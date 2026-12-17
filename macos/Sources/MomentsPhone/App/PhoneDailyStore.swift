import Foundation
import MomentsCore
import Observation
import SwiftData

/// Plain-value projection of a `DailyMoment` for iPhone pages (`phone-data` rule).
struct PhoneDailyMoment: Identifiable, Equatable, Hashable, Sendable {
    let id: String, circleID: String, sourceRecipient: DailyRecipient, isOwn: Bool
    let authorDisplayName: String, captureDate: Date?, createdAt: Date, mediaKind: MediaKind
    let placeName: String?, remarkText: String, previewKey: String
    let promotedMediaID: String?, promotedTripID: String?, promotedTripName: String?

    var isPromoted: Bool { promotedMediaID != nil && promotedTripID != nil }
    var canKeepInChapter: Bool { isOwn && !isPromoted }
    var displayDate: Date { captureDate ?? createdAt }
}

/// iPhone App-layer bridge for daily moments and S4-1a own-moment promotion.
/// Reads via isolated `ModelContext(container)` instances, assembles chapter covers
/// from `ChapterShelf`, and delegates writes to `DailyPromotionService`.
@MainActor
@Observable
final class PhoneDailyStore {
    private(set) var moments: [PhoneDailyMoment] = []
    private(set) var revision = 0
    /// S5a-3 quick-send / circle / face-binding coordinator (additive; does not alter existing members).
    var quickSend: PhoneDailyQuickSend?

    var isDailyCirclesEnabled: Bool { dailyCirclesEnabledProvider() }

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let shelf: ChapterShelf
    @ObservationIgnored private let previews: SharedPreviewFiles?
    @ObservationIgnored private let sharingScopeProvider: @MainActor () -> SharingScope
    @ObservationIgnored private let dailyCirclesEnabledProvider: @MainActor () -> Bool
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let onPromoted: (@MainActor (DailyPromotionResult) -> Void)?

    init(
        container: ModelContainer,
        shelf: ChapterShelf,
        previews: SharedPreviewFiles? = nil,
        sharingScope: @escaping @MainActor () -> SharingScope = { .selectedTrips([]) },
        dailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled },
        calendar: Calendar = .current,
        onPromoted: (@MainActor (DailyPromotionResult) -> Void)? = nil
    ) {
        self.container = container; self.shelf = shelf; self.previews = previews
        self.sharingScopeProvider = sharingScope; self.dailyCirclesEnabledProvider = dailyCirclesEnabled
        self.calendar = calendar; self.onPromoted = onPromoted
    }

    func refresh() {
        guard isDailyCirclesEnabled else {
            if !moments.isEmpty { moments = []; revision &+= 1 }
            return
        }
        let readContext = ModelContext(container)
        let fetched = (try? readContext.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.deletedAt == nil }))) ?? []
        let shelfNames = Dictionary(shelf.cards.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let missingTripIDs = Set(fetched.compactMap { m -> String? in
            guard let id = m.promotedTripID, shelfNames[id] == nil else { return nil }
            return id
        })
        var fallbackTripNames: [String: String] = [:]
        if !missingTripIDs.isEmpty, let trips = try? readContext.fetch(FetchDescriptor<Trip>()) {
            for trip in trips where missingTripIDs.contains(trip.id) { fallbackTripNames[trip.id] = trip.effectiveName }
        }
        moments = fetched.map { m in
            let promotedName = m.promotedTripID.flatMap { shelfNames[$0] ?? shelf.chapter(id: $0)?.name ?? fallbackTripNames[$0] }
            return PhoneDailyMoment(
                id: m.id, circleID: m.circleID, sourceRecipient: DailyPromotionService.sourceRecipient(for: m),
                isOwn: DailyPromotionService.canPromote(moment: m), authorDisplayName: m.authorDisplayName,
                captureDate: m.captureDate, createdAt: m.createdAt, mediaKind: m.mediaKind,
                placeName: Self.trimmedNonEmpty(m.aiPlaceName) ?? Self.trimmedNonEmpty(m.placeName),
                remarkText: m.remarkText, previewKey: SharedPreview.dailyMomentPreviewKey(momentID: m.id),
                promotedMediaID: m.promotedMediaID, promotedTripID: m.promotedTripID, promotedTripName: promotedName
            )
        }.sorted { lhs, rhs in
            if lhs.displayDate != rhs.displayDate { return rhs.displayDate < lhs.displayDate }
            if lhs.createdAt != rhs.createdAt { return rhs.createdAt < lhs.createdAt }
            return lhs.id < rhs.id
        }
        revision &+= 1
        quickSend?.refreshCircles()
    }

    func moment(id: String) -> PhoneDailyMoment? {
        guard isDailyCirclesEnabled else { return nil }
        _ = revision
        return moments.first { $0.id == id }
    }

    func previewFileURL(for momentID: String) -> URL? {
        guard isDailyCirclesEnabled, let previews else { return nil }
        let url = previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: momentID))
        return SharedPreviewFiles.isNonEmptyFile(at: url) ? url : nil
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
                id: rec.tripID, name: rec.name, startDate: start, endDate: end,
                isSharedWithPartner: rec.isSharedWithPartner, matchesCaptureDate: matchesDate, coverPhotoID: coverPhotoID
            )
        }
    }

    func pickerModel(for momentID: String) throws -> DailyPromotionPickerModel {
        DailyPromotionPickerModel(options: try chapterOptions(for: momentID))
    }

    @discardableResult
    func promoteOwn(
        momentID: String,
        to submission: DailyPromotionPickerSubmission,
        includeReplies: Bool = true,
        now: Date = .now
    ) throws -> DailyPromotionResult {
        let target: DailyPromotionTarget = switch submission {
        case .existingChapter(let tripID): .existingChapter(tripID: tripID)
        case .newChapter(let name): .newChapter(name: name)
        }
        let result = try DailyPromotionService.promote(
            momentID: momentID, to: target, in: ModelContext(container), previews: previews,
            includeReplies: includeReplies, calendar: calendar, now: now, dailyCirclesEnabled: isDailyCirclesEnabled
        )
        refresh()
        onPromoted?(result)
        return result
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
