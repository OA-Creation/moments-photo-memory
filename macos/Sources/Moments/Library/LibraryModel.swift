import Foundation
import Observation
import SwiftData
import MomentsCore

enum LibrarySortOrder: String, CaseIterable, Sendable {
    case oldestFirst
    case newestFirst
}

enum LibraryMediaTypeFilter: String, CaseIterable, Sendable {
    case all
    case photo
    case video
    case live
    case screenshot
    /// Starred items of any kind; a top-row choice next to All.
    case favorite
}

enum LibraryMemoryFilter: String, CaseIterable, Sendable {
    case all
    case hasMemory
    case noMemory
    case partnerWrote
    case bothWrote

    /// Whether filtering distinguishes who wrote the memory (own vs partner).
    var needsAuthorSplit: Bool {
        self == .partnerWrote || self == .bothWrote
    }
}

/// Formats video duration as `0:14`, `1:23`, or `1:02:03` for grid badges.
enum LibraryMediaDurationFormat {
    static func text(for duration: Double?) -> String? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        let totalSeconds: Int = max(1, Int(duration.rounded()))
        let hours: Int = totalSeconds / 3_600
        let minutes: Int = (totalSeconds % 3_600) / 60
        let seconds: Int = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

enum LibraryGrouping: String, CaseIterable, Sendable {
    /// What the Library shows: each chapter is a section, and photos in no
    /// chapter are sections by month, so the whole page reads as one line of
    /// time.
    case story
    case trip
    case place
    case type
    case month
}

enum LibraryLaunchState {
    static let appStorageKey = "moments.library.firstLaunchCompleted"

    static func shouldShowImportFlow(hasCompletedFirstLaunch: Bool, itemCount: Int) -> Bool {
        !hasCompletedFirstLaunch && itemCount == 0
    }
}

struct LibraryPlaceOption: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
}

/// The filters that shape the Library before it is grouped.
///
/// The model deliberately stays separate from SwiftData. It makes the AND
/// semantics testable with synthetic models and leaves relationship-derived
/// values (favorites, overrides, and memories) out of schema predicates.
struct LibraryFilterCriteria: Equatable, Sendable {
    var fromDate: Date?
    var toDate: Date?
    var placeID: String?
    var mediaType: LibraryMediaTypeFilter
    var favoritesOnly: Bool
    var tripKey: String?
    var memoryFilter: LibraryMemoryFilter
    /// Optional tag identifier or normalized/display name.
    var tagID: String?
    /// Local Person identifiers; a photo matches when every selected person
    /// appears in it (AND semantics, matching iPhone `ChapterFilter`). The
    /// relationship is resolved by the caller from FaceObservation records so
    /// the media schema stays independent from the private People data.
    var personIDs: Set<String>
    /// Single-person convenience bridge preserving existing call sites and tests.
    var personID: String? {
        get { personIDs.count == 1 ? personIDs.first : personIDs.sorted().first }
        set {
            if let id = newValue, !id.isEmpty {
                personIDs = [id]
            } else {
                personIDs = []
            }
        }
    }
    /// Words typed in the search field; matched against place, trip, memory
    /// and tags.
    var searchText: String

    init(
        fromDate: Date? = nil,
        toDate: Date? = nil,
        placeID: String? = nil,
        mediaType: LibraryMediaTypeFilter = .all,
        favoritesOnly: Bool = false,
        tripKey: String? = nil,
        memoryFilter: LibraryMemoryFilter = .all,
        tagID: String? = nil,
        personID: String? = nil,
        personIDs: Set<String> = [],
        searchText: String = ""
    ) {
        self.fromDate = fromDate
        self.toDate = toDate
        self.placeID = placeID
        // Favorites is picked like a media type but filters by the star.
        self.mediaType = mediaType == .favorite ? .all : mediaType
        self.favoritesOnly = favoritesOnly || mediaType == .favorite
        self.tripKey = tripKey
        self.memoryFilter = memoryFilter
        self.tagID = tagID
        var resolvedPeople: Set<String> = Set(personIDs.filter { !$0.isEmpty })
        if let personID, !personID.isEmpty {
            resolvedPeople.insert(personID)
        }
        self.personIDs = resolvedPeople
        self.searchText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let `default` = LibraryFilterCriteria()

    var isFiltered: Bool {
        self != .default
    }
}

struct LibrarySection: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let itemIDs: [String]
    let startDate: Date?
    let endDate: Date?
    /// The videos among `itemIDs`: the heading counts them apart from the
    /// photos. (A burst is never a video.)
    var videoCount: Int = 0
    /// Photos and videos before bursts were folded, each photo of a burst
    /// counted; `nil` for a section that was never folded (`itemIDs` holds
    /// them all).
    var unfoldedCount: Int? = nil

    /// The cells: a folded burst is one.
    var count: Int { itemIDs.count }

    /// The heading's photos and videos, each photo of a burst counted, as
    /// the chapter's card counts them.
    var media: MediaCounts { MediaCounts(all: unfoldedCount ?? count, videos: videoCount) }
}

struct LibraryMemorySnapshot: Equatable, Sendable {
    let id: String
    let text: String
    let updatedAt: Date
    let revision: Int
    let author: MemoryAuthor
    let authorAccountID: String?

    init(
        id: String,
        text: String,
        updatedAt: Date,
        revision: Int,
        author: MemoryAuthor = .me,
        authorAccountID: String? = nil
    ) {
        self.id = id
        self.text = text
        self.updatedAt = updatedAt
        self.revision = revision
        self.author = author
        self.authorAccountID = authorAccountID
    }

    init(memory: Memory) {
        self.id = memory.id
        self.text = memory.text
        self.updatedAt = memory.updatedAt
        self.revision = memory.revision
        self.author = memory.author
        self.authorAccountID = memory.authorAccountID
    }

    var isAuthoredByCurrentUser: Bool {
        if let authorAccountID {
            return authorAccountID == MomentsAccount.localID
        }
        return author == .me
    }
}

enum LibraryMemoryPersistenceDecision: Equatable {
    case noChange
    case conflict
    case insert
    case update
    case delete
}

enum LibraryMemoryPersistence {
    static func decision(
        draft: String,
        wasEdited: Bool,
        baseline: LibraryMemorySnapshot?,
        stored: LibraryMemorySnapshot?
    ) -> LibraryMemoryPersistenceDecision {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard wasEdited else {
            if let stored { return draft == stored.text ? .noChange : .conflict }
            return trimmed.isEmpty ? .noChange : .conflict
        }

        if let stored, draft == stored.text {
            return .noChange
        }

        if let baseline {
            guard let stored,
                  stored.id == baseline.id,
                  stored.text == baseline.text,
                  stored.updatedAt == baseline.updatedAt,
                  stored.revision == baseline.revision else {
                return .conflict
            }
        } else if let stored {
            // A memory can arrive after the first edit (for example when the
            // import review sheet saves one for the same item). If it is
            // mine, merge the draft into that record; a partner's memory is
            // read-only and is handled by the editor instead of here.
            guard stored.isAuthoredByCurrentUser else { return .conflict }
            return trimmed.isEmpty ? .noChange : .update
        }

        guard let stored else {
            return trimmed.isEmpty ? .noChange : .insert
        }
        guard draft != stored.text else { return .noChange }
        return trimmed.isEmpty ? .delete : .update
    }

