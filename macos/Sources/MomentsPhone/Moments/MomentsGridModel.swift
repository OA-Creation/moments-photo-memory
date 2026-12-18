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
    let dayKey: String?
    let isVideo: Bool
    let isLivePhoto: Bool
    let isFavorite: Bool
    let writers: PhoneWriters?
    let placeNames: [String]
    /// Additional search-only place hierarchy names (e.g. country/region from
    /// `OfflinePlaces`) kept separate from `placeNames` so the Places filter
    /// picker stays clean while country/region searches match.
    let searchPlaceNames: [String]
    let peopleNames: [String]
    let relationExactWords: [String]
    let memoryTexts: [String]
    /// Day- and chapter-level memories searchable on every photo in that
    /// day/chapter without marking an unwritten photo as individually written.
    let collectionMemoryTexts: [String]
    let commentTexts: [String]
    let translatedTexts: [String]
    let personIDs: Set<String>

    init(
        id: String,
        chapterID: String?,
        chapterName: String,
        title: String,
        date: Date?,
        dayKey: String? = nil,
        isVideo: Bool,
        isLivePhoto: Bool = false,
        isFavorite: Bool,
        writers: PhoneWriters?,
        placeNames: [String],
        searchPlaceNames: [String] = [],
        peopleNames: [String] = [],
        relationExactWords: [String] = [],
        memoryTexts: [String],
        collectionMemoryTexts: [String] = [],
        commentTexts: [String],
        translatedTexts: [String] = [],
        personIDs: Set<String> = []
    ) {
        self.id = id
        self.chapterID = chapterID
        self.chapterName = chapterName
        self.title = title
        self.date = date
        self.dayKey = dayKey
        self.isVideo = isVideo
        self.isLivePhoto = isLivePhoto
        self.isFavorite = isFavorite
        self.writers = writers
        self.placeNames = placeNames
        self.searchPlaceNames = searchPlaceNames
        self.peopleNames = peopleNames
        self.relationExactWords = relationExactWords
        self.memoryTexts = memoryTexts
        self.collectionMemoryTexts = collectionMemoryTexts
        self.commentTexts = commentTexts
        self.translatedTexts = translatedTexts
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

    var searchDocument: PhotoSearchDocument {
        PhotoSearchDocument(
            id: id,
            title: title,
            chapterName: chapterName,
            placeNames: placeNames + searchPlaceNames,
            peopleNames: peopleNames,
            relationExactWords: relationExactWords,
            memoryTexts: memoryTexts + collectionMemoryTexts,
            commentTexts: commentTexts + translatedTexts,
            dayKey: dayKey,
            date: date,
            isVideo: isVideo,
            isLivePhoto: isLivePhoto,
            isFavorite: isFavorite,
            hasWrittenMemory: hasWrittenMemory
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

/// Immutable snapshot of shelf, actions, and people inputs captured quickly on
/// `@MainActor` so the O(N) projection of 50,000 photos and `PhotoSearchIndex`
/// construction run completely off the main thread.
struct MomentsProjectionSourceSnapshot: Sendable {
    struct ChapterBundle: Sendable {
        let card: ChapterCard
        let chapter: TimelineTrip
        let offlinePlaceNames: [String]
        let chapterMemories: [String]
        let dayMemoriesByDayKey: [String: [String]]
    }

    struct PersonSearchTerms: Sendable {
        let namesAndRelationWords: [String]
        let relationExactWords: [String]
    }

    struct VoiceTranscriptSearchEntry: Equatable, Sendable {
        let text: String
        let isOwn: Bool
    }

    let bundles: [ChapterBundle]
    let dailyLifeTitle: String
    let commentsByMemory: [String: [String]]
    let favoritePhotoIDs: Set<String>
    let livePhotoIDs: Set<String>
    let personIDsByPhoto: [String: Set<String>]
    let personTermsByID: [String: PersonSearchTerms]
    let includeComments: Bool
    var translatedTermsBySourceHash: [String: [String]] = [:]
    var voiceTranscriptsByPhotoID: [String: [VoiceTranscriptSearchEntry]] = [:]
}

/// Pure grouping, sorting, searching, filtering, and routing helpers for the
/// Moments tab so every behaviour can be verified deterministically in tests.
enum MomentsGridProjection {
    /// Captures a `Sendable` snapshot of the current shelf, actions, and people
    /// state on `@MainActor` in O(chapters + favorites) so the heavy O(N) photo
    /// projection and search indexing can run off the main thread.
    @MainActor
    static func captureSourceSnapshot(
        from shelf: ChapterShelf,
        actions: PhoneActions,
        people: [PhonePeople.Entry] = [],
        personIDsByPhoto: [String: Set<String>] = [:],
        includeComments: Bool = true,
        translatedTermsBySourceHash: [String: [String]] = [:]
    ) -> MomentsProjectionSourceSnapshot {
        let commentsByMemory: [String: [String]] = includeComments ? actions.commentTextsByMemoryID() : [:]
        let rawFavorites: Set<String> = actions.favoritePhotoIDs()
        var expandedFavorites = Set<String>()
        expandedFavorites.reserveCapacity(rawFavorites.count * 2)
        for favID in rawFavorites {
            expandedFavorites.insert(favID)
            for foldedID in shelf.foldedPhotoIDs(for: favID) {
                expandedFavorites.insert(foldedID)
            }
        }
        let mediaBadges: [String: PhoneMediaBadge] = actions.mediaBadgesByPhotoID()
        var livePhotoIDs = Set<String>()
        for (id, badge) in mediaBadges where badge.isLivePhoto {
            livePhotoIDs.insert(id)
        }

        // Propagate counterpart person IDs onto each group's primary ID so the
        // background projection never needs to query `shelf.foldedPhotoIDs`.
        var mergedPersonIDsByPhoto: [String: Set<String>] = personIDsByPhoto
        if !personIDsByPhoto.isEmpty {
            for (photoID, ids) in personIDsByPhoto {
                let foldedIDs: [String] = shelf.foldedPhotoIDs(for: photoID)
                guard foldedIDs.count > 1 else { continue }
                for siblingID in foldedIDs where siblingID != photoID {
                    mergedPersonIDsByPhoto[siblingID, default: []].formUnion(ids)
                }
            }
        }

        var personTermsByID: [String: MomentsProjectionSourceSnapshot.PersonSearchTerms] = [:]
        personTermsByID.reserveCapacity(people.count)
        for entry in people {
            var words: [String] = []
            let cleanName = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanName.isEmpty { words.append(cleanName) }
            var exactWords: [String] = []
            if let relation = entry.relation {
                words.append(contentsOf: relation.searchWords)
                exactWords.append(contentsOf: relation.wordBoundarySearchWords)
            }
            personTermsByID[entry.id] = .init(
                namesAndRelationWords: words,
                relationExactWords: exactWords
            )
        }

        var bundles: [MomentsProjectionSourceSnapshot.ChapterBundle] = []
        bundles.reserveCapacity(shelf.cards.count)
        for card in shelf.cards {
            guard let chapter: TimelineTrip = shelf.chapter(id: card.id) else { continue }
            var dayKeySet = Set<String>()
            for day in chapter.days {
                if let key = day.memoryKey, !key.isEmpty {
                    dayKeySet.insert(key)
                }
            }
            let collectionMems = actions.collectionMemories(forChapter: chapter.id, dayKeys: dayKeySet)
            var chapterMemories: [String] = []
            var dayMemoriesByDayKey: [String: [String]] = [:]
            for mem in collectionMems {
                let clean = mem.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                if mem.scope == .day {
                    dayMemoriesByDayKey[mem.scopeKey, default: []].append(clean)
                } else {
                    chapterMemories.append(clean)
                }
            }
            bundles.append(.init(
                card: card,
                chapter: chapter,
                offlinePlaceNames: shelf.offlinePlaceNames(forChapter: card.id),
                chapterMemories: chapterMemories,
                dayMemoriesByDayKey: dayMemoriesByDayKey
            ))
        }

        var voiceTranscriptsByPhotoID: [String: [MomentsProjectionSourceSnapshot.VoiceTranscriptSearchEntry]] = [:]
        if actions.isVoiceMemoriesEnabled {
            for (photoID, records) in actions.voiceRecordsByPhotoID() {
                let entries = records.compactMap { rec -> MomentsProjectionSourceSnapshot.VoiceTranscriptSearchEntry? in
                    guard let trimmed = rec.transcript?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
                    return .init(text: trimmed, isOwn: rec.isOwn)
                }
                guard !entries.isEmpty else { continue }
                for targetID in Set([photoID] + shelf.foldedPhotoIDs(for: photoID)) {
                    voiceTranscriptsByPhotoID[targetID, default: []].append(contentsOf: entries)
                }
            }
        }

        return MomentsProjectionSourceSnapshot(
            bundles: bundles,
            dailyLifeTitle: String(localized: "Daily life"),
            commentsByMemory: commentsByMemory,
            favoritePhotoIDs: expandedFavorites,
            livePhotoIDs: livePhotoIDs,
            personIDsByPhoto: mergedPersonIDsByPhoto,
            personTermsByID: personTermsByID,
            includeComments: includeComments,
            translatedTermsBySourceHash: translatedTermsBySourceHash,
            voiceTranscriptsByPhotoID: voiceTranscriptsByPhotoID
        )
    }

    /// Pure off-main-thread builder converting a captured snapshot into section
    /// inputs, including per-photo offline country/region names, people names,
    /// relation words, and chapter/day memories.
    ///
    /// Constant chapter-level and day-level translation lookups are hoisted out
    /// of the per-photo loop so large libraries never re-hash repeated chapter
    /// titles, chapter/day memories, or camera filenames per photo. Checks
    /// `Task.isCancelled` periodically so stale rebuilds abort promptly.
    nonisolated static func buildInputs(
        from snapshot: MomentsProjectionSourceSnapshot
    ) -> [MomentsSectionInput] {
        let offline = OfflinePlaces.shipped
        var offlineCellCache: [String: [String]] = [:]
        let hasTranslations = !snapshot.translatedTermsBySourceHash.isEmpty
        var processedPhotos = 0

        var sections: [MomentsSectionInput] = []
        sections.reserveCapacity(snapshot.bundles.count)
        for bundle in snapshot.bundles {
            if Task.isCancelled { return [] }
            let card = bundle.card
            let chapter = bundle.chapter
            let isDailyLife: Bool = chapter.isUnsorted
            let sectionChapterID: String? = isDailyLife ? nil : chapter.id
            let sectionTitle: String = isDailyLife ? snapshot.dailyLifeTitle : chapter.name
            var entries: [MomentsPhotoEntry] = []
            entries.reserveCapacity(chapter.itemCount)

            var chapterSearchPlaces: [String] = []
            var seenChapterSearchPlaces = Set<String>()
            if !isDailyLife {
                if card.isAliased {
                    let cleanReal = card.realName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanReal.isEmpty, seenChapterSearchPlaces.insert(cleanReal).inserted {
                        chapterSearchPlaces.append(cleanReal)
                    }
                }
                for city in card.cityNames {
                    let clean = city.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty, seenChapterSearchPlaces.insert(clean).inserted {
                        chapterSearchPlaces.append(clean)
                    }
                }
                for place in bundle.offlinePlaceNames {
                    let clean = place.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty, seenChapterSearchPlaces.insert(clean).inserted {
                        chapterSearchPlaces.append(clean)
                    }
                }
            }

            let chapterTranslatedTexts: [String]
            if hasTranslations {
                var chapterSources: [String] = bundle.chapterMemories
                if !isDailyLife, !sectionTitle.isEmpty { chapterSources.append(sectionTitle) }
                chapterTranslatedTexts = TranslationSearchFeeder.translatedTerms(
                    for: chapterSources,
                    in: snapshot.translatedTermsBySourceHash
                )
            } else {
                chapterTranslatedTexts = []
            }

            for day in chapter.days {
                if Task.isCancelled { return [] }
                let dayMemories: [String] = day.memoryKey.flatMap { bundle.dayMemoriesByDayKey[$0] } ?? []
                let combinedCollectionMemories: [String]
                if bundle.chapterMemories.isEmpty {
                    combinedCollectionMemories = dayMemories
                } else if dayMemories.isEmpty {
                    combinedCollectionMemories = bundle.chapterMemories
                } else {
                    combinedCollectionMemories = bundle.chapterMemories + dayMemories
                }

                let dayAndChapterTranslatedTexts: [String]
                if !hasTranslations {
                    dayAndChapterTranslatedTexts = []
                } else if dayMemories.isEmpty {
                    dayAndChapterTranslatedTexts = chapterTranslatedTexts
                } else {
                    let dayTranslated = TranslationSearchFeeder.translatedTerms(
                        for: dayMemories,
                        in: snapshot.translatedTermsBySourceHash
                    )
                    dayAndChapterTranslatedTexts = Self.mergeUniqueStrings(chapterTranslatedTexts, dayTranslated)
                }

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
                        processedPhotos += 1
                        if processedPhotos & 0xFF == 0, Task.isCancelled { return [] }
                        var itemPlaces: [String] = placeLabels
                        if let hint = item.placeHint?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !hint.isEmpty,
                           !itemPlaces.contains(hint) {
                            itemPlaces.append(hint)
                        }

                        var extraSearchPlaces: [String] = chapterSearchPlaces
                        if let offline,
                           let lat = item.latitude,
                           let lon = item.longitude,
                           lat.isFinite, lon.isFinite {
                            let cellKey = "\(Int((lat * 20).rounded())):\(Int((lon * 20).rounded()))"
                            let looked: [String]
                            if let cached = offlineCellCache[cellKey] {
                                looked = cached
                            } else {
                                let found = offline.searchNames(at: GeoPoint(latitude: lat, longitude: lon))
                                offlineCellCache[cellKey] = found
                                looked = found
                            }
                            if extraSearchPlaces.isEmpty {
                                extraSearchPlaces = looked
                            } else if !looked.isEmpty {
                                var seen = seenChapterSearchPlaces
                                for name in looked where seen.insert(name).inserted {
                                    extraSearchPlaces.append(name)
                                }
                            }
                        }

                        let written: [TimelineMemorySnippet] = item.memories.filter { (memory: TimelineMemorySnippet) -> Bool in
                            !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }
                        let writers: PhoneWriters? = resolveWriters(from: written)
                        let searchable: [TimelineMemorySnippet] = item.searchableMemories
                        var memoryTexts: [String] = searchable.map(\.text)
                        if let voiceEntries = snapshot.voiceTranscriptsByPhotoID[item.id], !voiceEntries.isEmpty {
                            let masksPartnerVoice = !written.contains(where: \.isOwn)
                                && written.contains { !$0.isOwn && $0.isSealedUntilBothWritten }
                            for entry in voiceEntries where entry.isOwn || !masksPartnerVoice {
                                memoryTexts.append(entry.text)
                            }
                        }
                        var commentTexts: [String] = []
                        if snapshot.includeComments {
                            for memory in searchable where !memory.memoryID.isEmpty {
                                if let comments = snapshot.commentsByMemory[memory.memoryID] {
                                    commentTexts.append(contentsOf: comments)
                                }
                            }
                        }

                        let isFavorite: Bool = snapshot.favoritePhotoIDs.contains(item.id)
                        let isLivePhoto: Bool = item.kindRaw == MediaKind.live.rawValue
                            || snapshot.livePhotoIDs.contains(item.id)
                        let mergedPersonIDs: Set<String> = snapshot.personIDsByPhoto[item.id] ?? []

                        var peopleNames: [String] = []
                        var relationExactWords: [String] = []
                        if !mergedPersonIDs.isEmpty, !snapshot.personTermsByID.isEmpty {
                            for personID in mergedPersonIDs {
                                if let terms = snapshot.personTermsByID[personID] {
                                    peopleNames.append(contentsOf: terms.namesAndRelationWords)
                                    relationExactWords.append(contentsOf: terms.relationExactWords)
                                }
                            }
                        }

                        let translatedTexts: [String]
                        if !hasTranslations || (memoryTexts.isEmpty && commentTexts.isEmpty) {
                            translatedTexts = dayAndChapterTranslatedTexts
                        } else {
                            let itemSources: [String] = commentTexts.isEmpty
                                ? memoryTexts
                                : (memoryTexts.isEmpty ? commentTexts : memoryTexts + commentTexts)
                            let itemTranslated = TranslationSearchFeeder.translatedTerms(
                                for: itemSources,
                                in: snapshot.translatedTermsBySourceHash
                            )
                            translatedTexts = Self.mergeUniqueStrings(dayAndChapterTranslatedTexts, itemTranslated)
                        }

                        entries.append(MomentsPhotoEntry(
                            id: item.id,
                            chapterID: sectionChapterID,
                            chapterName: sectionTitle,
                            title: item.title,
                            date: item.date,
                            dayKey: item.dayKey ?? day.memoryKey,
                            isVideo: item.kindRaw == MediaKind.video.rawValue,
                            isLivePhoto: isLivePhoto,
                            isFavorite: isFavorite,
                            writers: writers,
                            placeNames: itemPlaces,
                            searchPlaceNames: extraSearchPlaces,
                            peopleNames: peopleNames,
                            relationExactWords: relationExactWords,
                            memoryTexts: memoryTexts,
                            collectionMemoryTexts: combinedCollectionMemories,
                            commentTexts: commentTexts,
                            translatedTexts: translatedTexts,
                            personIDs: mergedPersonIDs
                        ))
                    }
                }
            }

            if !entries.isEmpty {
                sections.append(MomentsSectionInput(
                    id: chapter.id,
                    chapterID: sectionChapterID,
                    title: sectionTitle,
                    startDate: card.startDate ?? chapter.startDate,
                    endDate: card.endDate ?? chapter.endDate,
                    isShared: card.isShared,
                    photos: entries
                ))
            }
        }
        return sections
    }

    nonisolated private static func mergeUniqueStrings(_ base: [String], _ extra: [String]) -> [String] {
        if extra.isEmpty { return base }
        if base.isEmpty { return extra }
        var seen = Set(base)
        var merged = base
        merged.reserveCapacity(base.count + extra.count)
        for item in extra where seen.insert(item).inserted {
            merged.append(item)
        }
        return merged
    }

    /// Builds a pre-folded `PhotoSearchIndex` over all section inputs so
    /// debounced search queries scan flat UTF-8 buffers in a few milliseconds.
    nonisolated static func buildSearchIndex(
        from inputs: [MomentsSectionInput],
        calendar: Calendar = .autoupdatingCurrent
    ) -> PhotoSearchIndex {
        var documents: [PhotoSearchDocument] = []
        let totalCount = inputs.reduce(0) { $0 + $1.photos.count }
        documents.reserveCapacity(totalCount)
        for input in inputs {
            if Task.isCancelled { return PhotoSearchIndex(documents: [], calendar: calendar) }
            for entry in input.photos {
                documents.append(entry.searchDocument)
            }
        }
        return PhotoSearchIndex(documents: documents, calendar: calendar)
    }

    /// Builds section inputs from the shared `ChapterShelf` and `PhoneActions`
    /// without reading SwiftData or the store directly.
    @MainActor
    static func inputs(
        from shelf: ChapterShelf,
        actions: PhoneActions,
        people: [PhonePeople.Entry] = [],
        personIDsByPhoto: [String: Set<String>] = [:],
        includeComments: Bool = true,
        translatedTermsBySourceHash: [String: [String]] = [:]
    ) -> [MomentsSectionInput] {
        let snapshot = captureSourceSnapshot(
            from: shelf,
            actions: actions,
            people: people,
            personIDsByPhoto: personIDsByPhoto,
            includeComments: includeComments,
            translatedTermsBySourceHash: translatedTermsBySourceHash
        )
        return buildInputs(from: snapshot)
    }

    /// Projects sections sorted newest-first (both across sections and within
    /// each section), filtered by `filter` and `searchQuery`.
    nonisolated static func sections(
        from inputs: [MomentsSectionInput],
        filter: ChapterFilter = .none,
        searchQuery: String = "",
        searchIndex: PhotoSearchIndex? = nil,
        calendar: Calendar = .autoupdatingCurrent,
        now: Date = Date()
    ) -> [MomentsGridSection] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingSearchIDs: Set<String>?
        if trimmedQuery.isEmpty {
            matchingSearchIDs = nil
        } else if let searchIndex {
            matchingSearchIDs = searchIndex.matchingIDs(for: trimmedQuery, calendar: calendar, now: now)
        } else {
            let builtIndex = buildSearchIndex(from: inputs, calendar: calendar)
            matchingSearchIDs = builtIndex.matchingIDs(for: trimmedQuery, calendar: calendar, now: now)
        }
        let hasActiveSearch = matchingSearchIDs != nil
        let orderedInputs: [MomentsSectionInput] = sortSectionsNewestFirst(inputs)
        var result: [MomentsGridSection] = []
        result.reserveCapacity(orderedInputs.count)

        for input in orderedInputs {
            let matching: [MomentsPhotoEntry] = input.photos.filter { (entry: MomentsPhotoEntry) -> Bool in
                if filter.isActive, !filter.matches(photo: entry.filterFact, calendar: calendar) {
                    return false
                }
                if let matchingSearchIDs, !matchingSearchIDs.contains(entry.id) {
                    return false
                }
                return true
            }
            guard !matching.isEmpty else { continue }
            let sortedPhotos: [MomentsPhotoEntry] = sortPhotosNewestFirst(matching)
            let dates: [Date] = sortedPhotos.compactMap(\.date)
            let effectiveStart: Date? = filter.isActive || hasActiveSearch
                ? (dates.min() ?? input.startDate)
                : (input.startDate ?? dates.min())
            let effectiveEnd: Date? = filter.isActive || hasActiveSearch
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
    nonisolated static func filterEntries(from inputs: [MomentsSectionInput]) -> [ChapterFilterEntry] {
        sortSectionsNewestFirst(inputs).map { (input: MomentsSectionInput) -> ChapterFilterEntry in
            var places: [String] = []
            var seenPlaces = Set<String>()
            for photo in input.photos {
                for place in photo.placeNames where seenPlaces.insert(place).inserted {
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
    nonisolated static func searchTokens(from query: String) -> [String] {
        MomentsGridSearchQuery.tokens(from: query)
    }

    /// Normalizes a string for diacritic- and case-insensitive search so
    /// `"betonnage"` matches `"Bétonnage"` and `"cafe"` matches `"Café"`.
    nonisolated static func foldForSearch(_ text: String) -> String {
        SearchFolding.fold(text)
    }

    /// True when `entry` matches `tokens` across chapter name, title, places
    /// (including country/region), people names, relation words, memories
    /// (photo/day/chapter), comments, and natural date/month queries.
    nonisolated static func matchesSearch(
        _ entry: MomentsPhotoEntry,
        tokens: [String],
        calendar: Calendar = .autoupdatingCurrent,
        now: Date = Date()
    ) -> Bool {
        guard !tokens.isEmpty else { return true }
        return PhotoSearchIndex.matches(
            entry.searchDocument,
            query: tokens.joined(separator: " "),
            calendar: calendar,
            now: now
        )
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
                var seenPlaces = Set<String>()
                for entry in allEntries {
                    for place in entry.placeNames where seenPlaces.insert(place).inserted {
                        places.append(place)
                    }
                }

                var searchPlaces: [String] = []
                var seenSearchPlaces = Set<String>()
                for entry in allEntries {
                    for place in entry.searchPlaceNames where seenSearchPlaces.insert(place).inserted {
                        searchPlaces.append(place)
                    }
                }

                var peopleNames: [String] = []
                var seenPeopleNames = Set<String>()
                for entry in allEntries {
                    for name in entry.peopleNames where seenPeopleNames.insert(name).inserted {
                        peopleNames.append(name)
                    }
                }

                var relationExactWords: [String] = []
                var seenRelationWords = Set<String>()
                for entry in allEntries {
                    for word in entry.relationExactWords where seenRelationWords.insert(word).inserted {
                        relationExactWords.append(word)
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

                var collectionMemories: [String] = []
                var seenCollectionMemories = Set<String>()
                for entry in allEntries {
                    for text in entry.collectionMemoryTexts {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, seenCollectionMemories.insert(trimmed).inserted else { continue }
                        collectionMemories.append(text)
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
                    dayKey: primary.dayKey ?? counterparts.compactMap(\.dayKey).first,
                    isVideo: primary.isVideo,
                    isLivePhoto: allEntries.contains(where: \.isLivePhoto),
                    isFavorite: mergedFavorite,
                    writers: mergedWriters,
                    placeNames: places,
                    searchPlaceNames: searchPlaces,
                    peopleNames: peopleNames,
                    relationExactWords: relationExactWords,
                    memoryTexts: memoryTexts,
                    collectionMemoryTexts: collectionMemories,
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
