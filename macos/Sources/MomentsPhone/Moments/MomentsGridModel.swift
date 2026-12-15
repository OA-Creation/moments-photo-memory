import Foundation
import MomentsCore

/// Plain-value input representing one section (a chapter, or daily-life photos
/// outside any chapter) handed into `MomentsGridProjection`.
struct MomentsSectionInput: Equatable, Sendable {
    let id: String
    /// Non-nil for a chapter (tapping the section header opens it); nil for
    /// daily-life photos that belong to no chapter.
    let chapterID: String?
    let title: String
    let startDate: Date?
    let endDate: Date?
    let isShared: Bool
    let photos: [MomentsPhotoEntry]
}

/// One photo tile in the Moments tab, carrying only plain values needed for
/// rendering, badges, search, filtering, and routing.
struct MomentsPhotoEntry: Identifiable, Equatable, Sendable {
    let id: String
    let chapterID: String?
    let chapterName: String
    let title: String
    let date: Date?
    let isVideo: Bool
    let isFavorite: Bool
    let writers: PhoneWriters?
    let placeNames: [String]
    let memoryTexts: [String]
    let commentTexts: [String]
    let personIDs: Set<String>

    init(
        id: String,
        chapterID: String?,
        chapterName: String,
        title: String,
        date: Date?,
        isVideo: Bool,
        isFavorite: Bool,
        writers: PhoneWriters?,
        placeNames: [String],
        memoryTexts: [String],
        commentTexts: [String],
        personIDs: Set<String> = []
    ) {
        self.id = id
        self.chapterID = chapterID
        self.chapterName = chapterName
        self.title = title
        self.date = date
        self.isVideo = isVideo
        self.isFavorite = isFavorite
        self.writers = writers
        self.placeNames = placeNames
        self.memoryTexts = memoryTexts
        self.commentTexts = commentTexts
        self.personIDs = personIDs
    }

    var hasWrittenMemory: Bool { writers != nil }

    var primaryPlaceName: String? { placeNames.first }

    var filterFact: ChapterPhotoFilterFact {
        ChapterPhotoFilterFact(
            id: id,
            date: date,
            places: placeNames,
            hasWrittenMemory: hasWrittenMemory,
            isFavorite: isFavorite,
            personIDs: personIDs,
            isVideo: isVideo
        )
    }
}

/// One displayed section of the Moments grid: a chapter (or daily-life group)
/// with its photos sorted newest-first after applying active filters and search.
struct MomentsGridSection: Identifiable, Equatable, Sendable {
    let id: String
    let chapterID: String?
    let title: String
    let startDate: Date?
    let endDate: Date?
    let isShared: Bool
    let photos: [MomentsPhotoEntry]

    var totalCount: Int { photos.count }

    var videoCount: Int {
        photos.reduce(0) { (sum: Int, entry: MomentsPhotoEntry) -> Int in
            entry.isVideo ? sum + 1 : sum
        }
    }

    var photoCount: Int { totalCount - videoCount }
}

/// Cached projection output for `MomentsPage` combining the projected sections
/// and their total displayed photo count so repeated body evaluations skip both
/// section projection and count reduction.
struct MomentsGridSectionsSnapshot: Equatable, Sendable {
    let sections: [MomentsGridSection]
    let displayedCount: Int
}