    /// Whether an update keeps the words it replaces in the memory's edit
    /// history (issue #28): once per editing session, so the history shows
    /// what the memory said before each sitting, not every pause in typing.
    static func keepsPreviousText(previous: String, new: String, alreadyKept: Bool) -> Bool {
        !alreadyKept
            && previous != new
            && !previous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether, after a save, this sitting's earlier words count as kept.
    /// A memory created in this sitting had no words before it, so the
    /// half-written text of a pause while typing never becomes an "edit".
    static func previousTextKept(after decision: LibraryMemoryPersistenceDecision, alreadyKept: Bool) -> Bool {
        alreadyKept || decision == .insert
    }
}

/// The app-layer mapping from SwiftData to the package's privacy-safe descriptor.
/// Explicit `true` is carried over; `false` stays `nil`, so the grouper's
/// screenshot detector still judges the photo itself.
enum MediaDescriptorMapper {
    static func descriptor(for item: MediaItem) -> MediaDescriptor {
        MediaDescriptor(
            id: item.id,
            captureDate: item.effectiveCaptureDate,
            pixelWidth: item.width,
            pixelHeight: item.height,
            isScreenshotFlag: item.isScreenshot ? true : nil,
            fileNameHint: item.title.isEmpty ? nil : item.title
        )
    }
}

/// Pure Library filtering and grouping logic, kept outside the view for XCTest.
enum LibraryFilterEngine {
    /// Folds each burst in a section into one cell showing its cover. The
    /// returned counts say how many photos stand behind each stacked cell.
    static func folding(_ sections: [LibrarySection], with index: PhotoStackIndex) -> (sections: [LibrarySection], stackCounts: [String: Int]) {
        guard !index.isEmpty else { return (sections, [:]) }
        var counts: [String: Int] = [:]
        let folded = sections.map { section -> LibrarySection in
            let entries = index.collapse(section.itemIDs)
            for entry in entries where entry.isStack { counts[entry.id] = entry.count }
            return LibrarySection(
                id: section.id,
                title: section.title,
                itemIDs: entries.map(\.id),
                startDate: section.startDate,
                endDate: section.endDate,
                videoCount: section.videoCount,
                unfoldedCount: section.itemIDs.count
            )
        }
        return (folded, counts)
    }

    @MainActor
    static func filteredItems(
        _ items: [MediaItem],
        by criteria: LibraryFilterCriteria,
        calendar: Calendar = .current,
        personIDsByMediaID: [String: Set<String>] = [:],
        searchExtras: [String: [String]] = [:],
        searchMatches: Set<String>? = nil
    ) -> [MediaItem] {
        items.filter { matches($0, criteria: criteria, calendar: calendar, hidesScreenshots: true, personIDsByMediaID: personIDsByMediaID, searchExtras: searchExtras, searchMatches: searchMatches) }
    }

