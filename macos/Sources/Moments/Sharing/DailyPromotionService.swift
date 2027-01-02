// high-risk: sharing: promotes own daily moments into chapters and writes MediaItem, Memory, Comment and preview files
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData

enum DailyPromotionError: Error, Equatable, Sendable {
    case featureDisabled, momentNotFound, momentDeleted, targetChapterNotFound, emptyChapterName
    /// Blocked when promoting another person's moment without `allowOthers`, or a foreign `.onlyMe` moment.
    case notOwnMoment
    case previewCopyFailed, sourceEncodingFailed, saveFailed
}

enum DailyPromotionTarget: Equatable, Sendable {
    case existingChapter(tripID: String)
    case newChapter(name: String)
}

struct DailyPromotionRecommendation: Equatable, Sendable, Identifiable {
    let tripID: String, name: String, startDate: Date?, endDate: Date?
    let isSharedWithPartner: Bool, matchesCaptureDate: Bool
    var id: String { tripID }
}

struct DailyPromotionResult: Equatable, Sendable {
    let momentID: String, sourceRecipient: DailyRecipient, mediaItemID: String, tripID: String, memoryID: String?
    let createdNewChapter: Bool, linkedExistingMedia: Bool, alreadyPromoted: Bool
}

/// Promotes a `DailyMoment` into a chapter (`Trip`) behind ``DailyCirclesFlag``:
/// own moments directly (S4-1a), and friend/partner moments as independent sanitized
/// copies with immutable `dailySourceJSON` provenance when `allowOthers` is `true` (S4-1b).
/// A promoted photo simply follows the chapter the user chooses: if the chapter is shared,
/// it syncs like any other own photo in that chapter; if not, it stays private.
enum DailyPromotionService {
    static func sourceRecipient(for moment: DailyMoment) -> DailyRecipient {
        sourceRecipient(forCircleID: moment.circleID)
    }

    static func sourceRecipient(forCircleID circleID: String) -> DailyRecipient {
        let trimmed = circleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == SyncModelCoding.coupleCircleID { return .couple }
        return trimmed.isEmpty ? .onlyMe : .circle(id: trimmed)
    }

    /// Whether `moment` was authored by this device's person.
    static func isOwnMoment(_ moment: DailyMoment) -> Bool {
        moment.authorAccountID == MomentsAccount.localID
    }

    /// Own daily moments are always eligible; friend/partner daily moments
    /// (S4-1b) are eligible when `allowOthers` is `true` and the moment
    /// belongs to the couple stream or a circle (never `.onlyMe`).
    static func canPromote(moment: DailyMoment, allowOthers: Bool = false) -> Bool {
        if isOwnMoment(moment) { return true }
        guard allowOthers else { return false }
        let author = moment.authorAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !author.isEmpty, sourceRecipient(for: moment) != .onlyMe else { return false }
        return true
    }

    @MainActor
    static func recommendedChapters(
        for moment: DailyMoment,
        sharingScope: SharingScope = .selectedTrips([]),
        in context: ModelContext,
        calendar: Calendar = .current,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        allowOthers: Bool = false
    ) throws -> [DailyPromotionRecommendation] {
        guard dailyCirclesEnabled, moment.deletedAt == nil, canPromote(moment: moment, allowOthers: allowOthers) else { return [] }
        let anchorDay = calendar.startOfDay(for: moment.captureDate ?? moment.createdAt)
        return try context.fetch(FetchDescriptor<Trip>())
            .filter { $0.mergeOverrideID == nil }
            .map {
                DailyPromotionRecommendation(
                    tripID: $0.id,
                    name: $0.effectiveName,
                    startDate: $0.startDate,
                    endDate: $0.endDate,
                    isSharedWithPartner: sharingScope.contains(tripID: $0.id),
                    matchesCaptureDate: tripCovers(day: anchorDay, trip: $0, calendar: calendar)
                )
            }
            .sorted { lhs, rhs in
                if lhs.matchesCaptureDate != rhs.matchesCaptureDate { return lhs.matchesCaptureDate }
                let l = lhs.endDate ?? lhs.startDate ?? .distantPast, r = rhs.endDate ?? rhs.startDate ?? .distantPast
                return l != r ? r < l : lhs.tripID < rhs.tripID
            }
    }