/// Pure grouping, sorting, searching, filtering, and routing helpers for the
/// Moments tab so every behaviour can be verified deterministically in tests.
enum MomentsGridProjection {
    /// Builds section inputs from the shared `ChapterShelf` and `PhoneActions`
    /// without reading SwiftData or the store directly.
    @MainActor
    static func inputs(
        from shelf: ChapterShelf,
        actions: PhoneActions,
        personIDsByPhoto: [String: Set<String>] = [:],
        includeComments: Bool = true
    ) -> [MomentsSectionInput] {
        let commentsByMemory: [String: [String]] = includeComments ? actions.commentTextsByMemoryID() : [:]
        let favoriteIDs: Set<String> = actions.favoritePhotoIDs()
        return shelf.cards.compactMap { (card: ChapterCard) -> MomentsSectionInput? in
            guard let chapter: TimelineTrip = shelf.chapter(id: card.id) else { return nil }
            let isDailyLife: Bool = chapter.isUnsorted
            let sectionChapterID: String? = isDailyLife ? nil : chapter.id
            let sectionTitle: String = isDailyLife ? String(localized: "Daily life") : chapter.name
            var entries: [MomentsPhotoEntry] = []
            entries.reserveCapacity(chapter.itemCount)

            for day in chapter.days {
                for place in day.places {
                    var placeLabels: [String] = []
                    if let name = place.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                        placeLabels.append(name)
                    }
                    if let city = place.cityName?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !city.isEmpty,
                       !placeLabels.contains(city) {
                        placeLabels.append(city)
                    }

                    for item in place.items {
                        var itemPlaces: [String] = placeLabels
                        if let hint = item.placeHint?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !hint.isEmpty,
                           !itemPlaces.contains(hint) {
                            itemPlaces.append(hint)
                        }
                        let written: [TimelineMemorySnippet] = item.memories.filter { (memory: TimelineMemorySnippet) -> Bool in
                            !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }
                        let writers: PhoneWriters? = resolveWriters(from: written)
                        let memoryTexts: [String] = written.map(\.text)
                        var commentTexts: [String] = []
                        if includeComments {
                            for memory in item.memories where !memory.memoryID.isEmpty {
                                if let comments = commentsByMemory[memory.memoryID] {
                                    commentTexts.append(contentsOf: comments)
                                }
                            }
                        }

                        let foldedIDs: [String] = shelf.foldedPhotoIDs(for: item.id)
                        let isFavorite: Bool = foldedIDs.contains { favoriteIDs.contains($0) }
                        let mergedPersonIDs: Set<String> = foldedIDs.reduce(into: Set<String>()) { result, id in
                            if let ids = personIDsByPhoto[id] {
                                result.formUnion(ids)
                            }
                        }

                        entries.append(MomentsPhotoEntry(
                            id: item.id,
                            chapterID: sectionChapterID,
                            chapterName: sectionTitle,
                            title: item.title,
                            date: item.date,
                            isVideo: item.kindRaw == MediaKind.video.rawValue,
                            isFavorite: isFavorite,
                            writers: writers,
                            placeNames: itemPlaces,
                            memoryTexts: memoryTexts,
                            commentTexts: commentTexts,
                            personIDs: mergedPersonIDs
                        ))
                    }
                }
            }

            guard !entries.isEmpty else { return nil }
            return MomentsSectionInput(
                id: chapter.id,
                chapterID: sectionChapterID,
                title: sectionTitle,
                startDate: card.startDate ?? chapter.startDate,
                endDate: card.endDate ?? chapter.endDate,
                isShared: card.isShared,
                photos: entries
            )
        }
    }

    /// Projects sections sorted newest-first (both across sections and within
    /// each section), filtered by `filter` and `searchQuery`.
    static func sections(
        from inputs: [MomentsSectionInput],
        filter: ChapterFilter = .none,
        searchQuery: String = "",
        calendar: Calendar = .autoupdatingCurrent
    ) -> [MomentsGridSection] {
        let foldedTokens: [String] = searchTokens(from: searchQuery).map(foldForSearch)
        let orderedInputs: [MomentsSectionInput] = sortSectionsNewestFirst(inputs)
        var result: [MomentsGridSection] = []
        result.reserveCapacity(orderedInputs.count)

        for input in orderedInputs {
            let matching: [MomentsPhotoEntry] = input.photos.filter { (entry: MomentsPhotoEntry) -> Bool in
                if filter.isActive, !filter.matches(photo: entry.filterFact, calendar: calendar) {
                    return false
                }
                if !foldedTokens.isEmpty, !matchesFoldedSearch(entry, foldedTokens: foldedTokens, calendar: calendar) {
                    return false
                }
                return true
            }
            guard !matching.isEmpty else { continue }
            let sortedPhotos: [MomentsPhotoEntry] = sortPhotosNewestFirst(matching)
            let dates: [Date] = sortedPhotos.compactMap(\.date)
            let effectiveStart: Date? = filter.isActive || !foldedTokens.isEmpty
                ? (dates.min() ?? input.startDate)
                : (input.startDate ?? dates.min())
            let effectiveEnd: Date? = filter.isActive || !foldedTokens.isEmpty
                ? (dates.max() ?? input.endDate)
                : (input.endDate ?? dates.max())
            result.append(MomentsGridSection(
                id: input.id,
                chapterID: input.chapterID,
                title: input.title,
                startDate: effectiveStart,
                endDate: effectiveEnd,
                isShared: input.isShared,
                photos: sortedPhotos
            ))
        }
        return result
    }

    /// Builds `ChapterFilterEntry` values from section inputs so the Moments
    /// tab reuses the exact same `ChaptersFilterSheet` and `ChapterFilter` logic.
    static func filterEntries(from inputs: [MomentsSectionInput]) -> [ChapterFilterEntry] {
        sortSectionsNewestFirst(inputs).map { (input: MomentsSectionInput) -> ChapterFilterEntry in
            var places: [String] = []
            for photo in input.photos {
                for place in photo.placeNames where !places.contains(place) {
                    places.append(place)
                }
            }
            return ChapterFilterEntry(
                id: input.id,
                startDate: input.startDate,
                endDate: input.endDate,
                places: places,
                photos: input.photos.map(\.filterFact)
            )
        }
    }

    /// Splits a raw search string into normalized non-empty query tokens.
    static func searchTokens(from query: String) -> [String] {
        MomentsGridSearchQuery.tokens(from: query)
    }

    /// Normalizes a string for diacritic- and case-insensitive search so
    /// `"betonnage"` matches `"Bétonnage"` and `"cafe"` matches `"Café"`.
    static func foldForSearch(_ text: String) -> String {
        MomentsGridSearchQuery.fold(text)
    }

    /// True when every search token matches at least one searchable field of
    /// `entry` (chapter name, place names, memories, comments, title, or year),
    /// ignoring case and diacritics.
    static func matchesSearch(
        _ entry: MomentsPhotoEntry,
        tokens: [String],
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        guard !tokens.isEmpty else { return true }
        return matchesFoldedSearch(entry, foldedTokens: tokens.map(foldForSearch), calendar: calendar)
    }

    private static func matchesFoldedSearch(
        _ entry: MomentsPhotoEntry,
        foldedTokens: [String],
        calendar: Calendar
    ) -> Bool {
        guard !foldedTokens.isEmpty else { return true }
        var haystack: [String] = []
        if !entry.chapterName.isEmpty { haystack.append(foldForSearch(entry.chapterName)) }
        if !entry.title.isEmpty { haystack.append(foldForSearch(entry.title)) }
        for place in entry.placeNames { haystack.append(foldForSearch(place)) }
        for memory in entry.memoryTexts { haystack.append(foldForSearch(memory)) }
        for comment in entry.commentTexts { haystack.append(foldForSearch(comment)) }
        if let date = entry.date {
            let year: Int = calendar.component(.year, from: date)
            haystack.append(String(year))
        }
        return foldedTokens.allSatisfy { (token: String) -> Bool in
            haystack.contains { (field: String) -> Bool in
                field.contains(token)
            }
        }
    }

    /// Sorts sections newest-first by their latest date (falling back to start
    /// date), keeping undated sections at the end in stable order.
    static func sortSectionsNewestFirst(_ inputs: [MomentsSectionInput]) -> [MomentsSectionInput] {
        inputs.enumerated().sorted { (lhs: (offset: Int, element: MomentsSectionInput), rhs: (offset: Int, element: MomentsSectionInput)) -> Bool in
            let lhsDate: Date? = sectionSortDate(lhs.element)
            let rhsDate: Date? = sectionSortDate(rhs.element)
            switch (lhsDate, rhsDate) {
            case let (l?, r?):
                if l != r { return l > r }
                return lhs.offset < rhs.offset
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// Sorts photos within one section newest-first, keeping undated photos at
    /// the end and preserving deterministic order on equal timestamps.
    static func sortPhotosNewestFirst(_ entries: [MomentsPhotoEntry]) -> [MomentsPhotoEntry] {
        entries.enumerated().sorted { (lhs: (offset: Int, element: MomentsPhotoEntry), rhs: (offset: Int, element: MomentsPhotoEntry)) -> Bool in
            switch (lhs.element.date, rhs.element.date) {
            case let (l?, r?):
                if l != r { return l > r }
                return lhs.offset > rhs.offset
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// Pushes a chapter onto the Moments tab navigation stack.
    @MainActor
    static func openChapter(_ chapterID: String, on router: PhoneRouter) {
        router.tab = .moments
        router.momentsPath.append(.chapter(chapterID))
    }

    /// Last projected photo IDs currently displayed on the Moments tab
    /// (including active filters or search queries) so opening a photo from
    /// Moments pages through the exact visible result set, matching Photos.
    @MainActor private static var displayedScope: (shelfRevision: Int, photoIDs: [String], photoIDSet: Set<String>)?

    @MainActor
    static func recordDisplayedPhotoIDs(_ photoIDs: [String], shelfRevision: Int) {
        var seen = Set<String>()
        seen.reserveCapacity(photoIDs.count)
        var deduped: [String] = []
        deduped.reserveCapacity(photoIDs.count)
        for id in photoIDs where seen.insert(id).inserted {
            deduped.append(id)
        }
        displayedScope = (shelfRevision: shelfRevision, photoIDs: deduped, photoIDSet: seen)
    }

    @MainActor
    static func clearDisplayedPhotoIDs() {
        displayedScope = nil
    }

    /// Returns the currently displayed Moments grid photo IDs when they match
    /// `shelfRevision` and contain `photoID`, otherwise `nil` so callers fall
    /// back to `allGridPhotoIDs(from:)`.
    @MainActor
    static func displayedPhotoIDs(forShelfRevision shelfRevision: Int, containing photoID: String) -> [String]? {
        guard let scope = displayedScope,
              scope.shelfRevision == shelfRevision,
              scope.photoIDSet.contains(photoID) else {
            return nil
        }
        return scope.photoIDs
    }

    /// Opens a photo from the Moments grid root. Overwrites a single root
    /// `.photo` entry instead of appending so rapid taps or tapping a second
    /// tile during zoom dismissal never build a `[.photo, .photo]` stack.
    @MainActor
    static func openPhoto(_ photoID: String, on router: PhoneRouter) {
        router.tab = .moments
        if router.momentsPath.isEmpty {
            router.momentsPath = [.photo(photoID, memoryID: nil)]
            return
        }
        if router.momentsPath.count == 1, case .photo = router.momentsPath[0] {
            router.momentsPath = [.photo(photoID, memoryID: nil)]
            return
        }
        router.momentsPath.append(.photo(photoID, memoryID: nil))
    }

    /// Ordered photo IDs matching the unfiltered Moments grid (sections
    /// newest-first, photos newest-first within each section) so full-screen
    /// paging opened from Moments steps across chapters in exact grid order.
    @MainActor
    static func allGridPhotoIDs(from shelf: ChapterShelf) -> [String] {
        let rawSections: [MomentsSectionInput] = shelf.cards.compactMap { (card: ChapterCard) -> MomentsSectionInput? in
            guard let chapter: TimelineTrip = shelf.chapter(id: card.id) else { return nil }
            let isDailyLife: Bool = chapter.isUnsorted
            let sectionChapterID: String? = isDailyLife ? nil : chapter.id
            var entries: [MomentsPhotoEntry] = []
            entries.reserveCapacity(chapter.itemCount)
            for day in chapter.days {
                for place in day.places {
                    for item in place.items {
                        entries.append(MomentsPhotoEntry(
                            id: item.id,
                            chapterID: sectionChapterID,
                            chapterName: "",
                            title: item.title,
                            date: item.date,
                            isVideo: item.kindRaw == MediaKind.video.rawValue,
                            isFavorite: false,
                            writers: nil,
                            placeNames: [],
                            memoryTexts: [],
                            commentTexts: []
                        ))
                    }
                }
            }
            guard !entries.isEmpty else { return nil }
            return MomentsSectionInput(
                id: chapter.id,
                chapterID: sectionChapterID,
                title: "",
                startDate: card.startDate ?? chapter.startDate,
                endDate: card.endDate ?? chapter.endDate,
                isShared: card.isShared,
                photos: entries
            )
        }
        var seen = Set<String>()
        var ordered: [String] = []
        for section in sortSectionsNewestFirst(rawSections) {
            for entry in sortPhotosNewestFirst(section.photos) where seen.insert(entry.id).inserted {
                ordered.append(entry.id)
            }
        }
        return ordered
    }

    static func resolveWriters(from memories: [TimelineMemorySnippet]) -> PhoneWriters? {
        let hasOwn: Bool = memories.contains(where: \.isOwn)
        let hasPartner: Bool = memories.contains { (memory: TimelineMemorySnippet) -> Bool in !memory.isOwn }
        switch ChapterReadWriters.from(hasOwn: hasOwn, hasPartner: hasPartner) {
        case .me: return .me
        case .partner: return .partner
        case .both: return .both
        case nil: return nil
        }
    }

    /// Folds cross-partner duplicate counterparts inside each section input
    /// so twin clones never appear side-by-side in the Moments grid, while
    /// merging their favorite state, writers, memories, comments, places, and
    /// tagged people into the primary tile.
    static func foldingCrossPartnerDuplicates(
        _ inputs: [MomentsSectionInput],
        resolution: CrossPartnerDuplicateResolution
    ) -> [MomentsSectionInput] {
        guard !resolution.isEmpty else { return inputs }
        return inputs.map { section in
            let byID: [String: MomentsPhotoEntry] = Dictionary(
                section.photos.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let foldedIDs: [String] = resolution.foldOrderedIDs(section.photos.map(\.id))
            let mergedPhotos: [MomentsPhotoEntry] = foldedIDs.compactMap { id in
                guard let primary = byID[id] else { return nil }
                let counterparts: [MomentsPhotoEntry] = resolution.counterpartIDs(for: id)
                    .compactMap { counterpartID in
                        counterpartID == id ? nil : byID[counterpartID]
                    }
                guard !counterparts.isEmpty else { return primary }

                let mergedFavorite = CrossPartnerDuplicateResolver.mergeFavorite(
                    primaryIsFavorite: primary.isFavorite,
                    counterpartFavorites: counterparts.map(\.isFavorite)
                )
                let allEntries = [primary] + counterparts
                let mergedWriters = mergeWriters(allEntries.compactMap(\.writers))

                var places: [String] = []
                for entry in allEntries {
                    for place in entry.placeNames where !places.contains(place) {
                        places.append(place)
                    }
                }

                var memoryTexts: [String] = []
                var seenMemories = Set<String>()
                for entry in allEntries {
                    for text in entry.memoryTexts {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, seenMemories.insert(trimmed).inserted else { continue }
                        memoryTexts.append(text)
                    }
                }

                var commentTexts: [String] = []
                var seenComments = Set<String>()
                for entry in allEntries {
                    for text in entry.commentTexts {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, seenComments.insert(trimmed).inserted else { continue }
                        commentTexts.append(text)
                    }
                }

                let mergedPeople = allEntries.reduce(into: Set<String>()) { result, entry in
                    result.formUnion(entry.personIDs)
                }

                return MomentsPhotoEntry(
                    id: primary.id,
                    chapterID: primary.chapterID,
                    chapterName: primary.chapterName,
                    title: primary.title,
                    date: primary.date,
                    isVideo: primary.isVideo,
                    isFavorite: mergedFavorite,
                    writers: mergedWriters,
                    placeNames: places,
                    memoryTexts: memoryTexts,
                    commentTexts: commentTexts,
                    personIDs: mergedPeople
                )
            }

            return MomentsSectionInput(
                id: section.id,
                chapterID: section.chapterID,
                title: section.title,
                startDate: section.startDate,
                endDate: section.endDate,
                isShared: section.isShared,
                photos: mergedPhotos
            )
        }
    }

    private static func mergeWriters(_ writersList: [PhoneWriters]) -> PhoneWriters? {
        var hasOwn = false
        var hasPartner = false
        for writers in writersList {
            switch writers {
            case .me: hasOwn = true
            case .partner: hasPartner = true
            case .both:
                hasOwn = true
                hasPartner = true
            }
        }
        switch ChapterReadWriters.from(hasOwn: hasOwn, hasPartner: hasPartner) {
        case .me: return .me
        case .partner: return .partner
        case .both: return .both
        case nil: return nil
        }
    }

    private static func sectionSortDate(_ input: MomentsSectionInput) -> Date? {
        input.endDate ?? input.startDate ?? input.photos.compactMap(\.date).max()
    }
}
