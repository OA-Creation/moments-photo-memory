import Foundation
import MomentsCore
import Observation
import SwiftData
import UIKit

/// Plain-value projection of a `DailyCircle` for iPhone pages (`phone-data` rule).
struct PhoneDailyCircle: Identifiable, Equatable, Hashable, Sendable {
    let id: String, name: String, iconGlyph: String, isCouple: Bool, lastReadAt: Date?
    var info: DailyFeedCircleInfo { DailyFeedCircleInfo(id: id, name: name, isCouple: isCouple, lastReadAt: lastReadAt) }
}

/// Plain-value projection of a `DailyReply` for iPhone pages (`phone-data` rule).
struct PhoneDailyReply: Identifiable, Equatable, Hashable, Sendable {
    let id: String, dailyMomentID: String, parentReplyID: String?, isOwn: Bool
    let authorDisplayName: String, text: String, createdAt: Date
}

/// Plain-value projection of a `DailyMoment` for iPhone pages (`phone-data` rule).
struct PhoneDailyMoment: Identifiable, Equatable, Hashable, Sendable {
    let id: String, circleID: String, sourceRecipient: DailyRecipient, isOwn: Bool
    let authorDisplayName: String, captureDate: Date?, createdAt: Date, mediaKind: MediaKind
    let placeName: String?, remarkText: String, previewKey: String
    let promotedMediaID: String?, promotedTripID: String?, promotedTripName: String?
    var aiPlaceName: String? = nil, aiPlaceNote: String? = nil, circleName: String? = nil
    var isCoupleCircle: Bool = false, replies: [PhoneDailyReply] = []
    var likeCount: Int = 0, isLikedByMe: Bool = false, isUnread: Bool = false

    var isPromoted: Bool { promotedMediaID != nil && promotedTripID != nil }
    var canKeepInChapter: Bool { isOwn && !isPromoted }
    var displayDate: Date { captureDate ?? createdAt }
    var feedSummary: DailyFeedItemSummary {
        DailyFeedItemSummary(id: id, circleID: circleID, isCoupleCircle: isCoupleCircle, isOwn: isOwn, createdAt: createdAt, displayDate: displayDate)
    }
}

/// iPhone App-layer bridge for daily moments, circles, unread state, and S4-1a own-moment promotion.
@MainActor
@Observable
final class PhoneDailyStore {
    static let readMomentIDsKey = "moments.daily.readMomentIDs"

    private(set) var moments: [PhoneDailyMoment] = []
    private(set) var circles: [PhoneDailyCircle] = []
    private(set) var bindingCircles: [PersonBindingCircleSummary] = []
    private(set) var personBindings = PersonRecipientBindings()
    private(set) var readMomentIDs: Set<String>
    /// The library photos with a copy in Daily; nil while that is not known
    /// (``DailySentPhotos``).
    var sentPhotoIDs: Set<String>? { sentPhotos.photoIDs(at: dailyMomentRevision()) }
    private var sentPhotos = DailySentPhotos.Answer()
    private(set) var revision = 0
    private(set) var bindingsRevision = 0
    private(set) var isLockedForForeignAccount = false
    /// S5a-3 quick-send / circle / face-binding coordinator (additive; does not alter existing members).
    var quickSend: PhoneDailyQuickSend?

    var isDailyCirclesEnabled: Bool { dailyCirclesEnabledProvider() }
    var isBindingsAvailable: Bool { isDailyCirclesEnabled && !isLockedForForeignAccount && !isAccountLockedProvider() }