    @MainActor
    @discardableResult
    static func promote(
        momentID: String,
        to target: DailyPromotionTarget,
        in context: ModelContext,
        previews: SharedPreviewFiles? = SharedPreviewFiles.standard,
        includeReplies: Bool = true,
        calendar: Calendar = .current,
        now: Date = .now,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        allowOthers: Bool = false,
        saveWorkContext: (ModelContext) throws -> Void = { try $0.save() }
    ) throws -> DailyPromotionResult {
        guard dailyCirclesEnabled else {
            MomentsLog.notice(.sharing, "daily-promote-refused-flag-off")
            throw DailyPromotionError.featureDisabled
        }

        // Run all promotion fetches, inserts and saves in a dedicated context so a
        // preview-copy or save failure drops only this context and never rolls back
        // unrelated unsaved edits in the caller's context.
        let workContext = ModelContext(context.container)
        workContext.autosaveEnabled = false

        guard let moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: workContext) else {
            throw DailyPromotionError.momentNotFound
        }
        guard moment.deletedAt == nil else { throw DailyPromotionError.momentDeleted }
        guard canPromote(moment: moment, allowOthers: allowOthers) else {
            MomentsLog.notice(.sharing, "daily-promote-blocked-not-own-moment")
            throw DailyPromotionError.notOwnMoment
        }

        let recipient = sourceRecipient(for: moment)