    /// Evaluates a single item against the shared filter semantics. Screenshot
    /// hiding belongs to the Library's normal segment; a caller asking about
    /// one photo can leave it off while still using the same predicate.
    @MainActor
    static func matches(
        _ item: MediaItem,
        criteria: LibraryFilterCriteria,
        calendar: Calendar = .current,
        hidesScreenshots: Bool = false,
        personIDsByMediaID: [String: Set<String>] = [:],
        searchExtras: [String: [String]] = [:],
        searchMatches: Set<String>? = nil
    ) -> Bool {
        if criteria.mediaType == .screenshot {
            guard item.isScreenshot else { return false }
        } else if hidesScreenshots {
            // The Library hides screenshots in every segment except Screenshots.
            guard !item.isScreenshot else { return false }
        }
        if let from = criteria.fromDate.map(calendar.startOfDay(for:)) {
            guard let captureDate = item.effectiveCaptureDate, captureDate.isOnOrAfter(from) else { return false }
        }
        if let to = criteria.toDate,
           let toExclusive = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: to)) {
            guard let captureDate = item.effectiveCaptureDate, captureDate < toExclusive else { return false }
        }
        if let placeID = criteria.placeID {
            if placeID.hasPrefix(PlaceNames.optionPrefix) {
                guard PlaceNames.matches(item, key: String(placeID.dropFirst(PlaceNames.optionPrefix.count))) else { return false }
            } else if placeID.hasPrefix("override:") {
                let overrideName = String(placeID.dropFirst("override:".count))
                guard item.effectivePlaceName == overrideName else { return false }
            } else {
                guard PlaceDisplayName.place(item.place, isWithin: placeID) else { return false }
            }
        }
        if criteria.mediaType != .all,
           criteria.mediaType != .screenshot,
           item.kind.rawValue != criteria.mediaType.rawValue {
            return false
        }
        if criteria.favoritesOnly && !item.isFavorite { return false }
        if let tripKey = criteria.tripKey, item.tripID != tripKey { return false }
        if let tagID = criteria.tagID,
           !item.tags.contains(where: { $0.id == tagID || $0.normalizedName == tagID || $0.displayName == tagID }) {
            return false
        }
        if !criteria.personIDs.isEmpty,
           !criteria.personIDs.isSubset(of: personIDsByMediaID[item.id, default: []]) {
            return false
        }
        if !criteria.searchText.isEmpty {
            if let searchMatches {
                // Worked out once for the whole search from the index, which
                // holds the photo's own words and everything below too.
                if !searchMatches.contains(item.id) { return false }
            } else {
                // Besides the photo's own words: who is in it, and when it was taken.
                let extras: [String] = (searchExtras[item.id] ?? []) + dateWords(of: item, calendar: calendar)
                if !matchesSearch(item, criteria.searchText, extras: extras) { return false }
            }
        }
        switch criteria.memoryFilter {
        case .all:
            break
        case .hasMemory:
            guard item.hasWrittenMemory else { return false }
        case .noMemory:
            guard !item.hasWrittenMemory else { return false }
        case .partnerWrote:
            guard item.hasPartnerWrittenMemory && !item.hasOwnWrittenMemory else { return false }
        case .bothWrote:
            guard item.hasOwnWrittenMemory && item.hasPartnerWrittenMemory else { return false }
        }
        return true
    }

    /// The photo's own words search looks in: its place, its trip (real name
    /// plus the partner's private chapter name on her own device), either
    /// person's unmasked memory and its tags. `LibrarySearchIndex` indexes the same.
    @MainActor
    static func searchableOwnTexts(of item: MediaItem) -> [String] {
        var tripTexts: [String] = []
        if let trip = item.trip {
            tripTexts.append(trip.effectiveName)
            if let sharing = SharingController.current,
               sharing.canSetPrivateChapterName(for: trip.id),
               let alias = sharing.privateChapterNameLedger().alias(for: trip.id),
               alias != trip.effectiveName {
                tripTexts.append(alias)
            }
        }
        return [
            item.effectivePlaceName,
            item.displayPlaceName,
        ].compactMap { $0 } + tripTexts + item.searchableMemories.map(\.text) + item.tags.map(\.displayName)
    }

    /// Every word must appear somewhere: place, trip, either person's memory or a tag.
    @MainActor
    static func matchesSearch(_ item: MediaItem, _ text: String) -> Bool {
        let haystack = searchableOwnTexts(of: item)
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { word in
            haystack.contains { $0.localizedStandardContains(word) }
        }
    }

    /// A search that also looks in `extras`: each word may be in the photo's
    /// own text or in one of them (a person's name, the year, the month).
    @MainActor
    static func matchesSearch(_ item: MediaItem, _ text: String, extras: [String]) -> Bool {
        guard !extras.isEmpty else { return matchesSearch(item, text) }
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { word in
            extras.contains { $0.localizedStandardContains(word) } || matchesSearch(item, String(word))
        }
    }

    /// The year and month a photo was taken, the ways someone would type
    /// them: "2024", "2024-05", "2024年5月", "May 2024".
    static func dateWords(of item: MediaItem, calendar: Calendar) -> [String] {
        dateWords(of: item.effectiveCaptureDate, calendar: calendar)
    }

    /// The same for a date already read.
    static func dateWords(of date: Date?, calendar: Calendar) -> [String] {
        guard let date else { return [] }
        let parts = calendar.dateComponents([.year, .month], from: date)
        guard let year = parts.year, let month = parts.month else { return [] }
        let symbols: [String] = calendar.monthSymbols
        let monthName: String = month >= 1 && month <= symbols.count ? symbols[month - 1] : ""
        let padded: String = month < 10 ? "0\(month)" : "\(month)"
        return ["\(year)", "\(year)-\(padded)", "\(year)年\(month)月", "\(monthName) \(year)"]
    }

    @MainActor
    static func filteredItems(
        _ items: [MediaItem],
        by criteria: LibraryFilterCriteria,
        preservingEditingItemID editingItemID: String?,
        calendar: Calendar = .current,
        personIDsByMediaID: [String: Set<String>] = [:],
        searchExtras: [String: [String]] = [:],
        searchMatches: Set<String>? = nil
    ) -> [MediaItem] {
        let filtered = filteredItems(items, by: criteria, calendar: calendar, personIDsByMediaID: personIDsByMediaID, searchExtras: searchExtras, searchMatches: searchMatches)
        guard criteria.memoryFilter != .all,
              let editingItemID,
              !filtered.contains(where: { $0.id == editingItemID }) else {
            return filtered
        }

        var withoutMemoryFilter = criteria
        withoutMemoryFilter.memoryFilter = .all
        guard let editingItem = items.first(where: { $0.id == editingItemID }),
              filteredItems([editingItem], by: withoutMemoryFilter, calendar: calendar, personIDsByMediaID: personIDsByMediaID, searchExtras: searchExtras, searchMatches: searchMatches).isEmpty == false else {
            return filtered
        }
        return filtered + [editingItem]
    }

    /// Screenshots are a Library-only segment. Other screens receive the same
    /// filters without the segment selector narrowing them to screenshots.
    @MainActor
    static func publishedItems(
        _ items: [MediaItem],
        by criteria: LibraryFilterCriteria,
        personIDsByMediaID: [String: Set<String>] = [:],
        searchExtras: [String: [String]] = [:],
        searchMatches: Set<String>? = nil
    ) -> [MediaItem] {
        guard criteria.mediaType == .screenshot else {
            return filteredItems(items, by: criteria, personIDsByMediaID: personIDsByMediaID, searchExtras: searchExtras, searchMatches: searchMatches)
        }
        var withoutScreenshotSegment = criteria
        withoutScreenshotSegment.mediaType = .all
        return filteredItems(items, by: withoutScreenshotSegment, personIDsByMediaID: personIDsByMediaID, searchExtras: searchExtras, searchMatches: searchMatches)
    }

    /// What `regroup` reads from the filters: the grid's photos before and
    /// after keeping the one being edited, and the ids the maps show.
    struct RegroupPasses {
        let filtered: [MediaItem]
        let visible: [MediaItem]
        let publishedIDs: Set<String>

        /// The visible photos by id. Two rows can share an id; the first in
        /// list order wins, as in `LibraryStore`.
        @MainActor
        func visibleByID() -> [String: MediaItem] {
            Dictionary(visible.map { (item: MediaItem) -> (String, MediaItem) in (item.id, item) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// What `regroup` needs from the filters, with each photo tested once
    /// in the usual case. Same results as calling `filteredItems` (both
    /// overloads) and `publishedItems` one after another.
    @MainActor
    static func regroupPasses(
        scopedItems: [MediaItem],
        allItems: [MediaItem],
        hasScope: Bool,
        criteria: LibraryFilterCriteria,
        editingItemID: String?,
        personIDsByMediaID: [String: Set<String>],
        searchExtras: [String: [String]] = [:],
        searchMatches: Set<String>? = nil
    ) -> RegroupPasses {
        let filtered = filteredItems(scopedItems, by: criteria, personIDsByMediaID: personIDsByMediaID, searchExtras: searchExtras, searchMatches: searchMatches)

        // Keeping a photo that the memory filter drops is the rare case: only
        // while someone edits that photo's memory.
        var keepsEditingItem = true
        if criteria.memoryFilter != .all, let editingItemID {
            keepsEditingItem = filtered.contains(where: { $0.id == editingItemID })
        }
        let visible: [MediaItem]
        if keepsEditingItem {
            visible = filtered
        } else {
            visible = filteredItems(
                scopedItems,
                by: criteria,
                preservingEditingItemID: editingItemID,
                personIDsByMediaID: personIDsByMediaID,
                searchExtras: searchExtras,
                searchMatches: searchMatches
            )
        }

        // The maps show the regular filters, so a scope from another screen
        // does not shrink them. `filtered` holds the same photos then.
        let publishedIDs: Set<String>
        if !hasScope && criteria.mediaType != .screenshot {
            publishedIDs = Set(filtered.map(\.id))
        } else {
            publishedIDs = Set(publishedItems(allItems, by: criteria, personIDsByMediaID: personIDsByMediaID, searchExtras: searchExtras, searchMatches: searchMatches).map(\.id))
        }
        return RegroupPasses(filtered: filtered, visible: visible, publishedIDs: publishedIDs)
    }

    @MainActor
    static func filteredItems(
        _ items: [MediaItem],
        by criteria: LibraryFilterCriteria,
        observations: [FaceObservation],
        calendar: Calendar = .current
    ) -> [MediaItem] {
        var ids: [String: Set<String>] = [:]
        for observation in observations {
            guard let personID = observation.personID else { continue }
            ids[observation.mediaID, default: []].insert(personID)
        }
        return filteredItems(items, by: criteria, calendar: calendar, personIDsByMediaID: ids)
    }

    /// The legacy burst groups remain available to older callers. LibraryView
    /// uses `sections` below so the visible group matches the selected popup.
    @MainActor
    static func groupedItems(
        _ items: [MediaItem],
        by criteria: LibraryFilterCriteria,
        sortOrder: LibrarySortOrder = .oldestFirst
    ) -> [MediaCollection] {
        let descriptors = filteredItems(items, by: criteria).map(MediaDescriptorMapper.descriptor(for:))
        let groups = CollectionGrouper().group(descriptors)
        return sortOrder == .oldestFirst ? groups : Array(groups.reversed())
    }

    @MainActor
    static func sections(
        _ items: [MediaItem],
        by grouping: LibraryGrouping,
        criteria: LibraryFilterCriteria = .default,
        sortOrder: LibrarySortOrder = .newestFirst
    ) -> [LibrarySection] {
        sections(
            forVisibleItems: filteredItems(items, by: criteria),
            by: grouping,
            sortOrder: sortOrder
        )
    }

    /// Builds sections from an already filtered result. LibraryView uses this
    /// overload so a large collection is filtered only once per state change.
    static func sections(
        forVisibleItems visible: [MediaItem],
        by grouping: LibraryGrouping,
        sortOrder: LibrarySortOrder = .newestFirst
    ) -> [LibrarySection] {
        // Every model property read below is a SwiftData read, so each photo is
        // read once here: its id, effective date and kind, and its title only
        // when it is the first photo of a new section, which is the only title
        // kept.
        var bucketIndexByKey: [String: Int] = [:]
        var buckets: [(key: String, title: String, entries: [SectionEntry])] = []
        bucketIndexByKey.reserveCapacity(min(visible.count, 64))
        buckets.reserveCapacity(min(visible.count, 64))

        for item in visible {
            let key = groupKey(for: item, grouping: grouping)
            let entry = SectionEntry(id: item.id, date: item.effectiveCaptureDate, isVideo: item.kindRaw == MediaKind.video.rawValue)
            if let bucketIndex = bucketIndexByKey[key] {
                buckets[bucketIndex].entries.append(entry)
            } else {
                bucketIndexByKey[key] = buckets.count
                buckets.append((key: key, title: groupTitle(for: item, grouping: grouping), entries: [entry]))
            }
        }

        let sections = buckets.map { bucket -> LibrarySection in
            let ordered = bucket.entries.sorted(by: sectionEntryOrder)
            var startDate: Date?
            var endDate: Date?
            var videos = 0
            for entry in ordered {
                if entry.isVideo { videos += 1 }
                guard let date = entry.date else { continue }
                if startDate == nil || date < startDate! { startDate = date }
                if endDate == nil || date > endDate! { endDate = date }
            }
            return LibrarySection(
                id: bucket.key,
                title: bucket.title,
                itemIDs: ordered.map(\.id),
                startDate: startDate,
                endDate: endDate,
                videoCount: videos
            )
        }

        return sections.sorted { lhs, rhs in
            let left = sortOrder == .oldestFirst ? (lhs.startDate ?? .distantPast) : (lhs.endDate ?? .distantPast)
            let right = sortOrder == .oldestFirst ? (rhs.startDate ?? .distantPast) : (rhs.endDate ?? .distantPast)
            if left != right { return sortOrder == .oldestFirst ? left < right : left > right }
            return lhs.id < rhs.id
        }
    }

    private static func canonicalOrder(_ lhs: MediaItem, _ rhs: MediaItem) -> Bool {
        switch (lhs.effectiveCaptureDate, rhs.effectiveCaptureDate) {
        case let (left?, right?) where left != right:
            return left < right
        case (nil, .some):
            return false
        case (.some, nil):
            return true
        default:
            return lhs.id < rhs.id
        }
    }

    /// One photo of a section, with the SwiftData values read once so sorting
    /// and the date span compare cached values instead of model properties.
    private struct SectionEntry {
        let id: String
        let date: Date?
        let isVideo: Bool
    }

    /// The exact order of `canonicalOrder`, on the cached dates: earlier first
    /// when both dates differ, a nil date after a date, and the id as the tie
    /// breaker for equal or both-missing dates.
    private static func sectionEntryOrder(_ lhs: SectionEntry, _ rhs: SectionEntry) -> Bool {
        switch (lhs.date, rhs.date) {
        case let (left?, right?) where left != right:
            return left < right
        case (nil, .some):
            return false
        case (.some, nil):
            return true
        default:
            return lhs.id < rhs.id
        }
    }

    private static func groupKey(for item: MediaItem, grouping: LibraryGrouping) -> String {
        switch grouping {
        case .story:
            if let tripID = item.tripID { return "trip:\(tripID)" }
            guard let date = item.effectiveCaptureDate else { return "month:unknown" }
            return "month:\(monthFormatter.string(from: date))"
        case .trip:
            return "trip:\(item.tripID ?? "unassigned")"
        case .place:
            return "place:\(item.displayPlaceName ?? "")"
        case .type:
            return "type:\(typeKey(for: item))"
        case .month:
            guard let date = item.effectiveCaptureDate else { return "month:unknown" }
            return "month:\(monthFormatter.string(from: date))"
        }
    }

    private static func groupTitle(for item: MediaItem, grouping: LibraryGrouping) -> String {
        switch grouping {
        case .story:
            if item.tripID != nil { return item.trip?.effectiveName ?? String(localized: "Unsorted") }
            guard let date = item.effectiveCaptureDate else { return String(localized: "Undated") }
            return date.formatted(.dateTime.year().month(.wide))
        case .trip:
            return item.trip?.effectiveName ?? String(localized: "Unsorted")
        case .place:
            return item.displayPlaceName ?? String(localized: "No place")
        case .type:
            switch typeKey(for: item) {
            case "screenshot": return String(localized: "Screenshots")
            case MediaKind.video.rawValue: return String(localized: "Videos")
            case MediaKind.live.rawValue: return String(localized: "Live Photos")
            default: return String(localized: "Photos")
            }
        case .month:
            guard let date = item.effectiveCaptureDate else { return String(localized: "Undated") }
            return date.formatted(.dateTime.year().month(.wide))
        }
    }

    private static func typeKey(for item: MediaItem) -> String {
        item.isScreenshot ? "screenshot" : item.kind.rawValue
    }

    private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"
        return formatter
    }()
}

#if os(macOS)
/// Per-batch hydration gate observed only by the small slice of grid cells
/// belonging to that batch during a pinch settle commit, so flipping it
/// hydrates only those cells without re-evaluating `LibrarySectionGrid.body`.
@MainActor
@Observable
final class LibraryPinchHydrationBatch {
    var isHydrated = false
}

/// State owned above the sidebar's detail switch so drafts, editing focus, and
/// the last scroll anchor survive while the user visits Places, Timeline, or
/// Footprints.
@MainActor
@Observable
final class LibraryViewState {
    /// The people of the library for the row of faces and the small faces on
    /// section titles; worked out once per change to faces or names.
    var peopleEntries: [PeopleStripEntry] = [] {
        didSet { autocompleteRevision &+= 1 }
    }
    /// Includes relation and photo-count changes even when the same people
    /// remain, and both displayed and real titles from the rows watcher.
    private(set) var autocompleteRevision = 0
    /// Each trip's shown name, and a key over them, kept up to date by
    /// `LibraryRowsWatcher`: the Library groups by them without reading
    /// a trip in its own body, which every refresh of the trips (after any
    /// save) would otherwise run again, and the whole grid with it.
    var tripNames: LibraryTripNames? {
        didSet { autocompleteRevision &+= 1 }
    }
    /// The day and trip memories, stack records, people and place notes, kept
    /// up to date by `LibraryRowsWatcher` so `LibraryView` itself holds zero
    /// SwiftData `@Query` controllers.
    var sectionMemories: LibraryKeyedRows<CollectionMemory>?
    var stackRecords: LibraryKeyedRows<UserGroup>?
    /// Read only inside `regroup()` for search; never observed by `LibraryView.body`.
    @ObservationIgnored var people: LibraryKeyedRows<Person>?
    var placeNotes: LibraryKeyedRows<PlaceNote>?
    /// Non-empty place notes grouped by normalized place key, updated alongside
    /// `placeNotes` so every print cell looks up its place description in O(1).
    var placeNotesByKey: [String: [PlaceNote]] = [:]
    /// Reply counts per memory ID watched once by `LibraryRowsWatcher`, so grid
    /// cells never mount per-cell SwiftData `@Query<Comment>` controllers.
    var commentCounts: LibraryCommentCounts?
    /// Last displayed regroup snapshot kept across sidebar switches so
    /// returning to Library renders immediately on frame 1 when nothing moved.
    @ObservationIgnored var lastDisplayedRegroup: LibraryDisplayedRegroup?
    /// Signature of the last `selection.visibleItemIDs` published by the
    /// Library, avoiding O(50,000) `Set ==` comparisons on unchanged regroups.
    @ObservationIgnored var lastPublishedIDsKey: Int?
    /// How many windows' `LibraryRowsWatcher`s are on screen; with none, the
    /// cached rows above are dropped.
    @ObservationIgnored var rowsWatcherCount = 0
    /// Your own memory on a photo while it is typed, by media ID, so
    /// switching views never loses the words before they are saved.
    var memoryDrafts: [String: String] = [:]
    /// Scroll ID of the section at the top of the Library, restored on return.
    var topSectionScrollID: String?
    /// `topSectionScrollID` while all photos showed, kept while a person's or
    /// a place's photos show so the way back returns there.
    var unscopedTopSectionScrollID: String?
    /// Set by the back button until all photos are grouped again.
    var pendingScopeReturnScrollID: String?
    /// Where the grid scrolls once all photos are laid out again.
    var scopeReturnScrollTarget: String?
    /// The photo whose memory is being typed in.
    var focusedMemoryItemID: String?
    /// The grid photo whose memory is typed in the floating card. The card
    /// is drawn over the whole page (lazy grids draw later photos on top of
    /// earlier ones whatever their zIndex), at the place its line reports.
    var floatingMemoryItemID: String?
    /// The floating card's field has the keyboard.
    var floatingMemoryHasFocus = false
    /// Frozen text for the single cell currently open in the floating memory
    /// editor, kept once here instead of a `@State` on every grid cell.
    var floatingMemoryLayoutText: String?
    /// The photo whose time button opened the `PhotoDateEditor` popover,
    /// kept once here so print cells mount zero per-cell `.popover` presenters.
    var dateEditorItemID: String?
    /// The grid line whose (invisible) field has the keyboard, for the
    /// moment before its card takes it over.
    var memoryLineFocusedID: String?
    /// What the grid line's field held back when its card took the focus: the
    /// person writes on there, so the card's field takes this over.
    @ObservationIgnored private var handedOver: (itemID: String, box: WritingBox)?

    func handOver(_ box: WritingBox, for itemID: String) {
        handedOver = (itemID, box)
    }

    func takeHandedOver(for itemID: String) -> WritingBox? {
        guard let handedOver, handedOver.itemID == itemID else { return nil }
        self.handedOver = nil
        return handedOver.box
    }
    /// The card a reveal request is waiting for; lazy grids build cards only
    /// near the viewport, so the final scroll happens when this card appears.
    var pendingRevealItemID: String?
    var appearedRevealItemID: String?
    /// The grid's photos section by section, in on-screen order, for
    /// Shift-click ranges, arrow keys and paging in the viewer.
    var gridSections: [[String]] = [] {
        didSet {
            guard !suppressingGridSectionsDidSet else { return }
            orderedItemIDs = gridSections.flatMap { $0 }
            // Screens without stacks (a group's page) page through what they show.
            viewerItemIDs = orderedItemIDs
            rebuildPinchSectionLookup(from: gridSections)
        }
    }
    @ObservationIgnored private var suppressingGridSectionsDidSet = false
    @ObservationIgnored private var gridListKey: [String] = []
    private(set) var orderedItemIDs: [String] = []
    /// Every photo the grid shows, each stack's shots in place of its cell,
    /// for the viewer, which folds them itself.
    @ObservationIgnored var viewerItemIDs: [String] = []
    /// O(1) lookup from photo ID to `(section, item)` indices in `gridSections`,
    /// so starting a pinch anchors in constant time even on 50,000 photos.
    @ObservationIgnored var pinchSectionLookup: [String: (section: Int, item: Int)] = [:]

    /// Sets `gridSections`, `orderedItemIDs` and `viewerItemIDs` together when
    /// the flattened order was already computed off the main thread.
    /// `scope` names the narrowed list they are of, if any.
    func setGridSections(_ sections: [[String]], orderedItemIDs: [String], viewerItemIDs: [String], scope: String? = nil) {
        let listKey = filters.listKey(scope: scope)
        if listKey != gridListKey {
            // Another list (a filter, a search, a person) starts at the left;
            // photos that only arrive or leave do not move the rest.
            gridListKey = listKey
            gridLead = nil
        }
        suppressingGridSectionsDidSet = true
        gridSections = sections
        suppressingGridSectionsDidSet = false
        self.orderedItemIDs = orderedItemIDs
        self.viewerItemIDs = viewerItemIDs
        rebuildPinchSectionLookup(from: sections)
    }

    private func rebuildPinchSectionLookup(from sections: [[String]]) {
        var lookup: [String: (section: Int, item: Int)] = [:]
        lookup.reserveCapacity(orderedItemIDs.count)
        for (sectionIndex, ids) in sections.enumerated() {
            for (itemIndex, id) in ids.enumerated() where lookup[id] == nil {
                lookup[id] = (sectionIndex, itemIndex)
            }
        }
        pinchSectionLookup = lookup
    }

    /// Shared key-filtered observable mirror of the Library search/filter
    /// `UserDefaults` keys so unrelated `UserDefaults` writes (such as grid
    /// column changes) never invalidate `LibraryView` or `LibraryFilterBar`.
    let filters: LibraryFilterState = .shared
    /// Columns in the Library grid: its rows and the up and down arrows.
    var gridColumns = LibraryThumbnailSize.defaultColumns {
        didSet {
            if let gridLead, gridLead.columns != gridColumns { self.gridLead = nil }
        }
    }
    /// What the last pinch left before a chapter's first photo, until that
    /// chapter is scrolled away or the photos per row change.
    var gridLead: GridLead?

    /// Sets the photos per row a pinch settled on together with its lead.
    func setGrid(columns: Int, lead: GridLead?) {
        gridColumns = columns
        gridLead = lead
    }
    /// Authoritative chosen column count kept in lockstep with `UserDefaults`
    /// (`LibraryThumbnailSize.storageKey`) so pinch and toolbar zoom read the
    /// latest value synchronously.
    var chosenGridColumns: Int? = nil
    /// Live column step shown by `LibraryZoomControl` while the CALayer pinch
    /// canvas is scaling across steps without reflowing the real grid.
    var pinchPreviewColumns: Int? = nil
    /// Non-observed flag set while the CALayer pinch canvas covers the grid,
    /// keeping `.scrollPosition` from clobbering `topSectionScrollID` without
    /// forcing `LibrarySectionGrid` to re-evaluate cells on pinch start/end.
    @ObservationIgnored var isCanvasPinching = false
    /// Invoked by toolbar zoom controls and keyboard navigation to flush or
    /// cancel an active pinch/settle before mutating grid state or selection.
    @ObservationIgnored var onCancelPinchForInteraction: (() -> Void)?
    /// Latest section/item/memory snapshot published by `LibraryView` for the
    /// CALayer pinch canvas to read in O(1) without copying arrays.
    @ObservationIgnored var pinchSnapshot: LibraryPinchSnapshot?
    /// Measured height of the top People header + strip above section 0 (0 when
    /// hidden), for pixel-exact canvas alignment at the top of the Library.
    @ObservationIgnored var peopleStripTopHeight: CGFloat = 0
    /// Upper bound on incremental dehydrate/hydrate ticks per settle so a
    /// malformed state can never loop forever.
    static let maxPinchHydrationTicks = 2048
    /// Default hydration state applied lazily to any `itemID` whose gate has
    /// not been created yet, allowing `setAllPinchGates(hydrated:)` to flip
    /// offscreen items in O(visited) (~100-300 cells) instead of mutating a
    /// multi-thousand-entry static pool, with 0% cross-item gate collisions.
    @ObservationIgnored private var pinchDefaultHydrated = true
    /// Per-item observable hydration gates keyed strictly by `itemID` (never
    /// by section/item position), so mid-settle sync insertions or deletions
    /// never shift any existing item's gate and flipping N gates wakes
    /// strictly N cells.
    @ObservationIgnored private var pinchGatesByID: [String: LibraryPinchHydrationBatch] = [:]
    /// Non-observed set of item IDs whose `Color.clear` placeholder branch is
    /// currently mounted in `LazyVGrid`, updated by `.onAppear`/`.onDisappear`
    /// on the placeholder branch only (zero overhead on normal cells).
    @ObservationIgnored var pinchMountedPlaceholders: Set<String> = []
    @ObservationIgnored private var pinchPlaceholderHeights: [String: CGFloat] = [:]
    @ObservationIgnored private var pinchDefaultPlaceholderHeight: CGFloat = 140

    func pinchGate(for itemID: String) -> LibraryPinchHydrationBatch {
        if let existing = pinchGatesByID[itemID] {
            return existing
        }
        let gate = LibraryPinchHydrationBatch()
        gate.isHydrated = pinchDefaultHydrated
        pinchGatesByID[itemID] = gate
        return gate
    }

    /// Updates exact (and fallback) cell placeholder heights used while cells
    /// are dehydrated during a pinch settle commit behind the opaque canvas.
    func setPinchPlaceholderHeights(_ heights: [String: CGFloat], defaultHeight: CGFloat) {
        pinchPlaceholderHeights = heights
        pinchDefaultPlaceholderHeight = max(1, defaultHeight)
    }

    /// Flips all existing and future gates to `hydrated` (used once mounted
    /// cells or placeholders have been stepped incrementally).
    func setAllPinchGates(hydrated: Bool) {
        pinchDefaultHydrated = hydrated
        for gate in pinchGatesByID.values where gate.isHydrated != hydrated {
            gate.isHydrated = hydrated
        }
    }

    /// True while any currently mounted grid cell still has a hydrated gate.
    var hasHydratedMountedCells: Bool {
        marquee.liveItemIDs.contains { pinchGate(for: $0).isHydrated }
    }

    /// Dehydrates up to `maxCells` currently mounted `LibraryPhotoCellContent`s
    /// (from `marquee.liveItemIDs`), returning how many live gates were flipped.
    func dehydrateNextMountedCells(maxCells: Int) -> Int {
        guard maxCells > 0 else { return 0 }
        var flipped = 0
        for id in marquee.liveItemIDs {
            let gate = pinchGate(for: id)
            guard gate.isHydrated else { continue }
            gate.isHydrated = false
            flipped += 1
            if flipped >= maxCells { break }
        }
        return flipped
    }

    /// Hydrates up to `maxCells` currently mounted `Color.clear` placeholders
    /// (prioritizing `priorityOrder` near the anchor first). When `allowedIDs`
    /// is non-nil, only placeholders inside `allowedIDs` (the visible viewport)
    /// are hydrated so reveal happens immediately without waiting on offscreen
    /// prefetch rows.
    func hydrateNextMountedPlaceholders(
        maxCells: Int,
        allowedIDs: Set<String>? = nil,
        priorityOrder: [String]
    ) -> Int {
        guard maxCells > 0, !pinchMountedPlaceholders.isEmpty else { return 0 }
        var flipped = 0
        for id in priorityOrder where pinchMountedPlaceholders.contains(id) {
            if let allowedIDs, !allowedIDs.contains(id) { continue }
            pinchMountedPlaceholders.remove(id)
            let gate = pinchGate(for: id)
            guard !gate.isHydrated else { continue }
            gate.isHydrated = true
            flipped += 1
            if flipped >= maxCells { return flipped }
        }
        if allowedIDs == nil, flipped < maxCells, !pinchMountedPlaceholders.isEmpty {
            let remaining = Array(pinchMountedPlaceholders)
            for id in remaining {
                pinchMountedPlaceholders.remove(id)
                let gate = pinchGate(for: id)
                guard !gate.isHydrated else { continue }
                gate.isHydrated = true
                flipped += 1
                if flipped >= maxCells { break }
            }
        }
        return flipped
    }

    /// Hydrates every mounted placeholder in `ids` immediately (used when a
    /// user clicks, scrolls, or presses a key within 100 ms of lifting fingers).
    @discardableResult
    func hydrateMountedPlaceholders(matching ids: Set<String>) -> Int {
        var flipped = 0
        for id in ids {
            pinchMountedPlaceholders.remove(id)
            let gate = pinchGate(for: id)
            if !gate.isHydrated {
                gate.isHydrated = true
                flipped += 1
            }
        }
        return flipped
    }

    var hasDehydratedPinchGates: Bool {
        !pinchDefaultHydrated || pinchGatesByID.values.contains { !$0.isHydrated }
    }

    /// Exact (or default) placeholder height for a dehydrated cell during a
    /// settle commit behind the opaque pinch canvas.
    func pinchPlaceholderHeight(for itemID: String) -> CGFloat {
        pinchPlaceholderHeights[itemID] ?? pinchDefaultPlaceholderHeight
    }

    /// Restores every gate immediately (used on view teardown) and clears
    /// placeholder height storage.
    func endPinchHydration() {
        setAllPinchGates(hydrated: true)
        pinchMountedPlaceholders.removeAll(keepingCapacity: false)
        pinchPlaceholderHeights = [:]
        if pinchGatesByID.count > 2048 {
            let live = Set(marquee.liveItemIDs)
            pinchGatesByID = pinchGatesByID.filter { live.contains($0.key) }
        }
    }

    /// Clears cached placeholder heights once all gates are hydrated, with
    /// zero SwiftUI observation churn.
    func clearPinchPlaceholderHeights() {
        pinchMountedPlaceholders.removeAll(keepingCapacity: true)
        pinchPlaceholderHeights = [:]
        if pinchDefaultHydrated && pinchGatesByID.count > 2048 {
            let live = Set(marquee.liveItemIDs)
            pinchGatesByID = pinchGatesByID.filter { live.contains($0.key) }
        }
    }
    /// The window's width, for how many photos per row it has room for.
    var windowWidth: CGFloat = 0
    /// Rubber-band selection on the grid; its rectangle redraws on its own.
    let marquee = LibraryMarquee()

    func draft(for item: MediaItem) -> String {
        memoryDrafts[item.id] ?? item.ownMemory?.text ?? ""
    }

    func setDraft(_ text: String, for item: MediaItem) {
        memoryDrafts[item.id] = text
    }

    func clearDraft(for item: MediaItem) {
        memoryDrafts.removeValue(forKey: item.id)
    }
}

/// Key-filtered observable mirror of the Library search/filter `UserDefaults`
/// keys so `LibraryView`, `LibraryFilterToolbarButton`, `LibraryFilterChips`,
/// `LibraryFilterPublisher`, and `CompactLibraryFilters` hold zero `@AppStorage`
/// bindings and are never invalidated by unrelated `UserDefaults` writes
/// (such as pinching the grid's column count).
@MainActor
@Observable
final class LibraryFilterState {
    static let shared = LibraryFilterState()

    var query: String {
        didSet { persistIfNeeded(query, forKey: LibraryFilterKeys.query) }
    }
    var typeRaw: String {
        didSet { persistIfNeeded(typeRaw, forKey: LibraryFilterKeys.type) }
    }
    var fromDateInterval: Double {
        didSet { persistIfNeeded(fromDateInterval, forKey: LibraryFilterKeys.fromDate) }
    }
    var toDateInterval: Double {
        didSet { persistIfNeeded(toDateInterval, forKey: LibraryFilterKeys.toDate) }
    }
    var placeFilterID: String {
        didSet { persistIfNeeded(placeFilterID, forKey: LibraryFilterKeys.place) }
    }
    var tripFilterKey: String {
        didSet { persistIfNeeded(tripFilterKey, forKey: LibraryFilterKeys.trip) }
    }
    var memoryFilterRaw: String {
        didSet { persistIfNeeded(memoryFilterRaw, forKey: LibraryFilterKeys.memory) }
    }
    var personFilterID: String {
        didSet { persistIfNeeded(personFilterID, forKey: LibraryFilterKeys.person) }
    }
    var dateModeRaw: String {
        didSet { persistIfNeeded(dateModeRaw, forKey: LibraryFilterKeys.dateMode) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var isSyncingFromDefaults = false
    @ObservationIgnored private nonisolated(unsafe) var observer: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.query = defaults.string(forKey: LibraryFilterKeys.query) ?? ""
        self.typeRaw = defaults.string(forKey: LibraryFilterKeys.type) ?? LibraryMediaTypeFilter.all.rawValue
        self.fromDateInterval = defaults.double(forKey: LibraryFilterKeys.fromDate)
        self.toDateInterval = defaults.double(forKey: LibraryFilterKeys.toDate)
        self.placeFilterID = defaults.string(forKey: LibraryFilterKeys.place) ?? ""
        self.tripFilterKey = defaults.string(forKey: LibraryFilterKeys.trip) ?? ""
        self.memoryFilterRaw = defaults.string(forKey: LibraryFilterKeys.memory) ?? LibraryMemoryFilter.all.rawValue
        self.personFilterID = defaults.string(forKey: LibraryFilterKeys.person) ?? ""
        self.dateModeRaw = defaults.string(forKey: LibraryFilterKeys.dateMode) ?? DateFilterMode.days.rawValue

        self.observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.syncFromDefaults() }
            } else {
                Task { @MainActor [weak self] in self?.syncFromDefaults() }
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Which list these show, within `scope`.
    func listKey(scope: String?) -> [String] {
        [
            query, typeRaw, "\(fromDateInterval)", "\(toDateInterval)", placeFilterID, tripFilterKey,
            memoryFilterRaw, personFilterID, dateModeRaw, scope ?? "",
        ]
    }

    /// Clears all chip filters (and optionally the search text).
    func clearFilters(includingSearch: Bool = false) {
        if includingSearch { query = "" }
        typeRaw = LibraryMediaTypeFilter.all.rawValue
        fromDateInterval = 0
        toDateInterval = 0
        placeFilterID = ""
        tripFilterKey = ""
        memoryFilterRaw = LibraryMemoryFilter.all.rawValue
        personFilterID = ""
        dateModeRaw = DateFilterMode.days.rawValue
    }

    /// Toggles one person in the multi-person AND filter without clearing others.
    func togglePerson(_ personID: String) {
        personFilterID = LibraryFilterKeys.togglingPerson(personID, in: personFilterID)
    }

    /// Toggles one of `MomentsCore`'s date quick presets (picking it sets its
    /// range; clicking the active preset clears the date filter).
    func applyDateQuickPreset(
        _ preset: DateQuickPreset,
        relativeTo referenceDate: Date = .now,
        calendar: Calendar = .current,
        policy: DateQuickPresetPolicy = MacLibraryFilterPolicy.recommended.datePresetPolicy
    ) {
        let next = LibraryFilterDateHelper.toggledIntervals(
            for: preset,
            currentFrom: fromDateInterval,
            currentTo: toDateInterval,
            relativeTo: referenceDate,
            calendar: calendar,
            policy: policy
        )
        fromDateInterval = next.from
        toDateInterval = next.to
        dateModeRaw = next.modeRaw
    }

    /// Cold-start reset: clears persisted filters and search from earlier
    /// sessions so relaunching always shows the full library.
    static func resetOnLaunch(defaults: UserDefaults = .standard, state: LibraryFilterState? = nil) {
        LibraryFilterKeys.clearAll(defaults)
        if let state {
            state.syncFromDefaults()
        } else if defaults === UserDefaults.standard {
            shared.syncFromDefaults()
        }
    }

    func syncFromDefaults() {
        guard !isSyncingFromDefaults else { return }
        isSyncingFromDefaults = true
        defer { isSyncingFromDefaults = false }

        let nextQuery = defaults.string(forKey: LibraryFilterKeys.query) ?? ""
        if query != nextQuery { query = nextQuery }
        let nextType = defaults.string(forKey: LibraryFilterKeys.type) ?? LibraryMediaTypeFilter.all.rawValue
        if typeRaw != nextType { typeRaw = nextType }
        let nextFrom = defaults.double(forKey: LibraryFilterKeys.fromDate)
        if fromDateInterval != nextFrom { fromDateInterval = nextFrom }
        let nextTo = defaults.double(forKey: LibraryFilterKeys.toDate)
        if toDateInterval != nextTo { toDateInterval = nextTo }
        let nextPlace = defaults.string(forKey: LibraryFilterKeys.place) ?? ""
        if placeFilterID != nextPlace { placeFilterID = nextPlace }
        let nextTrip = defaults.string(forKey: LibraryFilterKeys.trip) ?? ""
        if tripFilterKey != nextTrip { tripFilterKey = nextTrip }
        let nextMemory = defaults.string(forKey: LibraryFilterKeys.memory) ?? LibraryMemoryFilter.all.rawValue
        if memoryFilterRaw != nextMemory { memoryFilterRaw = nextMemory }
        let nextPerson = defaults.string(forKey: LibraryFilterKeys.person) ?? ""
        if personFilterID != nextPerson { personFilterID = nextPerson }
        let nextDateMode = defaults.string(forKey: LibraryFilterKeys.dateMode) ?? DateFilterMode.days.rawValue
        if dateModeRaw != nextDateMode { dateModeRaw = nextDateMode }
    }

    private func persistIfNeeded(_ value: String, forKey key: String) {
        guard !isSyncingFromDefaults else { return }
        isSyncingFromDefaults = true
        defer { isSyncingFromDefaults = false }
        if defaults.string(forKey: key) != value {
            defaults.set(value, forKey: key)
        }
    }

    private func persistIfNeeded(_ value: Double, forKey key: String) {
        guard !isSyncingFromDefaults else { return }
        isSyncingFromDefaults = true
        defer { isSyncingFromDefaults = false }
        if defaults.object(forKey: key) == nil || defaults.double(forKey: key) != value {
            defaults.set(value, forKey: key)
        }
    }
}

/// Key-filtered observable mirror of `LibraryLaunchState.appStorageKey` so
/// `ContentView` (the window root) holds zero `@AppStorage` bindings and never
/// rebuilds `NavigationSplitView` / `LibraryView` on unrelated `UserDefaults`
/// writes (such as grid column zoom).
@MainActor
@Observable
final class LibraryLaunchDefaultsState {
    static let shared = LibraryLaunchDefaultsState()

    var firstLaunchCompleted: Bool {
        didSet {
            guard !isSyncingFromDefaults else { return }
            isSyncingFromDefaults = true
            defer { isSyncingFromDefaults = false }
            if defaults.bool(forKey: LibraryLaunchState.appStorageKey) != firstLaunchCompleted {
                defaults.set(firstLaunchCompleted, forKey: LibraryLaunchState.appStorageKey)
            }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var isSyncingFromDefaults = false
    @ObservationIgnored private nonisolated(unsafe) var observer: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.firstLaunchCompleted = defaults.bool(forKey: LibraryLaunchState.appStorageKey)
        self.observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.syncFromDefaults() }
            } else {
                Task { @MainActor [weak self] in self?.syncFromDefaults() }
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func syncFromDefaults() {
        guard !isSyncingFromDefaults else { return }
        isSyncingFromDefaults = true
        defer { isSyncingFromDefaults = false }
        let next = defaults.bool(forKey: LibraryLaunchState.appStorageKey)
        if firstLaunchCompleted != next {
            firstLaunchCompleted = next
        }
    }
}
#endif

/// Arrow-key movement through a grid made of sections, like Photos: left and
/// right step through the photos in order, up and down keep the column and
/// cross into the neighbouring section at its edge.
enum LibraryGridNavigation {
    enum Direction { case left, right, up, down }

    static func move(from current: String?, _ direction: Direction, sections: [[String]], columns: Int, lead: (firstID: String, blanks: Int)? = nil) -> String? {
        let sections = sections.filter { !$0.isEmpty }
        guard let first = sections.first?.first else { return nil }
        guard let current,
              let s = sections.firstIndex(where: { $0.contains(current) }),
              let i = sections[s].firstIndex(of: current) else { return first }
        let columns = max(1, columns)
        let section = sections[s]
        // Empty places before a section's first photo count as places.
        func blanks(_ ids: [String]) -> Int { lead?.firstID == ids.first ? lead?.blanks ?? 0 : 0 }
        let place = i + blanks(section)
        switch direction {
        case .left:
            if i > 0 { return section[i - 1] }
            return s > 0 ? sections[s - 1].last : current
        case .right:
            if i + 1 < section.count { return section[i + 1] }
            return s + 1 < sections.count ? sections[s + 1].first : current
        case .down:
            if i + columns < section.count { return section[i + columns] }
            // A short last row: go to its last photo before leaving the section.
            if place / columns < (section.count - 1 + blanks(section)) / columns { return section[section.count - 1] }
            guard s + 1 < sections.count else { return current }
            let next = sections[s + 1]
            return next[min(max(place % columns - blanks(next), 0), next.count - 1)]
        case .up:
            if i >= columns { return section[i - columns] }
            if place >= columns { return section[0] }
            guard s > 0 else { return current }
            let previous = sections[s - 1]
            let lastRowStart = (previous.count - 1 + blanks(previous)) / columns * columns
            return previous[min(max(lastRowStart + place % columns - blanks(previous), 0), previous.count - 1)]
        }
    }
}

/// The Library's zoom: how many photos side by side, as in Photos. Resizing
/// or zooming the window, or moving the sidebar, makes the photos larger or
/// smaller but keeps the count; only − and + change it. A wider window has
/// room for more of the dense steps; a narrower one caps the count at the
/// densest step it fits, and widening it again brings the chosen count back.
/// Up to five in a row are prints with their place, memory and note line;
/// more are a dense grid of photos only, like Photos.
struct LibraryThumbnailSize: Equatable {
    /// The chosen photos per row; kept as chosen while the window changes.
    static let storageKey = "moments.library.photosPerRow"
    /// Before photos per row, a zoom level 0...3 for 8, 6, 4 and 3 in a row.
    static let legacyLevelKey = "moments.library.thumbnailSize"
    static let defaultColumns = 4
    /// The − and + steps, largest photos first.
    static let steps = [3, 4, 5, 6, 8, 10, 12, 15, 18, 22, 26, 30, 36]
    /// The smallest photo in the dense grid: which steps a window has room for.
    static let minimumPhotoWidth: CGFloat = 72
    static let minimumWindowWidth: CGFloat = 900
    static let defaultSidebarWidth: CGFloat = 190

    let columns: Int

    init(columns: Int) {
        self.columns = max(1, columns)
    }

    var isCompact: Bool { columns > 5 }
    var spacing: CGFloat { isCompact ? 6 : 24 }
    var rowSpacing: CGFloat { isCompact ? 6 : 28 }

    /// The steps a window `windowWidth` wide has room for, next to the
    /// sidebar at its default width whether or not it is showing: 3 to 8 at
    /// the smallest window, more as it gets wider.
    static func steps(windowWidth: CGFloat) -> [Int] {
        let grid = max(windowWidth, minimumWindowWidth) - defaultSidebarWidth - 2 * PaperMetrics.screenInset
        let room = Int((grid + 6) / (minimumPhotoWidth + 6))
        return steps.filter { $0 <= max(room, steps[0]) }
    }

    /// What the grid shows for the chosen count in this window.
    static func shown(chosen: Int, windowWidth: CGFloat) -> LibraryThumbnailSize {
        let available = steps(windowWidth: windowWidth)
        let nearest = available.min { abs($0 - chosen) < abs($1 - chosen) } ?? defaultColumns
        return LibraryThumbnailSize(columns: nearest)
    }

    /// The chosen count after `step` presses of + (positive, larger photos)
    /// or − (negative), from what the window shows now; nil at either end.
    static func zoomed(chosen: Int, by step: Int, windowWidth: CGFloat) -> Int? {
        let available = steps(windowWidth: windowWidth)
        let shown = shown(chosen: chosen, windowWidth: windowWidth).columns
        guard let index = available.firstIndex(of: shown), available.indices.contains(index - step) else { return nil }
        return available[index - step]
    }

    /// Carries a zoom level from before photos per row over to its count, once.
    static func migrateLegacyLevel(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: storageKey) == nil,
              let level = defaults.object(forKey: legacyLevelKey) as? Int else { return }
        let counts = [8, 6, 4, 3]
        defaults.set(counts[min(max(level, 0), counts.count - 1)], forKey: storageKey)
        defaults.removeObject(forKey: legacyLevelKey)
    }
}