    /// `LibraryStore.dailyMomentRevision` of the open library.
    @ObservationIgnored var dailyMomentRevision: @MainActor () -> Int = { 0 }
    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let shelf: ChapterShelf
    @ObservationIgnored private let previews: SharedPreviewFiles?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let sharingScopeProvider: @MainActor () -> SharingScope
    @ObservationIgnored private let dailyCirclesEnabledProvider: @MainActor () -> Bool
    @ObservationIgnored private let isAccountLockedProvider: @MainActor () -> Bool
    @ObservationIgnored private let decisionStore: (any DecisionStore)?
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let onLocalSave: (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void
    @ObservationIgnored private let onPromoted: (@MainActor (DailyPromotionResult) -> Void)?
    @ObservationIgnored nonisolated(unsafe) private var decisionObserver: (any NSObjectProtocol)?
    @ObservationIgnored var reactionLookup: (String, String, ModelContext) throws -> DailyReaction? = { momentID, accountID, context in
        try DailyReaction.lookup(dailyMomentID: momentID, accountID: accountID, in: context)
    }
    @ObservationIgnored private let previewCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 80
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private var cachedPreviewSizes: [String: Set<Int>] = [:]
    @ObservationIgnored var previewDecoder: @Sendable (URL, Int) -> CGImage? = { url, maxPixelSize in
        ImageDecoding.thumbnail(at: url, maxPixelSize: maxPixelSize)
    }

    init(
        container: ModelContainer,
        shelf: ChapterShelf,
        previews: SharedPreviewFiles? = nil,
        defaults: UserDefaults = .standard,
        sharingScope: @escaping @MainActor () -> SharingScope = { .selectedTrips([]) },
        dailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled },
        isAccountLocked: @escaping @MainActor () -> Bool = { false },
        decisionStore: (any DecisionStore)? = nil,
        calendar: Calendar = .current,
        onLocalSave: @escaping (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void = { _, _ in },
        onPromoted: (@MainActor (DailyPromotionResult) -> Void)? = nil
    ) {
        self.container = container; self.shelf = shelf; self.previews = previews; self.defaults = defaults
        self.readMomentIDs = Set(defaults.stringArray(forKey: Self.readMomentIDsKey) ?? [])
        self.sharingScopeProvider = sharingScope; self.dailyCirclesEnabledProvider = dailyCirclesEnabled
        self.isAccountLockedProvider = isAccountLocked
        self.decisionStore = decisionStore; self.calendar = calendar
        self.onLocalSave = onLocalSave; self.onPromoted = onPromoted
        self.decisionObserver = NotificationCenter.default.addObserver(
            forName: .libraryDecisionChanged,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            if let key = notification.object as? String, key != PeopleDecisionKeys.recipientBindings {
                return
            }
            MainActor.assumeIsolated {
                self?.reloadPersonBindings()
            }
        }
    }

    deinit {
        if let decisionObserver {
            NotificationCenter.default.removeObserver(decisionObserver)
        }
    }

    /// Freezes and clears daily/binding state immediately when a foreign iCloud
    /// account is observed mid-session so stale bindings can neither display nor mutate.
    func lockForForeignAccountSwitch() {
        isLockedForForeignAccount = true
        sentPhotos.ids = nil
        previewCache.removeAllObjects()
        cachedPreviewSizes.removeAll()
        if !moments.isEmpty || !circles.isEmpty { moments = []; circles = []; revision &+= 1 }
        if !bindingCircles.isEmpty || !personBindings.isEmpty {
            bindingCircles = []; personBindings = PersonRecipientBindings(); bindingsRevision &+= 1
        }
    }

    var preview: DailyFeedPreview {
        guard isDailyCirclesEnabled else { return DailyFeedPreview(itemIDs: [], unreadCount: 0, totalCount: 0) }
        _ = revision
        return DailyFeedModel.preview(items: moments.map(\.feedSummary), lastReadByCircleID: lastReadByCircleID(), readMomentIDs: readMomentIDs)
    }

    var filterChips: [DailyFeedFilterChip] {
        guard isDailyCirclesEnabled else { return [] }
        _ = revision
        return DailyFeedModel.chips(items: moments.map(\.feedSummary), circles: circles.map(\.info), lastReadByCircleID: lastReadByCircleID(), readMomentIDs: readMomentIDs)
    }

    func previewMoments() -> [PhoneDailyMoment] {
        guard isDailyCirclesEnabled else { return [] }
        let byID = Dictionary(moments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return preview.itemIDs.compactMap { byID[$0] }
    }

    func filteredMoments(for filter: DailyFeedFilter) -> [PhoneDailyMoment] {
        guard isDailyCirclesEnabled else { return [] }
        _ = revision
        return DailyFeedModel.filtered(moments, by: filter) { $0.feedSummary }
    }

    func refresh() {
        // Asked for even with Daily off: what was sent before stays sent.
        let isLocked: Bool = isLockedForForeignAccount || isAccountLockedProvider()
        let readAt: Int = dailyMomentRevision()
        let sent: Set<String>? = isLocked ? nil : DailySentPhotos(defaults: defaults).photoIDs(in: ModelContext(container))
        if sentPhotos.ids != sent || sentPhotos.revision != readAt { sentPhotos = .init(ids: sent, revision: readAt) }
        guard isBindingsAvailable else {
            previewCache.removeAllObjects()
            cachedPreviewSizes.removeAll()
            if !moments.isEmpty || !circles.isEmpty { moments = []; circles = []; revision &+= 1 }
            if !bindingCircles.isEmpty || !personBindings.isEmpty {
                bindingCircles = []; personBindings = PersonRecipientBindings(); bindingsRevision &+= 1
            }
            quickSend?.refreshCircles()
            return
        }
        let readContext = ModelContext(container)
        let rawMoments: [DailyMoment] = (try? readContext.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.deletedAt == nil }))) ?? []
        let rawCircles: [DailyCircle] = (try? readContext.fetch(FetchDescriptor<DailyCircle>())) ?? []
        refreshBindingCircles(from: rawCircles)
        let loadedBindings = readStoredPersonBindings(in: readContext)
        if personBindings != loadedBindings { personBindings = loadedBindings; bindingsRevision &+= 1 }
        let rawReplies: [DailyReply] = (try? readContext.fetch(FetchDescriptor<DailyReply>())) ?? []
        let rawReactions: [DailyReaction] = (try? readContext.fetch(FetchDescriptor<DailyReaction>())) ?? []