        if let mediaID = moment.promotedMediaID, let tripID = moment.promotedTripID,
           let media = try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == mediaID }, in: workContext),
           media.deletedAt == nil,
           try SyncModelCoding.find(Trip.self, #Predicate { $0.id == tripID }, in: workContext) != nil {
            let firstWord = try ownWords(for: moment, includeReplies: includeReplies, in: workContext).first?.text
            let memoryID: String? = firstWord.flatMap { lead in
                media.memories.first(where: {
                    $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == lead
                        && ($0.authorAccountID ?? MomentsAccount.localID) == MomentsAccount.localID
                })?.id
            }
            return DailyPromotionResult(
                momentID: moment.id, sourceRecipient: recipient, mediaItemID: media.id, tripID: tripID,
                memoryID: memoryID, createdNewChapter: false, linkedExistingMedia: false, alreadyPromoted: true
            )
        }

        let captureDate = moment.captureDate ?? moment.createdAt
        let (trip, createdNew) = try resolveTrip(
            target: target, captureDay: calendar.startOfDay(for: captureDate), now: now, in: workContext
        )
        let isOwn = isOwnMoment(moment)
        let dailySourceJSON: String? = isOwn
            ? nil
            : try buildDailySourceJSON(for: moment, includeReplies: includeReplies, in: workContext)
        let (mediaItem, linkedExisting, writtenPreviewID) = try resolveMediaItem(
            for: moment, isOwn: isOwn, dailySourceJSON: dailySourceJSON,
            in: trip, previews: previews,
            captureDate: captureDate, calendar: calendar, now: now, in: workContext
        )
        var saved = false
        defer {
            if !saved, let writtenPreviewID {
                previews?.remove(mediaID: writtenPreviewID)
            }
        }
        let memoryID = try migrateWords(for: moment, onto: mediaItem, includeReplies: includeReplies, in: workContext)

        // Local-only promotion markers; never touch `moment.updatedAt` or synced fields.
        moment.promotedMediaID = mediaItem.id
        moment.promotedTripID = trip.id
        do {
            try saveWorkContext(workContext)
            saved = true
        } catch {
            MomentsLog.error(.sharing, "daily-promote-save-failed", error: error)
            throw DailyPromotionError.saveFailed
        }
        MomentsLog.notice(.sharing, "daily-promoted")
        return DailyPromotionResult(
            momentID: moment.id, sourceRecipient: recipient, mediaItemID: mediaItem.id, tripID: trip.id,
            memoryID: memoryID, createdNewChapter: createdNew, linkedExistingMedia: linkedExisting, alreadyPromoted: false
        )
    }

    // MARK: - Helpers

    private static func resolveTrip(
        target: DailyPromotionTarget, captureDay: Date, now: Date, in context: ModelContext
    ) throws -> (trip: Trip, createdNew: Bool) {
        switch target {
        case .existingChapter(let tripID):
            guard let trip = try SyncModelCoding.find(Trip.self, #Predicate { $0.id == tripID }, in: context) else {
                throw DailyPromotionError.targetChapterNotFound
            }
            var changed = false
            if let s = trip.startDate { if captureDay < s { trip.startDate = captureDay; changed = true } } else { trip.startDate = captureDay; changed = true }
            if let e = trip.endDate { if e < captureDay { trip.endDate = captureDay; changed = true } } else { trip.endDate = captureDay; changed = true }
            if changed { trip.updatedAt = .edited(after: trip.updatedAt, now: now); trip.updatedBy = MomentsAccount.localID }
            return (trip, false)
        case .newChapter(let rawName):
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw DailyPromotionError.emptyChapterName }
            let trip = Trip(id: UUID().uuidString, name: trimmed, startDate: captureDay, endDate: captureDay, updatedAt: now, updatedBy: MomentsAccount.localID)
            context.insert(trip)
            return (trip, true)
        }
    }

    private static func resolveMediaItem(
        for moment: DailyMoment, isOwn: Bool, dailySourceJSON: String?,
        in trip: Trip, previews: SharedPreviewFiles?,
        captureDate: Date, calendar: Calendar, now: Date, in context: ModelContext
    ) throws -> (item: MediaItem, linkedExisting: Bool, writtenPreviewID: String?) {
        if isOwn, let existing = try findReusableLocalMedia(for: moment, targetTripID: trip.id, in: context) {
            if existing.trip?.id != trip.id || existing.tripID != trip.id {
                existing.trip = trip; existing.tripID = trip.id
                existing.updatedAt = .edited(after: existing.updatedAt, now: now); existing.updatedBy = MomentsAccount.localID
            }
            return (existing, true, nil)
        }
        let previewData = previews?.data(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: moment.id))
        let scrubbedPreviewData: Data?
        if let previewData {
            if isOwn {
                scrubbedPreviewData = previewData
            } else if let stripped = SharedPreview.stripMetadataSegments(from: previewData) {
                scrubbedPreviewData = stripped
            } else if let rendered = SharedPreview.render(imageData: previewData)?.data {
                scrubbedPreviewData = rendered
            } else {
                MomentsLog.error(.sharing, "daily-promote-preview-copy-failed")
                throw DailyPromotionError.previewCopyFailed
            }
        } else {
            scrubbedPreviewData = nil
        }
        let size = scrubbedPreviewData.flatMap(pixelDimensions(of:)) ?? (0, 0)
        let newItem = MediaItem(
            id: UUID().uuidString, captureDate: captureDate, kind: moment.mediaKind,
            width: size.0, height: size.1, source: .file, trip: trip,
            updatedAt: now, updatedBy: MomentsAccount.localID,
            originalContentHash: isOwn ? moment.originalContentHash : nil,
            localDayKey: PhotoNoteDay.key(for: captureDate, calendar: calendar),
            photosLocalIdentifier: isOwn ? moment.photosLocalIdentifier : nil,
            dailySourceJSON: dailySourceJSON
        )
        newItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        newItem.ownerAccountID = MomentsAccount.localID

        var writtenPreviewID: String?
        if let scrubbedPreviewData, let previews {
            do { _ = try previews.write(scrubbedPreviewData, mediaID: newItem.id); writtenPreviewID = newItem.id }
            catch {
                MomentsLog.error(.sharing, "daily-promote-preview-copy-failed", error: error)
                throw DailyPromotionError.previewCopyFailed
            }
        }
        context.insert(newItem)
        let coarsePlace = (moment.aiPlaceName ?? moment.placeName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let coarsePlace, !coarsePlace.isEmpty {
            context.insert(PlaceOverride(mediaID: newItem.id, accountID: MomentsAccount.localID, nameOverride: coarsePlace, updatedAt: now, updatedBy: MomentsAccount.localID, mediaItem: newItem))
        }
        return (newItem, false, writtenPreviewID)
    }

    private static func findReusableLocalMedia(
        for moment: DailyMoment, targetTripID: String, in context: ModelContext
    ) throws -> MediaItem? {
        func isReusableOwnMedia(_ item: MediaItem) -> Bool {
            guard item.deletedAt == nil, item.dailySourceJSON == nil, SyncModelCoding.isOwnPhoto(item) else { return false }
            let existingTripID = item.trip?.id ?? item.tripID
            return existingTripID == nil || existingTripID == targetTripID
        }
        if let localID = moment.photosLocalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !localID.isEmpty,
           let hit = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.photosLocalIdentifier == localID })).first(where: isReusableOwnMedia) { return hit }
        if let hash = moment.originalContentHash?.trimmingCharacters(in: .whitespacesAndNewlines), !hash.isEmpty,
           let hit = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.originalContentHash == hash })).first(where: isReusableOwnMedia) { return hit }
        return nil
    }

    private static func buildDailySourceJSON(
        for moment: DailyMoment,
        includeReplies: Bool,
        in context: ModelContext
    ) throws -> String {
        let recipient = sourceRecipient(for: moment)
        let circleName: String
        let circleKindRaw: String
        var memberNames: [String: String] = [:]

        switch recipient {
        case .couple:
            circleKindRaw = PromotedDailyCircleKind.couple.rawValue
            let coupleID = SyncModelCoding.coupleCircleID
            if let circle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == coupleID }, in: context) {
                circleName = circle.name
                memberNames = decodeMemberNames(circle.memberNamesJSON)
            } else {
                circleName = ""
            }
        case .circle(let circleID):
            if let circle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == circleID }, in: context) {
                circleName = circle.name
                circleKindRaw = (circle.kind == .direct)
                    ? PromotedDailyCircleKind.direct.rawValue
                    : PromotedDailyCircleKind.group.rawValue
                memberNames = decodeMemberNames(circle.memberNamesJSON)
            } else {
                circleName = ""
                circleKindRaw = PromotedDailyCircleKind.group.rawValue
            }
        case .onlyMe:
            throw DailyPromotionError.notOwnMoment
        }

        let targetMomentID = moment.id
        let allReplies = try context.fetch(FetchDescriptor<DailyReply>(predicate: #Predicate {
            $0.dailyMomentID == targetMomentID
        }))

        var forbiddenAccountIDs: Set<String> = [MomentsAccount.localID]
        let momentAuthorID = moment.authorAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !momentAuthorID.isEmpty { forbiddenAccountIDs.insert(momentAuthorID) }
        for memberKey in memberNames.keys {
            let trimmedKey = memberKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty { forbiddenAccountIDs.insert(trimmedKey) }
        }
        for reply in allReplies {
            let replyAuthorID = reply.authorAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !replyAuthorID.isEmpty { forbiddenAccountIDs.insert(replyAuthorID) }
        }

        func displayName(explicit: String, accountID: String) -> String {
            let sanitizedExplicit = PromotedDailySource.sanitizedDisplayName(
                explicit, forbiddenAccountIDs: forbiddenAccountIDs
            )
            if !sanitizedExplicit.isEmpty { return sanitizedExplicit }
            if let mapped = memberNames[accountID] {
                let sanitizedMapped = PromotedDailySource.sanitizedDisplayName(
                    mapped, forbiddenAccountIDs: forbiddenAccountIDs
                )
                if !sanitizedMapped.isEmpty { return sanitizedMapped }
            }
            return ""
        }

        let friendReplies: [PromotedDailyReplySnapshot] = includeReplies
            ? allReplies.compactMap { reply in
                guard reply.authorAccountID != MomentsAccount.localID else { return nil }
                let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return PromotedDailyReplySnapshot(
                    id: reply.id,
                    authorDisplayName: displayName(explicit: reply.authorDisplayName, accountID: reply.authorAccountID),
                    text: text,
                    createdAtMs: PromotedDailySource.timestampMs(reply.createdAt)
                )
            }
            : []

        let source = PromotedDailySource(
            authorDisplayName: displayName(explicit: moment.authorDisplayName, accountID: moment.authorAccountID),
            circleName: circleName,
            circleKindRaw: circleKindRaw,
            publishedAtMs: PromotedDailySource.timestampMs(moment.createdAt),
            remarkText: moment.remarkText,
            friendReplies: friendReplies,
            sourceDailyMomentID: moment.id,
            forbiddenAccountIDs: forbiddenAccountIDs
        )
        guard let encoded = source.encodedJSON() else {
            MomentsLog.error(.sharing, "daily-promote-source-encoding-failed")
            throw DailyPromotionError.sourceEncodingFailed
        }
        return encoded
    }

    private static func decodeMemberNames(_ json: String) -> [String: String] {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func ownWords(
        for moment: DailyMoment, includeReplies: Bool, in context: ModelContext
    ) throws -> [(text: String, createdAt: Date, updatedAt: Date)] {
        var words: [(text: String, createdAt: Date, updatedAt: Date)] = []
        if isOwnMoment(moment) {
            let remark = moment.remarkText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remark.isEmpty {
                words.append((text: remark, createdAt: moment.createdAt, updatedAt: moment.updatedAt))
            }
        }
        if includeReplies {
            let targetMomentID = moment.id
            let ownAccountID = MomentsAccount.localID
            let replies = try context.fetch(FetchDescriptor<DailyReply>(predicate: #Predicate {
                $0.dailyMomentID == targetMomentID && $0.authorAccountID == ownAccountID
            }))
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            for reply in replies {
                let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                words.append((text: text, createdAt: reply.createdAt, updatedAt: reply.updatedAt))
            }
        }
        return words
    }

    private static func migrateWords(
        for moment: DailyMoment, onto mediaItem: MediaItem, includeReplies: Bool, in context: ModelContext
    ) throws -> String? {
        let words = try ownWords(for: moment, includeReplies: includeReplies, in: context)
        guard let lead = words.first else { return nil }
        let ownAccountID = MomentsAccount.localID
        let memory: Memory
        if let existing = mediaItem.memories.first(where: {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == lead.text
                && ($0.authorAccountID ?? ownAccountID) == ownAccountID
        }) {
            memory = existing
        } else {
            let created = Memory(
                text: lead.text, author: .me, authorAccountID: ownAccountID,
                createdAt: lead.createdAt, updatedAt: lead.updatedAt, updatedBy: ownAccountID, mediaItem: mediaItem
            )
            context.insert(created); memory = created
        }
        for followUp in words.dropFirst() {
            context.insert(Comment(
                memoryID: memory.id, text: followUp.text, authorAccountID: ownAccountID,
                createdAt: followUp.createdAt, updatedAt: followUp.updatedAt
            ))
        }
        return memory.id
    }

    private static func tripCovers(day: Date, trip: Trip, calendar: Calendar) -> Bool {
        guard let a = trip.startDate ?? trip.endDate, let b = trip.endDate ?? trip.startDate else { return false }
        let start = calendar.startOfDay(for: a < b ? a : b), end = calendar.startOfDay(for: a < b ? b : a)
        return day.isOnOrAfter(start) && day.isOnOrBefore(end)
    }

    private static func pixelDimensions(of data: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), // design-allow: image-decode 只读元数据获取日常预览图宽高
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { return nil }
        return (w, h)
    }
}