        let fetched = Self.deduplicated(rawMoments, id: \.id) { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.createdAt > rhs.createdAt
        }
        let fetchedReplies = Self.deduplicated(rawReplies, id: \.id) { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.createdAt > rhs.createdAt
        }
        let fetchedReactions = Self.deduplicated(
            rawReactions,
            id: { DailyReaction.recordID(dailyMomentID: $0.dailyMomentID, accountID: $0.accountID) },
            isNewer: { $0.changedAt > $1.changedAt }
        )

        var circleRowsByID: [String: (row: DailyCircle, lastReadAt: Date?)] = [:]
        var circleOrder: [String] = []
        for row in rawCircles {
            if let existing = circleRowsByID[row.id] {
                let chosen = row.updatedAt > existing.row.updatedAt ? row : existing.row
                circleRowsByID[row.id] = (chosen, Self.newerDate(existing.lastReadAt, row.lastReadAt))
            } else {
                circleRowsByID[row.id] = (row, row.lastReadAt)
                circleOrder.append(row.id)
            }
        }
        circles = circleOrder.compactMap { id in
            guard let entry = circleRowsByID[id] else { return nil }
            let c = entry.row
            return PhoneDailyCircle(
                id: c.id, name: c.name, iconGlyph: c.iconGlyph,
                isCouple: Self.isCoupleCircle(c),
                lastReadAt: entry.lastReadAt
            )
        }
        let circleByID = Dictionary(circles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let lastReadMap = lastReadByCircleID()
        let repliesByMoment = Dictionary(grouping: fetchedReplies, by: \.dailyMomentID).mapValues { group in
            group.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }.map {
                PhoneDailyReply(id: $0.id, dailyMomentID: $0.dailyMomentID, parentReplyID: $0.parentReplyID,
                                isOwn: $0.authorAccountID == MomentsAccount.localID, authorDisplayName: $0.authorDisplayName,
                                text: $0.text, createdAt: $0.createdAt)
            }
        }
        let reactionsByMoment = Dictionary(grouping: fetchedReactions, by: \.dailyMomentID)
        let shelfNames = Dictionary(shelf.cards.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let missingTripIDs = Set(fetched.compactMap { m -> String? in
            guard let id = m.promotedTripID, shelfNames[id] == nil else { return nil }; return id
        })
        var fallbackTripNames: [String: String] = [:]
        if !missingTripIDs.isEmpty, let trips = try? readContext.fetch(FetchDescriptor<Trip>()) {
            for trip in trips where missingTripIDs.contains(trip.id) {
                fallbackTripNames[trip.id] = shelf.displayTitle(for: trip.id, realName: trip.effectiveName)
            }
        }
        let projected: [PhoneDailyMoment] = fetched.map { m in
            let promotedName = m.promotedTripID.flatMap { shelfNames[$0] ?? shelf.chapter(id: $0)?.name ?? fallbackTripNames[$0] }
            let recipient = DailyPromotionService.sourceRecipient(for: m), isOwn = DailyPromotionService.canPromote(moment: m)
            let isCouple = recipient == .couple
            let likes = (reactionsByMoment[m.id] ?? []).filter(\.isLiked)
            let summary = DailyFeedItemSummary(id: m.id, circleID: m.circleID, isCoupleCircle: isCouple, isOwn: isOwn, createdAt: m.createdAt, displayDate: m.captureDate ?? m.createdAt)
            return PhoneDailyMoment(
                id: m.id, circleID: m.circleID, sourceRecipient: recipient, isOwn: isOwn,
                authorDisplayName: m.authorDisplayName, captureDate: m.captureDate, createdAt: m.createdAt, mediaKind: m.mediaKind,
                placeName: Self.trimmedNonEmpty(m.aiPlaceName) ?? Self.trimmedNonEmpty(m.placeName),
                remarkText: m.remarkText, previewKey: SharedPreview.dailyMomentPreviewKey(momentID: m.id),
                promotedMediaID: m.promotedMediaID, promotedTripID: m.promotedTripID, promotedTripName: promotedName,
                aiPlaceName: Self.trimmedNonEmpty(m.aiPlaceName), aiPlaceNote: Self.trimmedNonEmpty(m.aiPlaceNote),
                circleName: circleByID[m.circleID]?.name, isCoupleCircle: isCouple,
                replies: repliesByMoment[m.id] ?? [], likeCount: likes.count,
                isLikedByMe: likes.contains { $0.accountID == MomentsAccount.localID },
                isUnread: DailyFeedModel.isUnread(summary, lastReadByCircleID: lastReadMap, readMomentIDs: readMomentIDs)
            )
        }
        moments = DailyFeedModel.orderedNewestFirst(projected) { $0.feedSummary }
        revision &+= 1
        quickSend?.refreshCircles()
    }

    func moment(id: String) -> PhoneDailyMoment? {
        guard isDailyCirclesEnabled else { return nil }
        _ = revision
        return moments.first { $0.id == id }
    }

    func markMomentRead(_ momentID: String) {
        guard isDailyCirclesEnabled, !momentID.isEmpty, readMomentIDs.insert(momentID).inserted else { return }
        defaults.set(Array(readMomentIDs).sorted(), forKey: Self.readMomentIDsKey)
        updateUnreadFlags()
    }

    func markFilterRead(_ filter: DailyFeedFilter, now: Date = .now) {
        guard isDailyCirclesEnabled else { return }
        let writeContext = ModelContext(container)
        writeContext.autosaveEnabled = false
        let storedCircles = (try? writeContext.fetch(FetchDescriptor<DailyCircle>())) ?? []
        var updatedCircleIDs: Set<String> = []
        for circle in storedCircles {
            let isCouple = Self.isCoupleCircle(circle)
            let matches: Bool = switch filter {
            case .all: true
            case .couple: isCouple
            case .circle(let circleID): !isCouple && circle.id == circleID
            }
            guard matches else { continue }
            if circle.lastReadAt.map({ $0 < now }) ?? true {
                circle.lastReadAt = now
                updatedCircleIDs.insert(circle.id)
            }
        }
        var circlesChanged = false
        if !updatedCircleIDs.isEmpty {
            guard writeContext.saveOrReport() else {
                writeContext.rollback()
                return
            }
            for i in circles.indices where updatedCircleIDs.contains(circles[i].id) {
                let c = circles[i]
                if c.lastReadAt.map({ $0 < now }) ?? true {
                    circles[i] = PhoneDailyCircle(
                        id: c.id, name: c.name, iconGlyph: c.iconGlyph,
                        isCouple: c.isCouple, lastReadAt: now
                    )
                }
            }
            circlesChanged = true
        }
        let updatedLastRead = lastReadByCircleID()
        var readIDsChanged = false
        for item in filteredMoments(for: filter) where DailyFeedModel.isUnread(item.feedSummary, lastReadByCircleID: updatedLastRead, readMomentIDs: readMomentIDs) {
            if readMomentIDs.insert(item.id).inserted { readIDsChanged = true }
        }
        if readIDsChanged {
            defaults.set(Array(readMomentIDs).sorted(), forKey: Self.readMomentIDsKey)
        }
        if circlesChanged || readIDsChanged {
            updateUnreadFlags()
        }
    }

    func previewFileURL(for momentID: String) -> URL? {
        guard isDailyCirclesEnabled, let previews else { return nil }
        let url = previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: momentID))
        return SharedPreviewFiles.isNonEmptyFile(at: url) ? url : nil
    }

    func cachedPreviewImage(for momentID: String, maxPixelSize: Int) -> UIImage? {
        guard isDailyCirclesEnabled else { return nil }
        return previewCache.object(forKey: Self.previewCacheKey(momentID: momentID, maxPixelSize: maxPixelSize))
    }

    func bestCachedPreviewImage(for momentID: String) -> UIImage? {
        guard isDailyCirclesEnabled, let sizes = cachedPreviewSizes[momentID] else { return nil }
        for size in sizes.sorted(by: >) {
            if let image = previewCache.object(forKey: Self.previewCacheKey(momentID: momentID, maxPixelSize: size)) {
                return image
            }
        }
        return nil
    }

    func loadPreviewImage(for momentID: String, maxPixelSize: Int = 900) async -> UIImage? {
        guard isDailyCirclesEnabled else { return nil }
        let key = Self.previewCacheKey(momentID: momentID, maxPixelSize: maxPixelSize)
        if let cached = previewCache.object(forKey: key) { return cached }
        guard let url = previewFileURL(for: momentID) else { return nil }
        let decoder = previewDecoder
        let cgImage = await Task.detached(priority: .userInitiated) {
            decoder(url, maxPixelSize)
        }.value
        guard isDailyCirclesEnabled, let cgImage else { return nil }
        let image = UIImage(cgImage: cgImage)
        previewCache.setObject(image, forKey: key, cost: cgImage.width * cgImage.height * 4)
        cachedPreviewSizes[momentID, default: []].insert(maxPixelSize)
        return image
    }

    private static func previewCacheKey(momentID: String, maxPixelSize: Int) -> NSString {
        "\(momentID)|\(maxPixelSize)" as NSString
    }

    @discardableResult
    func toggleLike(momentID: String, now: Date = .now) -> Bool {
        guard isDailyCirclesEnabled, !momentID.isEmpty else { return false }
        let writeContext = ModelContext(container)
        writeContext.autosaveEnabled = false
        let moment: DailyMoment?
        do {
            moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: writeContext)
        } catch {
            return false
        }
        guard let moment, moment.deletedAt == nil else { return false }
        let existingReaction: DailyReaction?
        do {
            existingReaction = try reactionLookup(momentID, MomentsAccount.localID, writeContext)
        } catch {
            return false
        }
        let reaction: DailyReaction
        if let existing = existingReaction {
            existing.isLiked.toggle()
            existing.changedAt = .edited(after: existing.changedAt, now: now)
            reaction = existing
        } else {
            let created = DailyReaction(dailyMomentID: momentID, accountID: MomentsAccount.localID, isLiked: true, changedAt: now)
            writeContext.insert(created)
            reaction = created
        }
        guard writeContext.saveOrReport() else {
            writeContext.rollback()
            return false
        }
        onLocalSave([SyncRecordKey(.dailyReaction, reaction.id)], [])
        refresh()
        return reaction.isLiked
    }

    @discardableResult
    func addReply(
        momentID: String, text: String, parentReplyID: String? = nil,
        authorDisplayName: String? = nil, id: String = UUID().uuidString, now: Date = .now
    ) -> PhoneDailyReply? {
        guard isDailyCirclesEnabled, !momentID.isEmpty else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalizedParentID: String?
        if let rawParentID = parentReplyID {
            guard let trimmedParentID = Self.trimmedNonEmpty(rawParentID) else { return nil }
            normalizedParentID = trimmedParentID
        } else {
            normalizedParentID = nil
        }
        let writeContext = ModelContext(container)
        writeContext.autosaveEnabled = false
        let moment: DailyMoment?
        do {
            moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: writeContext)
        } catch {
            return nil
        }
        guard let moment, moment.deletedAt == nil else { return nil }
        if let parentID = normalizedParentID {
            let parent: DailyReply?
            do {
                parent = try SyncModelCoding.find(
                    DailyReply.self,
                    #Predicate { $0.id == parentID && $0.dailyMomentID == momentID },
                    in: writeContext
                )
            } catch {
                return nil
            }
            guard parent != nil else { return nil }
        }
        let resolvedName = Self.trimmedNonEmpty(authorDisplayName) ?? AuthorNames.label(isOwn: true, defaults: defaults)
        let reply = DailyReply(
            id: id, dailyMomentID: momentID, parentReplyID: normalizedParentID,
            authorAccountID: MomentsAccount.localID, authorDisplayName: resolvedName,
            text: trimmed, createdAt: now, updatedAt: now
        )
        writeContext.insert(reply)
        guard writeContext.saveOrReport() else {
            writeContext.rollback()
            return nil
        }
        onLocalSave([SyncRecordKey(.dailyReply, reply.id)], [])
        refresh()
        return PhoneDailyReply(
            id: reply.id, dailyMomentID: reply.dailyMomentID, parentReplyID: reply.parentReplyID,
            isOwn: true, authorDisplayName: reply.authorDisplayName, text: reply.text, createdAt: reply.createdAt
        )
    }

    func chapterOptions(for momentID: String) throws -> [DailyPromotionChapterOption] {
        guard isDailyCirclesEnabled else { return [] }
        let readContext = ModelContext(container)
        guard let moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: readContext),
              moment.deletedAt == nil, DailyPromotionService.canPromote(moment: moment) else { return [] }
        let recs = try DailyPromotionService.recommendedChapters(
            for: moment, sharingScope: sharingScopeProvider(), in: readContext, calendar: calendar, dailyCirclesEnabled: true
        )
        let cardsByID = Dictionary(shelf.cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let anchorDay = calendar.startOfDay(for: moment.captureDate ?? moment.createdAt)
        return recs.map { rec in
            let card = cardsByID[rec.tripID]
            let coverPhotoID = card?.coverPhotoIDs.first ?? shelf.chapter(id: rec.tripID)?.covers.first?.id
            let start = rec.startDate ?? card?.startDate, end = rec.endDate ?? card?.endDate
            let matchesDate = rec.matchesCaptureDate || ((rec.startDate == nil || rec.endDate == nil) && Self.rangeCovers(day: anchorDay, start: start, end: end, calendar: calendar))
            return DailyPromotionChapterOption(
                id: rec.tripID, name: card?.name ?? shelf.displayTitle(for: rec.tripID, realName: rec.name), startDate: start, endDate: end,
                isSharedWithPartner: rec.isSharedWithPartner, matchesCaptureDate: matchesDate, coverPhotoID: coverPhotoID
            )
        }
    }

    func pickerModel(for momentID: String) throws -> DailyPromotionPickerModel {
        DailyPromotionPickerModel(options: try chapterOptions(for: momentID))
    }

    @discardableResult
    func promoteOwn(
        momentID: String, to submission: DailyPromotionPickerSubmission, includeReplies: Bool = true, now: Date = .now
    ) throws -> DailyPromotionResult {
        let target: DailyPromotionTarget = switch submission {
        case .existingChapter(let tripID): .existingChapter(tripID: tripID)
        case .newChapter(let name): .newChapter(name: name)
        }
        let result = try DailyPromotionService.promote(
            momentID: momentID, to: target, in: ModelContext(container), previews: previews,
            includeReplies: includeReplies, calendar: calendar, now: now, dailyCirclesEnabled: isDailyCirclesEnabled
        )
        if !result.alreadyPromoted {
            var savedKeys: Set<SyncRecordKey> = [SyncRecordKey(.trip, result.tripID), SyncRecordKey(.mediaItem, result.mediaItemID)]
            if let previews, SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: result.mediaItemID)) {
                savedKeys.insert(SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: result.mediaItemID)))
            }
            let readContext = ModelContext(container), targetMediaID: String? = result.mediaItemID
            for o in (try? readContext.fetch(FetchDescriptor<PlaceOverride>(predicate: #Predicate { $0.mediaID == targetMediaID }))) ?? [] {
                savedKeys.insert(SyncRecordKey(.placeOverride, o.id))
            }
            if let memoryID = result.memoryID {
                savedKeys.insert(SyncRecordKey(.memory, memoryID))
                for c in (try? readContext.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.memoryID == memoryID }))) ?? [] {
                    savedKeys.insert(SyncRecordKey(.comment, c.id))
                }
            }
            onLocalSave(savedKeys, [])
        }
        refresh(); onPromoted?(result); return result
    }

    private func lastReadByCircleID() -> [String: Date] {
        var map: [String: Date] = [:]
        for c in circles {
            guard let t = c.lastReadAt else { continue }
            let key = c.isCouple ? DailyFeedModel.coupleCircleID : c.id
            if let existing = map[key] {
                if t > existing { map[key] = t }
            } else {
                map[key] = t
            }
        }
        return map
    }

    private func updateUnreadFlags() {
        let map = lastReadByCircleID()
        for i in moments.indices { moments[i].isUnread = DailyFeedModel.isUnread(moments[i].feedSummary, lastReadByCircleID: map, readMomentIDs: readMomentIDs) }
        revision &+= 1
    }

    private static func isCoupleCircle(_ circle: DailyCircle) -> Bool {
        circle.id == SyncModelCoding.coupleCircleID || circle.zoneName == SyncSpace.shared.defaultZoneName
    }

    private static func newerDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (l?, r?): l > r ? l : r
        case let (l?, nil): l
        case let (nil, r?): r
        case (nil, nil): nil
        }
    }

    private static func deduplicated<T>(_ items: [T], id: (T) -> String, isNewer: (T, T) -> Bool) -> [T] {
        var chosen: [String: T] = [:]
        var order: [String] = []
        for item in items {
            let key = id(item)
            if let existing = chosen[key] {
                if isNewer(item, existing) { chosen[key] = item }
            } else {
                chosen[key] = item
                order.append(key)
            }
        }
        return order.compactMap { chosen[$0] }
    }

    func reloadPersonBindings() {
        guard isBindingsAvailable else {
            if !personBindings.isEmpty || !bindingCircles.isEmpty {
                personBindings = PersonRecipientBindings()
                bindingCircles = []
                bindingsRevision &+= 1
            }
            return
        }
        let readContext = ModelContext(container)
        refreshBindingCircles(in: readContext)
        let loaded = readStoredPersonBindings(in: readContext)
        if personBindings != loaded { personBindings = loaded; bindingsRevision &+= 1 }
    }

    func binding(for personID: String) -> PersonRecipientBinding? {
        guard isBindingsAvailable else { return nil }
        _ = bindingsRevision
        return personBindings.binding(for: personID)
    }

    func circleName(for circleID: String) -> String? {
        guard isBindingsAvailable else { return nil }
        _ = bindingsRevision
        return bindingCircles.first(where: { $0.id == circleID })?.name
    }

    @discardableResult
    func setPersonBinding(
        for personID: String, target: PersonRecipientTarget, autoSend: Bool = false, relation: PersonRelation?, now: Date = .now
    ) throws -> PersonRecipientBindings {
        guard isBindingsAvailable else { return PersonRecipientBindings() }
        let readContext = ModelContext(container)
        if case .circle(let rawCircleID) = target {
            let trimmedCircleID = rawCircleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCircleID.isEmpty else { throw PersonBindingValidationError.emptyCircleID }
            refreshBindingCircles(in: readContext)
            guard trimmedCircleID != SyncModelCoding.coupleCircleID,
                  bindingCircles.contains(where: { $0.id == trimmedCircleID }) else {
                return personBindings
            }
        }
        let updated = try readStoredPersonBindings(in: readContext).setting(
            target, autoSend: autoSend, for: personID, relation: relation, updatedAt: now
        )
        guard persistPersonBindings(updated, now: now) else { return personBindings }
        personBindings = updated; bindingsRevision &+= 1
        onLocalSave([SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)], [])
        return updated
    }

    @discardableResult
    func setPartnerAutoSend(_ enabled: Bool, for personID: String, relation: PersonRelation?, now: Date = .now) throws -> PersonRecipientBindings {
        guard isBindingsAvailable else { return PersonRecipientBindings() }
        guard let existing = personBindings.binding(for: personID),
              PersonRecipientBindings.canEnableAutoSend(relation: relation, target: existing.target) else { return personBindings }
        return try setPersonBinding(for: personID, target: existing.target, autoSend: enabled, relation: relation, now: now)
    }

    @discardableResult
    func removePersonBinding(for personID: String) -> PersonRecipientBindings {
        guard isBindingsAvailable else { return PersonRecipientBindings() }
        let before = readStoredPersonBindings(in: ModelContext(container))
        let updated = before.removing(personID: personID)
        guard updated != before else {
            if personBindings != updated { personBindings = updated; bindingsRevision &+= 1 }
            return updated
        }
        guard persistPersonBindings(updated, now: .now) else { return personBindings }
        personBindings = updated; bindingsRevision &+= 1
        let syncKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)
        onLocalSave(updated.isEmpty ? [] : [syncKey], updated.isEmpty ? [syncKey] : [])
        return updated
    }

    private func readStoredPersonBindings(in context: ModelContext) -> PersonRecipientBindings {
        if let decisionStore {
            return PersonBindingStore.activeBindings(decisionStore, dailyCirclesEnabled: isBindingsAvailable)
        }
        return PersonBindingStore.bindings(in: context)
    }

    private func persistPersonBindings(_ updated: PersonRecipientBindings, now: Date) -> Bool {
        if let decisionStore {
            PersonBindingStore.save(updated, defaults: decisionStore)
            return true
        }
        let writeContext = ModelContext(container)
        writeContext.autosaveEnabled = false
        PersonBindingStore.write(updated, in: writeContext, now: now)
        guard writeContext.saveOrReport() else {
            writeContext.rollback()
            return false
        }
        PersonBindingStore.syncInMemoryCache(updated, container: container, postNotification: false)
        return true
    }

    private func refreshBindingCircles(in readContext: ModelContext) {
        let rawCircles = (try? readContext.fetch(FetchDescriptor<DailyCircle>())) ?? []
        refreshBindingCircles(from: rawCircles)
    }

    private func refreshBindingCircles(from rawCircles: [DailyCircle]) {
        let deduped = Self.deduplicated(rawCircles, id: \.id) { lhs, rhs in
            lhs.updatedAt > rhs.updatedAt
        }
        let projected: [PersonBindingCircleSummary] = deduped.compactMap { circle -> (summary: PersonBindingCircleSummary, lastSentAt: Date?)? in
            guard !Self.isCoupleCircle(circle) else { return nil }
            let trimmed = circle.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (PersonBindingCircleSummary(id: circle.id, name: trimmed), circle.lastSentAt)
        }.sorted { lhs, rhs in
            if lhs.lastSentAt != rhs.lastSentAt { return (lhs.lastSentAt ?? .distantPast) > (rhs.lastSentAt ?? .distantPast) }
            let cmp = lhs.summary.name.localizedCaseInsensitiveCompare(rhs.summary.name)
            return cmp != .orderedSame ? cmp == .orderedAscending : lhs.summary.id < rhs.summary.id
        }.map(\.summary)
        if bindingCircles != projected { bindingCircles = projected; bindingsRevision &+= 1 }
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func rangeCovers(day: Date, start: Date?, end: Date?, calendar: Calendar) -> Bool {
        guard let a = start ?? end, let b = end ?? start else { return false }
        let lower = calendar.startOfDay(for: a < b ? a : b), upper = calendar.startOfDay(for: a < b ? b : a)
        return day.isOnOrAfter(lower) && day.isOnOrBefore(upper)
    }
}
