import SwiftUI
import SwiftData
import MomentsCore
import QuartzCore

/// What one Chapters build works from: everything the main actor reads, as
/// plain values, so the build can run off the main thread and an app-level
/// pre-builder can hand the page the same thing.
struct ChaptersBuildInputs: Sendable {
    /// The key the result is looked up and stored under.
    let key: Int
    /// Every photo the Library shows (no screenshots), in store order,
    /// before place hints.
    let sourceItems: [TimelineItemSnapshot]
    /// The trips in store order, as plain values.
    let sourceTrips: [TimelineSourceTrip]
    /// The chapters that are not trips, as plain values.
    let chapterSources: [TripsScreen.ChapterSource]
    let placeIndex: NearestPlaceIndex
    let calendar: Calendar
}

/// Chapters: one cover card per stretch of life — trips, events,
/// celebrations, stretches of time and custom kinds. Opening one shows it
/// day by day and place by place, with its own and each day's memories
/// written right there. Browsing and filtering every photo stays in the
/// Library, so this screen ignores the Library filters.
///
/// A chapter's photos can be changed here: new dates re-sort them, a day
/// can be added or taken out, a trip split or merged. Each change shows a
/// short note at the bottom with Undo (also on ⌘Z).
///
/// Trips are `Trip`s (a photo is in at most one trip); the other kinds are
/// `UserGroup`s of kind `.chapter`, so a photo can be in a trip and in a
/// birthday at once. Their cards and pages use the id "chapter.<group id>".
struct TripsScreen: View {
    @Environment(LibraryStore.self) private var store
    @Environment(ImportController.self) private var importController
    // The library's photos and places come from the shared store, which
    // fetches them once for every page. Screenshots imported before they
    // were skipped on import stay out of every chapter.
    private var items: [MediaItem] { store.regularItems }
    @Query private var trips: [Trip]
    @Query(filter: #Predicate<UserGroup> { $0.kindRaw == "chapter" }) private var chapterGroups: [UserGroup]
    @Query(sort: \CollectionMemory.createdAt) private var memories: [CollectionMemory]
    @Environment(SelectionModel.self) private var selection
    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(SharingController.self) private var sharing: SharingController?
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?
    @Environment(PhotoStackModel.self) private var stacks: PhotoStackModel?
    /// The card to scroll back to when leaving a trip.
    @State private var returnTripID: String?
    /// True while the shelf steps back (scales to 0.97) during chapter open;
    /// silently reset to false once invisible so returning cards stay still
    /// and report exact 1.0-scale coordinates across window resizes.
    @State private var shelfScaledDown = false
    /// Rebuilt only when the inputs change, not on every selection change or render.
    @State private var document = TimelineDocument(trips: [])
    /// Thumbnails need the models; looked up by id, rebuilt with `document`.
    @State private var itemByID: [String: MediaItem] = [:]
    /// The last change, with its Undo.
    @State private var notice: TripNotice?
    /// An edit is running on the edit worker and has taken more than a moment.
    @State private var isWorking = false
    /// The edit `isWorking` is about; a newer edit takes it over.
    @State private var workingToken: UUID?
    /// On the partner's Mac: her own photos that belong in each trip the
    /// other person shared, by that trip's id.
    @State private var joinOffers: [String: JoinSuggestion] = [:]
    /// Review item 16: photos an import made a chapter of their own for,
    /// offered on a chapter of the same trip the person touched, by that
    /// chapter's id.
    @State private var newPhotoOffers: [String: SameTripImport.Offer] = [:]
    /// Trips the other person shared with this Mac.
    @State private var receivedTripIDs: Set<String> = []
    /// Covers chosen by hand, by trip id; a library decision. This screen is
    /// the only place that changes them.
    @State private var coverStore = TripAssignmentLocks.store.string(forKey: TripCoverChoice.defaultsKey) ?? ""
    /// Manual cover framing overrides, by chapter id then photo id; a library decision.
    @State private var coverFocusStore = TripAssignmentLocks.store.string(forKey: TripCoverFocusChoice.defaultsKey) ?? ""
    /// Covers the device (or the person's AI) picked for chapters nobody
    /// chose one for, by chapter id (`ChapterCoverRunner`).
    @State private var pickedCovers: [String: String] = ChapterCoverStore.picked()
    /// One picker for the library, kept while this page comes and goes, so
    /// a question on its way to the AI is waited for, not sent again, when
    /// the page comes back.
    @MainActor private static let coverRunner = ChapterCoverRunner(tools: ChapterCoverRunner.Tools { (item: MediaItem) async -> CGImage? in
        await ThumbnailCache.shared.lookImage(for: ThumbnailSource(item: item), width: ChapterCoverRunner.lookWidth, height: ChapterCoverRunner.lookHeight)
    })
    @Environment(ImportController.self) private var folderImport: ImportController?
    @Environment(PhotosImportController.self) private var photosImport: PhotosImportController?
    @State private var isCreatingTrip = false
    /// The trip "This is not a trip" was chosen on.
    @State private var notTripRequest: NotTripRequest?
    /// Places the photos call home, found after the photos change.
    @State private var foundPlaces: [FoundPlace] = []
    /// Shown once after an import, when nobody named a place yet.
    @State private var confirmingPlaces: [FoundPlace] = []
    @State private var placeBook = KnownPlaceStore.book()
    @State private var isConfirmingPlaces = false
    /// The chapter judge: what each trip was, and the trips it asks about.
    @State private var judge = ChapterJudgeRunner()
    @State private var judgeBook = ChapterJudgeStore.book()
    /// Moves when chapters the model missed are to be asked again while the
    /// page is open: Settings found the setup working, or a pause ended.
    @State private var judgeAgain = 0
    /// The photos' revision the places were last looked for at.
    @State private var placesRevision: Int?
    /// Whether a pass of finding places and judging is under way, and
    /// whether another was asked for meanwhile.
    @State private var judgePacing = JudgePassPacing()
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var aiEnabled = true
    @AppStorage(AISettings.engineKey, store: AISettings.store) private var aiEngineRaw = AISettings.defaultEngine.rawValue
    @AppStorage(AISettings.baseURLKey, store: AISettings.store) private var aiBaseURL = ""
    @AppStorage(AISettings.providerIDKey, store: AISettings.store) private var aiProviderID = ""
    @AppStorage(AISettings.presetIDKey, store: AISettings.store) private var aiPresetID = ""
    @State private var isOrganizingChaptersManually = false
    @State private var asking: [ChapterQuestion] = []
    /// Which question is open and what was typed, kept while a photo is large.
    @State private var askProgress = ChapterAskProgressBox()
    /// The question sheet steps aside while one of its photos is open large,
    /// and comes back when the large view closes.
    @State private var isAskShowingPhoto = false
    /// Chapters that are not trips, built like trips, by "chapter.<id>".
    @State private var chapterDocs: [String: TimelineTrip] = [:]
    /// The long stays and frequent places found in this Mac's photos, and
    /// the same as chapters built from the shelf's document (see
    /// `LongStayFinder`).
    @State private var finds = PlaceChapterFinds()
    @State private var longStays: [LongStayChapter] = []
    @State private var frequentPlaces: [FrequentPlaceChapter] = []
    @State private var frequentBook = FrequentPlaceStore.book()
    /// The `buildCacheKey` the shown document was built for.
    @State private var documentKey = 0
    /// The last stays and frequent places built as chapters, kept across
    /// visits like `lastBuild`, so coming back shows them with the shelf at
    /// once instead of a moment later.
    @MainActor private static var lastPlaceChapters: (key: Int, stays: [LongStayChapter], places: [FrequentPlaceChapter])?
    /// Moves each time `inputKey` changes.
    @State private var wantedBuild = 0
    /// The `wantedBuild` the shown result was built for.
    @State private var shownBuild = -1
    @State private var isBuilding = false
    /// The last finished build, kept across visits to the page: SwiftUI drops
    /// the page's `@State` when it is left, but the built values stay valid
    /// as long as the inputs key below is unchanged.
    @MainActor private static var lastBuild: (key: Int, result: ChaptersBuildResult)?
    /// Caches derived shelf collections (`tripByID`, `allChapters`,
    /// `resolvedCovers`, `shelfRenderToken`) across `selection.openTripID`
    /// toggles so opening/closing a chapter costs O(1) inside `TripsScreen.body`.
    @State private var shelfMemo = ShelfMemo()
    /// Shares `TripShelfView`'s already-computed companions per chapter with
    /// `TripDetailView` so Frame 0 of `ChapterPeopleRow` shows faces with zero delay.
    @State private var companionsCache = ShelfCompanionsCache()
    @State private var chaptersMode: ChaptersMode = .shelf
    @State private var selectedRecapYear: Int?
    @State private var availableRecapYears: [Int] = []
    @State private var dismissedRecapHintYears: Set<Int> = YearRecapHintStore.dismissedYears()
    @State private var openSmartCollection: SmartCollectionKind?
    @State private var dismissedShareSuggestionIDs: Set<String> = SmartShareSuggestionStore.dismissedChapterIDs()
    @State private var shareSuggestion: SmartShareSuggestion?

    private final class ShelfCompanionsCache {
        var byTripID: [String: [PeopleStripEntry]] = [:]
    }

    private final class ShelfMemo {
        struct Key: Equatable {
            let storeSerial: Int
            let documentKey: Int
            let chapterSourcesRevision: Int
            let writtenTextRevision: Int
            let coverStore: String
            let coverFocusStore: String
            let pickedCoversCount: Int
            let pickedCoversHash: Int
            let receivedTripIDs: Set<String>
            let asksAboutTravel: Bool
            let tripsCount: Int
            let chapterGroupsCount: Int
            let memoriesCount: Int
            let longStaysCount: Int
            let frequentPlacesCount: Int
            let frequentLabelsHash: Int
            let joinOffersHash: Int
            let newPhotoOffersHash: Int
            let showsManualAIControls: Bool
            let recapHintYear: Int?
            let shareSuggestionID: String?
        }

        struct Snapshot {
            let tripsByID: [String: Trip]
            let chapters: [TimelineTrip]
            let resolvedCovers: [String: String]
            let staysByID: [String: LongStayChapter]
            let frequentByID: [String: FrequentPlaceChapter]
            let renderToken: Int
        }

        var key: Key?
        var snapshot: Snapshot?
    }

    /// Moves when anything the page builds from changes. `.onChange` follows
    /// it; the calendar is left out on purpose, as it always was.
    private var inputKey: Int { Self.inputKey(store: store) }

    /// The key the last finished build is stored under: the same `inputKey`
    /// that decides whether the open page rebuilds, plus the calendar the
    /// build groups by, so a different calendar never shows the old result.
    private var buildCacheKey: Int {
        Self.buildKey(store: store, calendar: Calendar.autoupdatingCurrent)
    }

    /// What the page builds from, as two numbers the store moves on save:
    /// the photos and places, and the memories, trips, groups and
    /// memberships. Reading every one of those rows here, through its model
    /// on the main thread, took about a third of the stall when the page
    /// opened on a large library. Every edit to those rows is saved right
    /// away, and the store's revisions are observed, so the page still
    /// rebuilds after each edit. The build reads its rows fresh from the
    /// context (`chaptersRows`), so a build stored under a key always holds
    /// the rows that key was taken for.
    @MainActor
    private static func inputKey(store: LibraryStore) -> Int {
        var hasher = Hasher()
        // Faces are left out because the page does not read them, so a save
        // that changed nothing but faces does not rebuild the chapters. The
        // serial keeps one store's build from answering for another.
        hasher.combine(store.serial)
        hasher.combine(store.photoPlaceRevision)
        hasher.combine(store.chapterSourcesRevision)
        return hasher.finalize()
    }

    /// The one key for a Chapters build: the `inputKey` above, then the
    /// calendar the build groups by, so a different calendar never shows the
    /// old result. The pre-builder calls this too.
    @MainActor
    static func buildKey(store: LibraryStore, calendar: Calendar) -> Int {
        var hasher = Hasher()
        hasher.combine(Self.inputKey(store: store))
        hasher.combine(calendar.identifier)
        hasher.combine(calendar.timeZone.identifier)
        return hasher.finalize()
    }

    /// The rows a Chapters build reads besides the photos: trips, chapter
    /// groups, the members of those chapters only, and memories, fetched
    /// fresh from `context` so they are the rows the store's revisions
    /// describe now (a page's `@Query` may not have caught up with a save).
    struct ChaptersRows {
        let trips: [Trip]
        let chapterGroups: [UserGroup]
        let chapterMembers: [UserGroupItem]
        let memories: [Memory]
    }

    /// `includesMemories: false` leaves the memories out (empty): a build
    /// from the photo replica takes each photo's memories from its records.
    @MainActor
    static func chaptersRows(context: ModelContext, includesMemories: Bool = true) -> ChaptersRows {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("chapters: rows", since: probeStarted) }
        #endif
        return fetchChaptersRows(context: context, includesMemories: includesMemories)
    }

    /// The fetches behind `chaptersRows`, on whichever thread owns `context`.
    nonisolated private static func fetchChaptersRows(context: ModelContext, includesMemories: Bool) -> ChaptersRows {
        let trips: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let groups: [UserGroup] = (try? context.fetch(
            FetchDescriptor<UserGroup>(predicate: #Predicate<UserGroup> { $0.kindRaw == "chapter" })
        )) ?? []
        // Only the chapters' own members, never excluded ones: memberships of
        // every other group are most of the table and the build ignores them.
        let groupIDs: [String] = groups.map { (group: UserGroup) -> String in group.id }
        let members: [UserGroupItem] = groupIDs.isEmpty ? [] : ((try? context.fetch(
            FetchDescriptor<UserGroupItem>(predicate: #Predicate<UserGroupItem> { item in
                groupIDs.contains(item.groupID) && !item.excluded
            })
        )) ?? [])
        // Oldest `updatedAt` first, as the page's `@Query` holds them, for
        // the build's memory lines.
        let fetched: [Memory] = includesMemories ? ((try? context.fetch(FetchDescriptor<Memory>())) ?? []) : []
        let memories: [Memory] = fetched.sorted { (first: Memory, second: Memory) -> Bool in
            first.updatedAt < second.updatedAt
        }
        return ChaptersRows(trips: trips, chapterGroups: groups, chapterMembers: members, memories: memories)
    }

    /// The rows a build from the photo replica reads besides the photos (the
    /// trips, and the chapters that are not trips with their members), as
    /// plain values, plus the nearest-place index built off the main thread.
    struct ChaptersRowValues: Sendable {
        /// One trip as the build names and dates it.
        struct TripValues: Sendable {
            let id: String
            let name: String
            let startDate: Date?
            let endDate: Date?
        }

        let trips: [TripValues]
        let chapterSources: [ChapterSource]
        let placeIndex: NearestPlaceIndex
    }

    /// Builds a `NearestPlaceIndex` from a `PlaceTable` sorted by place id,
    /// matching `NearestPlaceIndex(places: store.places)` order without
    /// touching SwiftData `Place` models on the main thread.
    nonisolated static func placeIndex(from table: PlaceTable) -> NearestPlaceIndex {
        let sorted: [PlaceRecord] = table.byRow.values.sorted { (left: PlaceRecord, right: PlaceRecord) -> Bool in
            left.id < right.id
        }
        let entries: [NearestPlaceIndex.Entry] = sorted.compactMap { (place: PlaceRecord) -> NearestPlaceIndex.Entry? in
            guard let latitude = place.latitude, let longitude = place.longitude,
                  let name = place.resolvedName else { return nil }
            return NearestPlaceIndex.Entry(point: GeoPoint(latitude: latitude, longitude: longitude), name: name)
        }
        return NearestPlaceIndex(entries: entries)
    }

    /// Builds a `NearestPlaceIndex` from a background `ModelContext` using one
    /// batch fetch of place overrides and one fetch of places.
    nonisolated static func placeIndex(in context: ModelContext) -> NearestPlaceIndex {
        let localID: String = MomentsAccount.localID
        let renames = FetchDescriptor<PlaceOverride>(
            predicate: #Predicate<PlaceOverride> { $0.mediaID == nil && $0.accountID == localID }
        )
        var corrected: [PersistentIdentifier: String] = [:]
        var seen: Set<PersistentIdentifier> = []
        for row in (try? context.fetch(renames)) ?? [] {
            guard let place = row.place, seen.insert(place.persistentModelID).inserted else { continue }
            if let name = place.correctedName { corrected[place.persistentModelID] = name }
        }
        var descriptor = FetchDescriptor<Place>(sortBy: [SortDescriptor(\Place.id)])
        descriptor.relationshipKeyPathsForPrefetching = [\.parent]
        let places: [Place] = (try? context.fetch(descriptor)) ?? []
        let table: PlaceTable = PlaceRecord.placeTable(places, correctedNames: corrected)
        return placeIndex(from: table)
    }

    /// `chaptersRows(includesMemories: false)` and the nearest-place index read
    /// off the main thread, in a context of its own, and turned into plain
    /// values there: on a large library those fetches and place faults held
    /// the main thread for hundreds of milliseconds after launch or edits.
    nonisolated static func chaptersRowValues(
        container: ModelContainer,
        placeTable: PlaceTable? = nil,
        priority: TaskPriority
    ) async -> (values: ChaptersRowValues, seconds: Double) {
        await Task.detached(priority: priority) { () -> (values: ChaptersRowValues, seconds: Double) in
            let started: CFTimeInterval = CACurrentMediaTime()
            // Models from this context never leave this task.
            let bgContext = ModelContext(container)
            let rows: ChaptersRows = fetchChaptersRows(context: bgContext, includesMemories: false)
            let trips: [ChaptersRowValues.TripValues] = rows.trips.map { (trip: Trip) -> ChaptersRowValues.TripValues in
                ChaptersRowValues.TripValues(id: trip.id, name: trip.effectiveName, startDate: trip.startDate, endDate: trip.endDate)
            }
            let index: NearestPlaceIndex = placeTable.map(Self.placeIndex(from:)) ?? Self.placeIndex(in: bgContext)
            let values = ChaptersRowValues(
                trips: trips,
                chapterSources: chapterSources(groups: rows.chapterGroups, members: rows.chapterMembers),
                placeIndex: index
            )
            return (values: values, seconds: CACurrentMediaTime() - started)
        }.value
    }

    nonisolated static func chapterID(_ group: UserGroup) -> String { group.chapterPageID }

    /// One chapter that is not a trip, as plain values: the main actor reads
    /// the group, its dates and its member photo ids; the build then runs off it.
    struct ChapterSource: Sendable {
        let id: String
        let name: String
        let mediaIDs: [String]
        let startDate: Date?
        let endDate: Date?
    }

    /// Each chapter that is not a trip, built from its own photos only, so
    /// photos it shares with a trip appear in both.
    nonisolated private static func buildChapters(
        sources: [ChapterSource],
        snapshots: [String: TimelineItemSnapshot],
        calendar: Calendar
    ) -> [String: TimelineTrip] {
        var result: [String: TimelineTrip] = [:]
        let builder = TimelineBuilder(calendar: calendar)
        for source in sources {
            let members = source.mediaIDs.compactMap { snapshots[$0] }
            let trips = [TimelineSourceTrip(
                id: source.id,
                name: source.name,
                itemIDs: source.mediaIDs,
                startDate: source.startDate,
                endDate: source.endDate
            )]
            let built = builder.build(items: members, trips: trips).trips.first { $0.id == source.id }
            result[source.id] = built ?? TimelineTrip(
                id: source.id,
                name: source.name,
                days: [],
                startDate: source.startDate,
                plannedEndDate: source.endDate
            )
        }
        return result
    }

    nonisolated private static func buildDocument(
        _ sourceItems: [TimelineItemSnapshot],
        sourceTrips: [TimelineSourceTrip],
        calendar: Calendar
    ) -> TimelineDocument {
        TimelineBuilder(calendar: calendar).build(
            items: sourceItems,
            trips: sourceTrips
        )
    }

    /// Every chapter, newest first, like a photo album shelf. Chapters other
    /// than trips show even before they have photos. Photos in no trip are
    /// daily life, which lives in the Library and Timeline, not here.
    private var allChapters: [TimelineTrip] {
        // A trip someone made by hand keeps its card even before photos join.
        // Imports mark their trips as suggested or confirmed; hand-made ones carry no status.
        let planned = Set(trips.filter { $0.startDate != nil && $0.suggestionStatusRaw == nil }.map(\.id))
        // A trip made from a long stay, or a visit to a frequent place,
        // shows on that card instead.
        var listed = Set(longStays.flatMap { (stay: LongStayChapter) -> [String] in stay.outings.map(\.id) })
        listed.formUnion(frequentPlaces.flatMap { (place: FrequentPlaceChapter) -> [String] in place.visits.map(\.id) })
        let shelved = document.trips.filter { !$0.isUnsorted && !listed.contains($0.id) && ($0.itemCount > 0 || planned.contains($0.id)) }
        let real = shelved + Array(chapterDocs.values) + longStays.map(\.trip) + frequentPlaces.map(\.trip)
        // A frequent place sits where its newest visit would.
        var sortDates: [String: Date] = [:]
        for place in frequentPlaces {
            if let latest = place.latestDate { sortDates[place.id] = latest }
        }
        func sortDate(_ trip: TimelineTrip) -> Date? { sortDates[trip.id] ?? trip.startDate }
        let dated = real.filter { sortDate($0) != nil }.sorted { (sortDate($0) ?? .distantPast, $0.id) > (sortDate($1) ?? .distantPast, $1.id) }
        let undated = real.filter { sortDate($0) == nil }
        return dated + undated
    }

    /// The kinds that have chapters, presets first, for a new chapter's kind.
    private var typesPresent: [ChapterType] {
        let present = Set(allChapters.filter { !$0.isUnsorted }.map { chapterType(of: $0) })
        let custom = present.filter { if case .custom = $0 { return true } else { return false } }.sorted { $0.label < $1.label }
        return ChapterType.builtIn.filter(present.contains) + custom
    }

    private func chapterType(of chapter: TimelineTrip) -> ChapterType {
        target(of: chapter.id)?.type ?? .trip
    }

    private var openTrip: TimelineTrip? {
        guard let id = selection.openTripID else { return nil }
        return document.trips.first { $0.id == id } ?? chapterDocs[id] ?? longStay(id)?.trip ?? frequentPlace(id)?.trip
    }

    private func frequentPlace(_ id: String) -> FrequentPlaceChapter? {
        guard FrequentPlaceChapter.isFrequentPlace(id) else { return nil }
        return frequentPlaces.first { (place: FrequentPlaceChapter) -> Bool in place.id == id }
    }

    /// "Long stay" or the frequent place's name, over a chapter that is one.
    private func kindLabel(of id: String) -> (title: String, symbol: String)? {
        if longStay(id) != nil { return (title: String(localized: "Long stay"), symbol: "house") }
        if let place = frequentPlace(id) {
            let name: String = frequentBook.label(near: place.centre, radiusMeters: TripSegmenter().frequentPlaceRadiusMeters)
                ?? String(localized: "Frequent place")
            return (title: name, symbol: "arrow.triangle.2.circlepath")
        }
        return nil
    }

    private func longStay(_ id: String) -> LongStayChapter? {
        guard LongStayChapter.isStay(id) else { return nil }
        return longStays.first { (stay: LongStayChapter) -> Bool in stay.id == id }
    }

    private var tripByID: [String: Trip] {
        Dictionary(trips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func target(of id: String, tripsByID: [String: Trip]? = nil) -> ChapterTarget? {
        let map: [String: Trip] = tripsByID ?? tripByID
        if let trip = map[id] { return .trip(trip) }
        if id.hasPrefix("chapter."), let group = chapterGroups.first(where: { Self.chapterID($0) == id }) { return .group(group) }
        return nil
    }

    /// `target(of:)` for every card of one shelf: the trips and chapters are
    /// indexed once, not once per card and call.
    private func targetLookup(tripsByID: [String: Trip]) -> (String) -> ChapterTarget? {
        var groups: [String: UserGroup] = [:]
        for group in chapterGroups where groups[Self.chapterID(group)] == nil {
            groups[Self.chapterID(group)] = group
        }
        return { (id: String) -> ChapterTarget? in
            if let trip = tripsByID[id] { return .trip(trip) }
            if let group = groups[id] { return .group(group) }
            return nil
        }
    }

    /// Fingerprint of every data input shown on `TripShelfView` so toggling
    /// `selection.openTripID` (opening or closing a chapter) skips diffing the
    /// warm shelf completely while any real chapter/cover/memory edit refreshes it.
    private func shelfRenderToken(
        chapters: [TimelineTrip],
        covers: [String: String],
        recapHintYear: Int?,
        shareSuggestionID: String?
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(documentKey)
        hasher.combine(recapHintYear)
        hasher.combine(shareSuggestionID)
        hasher.combine(coverStore)
        hasher.combine(coverFocusStore)
        hasher.combine(store.writtenTextRevision)
        hasher.combine(receivedTripIDs)
        hasher.combine(placeBook.longStaysThatLookLikeTravel == nil)
        hasher.combine(showsManualAIControls)
        hasher.combine(chapters.count)
        for chapter in chapters {
            hasher.combine(chapter.id)
            hasher.combine(chapter.name)
            hasher.combine(chapter.itemCount)
            hasher.combine(covers[chapter.id])
            hasher.combine(joinOffers[chapter.id]?.photoIDs.count)
            hasher.combine(newPhotoOffers[chapter.id]?.count)
        }
        for trip in trips {
            hasher.combine(trip.id)
            hasher.combine(trip.effectiveName)
            hasher.combine(trip.startDate)
            hasher.combine(trip.endDate)
            hasher.combine(trip.suggestionStatusRaw)
        }
        for group in chapterGroups {
            let info = group.chapterInfo
            hasher.combine(group.id)
            hasher.combine(group.name)
            hasher.combine(info.type)
            hasher.combine(info.symbol)
            hasher.combine(info.startDate)
            hasher.combine(info.endDate)
        }
        for memory in memories where memory.scope == .trip {
            hasher.combine(memory.id)
            hasher.combine(memory.scopeKey)
            hasher.combine(memory.text)
        }
        for stay in longStays {
            hasher.combine(stay.id)
            hasher.combine(stay.outings.count)
            hasher.combine(stay.looksLikeTravel)
        }
        let frequentRadius = TripSegmenter().frequentPlaceRadiusMeters
        for place in frequentPlaces {
            hasher.combine(place.id)
            hasher.combine(frequentBook.label(near: place.centre, radiusMeters: frequentRadius))
        }
        return hasher.finalize()
    }

    private var activeShelfBannerSlot: ChapterBannerQueue.ShelfBannerSlot? {
        ChapterBannerQueue.shelfBanner(
            hasNewPlace: newPlace != nil,
            isJudgeRunning: judge.isRunning,
            hasJudgeMisses: judgeMisses != nil,
            hasChapterQuestions: !questionTrips.isEmpty,
            hasShareSuggestion: shareSuggestion != nil && selection.filteredItemIDs == nil
        )
    }

    @ViewBuilder
    private var shelfBanners: some View {
        let misses = judgeMisses
        let slot = activeShelfBannerSlot
        let showsInsetBanner = slot != nil && slot != .shareSuggestion
        Group {
            switch slot {
            case .newPlace:
                if let place = newPlace {
                    NewPlaceBanner(
                        place: place,
                        onWork: { answer(place, role: .work) },
                        onTrip: { answerTrip(place) },
                        onLater: { answer(place, role: nil) }
                    )
                }
            case .judgeProgress:
                let wait = AIThrottleWatch.shared.wait
                ChapterJudgeProgressBanner(
                    done: judge.done,
                    total: judge.total,
                    waitingUntil: wait?.until,
                    refusedAtOneLane: wait?.refusedAtOneLane ?? false
                )
            case .judgeMiss:
                if let misses {
                    ChapterJudgeMissBanner(count: misses.count, failure: misses.failure)
                }
            case .chapterQuestions:
                ChapterQuestionBanner(
                    count: questionTrips.count,
                    onLook: {
                        askProgress.value = ChapterAskProgress()
                        asking = questionTrips.map(question(for:))
                    },
                    onLater: deferQuestions
                )
            case .shareSuggestion, nil:
                EmptyView()
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, showsInsetBanner ? 12 : 0)
        .transition(.opacity)
    }

    var body: some View {
        // A ZStack, so the closing page and the returning shelf overlap
        // while one gives way to the other.
        let currentOpenTrip: TimelineTrip? = openTrip
        ZStack {
            if items.isEmpty {
                // No photos yet: the page has no + of its own, so it offers
                // the two ways in.
                PaperEmptyState(
                    symbol: "book.pages",
                    title: String(localized: "No chapters yet"),
                    message: String(localized: "Chapters appear here on their own once you import photos.")
                ) {
                    HStack(spacing: 8) {
                        Button(String(localized: "Import Folder…")) { importController.chooseFolder() }
                            .buttonStyle(.borderedProminent)
                            .tint(Paper.accent)
                            .accessibilityIdentifier("trips.empty.importFolder")
                        Button(String(localized: "Import from Apple Photos…")) {
                            NotificationCenter.default.post(name: .momentsShowPhotosImport, object: nil)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("trips.empty.importPhotos")
                    }
                }
                .accessibilityIdentifier("trips.empty")
                // On paper, as every other page; the bare state is white.
                .background(Paper.canvas)
            } else if document.trips.isEmpty && chapterDocs.isEmpty {
                // Built on appear; until then show the bare page, not "0 trips".
                Paper.canvas
            } else {
                let docYears = YearRecapHintStore.availableYears(in: document)
                let recapYears = availableRecapYears.isEmpty ? docYears : availableRecapYears
                let recapHint = YearRecapHintStore.activeHint(
                    availableYears: Set(docYears),
                    dismissedYears: dismissedRecapHintYears
                )
                let activeShareSuggestion = activeShelfBannerSlot == .shareSuggestion ? shareSuggestion : nil
                let shelf = resolvedShelfSnapshot(
                    recapHintYear: recapHint?.year,
                    shareSuggestionID: activeShareSuggestion?.chapterID
                )
                let tripsByID: [String: Trip] = shelf.tripsByID
                let chapters: [TimelineTrip] = shelf.chapters
                let resolvedCovers: [String: String] = shelf.resolvedCovers
                let staysByID: [String: LongStayChapter] = shelf.staysByID
                let frequentByID: [String: FrequentPlaceChapter] = shelf.frequentByID
                let renderToken: Int = shelf.renderToken
                let isShelfVisible: Bool = currentOpenTrip == nil && chaptersMode == .shelf

                // Keep the shelf warm behind the open chapter so returning has
                // zero cold-mount, zero `@Query` rebuild, zero scroll jump, and
                // immediate frame-0 card coordinates for the closing flight.
                TripShelfView(
                    renderToken: renderToken,
                    trips: chapters,
                    target: targetLookup(tripsByID: tripsByID),
                    itemByID: itemByID,
                    covers: resolvedCovers,
                    memories: memories,
                    joinOffers: joinOffers,
                    newPhotoOffers: newPhotoOffers,
                    actions: actions,
                    stays: staysByID,
                    asksAboutTravel: placeBook.longStaysThatLookLikeTravel == nil,
                    frequent: frequentByID,
                    frequentLabel: { (place: FrequentPlaceChapter) -> String? in
                        frequentBook.label(near: place.centre, radiusMeters: TripSegmenter().frequentPlaceRadiusMeters)
                    },
                    recapHint: recapHint,
                    onOpenRecap: { year in
                        selectedRecapYear = year
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: motionReduced)) {
                            chaptersMode = .recap
                        }
                    },
                    onDismissRecapHint: { year in
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: motionReduced)) {
                            dismissedRecapHintYears = YearRecapHintStore.dismiss(year: year)
                        }
                    },
                    shareSuggestion: activeShareSuggestion,
                    onShareSuggestedTrip: shareSuggestedTrip,
                    onDismissShareSuggestion: { chapterID in
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: motionReduced)) {
                            dismissedShareSuggestionIDs = SmartShareSuggestionStore.dismiss(chapterID: chapterID)
                            shareSuggestion = nil
                        }
                    },
                    onCompanionsResolved: { resolved in
                        companionsCache.byTripID = resolved
                    },
                    onOpen: open,
                    onOpenID: openChapter,
                    onAnswer: answerLongStays,
                    onOwnChapter: makeOwnChapter,
                    onRename: renameFrequentPlace,
                    onNew: { isCreatingTrip = true }
                )
                .equatable()
                .safeAreaInset(edge: .top, spacing: 0) {
                    shelfBanners
                }
                .scaleEffect(shelfScaledDown && !motionReduced ? 0.97 : 1)
                .opacity(isShelfVisible ? 1 : 0)
                .transaction(value: isShelfVisible) { transaction in
                    if motionReduced {
                        transaction.animation = Motion.fadeIn
                    }
                }
                .allowsHitTesting(isShelfVisible)
                .accessibilityHidden(!isShelfVisible)

                if let trip = currentOpenTrip {
                    let tripTarget: ChapterTarget? = target(of: trip.id, tripsByID: tripsByID)
                    TripDetailView(
                        trip: trip,
                        target: tripTarget,
                        otherTrips: mergeCandidates(for: trip, tripsByID: tripsByID, chapters: chapters),
                        loadAround: tripTarget == nil ? nil : { await daysAroundAsync(trip, tripsByID: tripsByID) },
                        itemByID: itemByID,
                        memories: memories,
                        actions: actions,
                        initialCompanions: companionsCache.byTripID[trip.id] ?? [],
                        stay: longStay(trip.id),
                        kindLabel: kindLabel(of: trip.id),
                        cover: coverItem(of: trip, resolvedCovers: resolvedCovers),
                        frequent: frequentPlace(trip.id),
                        onOpenOuting: openChapter
                    )
                    .transition(motionReduced ? ChapterMotion.fade : (flight?.isEntering(trip.id) == true ? ChapterMotion.pageUnderCover : ChapterMotion.page))
                } else if chaptersMode == .recap, let smartKind = openSmartCollection {
                    SmartCollectionsDetailView(
                        selectedKind: Binding(
                            get: { openSmartCollection ?? smartKind },
                            set: { openSmartCollection = $0 }
                        ),
                        coverIDs: Set(resolvedCovers.values),
                        itemByID: itemByID,
                        onBack: {
                            withAnimation(Motion.animation(Motion.quick, reduceMotion: motionReduced)) {
                                openSmartCollection = nil
                            }
                        }
                    )
                } else {
                    if chaptersMode == .recap {
                        YearRecapView(
                            coverIDs: Set(resolvedCovers.values),
                            itemByID: itemByID,
                            selectedYear: $selectedRecapYear,
                            availableYears: $availableRecapYears,
                            onOpenSmartCollection: { kind in
                                withAnimation(Motion.animation(Motion.quick, reduceMotion: motionReduced)) {
                                    openSmartCollection = kind
                                }
                            }
                        )
                    }
                    TripShelfChrome(
                        mode: $chaptersMode,
                        selectedRecapYear: $selectedRecapYear,
                        recapYears: recapYears,
                        chapterCount: chapters.filter { !$0.isUnsorted }.count,
                        onNew: { isCreatingTrip = true },
                        onOrganizeWithAI: showsManualAIControls ? {
                            Task { await organizeAllChaptersManually() }
                        } : nil,
                        isOrganizingWithAI: isOrganizingChaptersManually || judge.isRunning
                    )
                }
            }
        }
        // One filter publisher shared across the shelf and open chapter so
        // opening/closing a chapter never tears down and re-runs SwiftData `@Query`s.
        .background {
            if !items.isEmpty {
                LibraryFilterPublisher(ignoresSearch: currentOpenTrip != nil || chaptersMode == .recap)
            }
        }
        // A chapter's prints growing into its cover, and back.
        .overlay { ChapterFlightLayer() }
        .overlay(alignment: .bottom) {
            if isWorking {
                TripWorkingBar()
                    .padding(.bottom, 20)
                    .transition(.opacity)
            } else if let notice {
                TripNoticeBar(notice: notice, onUndo: { undo(notice) }, onAdopt: { adopt(notice) }, onClose: { self.notice = nil })
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: notice?.id)
        // ⌘Z already put things back; the note and its offer no longer apply.
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange)) { _ in
            judgeBook = ChapterJudgeStore.book()
            notice = nil
        }
        // However the chapter closed (the window's back button too), the
        // shelf comes back at its card. Heavy ordinary-day settling waits
        // until the close flight finishes so frame 0 stays free.
        .onChange(of: selection.openTripID) { (old: String?, new: String?) in
            if new == nil, let old {
                returnTripID = old
                if shelfScaledDown {
                    flight?.ignoresPrintGeometry = false
                    withAnimation(Motion.animation(Motion.close, reduceMotion: motionReduced)) {
                        shelfScaledDown = false
                    }
                }
            }
        }
        .task(id: selection.openTripID) {
            if selection.openTripID != nil {
                guard shelfScaledDown else { return }
                // Wait for the GPU flight to finish hiding the shelf, then
                // silently restore 1.0 scale so returning cards stay still and
                // report exact coordinates if the window resizes.
                await TransitionFreezeGate.shared.waitUntilSettled()
                guard !Task.isCancelled, selection.openTripID != nil else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { shelfScaledDown = false }
                flight?.ignoresPrintGeometry = false
            } else if returnTripID != nil {
                await TransitionFreezeGate.shared.waitUntilSettled()
                guard !Task.isCancelled, selection.openTripID == nil else { return }
                settleOrdinaryDays()
            }
        }
        .onDisappear {
            flight?.ignoresPrintGeometry = false
        }
        // Ordinary days left while another change's Undo was up.
        .onChange(of: notice == nil) { (_: Bool, cleared: Bool) in
            if cleared { settleOrdinaryDays() }
        }
        #if DEBUG
        .onAppear {
            PageProbe.shellReady(token: PageProbe.phaseToken)
        }
        #endif
        .task(id: notice?.id) {
            // A note without a question goes away by itself.
            guard let notice, notice.offer == nil else { return }
            try? await Task.sleep(for: .seconds(10))
            if self.notice?.id == notice.id { self.notice = nil }
        }
        .sheet(item: $notTripRequest) { request in
            NotTripSheet(
                tripName: request.name,
                summary: request.summary,
                placeName: request.place?.name,
                usedTypes: typesPresent.compactMap { if case let .custom(label) = $0 { return label } else { return nil } },
                onDone: { choice, remember in markNotTrip(request, as: choice, remember: remember) }
            )
        }
        .sheet(isPresented: $isConfirmingPlaces) {
            PlaceConfirmSheet(
                places: confirmingPlaces,
                onConfirm: confirmPlaces,
                onLater: {
                    KnownPlaceStore.change(context: nil) { $0.markAsked(confirmingPlaces.map(\.candidate.centre)) }
                    isConfirmingPlaces = false
                }
            )
            .interactiveDismissDisabled()
        }
        // One pass at a time: asking missed chapters again restarts it.
        .task(id: JudgePass(revision: store.photoPlaceRevision, again: judgeAgain, manualOnly: requiresManualTriggerForAutomaticAI)) {
            let manualOnly = requiresManualTriggerForAutomaticAI
            // Kept only while chapters the model missed are asked again.
            let paced = ChapterJudgeMisses.isEnabled && !manualOnly
            let started = Date.now
            if paced { judgePacing.started(at: started) }
            defer {
                // One more pass when one was asked for meanwhile, or a
                // chapter came due while this one ran.
                let finished = !Task.isCancelled
                if paced, judgePacing.ended(startedAt: started, finished: finished, cameDue: finished && judgeCameDue(since: started)) {
                    judgeAgain &+= 1
                }
            }
            // Places change with the photos: when only chapters the model
            // missed are asked again, the places found stay.
            if placesRevision != store.photoPlaceRevision {
                await findPlaces()
                guard !Task.isCancelled else { return }
                placesRevision = store.photoPlaceRevision
            }
            guard !manualOnly else { return }
            await judgeChapters()
        }
        .task(id: judgeAgainTimes) {
            // Each time a chapter the model missed is due while the page is
            // open, a pass asks it again (one due already was asked as the
            // page opened); a pass under way is left to finish, as starting
            // over would throw its work away. A pass that marks the chapter
            // again restarts this.
            for next in judgeAgainTimes where next > .now {
                do { try await Task.sleep(for: .seconds(next.timeIntervalSinceNow + 1)) } catch { return }
                if judgePacing.ask() { judgeAgain &+= 1 }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .aiSetupWorks)) { _ in
            // Chapters the model missed are asked again now, or right after
            // the pass under way, which may miss some yet.
            guard ChapterJudgeMisses.isEnabled, aiEnabled, !requiresManualTriggerForAutomaticAI,
                  judgeMisses != nil || judgePacing.passStart != nil else { return }
            if judgePacing.ask() { judgeAgain &+= 1 }
        }
        .task(id: staysKey) {
            await findStays()
        }
        .task(id: placeChaptersKey) {
            await buildPlaceChapters()
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { note in
            switch note.object as? String {
            case KnownPlaceStore.key: placeBook = KnownPlaceStore.book()
            case FrequentPlaceStore.key: frequentBook = FrequentPlaceStore.book()
            case ChapterJudgeStore.key: judgeBook = ChapterJudgeStore.book()
            case ChapterCoverStore.key: pickedCovers = ChapterCoverStore.picked()
            case TripCoverChoice.defaultsKey:
                coverStore = TripAssignmentLocks.store.string(forKey: TripCoverChoice.defaultsKey) ?? ""
            case TripCoverFocusChoice.defaultsKey:
                coverFocusStore = TripAssignmentLocks.store.string(forKey: TripCoverFocusChoice.defaultsKey) ?? ""
            case SameTripImport.offersKey, SameTripImport.datesByHandKey: refreshNewPhotoOffers()
            case YearRecapHintPolicy.dismissalDecisionKey:
                dismissedRecapHintYears = YearRecapHintStore.dismissedYears()
            case SmartShareSuggestionPolicy.dismissalDecisionKey:
                dismissedShareSuggestionIDs = SmartShareSuggestionStore.dismissedChapterIDs()
            default: break
            }
        }
        .sheet(isPresented: Binding(
            get: { !asking.isEmpty && !isAskShowingPhoto },
            set: { if !$0, !isAskShowingPhoto { asking = [] } }
        )) {
            ChapterAskSheet(
                questions: asking,
                progress: askProgress.value,
                onAnswer: { setKind($0.id, $1) },
                onLater: { question in
                    judgeBook = ChapterJudgeStore.change { $0.deferQuestion(for: question.id, now: .now) }
                },
                onOpenPhoto: { question, itemID in
                    isAskShowingPhoto = true
                    selection.openViewer(itemID, in: question.photoIDs)
                },
                onProgress: { askProgress.value = $0 }
            )
        }
        // The large view closed (Esc, Space, a click outside): the question
        // is back where it was. Left for another page or a chapter from the
        // large view, it waits on the banner instead.
        .onChange(of: selection.viewerRequest == nil) { _, closed in
            guard closed, isAskShowingPhoto else { return }
            if selection.requestedDestination != nil || selection.mapScope != nil || selection.openTripID != nil {
                asking = []
            }
            isAskShowingPhoto = false
        }
        .sheet(isPresented: $isCreatingTrip) {
            ChapterNewSheet(
                initialType: .trip,
                customTypes: typesPresent.filter { if case .custom = $0 { return true } else { return false } },
                onCreate: createChapter
            )
        }
        .onChange(of: inputKey, initial: true) { _, _ in
            wantedBuild &+= 1
            // Coming back to the page with the last build still current: show
            // it in this very update, so the first frame is the shelf and not
            // a bare page waiting a run loop for the build task. Only while no
            // build runs, so an older result can never land after it.
            if !isBuilding, showCachedBuild(key: buildCacheKey) {
                shownBuild = wantedBuild
                #if DEBUG
                PageProbe.contentReady(token: PageProbe.phaseToken)
                #endif
                return
            }
            startBuildingIfIdle()
        }
        .task(id: joinOfferKey) { await findJoinOffers() }
        .task(id: coverPickKey) { await pickCovers() }
        .task(id: shareSuggestionKey) { await refreshShareSuggestion() }
        // After every change to the library, as the photos offered may have
        // moved, gone or come back.
        .task(id: wantedBuild) { refreshNewPhotoOffers() }
        .onChange(of: chaptersMode) { _, mode in
            if mode != .recap { openSmartCollection = nil }
        }
        #if DEBUG
        .task(id: inputKey) {
            SmartRecapUITestFixture.applyIfRequested(store: store, context: modelContext)
        }
        #endif
    }

    private var shareSuggestionKey: Int {
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(documentKey)
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.relationRevision)
        hasher.combine(dismissedShareSuggestionIDs)
        hasher.combine(receivedTripIDs)
        hasher.combine(sharing?.canOfferSharing ?? false)
        hasher.combine(sharing?.effectiveSharedTripIDs ?? [])
        return hasher.finalize()
    }

    private func refreshShareSuggestion() async {
        guard !items.isEmpty, documentKey != 0 else { shareSuggestion = nil; return }
        let candidates = SmartShareSuggestionLoader.candidates(
            from: document.trips,
            knownTripIDs: Set(tripByID.keys),
            sharedTripIDs: (sharing?.effectiveSharedTripIDs ?? []).union(receivedTripIDs),
            isShared: { sharing?.isShared(tripID: $0) == true }
        )
        let available = SmartShareSuggestionStore.isSharingAvailable(canOfferSharing: sharing?.canOfferSharing ?? false)
        let found = await SmartShareSuggestionLoader.evaluate(
            key: shareSuggestionKey, candidates: candidates, store: store,
            dismissedChapterIDs: dismissedShareSuggestionIDs, isSharingAvailable: available
        )
        guard !Task.isCancelled else { return }
        if found != shareSuggestion { shareSuggestion = found }
    }

    private func shareSuggestedTrip(_ chapterID: String) {
        if SmartShareSuggestionStore.confirmShare(chapterID: chapterID, sharing: sharing, openSettings: { openSettings() }) {
            withAnimation(Motion.animation(Motion.quick, reduceMotion: motionReduced)) {
                dismissedShareSuggestionIDs = SmartShareSuggestionStore.dismiss(chapterID: chapterID)
                shareSuggestion = nil
            }
        }
    }

    /// True when the active cloud plan requires explicit user triggers for
    /// automatic AI work (personal coding plans).
    private var requiresManualTriggerForAutomaticAI: Bool {
        AISettings.requiresManualTrigger(
            engineRaw: aiEngineRaw,
            providerID: aiProviderID,
            presetID: aiPresetID,
            baseURL: aiBaseURL
        )
    }

    private var showsManualAIControls: Bool {
        aiEnabled && requiresManualTriggerForAutomaticAI
    }

    /// An import is bringing photos in: covers are picked as they arrive,
    /// but the AI is asked only once the chapter is whole.
    private var isImporting: Bool {
        folderImport?.isRunning == true || photosImport?.isRunning == true
    }

    /// Moves when a chapter's photos, favorites, memories, people relations,
    /// a cover chosen by hand, or an import starting or ending could change
    /// what the cover picker does.
    private var coverPickKey: Int {
        var hasher = Hasher()
        for chapter in allChapters {
            hasher.combine(chapter.id)
            hasher.combine(chapter.itemCount)
        }
        hasher.combine(coverStore)
        hasher.combine(isImporting)
        hasher.combine(requiresManualTriggerForAutomaticAI)
        hasher.combine(documentKey != 0)
        hasher.combine(shelfIsComplete)
        hasher.combine(store.favoriteRevision)
        hasher.combine(store.relationRevision)
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.writtenTextRevision)
        hasher.combine(memories.count)
        return hasher.finalize()
    }

    /// Every kind of chapter has been built for the photos shown: the
    /// document, and the long stays and frequent places found in it.
    private var shelfIsComplete: Bool {
        guard documentKey != 0, let found = LongStayFinder.cached(key: staysKey) else { return false }
        if found.stays.isEmpty && found.frequentPlaceIDs.isEmpty { return true }
        return Self.lastPlaceChapters?.key == placeChaptersKey
    }

    /// Picks the covers of chapters nobody chose one for, after the page
    /// has settled (see `ChapterCoverRunner`). Waits for the first build:
    /// until then there are no chapters to pick for.
    private func pickCovers() async {
        guard ChapterCoverRunner.isOn, !items.isEmpty, documentKey != 0 else { return }
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled else { return }
        let index: PeopleFaceIndex = await store.peopleIndex()
        guard !Task.isCancelled else { return }
        await Self.coverRunner.run(
            chapters: allChapters,
            chosen: TripCoverChoice.decode(coverStore),
            itemByID: itemByID,
            memories: memories,
            ourPhotos: ChapterCoverRunner.ourPhotos(index: index, relations: store.relations),
            stackIndex: stacks?.index ?? .empty,
            context: modelContext,
            askAI: !isImporting && !requiresManualTriggerForAutomaticAI,
            shelfIsComplete: shelfIsComplete
        )
    }

    /// User-triggered cloud AI cover pick for a single chapter (personal-plan button).
    private func pickCoverWithAI(for chapter: TimelineTrip) async {
        guard !items.isEmpty else { return }
        let index: PeopleFaceIndex = await store.peopleIndex()
        guard !Task.isCancelled else { return }
        let updated = await Self.coverRunner.run(
            chapters: [chapter],
            chosen: [:],
            itemByID: itemByID,
            memories: memories,
            ourPhotos: ChapterCoverRunner.ourPhotos(index: index, relations: store.relations),
            stackIndex: stacks?.index ?? .empty,
            context: modelContext,
            askAI: true,
            shelfIsComplete: false,
            manualAI: true,
            forceReaskAI: true
        )
        guard !Task.isCancelled else { return }
        if updated.contains(chapter.id) {
            actions.resetCover(chapter.id)
        }
    }

    /// User-triggered AI chapter organization (type judging + cover pick) for one chapter.
    private func organizeChapterManually(_ chapter: TimelineTrip, model: Trip?) async {
        if let model {
            await judgeChapters(targetTrips: [model], manual: true)
            guard !Task.isCancelled else { return }
        }
        guard !actions.hasManualCover(chapter.id) else { return }
        await pickCoverWithAI(for: chapter)
    }

    /// User-triggered AI organization across all chapters on the shelf.
    private func organizeAllChaptersManually() async {
        guard !isOrganizingChaptersManually else { return }
        isOrganizingChaptersManually = true
        defer { isOrganizingChaptersManually = false }
        await judgeChapters(manual: true)
        guard !Task.isCancelled else { return }
        let index: PeopleFaceIndex = await store.peopleIndex()
        guard !Task.isCancelled else { return }
        await Self.coverRunner.run(
            chapters: allChapters,
            chosen: TripCoverChoice.decode(coverStore),
            itemByID: itemByID,
            memories: memories,
            ourPhotos: ChapterCoverRunner.ourPhotos(index: index, relations: store.relations),
            stackIndex: stacks?.index ?? .empty,
            context: modelContext,
            askAI: true,
            shelfIsComplete: shelfIsComplete,
            manualAI: true
        )
    }

    /// What each touched chapter offers now (`SameTripImport.offers`).
    private func refreshNewPhotoOffers() {
        // Indexed once, not once a chapter offering.
        let trips: [String: Trip] = tripByID
        let offers: [String: SameTripImport.Offer] = SameTripImport.offers(
            trip: { (id: String) -> Trip? in trips[id] },
            // Never a photo a batch removed while the lists still hold it.
            item: { (id: String) -> MediaItem? in store.liveItem(id: id) }
        )
        if offers != newPhotoOffers { newPhotoOffers = offers }
    }

    /// Moves when what the join offers are worked out from changes:
    /// `wantedBuild` moves with the page's inputs, without hashing them again.
    private var joinOfferKey: Int {
        var hasher = Hasher()
        hasher.combine(wantedBuild)
        hasher.combine(sharing?.sharedTripIDs ?? [])
        hasher.combine(sharing?.phase == .shared(isOwner: false))
        return hasher.finalize()
    }

    /// Which trips came from the other Mac, and which of this person's
    /// photos belong in them. Nothing to do on a Mac that receives no
    /// shares; read from the saved settings too, so it is right at launch.
    /// The library is read and the rules run off the main actor; a burst of
    /// changes (an import saving step by step) is worked out once, at its end.
    private func findJoinOffers() async {
        let sharingHere = SharingController.sharingOnThisMac(context: modelContext)
        guard sharingHere.receivesShares else {
            if !receivedTripIDs.isEmpty { receivedTripIDs = [] }
            if !joinOffers.isEmpty { joinOffers = [:] }
            return
        }
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        let declined = SharedTripJoining.declined()
        guard let found = await SharedTripJoining.find(
            in: modelContext.container,
            sharedOut: sharingHere.tripIDs,
            declined: declined
        ), !Task.isCancelled else { return }
        if found.received != receivedTripIDs { receivedTripIDs = found.received }
        // A "No thanks" given while this ran holds: that trip's offer waits
        // for the next look.
        let latest = SharedTripJoining.declined()
        let offers = found.offers.filter { latest[$0.key] == declined[$0.key] }
        if offers != joinOffers { joinOffers = offers }
    }

    /// Starts a build when none runs. At most one build runs on this page:
    /// inputs that change meanwhile only move `wantedBuild`, so when the build
    /// ends its result is shown, and then exactly one more build starts for
    /// the newest inputs. A newer input therefore never abandons a running
    /// build, and dozens of superseded builds never run at once.
    private func startBuildingIfIdle() {
        guard !isBuilding else { return }
        isBuilding = true
        Task { @MainActor in
            while shownBuild != wantedBuild {
                #if DEBUG
                let probeToken = PageProbe.phaseToken
                #endif
                let target: Int = wantedBuild
                await rebuild()
                shownBuild = target
                #if DEBUG
                PageProbe.contentReady(token: probeToken)
                #endif
            }
            isBuilding = false
        }
    }

    /// The last finished build for a key, if it is still the one asked for.
    @MainActor
    static func cachedBuild(key: Int) -> ChaptersBuildResult? {
        guard let lastBuild, lastBuild.key == key else { return nil }
        return lastBuild.result
    }

    /// Remembers a finished build under the key it was built for.
    @MainActor
    static func storeBuild(_ result: ChaptersBuildResult, key: Int) {
        lastBuild = (key: key, result: result)
    }

    /// Everything the build reads from SwiftData, in one main-actor pass, as
    /// plain values only: the place index, memories by photo, the snapshots,
    /// the source trips and the chapter sources, all in store order.
    @MainActor
    static func buildInputs(
        key: Int,
        store: LibraryStore,
        rows: ChaptersRows,
        calendar: Calendar
    ) -> ChaptersBuildInputs {
        let placeIndex: NearestPlaceIndex = store.photoReplica.placeTable().map(Self.placeIndex(from:))
            ?? NearestPlaceIndex(places: store.places)
        let memoriesByPhotoID = Self.memoriesByPhotoID(rows.memories)
        let sourceItems: [TimelineItemSnapshot] = store.regularItems.map { (item: MediaItem) -> TimelineItemSnapshot in
            TimelineItemSnapshot(item: item, placeHint: nil, memories: memoriesByPhotoID[item.persistentModelID] ?? [])
        }
        let sourceTrips: [TimelineSourceTrip] = rows.trips.map { (trip: Trip) -> TimelineSourceTrip in
            TimelineSourceTrip(
                id: trip.id,
                name: trip.effectiveName,
                itemIDs: trip.items.map(\.id),
                startDate: trip.startDate,
                endDate: trip.endDate
            )
        }
        let chapterSources: [ChapterSource] = Self.chapterSources(groups: rows.chapterGroups, members: rows.chapterMembers)
        return ChaptersBuildInputs(
            key: key,
            sourceItems: sourceItems,
            sourceTrips: sourceTrips,
            chapterSources: chapterSources,
            placeIndex: placeIndex,
            calendar: calendar
        )
    }

    /// The same inputs as `buildInputs`, with the photos and their memories
    /// read from the photo replica's records off the main thread
    /// (`ChaptersPhotoSource`), and the trips, chapter groups and their
    /// members read off it too (`chaptersRowValues`): the main thread reads
    /// no photo model, memory, trip or chapter, only the place list for the
    /// place index. Nil when the replica cannot answer, when the trips or
    /// chapters changed during the reads, or when `isStillWanted` says no;
    /// the caller then reads the models, as before.
    @MainActor
    static func buildInputsFromReplica(
        key: Int,
        store: LibraryStore,
        context: ModelContext,
        calendar: Calendar,
        priority: TaskPriority = .userInitiated,
        waitForCurrent: Duration = .milliseconds(400),
        isStillWanted: () -> Bool = { () -> Bool in true }
    ) async -> ChaptersBuildInputs? {
        guard store.photoReplica.isReady else { return nil }
        // A save to the trips, chapters, memories or places while the photos
        // are read ends it: the photos and the rows fetched after them must
        // describe one library.
        let chaptersAtStart: Int = store.chapterSourcesRevision
        let placesAtStart: Int = store.placeRevision
        guard let photos: ChaptersPhotoSource.Photos = await ChaptersPhotoSource.photos(
            from: store,
            priority: priority,
            waitForCurrent: waitForCurrent,
            isStillWanted: isStillWanted
        ) else { return nil }
        guard !Task.isCancelled, store.chapterSourcesRevision == chaptersAtStart, store.placeRevision == placesAtStart else { return nil }
        // Grab the current place table in O(1) on the main actor so the
        // nearest-place index builds off the main thread without faulting
        // SwiftData `Place` models.
        let placeTable: PlaceTable? = store.photoReplica.placeTable()
        // Read after the photos, so a read that ends with nil fetched
        // nothing the caller's own read fetches again; off the main thread,
        // so the main thread reads no trip, chapter, member or place either.
        let read: (values: ChaptersRowValues, seconds: Double) = await Self.chaptersRowValues(
            container: context.container,
            placeTable: placeTable,
            priority: priority
        )
        #if DEBUG
        // Not main-thread time.
        PageProbe.tally("chapters: rows (off main)", seconds: read.seconds)
        #endif
        // A save to the trips, chapters, memories or places while they were
        // read ends it too: the key this build is stored under must describe
        // the rows it read.
        guard !Task.isCancelled, isStillWanted(), store.chapterSourcesRevision == chaptersAtStart, store.placeRevision == placesAtStart else { return nil }
        let rows: ChaptersRowValues = read.values
        #if DEBUG
        let started: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("chapters: trips and places for replica inputs", since: started) }
        #endif
        let sourceTrips: [TimelineSourceTrip] = rows.trips.map { (trip: ChaptersRowValues.TripValues) -> TimelineSourceTrip in
            TimelineSourceTrip(
                id: trip.id,
                name: trip.name,
                itemIDs: photos.photoIDsByTrip[trip.id] ?? [],
                startDate: trip.startDate,
                endDate: trip.endDate
            )
        }
        return ChaptersBuildInputs(
            key: key,
            sourceItems: photos.snapshots,
            sourceTrips: sourceTrips,
            chapterSources: rows.chapterSources,
            placeIndex: rows.placeIndex,
            calendar: calendar
        )
    }

    /// Fallback when `PhotoReplica` cannot answer (for example, timed out while
    /// a background full read is running): reads every regular photo, memory,
    /// trip, chapter and place off the main thread in a dedicated
    /// `ModelContext(container)` instead of blocking the main thread for >1 s
    /// faulting 50,000 `MediaItem` entities. Returns `nil` if `context` has
    /// unsaved edits or revisions moved while reading.
    @MainActor
    static func buildInputsOffMainThread(
        key: Int,
        store: LibraryStore,
        context: ModelContext,
        calendar: Calendar,
        priority: TaskPriority = .userInitiated,
        isStillWanted: () -> Bool = { () -> Bool in true }
    ) async -> ChaptersBuildInputs? {
        guard !context.hasChanges else { return nil }
        let photoPlaceAtStart: Int = store.photoPlaceRevision
        let chaptersAtStart: Int = store.chapterSourcesRevision
        // Reading `persistentModelID` does not fault SwiftData models and
        // preserves exact store order (including duplicate string IDs).
        let regularPIDs: [PersistentIdentifier] = store.regularItems.map(\.persistentModelID)
        let placeTable: PlaceTable? = store.photoReplica.placeTable()
        let container: ModelContainer = context.container
        #if DEBUG
        let started: CFTimeInterval = CACurrentMediaTime()
        #endif
        let inputs: ChaptersBuildInputs = await Task.detached(priority: priority) { () -> ChaptersBuildInputs in
            let rowValues: ChaptersRowValues
            var snippetsByPhotoPID: [PersistentIdentifier: [TimelineMemorySnippet]] = [:]
            do {
                let bgContext = ModelContext(container)
                let rows: ChaptersRows = fetchChaptersRows(context: bgContext, includesMemories: true)
                let trips: [ChaptersRowValues.TripValues] = rows.trips.map { (trip: Trip) -> ChaptersRowValues.TripValues in
                    ChaptersRowValues.TripValues(id: trip.id, name: trip.effectiveName, startDate: trip.startDate, endDate: trip.endDate)
                }
                let index: NearestPlaceIndex = placeTable.map(Self.placeIndex(from:)) ?? Self.placeIndex(in: bgContext)
                rowValues = ChaptersRowValues(
                    trips: trips,
                    chapterSources: chapterSources(groups: rows.chapterGroups, members: rows.chapterMembers),
                    placeIndex: index
                )
                let memoriesByPID: [PersistentIdentifier: [Memory]] = Self.memoriesByPhotoID(rows.memories)
                snippetsByPhotoPID.reserveCapacity(memoriesByPID.count)
                for (photoPID, memories) in memoriesByPID {
                    guard let photo = bgContext.model(for: photoPID) as? MediaItem else { continue }
                    snippetsByPhotoPID[photoPID] = TimelineItemSnapshot(item: photo, placeHint: nil, memories: memories).memories
                }
            }

            var sourceItems: [TimelineItemSnapshot] = []
            sourceItems.reserveCapacity(regularPIDs.count)
            var photoIDsByTrip: [String: [String]] = [:]
            let chunkSize = 2_000
            for start in stride(from: 0, to: regularPIDs.count, by: chunkSize) {
                let chunk: [PersistentIdentifier] = Array(regularPIDs[start..<min(start + chunkSize, regularPIDs.count)])
                autoreleasepool {
                    let chunkContext = ModelContext(container)
                    var descriptor = FetchDescriptor<MediaItem>(
                        predicate: #Predicate<MediaItem> { chunk.contains($0.persistentModelID) }
                    )
                    descriptor.relationshipKeyPathsForPrefetching = [\.trip]
                    let fetched: [MediaItem] = (try? chunkContext.fetch(descriptor)) ?? []
                    var byPID: [PersistentIdentifier: MediaItem] = [:]
                    byPID.reserveCapacity(fetched.count)
                    for item in fetched { byPID[item.persistentModelID] = item }
                    for pid in chunk {
                        guard let item = byPID[pid] else { continue }
                        if let tripID = item.trip?.id {
                            photoIDsByTrip[tripID, default: []].append(item.id)
                        }
                        sourceItems.append(TimelineItemSnapshot(
                            id: item.id,
                            title: item.title,
                            date: item.effectiveCaptureDate,
                            latitude: item.latitude,
                            longitude: item.longitude,
                            kindRaw: item.kind.rawValue,
                            tripID: item.tripID,
                            placeHint: nil,
                            memories: snippetsByPhotoPID[pid] ?? [],
                            dayKey: PhotoNoteDay.key(for: item)
                        ))
                    }
                }
            }

            let sourceTrips: [TimelineSourceTrip] = rowValues.trips.map { (trip: ChaptersRowValues.TripValues) -> TimelineSourceTrip in
                TimelineSourceTrip(
                    id: trip.id,
                    name: trip.name,
                    itemIDs: photoIDsByTrip[trip.id] ?? [],
                    startDate: trip.startDate,
                    endDate: trip.endDate
                )
            }
            return ChaptersBuildInputs(
                key: key,
                sourceItems: sourceItems,
                sourceTrips: sourceTrips,
                chapterSources: rowValues.chapterSources,
                placeIndex: rowValues.placeIndex,
                calendar: calendar
            )
        }.value
        #if DEBUG
        PageProbe.tally("chapters: inputs (off main fallback)", seconds: CACurrentMediaTime() - started)
        #endif
        guard !Task.isCancelled, isStillWanted(),
              store.photoPlaceRevision == photoPlaceAtStart,
              store.chapterSourcesRevision == chaptersAtStart else { return nil }
        return inputs
    }

    /// The same inputs as `buildInputs`, made for an app-level pre-build: the
    /// snapshots are taken in slices, each waiting for the main thread's
    /// shared budget (`MainThreadTurns`), so a 50 000 photo library never
    /// means one long main-actor pass. A photo is only
    /// touched while the photos and places it was read for still stand;
    /// anything moving under the read returns nil.
    @MainActor
    static func buildInputsSliced(
        key: Int,
        store: LibraryStore,
        rows: ChaptersRows,
        calendar: Calendar
    ) async -> ChaptersBuildInputs? {
        // Taken before anything is read: this describes the library the
        // snapshots below belong to.
        let revisionAtStart: Int = store.photoPlaceRevision
        // The rows were fetched before the slices: a save to them meanwhile
        // (a trip or chapter deleted) ends the read before it touches one.
        let chaptersAtStart: Int = store.chapterSourcesRevision
        let placeIndex: NearestPlaceIndex
        if let table: PlaceTable = store.photoReplica.placeTable() {
            placeIndex = await Task.detached(priority: .utility) { () -> NearestPlaceIndex in
                Self.placeIndex(from: table)
            }.value
            guard PagePrebuildSliceRule.readIsCurrent(
                startedAtPhotoPlaceRevision: revisionAtStart,
                photoPlaceRevision: store.photoPlaceRevision,
                startedAtVisibleGeneration: nil,
                visibleGeneration: nil,
                isCancelled: Task.isCancelled
            ) else { return nil }
            guard store.chapterSourcesRevision == chaptersAtStart else { return nil }
        } else {
            placeIndex = NearestPlaceIndex(places: store.places)
        }
        let memoriesByPhotoID = Self.memoriesByPhotoID(rows.memories)
        let items: [MediaItem] = store.regularItems
        var sourceItems: [TimelineItemSnapshot] = []
        sourceItems.reserveCapacity(items.count)
        // Each trip's photos, gathered from the photos' side within the
        // slices. Reading them through every trip's `items` after the slices
        // held the main thread for about 450 ms on 50,000 photos. The build
        // only looks up photos it was given, so the shown photos are all a
        // trip's list needs.
        var photoIDsByTrip: [String: [String]] = [:]
        var start = 0
        while start < items.count {
            // The main thread's shared budget: each slice, the first too,
            // waits for a later pass once the current one is used up.
            await MainThreadTurns.waitForBudget()
            // Checked after the wait and before any photo is read: nothing
            // else runs between this and the slice.
            guard PagePrebuildSliceRule.readIsCurrent(
                startedAtPhotoPlaceRevision: revisionAtStart,
                photoPlaceRevision: store.photoPlaceRevision,
                startedAtVisibleGeneration: nil,
                visibleGeneration: nil,
                isCancelled: Task.isCancelled
            ) else { return nil }
            guard store.chapterSourcesRevision == chaptersAtStart else { return nil }
            let end = min(items.count, start + PagePrebuildSliceRule.sliceSize)
            for index in start..<end {
                let item: MediaItem = items[index]
                if let tripID = item.trip?.id { photoIDsByTrip[tripID, default: []].append(item.id) }
                sourceItems.append(
                    TimelineItemSnapshot(
                        item: item,
                        placeHint: nil,
                        memories: memoriesByPhotoID[item.persistentModelID] ?? []
                    )
                )
            }
            start = end
        }
        // The trips and chapters below are read in a pass with budget too.
        await MainThreadTurns.waitForBudget()
        guard PagePrebuildSliceRule.readIsCurrent(
            startedAtPhotoPlaceRevision: revisionAtStart,
            photoPlaceRevision: store.photoPlaceRevision,
            startedAtVisibleGeneration: nil,
            visibleGeneration: nil,
            isCancelled: Task.isCancelled
        ) else { return nil }
        guard store.chapterSourcesRevision == chaptersAtStart else { return nil }
        let sourceTrips: [TimelineSourceTrip] = rows.trips.map { (trip: Trip) -> TimelineSourceTrip in
            TimelineSourceTrip(
                id: trip.id,
                name: trip.effectiveName,
                itemIDs: photoIDsByTrip[trip.id] ?? [],
                startDate: trip.startDate,
                endDate: trip.endDate
            )
        }
        let chapterSources: [ChapterSource] = Self.chapterSources(groups: rows.chapterGroups, members: rows.chapterMembers)
        return ChaptersBuildInputs(
            key: key,
            sourceItems: sourceItems,
            sourceTrips: sourceTrips,
            chapterSources: chapterSources,
            placeIndex: placeIndex,
            calendar: calendar
        )
    }

    /// The one Chapters build: place hints, then the shelf's document and
    /// every chapter. This is the body `rebuild()` ran in its detached task,
    /// unchanged, so an app-level pre-builder can run the same build.
    nonisolated static func build(
        _ inputs: ChaptersBuildInputs,
        priority: TaskPriority = .userInitiated
    ) async -> ChaptersBuildResult {
        let sourceItems: [TimelineItemSnapshot] = inputs.sourceItems
        let sourceTrips: [TimelineSourceTrip] = inputs.sourceTrips
        let chapterSources: [ChapterSource] = inputs.chapterSources
        let placeIndex: NearestPlaceIndex = inputs.placeIndex
        let calendar: Calendar = inputs.calendar
        let built = await Task.detached(priority: priority) { () -> ChaptersBuildResult in
            let hinted = sourceItems.map { snapshot in
                snapshot.withPlaceHint(snapshot.chapterPlaceHint(in: placeIndex))
            }
            let byID = Dictionary(hinted.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let document = Self.buildDocument(hinted, sourceTrips: sourceTrips, calendar: calendar)
            let chapterDocs = Self.buildChapters(sources: chapterSources, snapshots: byID, calendar: calendar)
            return ChaptersBuildResult(document: document, chapterDocs: chapterDocs)
        }.value
        return built
    }

    /// Shows the last finished build when it was built for `key`: nothing
    /// changed since, so no snapshots, place hints or builder are needed.
    /// Returns whether it did.
    private func showCachedBuild(key: Int) -> Bool {
        guard let cached = Self.cachedBuild(key: key) else { return false }
        document = cached.document
        chapterDocs = cached.chapterDocs
        itemByID = store.itemsByID
        documentKey = key
        restorePlaceChapters()
        #if DEBUG
        PageProbe.tally("chapters last build reused", seconds: 0)
        #endif
        return true
    }

    /// Reads everything SwiftData in one pass on the main actor, then builds
    /// the shelf and every chapter off the main thread. Only one build runs at
    /// a time, so no older result can arrive late and overwrite a newer one.
    private func rebuild() async {
        // Taken before anything is read: these are the inputs this build uses,
        // and a change during the build must not be stored under a newer key.
        let cacheKey = buildCacheKey
        if showCachedBuild(key: cacheKey) { return }
        var key: Int = cacheKey
        let libraryItemByID: [String: MediaItem]
        let built: ChaptersBuildResult
        if let joined = await PagePrebuilder.shared.joinChapters(key: cacheKey) {
            // A pre-build for this key was running: its result, without
            // reading anything here.
            libraryItemByID = store.itemsByID
            built = joined
        } else {
            PagePrebuilder.shared.cancel()
            if let inputs = await Self.buildInputsFromReplica(
                key: cacheKey,
                store: store,
                context: modelContext,
                calendar: Calendar.autoupdatingCurrent
            ) {
                // The photos from the replica's records, read off the main
                // thread; the models for showing them are the store's now.
                libraryItemByID = store.itemsByID
                built = await Self.build(inputs)
            } else {
                // The replica could not answer (e.g. timed out while a full
                // read runs in the background): read the saved store off the
                // main thread instead of freezing the UI for >1 s. Fall back
                // to the main actor only when `modelContext` has unsaved edits.
                key = buildCacheKey
                libraryItemByID = store.itemsByID
                if let offMain = await Self.buildInputsOffMainThread(
                    key: key,
                    store: store,
                    context: modelContext,
                    calendar: Calendar.autoupdatingCurrent
                ) {
                    built = await Self.build(offMain)
                } else {
                    // If revisions moved while reading off-main and there are
                    // no unsaved local edits, let the outer `wantedBuild` loop
                    // run a fresh off-main build for the newest key.
                    if !modelContext.hasChanges, buildCacheKey != key { return }
                    #if DEBUG
                    PageProbe.tally("chapters: inputs from models")
                    #endif
                    key = buildCacheKey
                    let inputs = Self.buildInputs(
                        key: key,
                        store: store,
                        rows: Self.chaptersRows(context: modelContext),
                        calendar: Calendar.autoupdatingCurrent
                    )
                    built = await Self.build(inputs)
                }
            }
        }
        document = built.document
        chapterDocs = built.chapterDocs
        itemByID = libraryItemByID
        documentKey = key
        Self.storeBuild(built, key: key)
    }

    /// The chapters that are not trips, as plain values: their ids, names,
    /// own dates, and the photo ids of their members (`excluded` left out).
    nonisolated private static func chapterSources(
        groups: [UserGroup],
        members: [UserGroupItem]
    ) -> [ChapterSource] {
        let membersByGroup = Dictionary(grouping: members.filter { !$0.excluded }, by: \.groupID)
        return groups.map { group in
            let mediaIDs = Array(Set((membersByGroup[group.id] ?? []).map(\.mediaID)))
            let info = group.chapterInfo
            return ChapterSource(
                id: chapterID(group),
                name: group.name,
                mediaIDs: mediaIDs,
                startDate: info.startDate,
                endDate: info.endDate
            )
        }
    }

    /// The page's grouped memories: every `Memory` once, under the photo its
    /// own inverse relationship names. A memory without a photo is left out,
    /// exactly as `item.memories` never showed it.
    nonisolated static func memoriesByPhotoID(_ records: [Memory]) -> [PersistentIdentifier: [Memory]] {
        var grouped: [PersistentIdentifier: [Memory]] = [:]
        for memory in records {
            guard let photo = memory.mediaItem else { continue }
            grouped[photo.persistentModelID, default: []].append(memory)
        }
        return grouped
    }

    /// Reduce Motion, unless a UI test plays the chapter motion anyway.
    private var motionReduced: Bool { reduceMotion && !ChapterFlight.forcesMotion }

    /// Exposed for headless unit tests verifying front cover + shortlist backing prints.
    static func cardCoverItems(
        for trip: TimelineTrip,
        chosen: [String: String],
        itemByID: [String: MediaItem],
        shortlist: [String] = []
    ) -> [MediaItem] {
        TripShelfView.coverItems(for: trip, chosen: chosen, itemByID: itemByID, shortlist: shortlist)
    }

    /// The chapter's cover, for its page: the card's print in front.
    private func coverItem(of trip: TimelineTrip, resolvedCovers: [String: String]? = nil) -> MediaItem? {
        guard !trip.isUnsorted else { return nil }
        // The card's front print: chosen by hand, else picked, else the first.
        let covers: [String: String] = resolvedCovers ?? ChapterCoverStore.covers(chosen: TripCoverChoice.decode(coverStore), picked: pickedCovers, chapters: [trip])
        return TripShelfView.coverItems(for: trip, chosen: covers, itemByID: itemByID).first
    }

    /// Returns cached shelf collections and render token when no data input
    /// changed (e.g. toggling `selection.openTripID` on open/close), bypassing
    /// O(N) sorting and hashing on Frame 0.
    private func resolvedShelfSnapshot(recapHintYear: Int?, shareSuggestionID: String?) -> ShelfMemo.Snapshot {
        var pickedHasher = Hasher()
        for key in pickedCovers.keys.sorted() {
            pickedHasher.combine(key)
            pickedHasher.combine(pickedCovers[key])
        }
        var joinHasher = Hasher()
        for key in joinOffers.keys.sorted() {
            joinHasher.combine(key)
            joinHasher.combine(joinOffers[key]?.photoIDs.count)
        }
        var newOffersHasher = Hasher()
        for key in newPhotoOffers.keys.sorted() {
            newOffersHasher.combine(key)
            newOffersHasher.combine(newPhotoOffers[key]?.count)
        }
        let frequentRadius = TripSegmenter().frequentPlaceRadiusMeters
        var frequentHasher = Hasher()
        for place in frequentPlaces {
            frequentHasher.combine(place.id)
            frequentHasher.combine(frequentBook.label(near: place.centre, radiusMeters: frequentRadius))
        }
        let memoKey = ShelfMemo.Key(
            storeSerial: store.serial,
            documentKey: documentKey,
            chapterSourcesRevision: store.chapterSourcesRevision,
            writtenTextRevision: store.writtenTextRevision,
            coverStore: coverStore,
            coverFocusStore: coverFocusStore,
            pickedCoversCount: pickedCovers.count,
            pickedCoversHash: pickedHasher.finalize(),
            receivedTripIDs: receivedTripIDs,
            asksAboutTravel: placeBook.longStaysThatLookLikeTravel == nil,
            tripsCount: trips.count,
            chapterGroupsCount: chapterGroups.count,
            memoriesCount: memories.count,
            longStaysCount: longStays.count,
            frequentPlacesCount: frequentPlaces.count,
            frequentLabelsHash: frequentHasher.finalize(),
            joinOffersHash: joinHasher.finalize(),
            newPhotoOffersHash: newOffersHasher.finalize(),
            showsManualAIControls: showsManualAIControls,
            recapHintYear: recapHintYear,
            shareSuggestionID: shareSuggestionID
        )
        if !store.hasUnsavedEdits, shelfMemo.key == memoKey, let cached = shelfMemo.snapshot {
            return cached
        }
        let tripsByID: [String: Trip] = tripByID
        let chapters: [TimelineTrip] = allChapters
        let resolvedCovers: [String: String] = ChapterCoverStore.covers(
            chosen: TripCoverChoice.decode(coverStore),
            picked: pickedCovers,
            chapters: chapters
        )
        let staysByID: [String: LongStayChapter] = Dictionary(
            longStays.map { (stay: LongStayChapter) -> (String, LongStayChapter) in (stay.id, stay) },
            uniquingKeysWith: { (first: LongStayChapter, _: LongStayChapter) -> LongStayChapter in first }
        )
        let frequentByID: [String: FrequentPlaceChapter] = Dictionary(
            frequentPlaces.map { (place: FrequentPlaceChapter) -> (String, FrequentPlaceChapter) in (place.id, place) },
            uniquingKeysWith: { (first: FrequentPlaceChapter, _: FrequentPlaceChapter) -> FrequentPlaceChapter in first }
        )
        let renderToken: Int = shelfRenderToken(
            chapters: chapters,
            covers: resolvedCovers,
            recapHintYear: recapHintYear,
            shareSuggestionID: shareSuggestionID
        )
        let built = ShelfMemo.Snapshot(
            tripsByID: tripsByID,
            chapters: chapters,
            resolvedCovers: resolvedCovers,
            staysByID: staysByID,
            frequentByID: frequentByID,
            renderToken: renderToken
        )
        if !store.hasUnsavedEdits {
            shelfMemo.key = memoKey
            shelfMemo.snapshot = built
        }
        return built
    }

    /// From its card: the print in front grows into the chapter's cover on GPU
    /// `CALayer`s in the same transaction while `TransitionFreezeGate` pauses
    /// heavy secondary work, eliminating the Turn-2 main-thread stall.
    private func open(_ trip: TimelineTrip) {
        if flight?.isOpening(trip.id) == true { return }
        let animation: Animation? = Motion.animation(Motion.open, reduceMotion: motionReduced)
        if let flight, flight.beginOpen(trip.id, reduceMotion: motionReduced) {
            flight.ignoresPrintGeometry = true
            withAnimation(animation) {
                shelfScaledDown = true
                selection.openTripID = trip.id
            }
        } else {
            flight?.cancel()
            flight?.ignoresPrintGeometry = false
            withAnimation(animation) {
                if !motionReduced { shelfScaledDown = true }
                selection.openTripID = trip.id
            }
        }
    }

    /// Opens a chapter by its id, as an outing listed under a long stay.
    private func openChapter(_ id: String) {
        selection.viewerRequest = nil
        flight?.cancel()
        flight?.ignoresPrintGeometry = false
        withAnimation(Motion.animation(Motion.open, reduceMotion: motionReduced)) {
            selection.openTripID = id
        }
    }

    private func closeTrip() {
        selection.viewerRequest = nil
        returnTripID = selection.openTripID
        let animation: Animation? = Motion.animation(Motion.close, reduceMotion: motionReduced)
        if let flight, let id = selection.openTripID {
            if flight.isClosing(id) { return }
            if flight.beginClose(id, reduceMotion: motionReduced) {
                withAnimation(animation) { selection.openTripID = nil }
                return
            }
        }
        flight?.cancel()
        withAnimation(animation) { selection.openTripID = nil }
    }

    // MARK: Changes

    private var actions: TripActions {
        TripActions(
            changeDates: changeDates,
            makePreview: makePreview,
            addPhotos: { ids, target in
                // Off the main thread: hundreds of photos at a time.
                switch target {
                case let .trip(trip):
                    let tripID: String = trip.id
                    // The other person's trip keeps its dates and name.
                    let keepsTarget: Bool = isReceivedNow(trip)
                    editInBackground(String(localized: "Added")) { (session: TripEdits.Session) -> Void in
                        guard let trip = session.trip(id: tripID) else { return }
                        TripEdits.add(ids, to: trip, session: session, keepsTarget: keepsTarget)
                    }
                case let .group(group):
                    let groupID: String = group.id
                    editInBackground(String(localized: "Added")) { (session: TripEdits.Session) -> Void in
                        guard let group = session.group(id: groupID) else { return }
                        TripEdits.add(ids, to: group, session: session)
                    }
                }
            },
            removeDay: { day, target in
                edit(String(localized: "Day taken out")) { session in
                    switch target {
                    case let .trip(trip) where isReceivedNow(trip):
                        SharedTripJoining.removeDay(day, from: trip, session: session)
                    case let .trip(trip): TripEdits.removeDay(day, from: trip, session: session)
                    case let .group(group): TripEdits.removeDay(day, from: group, session: session)
                    }
                }
            },
            split: { day, trip in
                guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { actions.split(day, trip) } }
                // The other person's trip is theirs to split.
                guard !isReceivedNow(trip) else { return }
                let session = TripEdits.Session(context: modelContext)
                guard let part = TripEdits.split(trip, at: day, session: session) else { return }
                post(TripNotice(message: String(localized: "Split off “\(part.effectiveName)”"), undo: session.undo))
            },
            merge: { other, trip in
                // A trip the other person shared is never merged away here:
                // this person's trip joins it instead, without her deleted
                // photos and old screenshots.
                if isReceivedNow(other) {
                    guard !isReceivedNow(trip) else { return }
                    let name = other.effectiveName
                    edit(String(localized: "Merged into “\(name)”")) { SharedTripJoining.merge(trip, into: other, session: $0) }
                    withAnimation(Motion.animation(Motion.open, reduceMotion: reduceMotion)) {
                        selection.openTripID = other.id
                    }
                    return
                }
                let name = other.effectiveName
                if isReceivedNow(trip) {
                    edit(String(localized: "Merged “\(name)” into this trip")) { SharedTripJoining.merge(other, into: trip, session: $0) }
                    return
                }
                edit(String(localized: "Merged “\(name)” into this trip")) { TripEdits.merge(other, into: trip, session: $0) }
            },
            delete: { target in
                if case let .group(group) = target, !UserGroupRuleEngine.canDelete(group) { return }
                // Only the person who shared a trip deletes it.
                if case let .trip(trip) = target, isReceivedNow(trip) { return }
                let name = target.name
                closeTrip()
                // Brought back with Undo, the judge asks about it rather
                // than taking it away again.
                var deleted: ChapterJudgeUndo?
                if case let .trip(trip) = target { deleted = .ask([trip.id]) }
                edit(String(localized: "Deleted “\(name)”"), judgeUndo: deleted) { session in
                    switch target {
                    case let .trip(trip): TripEdits.delete(trip, session: session)
                    case let .group(group): TripEdits.delete(group, session: session)
                    }
                }
            },
            rename: { target, name in
                guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { actions.rename(target, name) } }
                switch target {
                case let .trip(trip): TripRenaming.rename(trip, to: name, context: modelContext)
                case let .group(group):
                    // Only whoever made the chapter renames it (issue #28).
                    guard UserGroupRuleEngine.canEdit(group) else { return }
                    let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty, value != group.name else { return }
                    let log = TripCorrectionSnapshotBuilder(context: modelContext)
                    let before = [log.chapter(group)]
                    group.name = value
                    group.updatedAt = .now
                    modelContext.saveOrReport()
                    TripCorrectionRecorder.record(.rename, before: before, after: [log.chapter(group)])
                }
            },
            notTrip: { trip in
                guard !isReceivedNow(trip) else { return }
                notTripRequest = NotTripRequest(trip: trip, summary: notTripSummary(trip), place: KnownPlaceStore.placeOfTrip(trip.items))
            },
            setCover: { tripID, itemID in
                var choices = TripCoverChoice.decode(coverStore)
                choices[tripID] = itemID
                coverStore = TripCoverChoice.encode(choices)
                TripAssignmentLocks.store.set(coverStore, forKey: TripCoverChoice.defaultsKey)
            },
            resetCover: { tripID in
                var choices = TripCoverChoice.decode(coverStore)
                if choices.removeValue(forKey: tripID) != nil {
                    coverStore = TripCoverChoice.encode(choices)
                    TripAssignmentLocks.store.set(coverStore, forKey: TripCoverChoice.defaultsKey)
                }
                coverFocusStore = TripCoverFocusChoice.clearChapter(tripID)
            },
            hasManualCover: { tripID in
                TripCoverChoice.decode(coverStore)[tripID] != nil
                    || TripCoverFocusChoice.hasOverride(for: tripID, in: coverFocusStore)
            },
            coverFocus: { tripID, itemID in
                TripCoverFocusChoice.focus(for: tripID, itemID: itemID, in: coverFocusStore)
            },
            setCoverFocus: { tripID, itemID, focus in
                coverFocusStore = TripCoverFocusChoice.set(focus, for: tripID, itemID: itemID)
            },
            judged: judgeState(for:),
            setKind: { trip, kind in _ = setKind(trip.id, kind) },
            confirmKind: confirmKind,
            joinOwnPhotos: joinOwnPhotos,
            declineOwnPhotos: { suggestion in
                SharedTripJoining.decline(suggestion)
                joinOffers[suggestion.tripID] = nil
            },
            joinNewPhotos: joinNewPhotos,
            declineNewPhotos: { (offer: SameTripImport.Offer) in
                SameTripImport.decline(offer)
                newPhotoOffers[offer.chapterID] = nil
            },
            takeOutOwnPhotos: { trip in
                edit(String(localized: "Your photos are back in a trip of your own")) { session in
                    _ = SharedTripJoining.takeOutOwnPhotos(from: trip, session: session)
                }
            },
            isReceived: { receivedTripIDs.contains($0) },
            organizeChapterWithAI: showsManualAIControls ? { chapter, model in
                Task { await organizeChapterManually(chapter, model: model) }
            } : nil,
            pickCoverWithAI: showsManualAIControls ? { chapter in
                await pickCoverWithAI(for: chapter)
            } : nil
        )
    }

    /// Her photos join the trip the other person shared, with Undo.
    private func joinOwnPhotos(_ suggestion: JoinSuggestion) {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { joinOwnPhotos(suggestion) } }
        guard let trip = tripByID[suggestion.tripID] else { return }
        let session = TripEdits.Session(context: modelContext)
        let joined = SharedTripJoining.join(suggestion, into: trip, session: session)
        guard !session.undo.isEmpty else { return }
        joinOffers[suggestion.tripID] = nil
        let message = suggestion.samePhotos.isEmpty
            ? String(localized: "Added \(joined) photos")
            : String(localized: "Added \(joined) photos; the ones you both have show as one")
        post(TripNotice(message: message, undo: session.undo))
    }

    /// Review item 16: an import's photos of the same trip join a chapter
    /// the person touched, which keeps its name, memories and cover; with
    /// Undo. Off the main thread: a camera's card can be thousands of photos.
    private func joinNewPhotos(_ offer: SameTripImport.Offer) {
        newPhotoOffers[offer.chapterID] = nil
        let chapterID: String = offer.chapterID
        // As many as joined: some offered may have gone since, or fall
        // outside dates the person changed.
        let offered: Set<String> = Set(offer.photos.values.joined())
        let message: @Sendable (TripEdits.Undo) -> String = { (undo: TripEdits.Undo) -> String in
            let joined: Int = undo.items.keys.filter { (id: String) -> Bool in offered.contains(id) }.count
            return String(localized: "Added \(joined) photos")
        }
        editInBackground(message) { (session: TripEdits.Session) -> Void in
            guard let trip = session.trip(id: chapterID) else { return }
            SameTripImport.join(offer, into: trip, session: session)
        }
    }

    /// What new dates would do, from photos gathered once when the dates open.
    private func makePreview(_ target: ChapterTarget) -> (Date, Date) -> TripEdits.Plan {
        let calendar = Calendar.current
        switch target {
        case let .trip(trip):
            let members = TripEdits.members(context: modelContext)
            return { TripEdits.plan(for: trip, start: $0, end: $1, members: members, calendar: calendar) }
        case let .group(group):
            let members = TripEdits.members(of: group, context: modelContext)
            return { TripEdits.plan(for: group.id, start: $0, end: $1, members: members, calendar: calendar) }
        }
    }

    private func edit(_ message: String, judgeUndo: ChapterJudgeUndo? = nil, _ change: @escaping (TripEdits.Session) -> Void) {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { edit(message, judgeUndo: judgeUndo, change) } }
        let session = TripEdits.Session(context: modelContext)
        change(session)
        guard !session.undo.isEmpty else { return }
        var notice = TripNotice(message: message, undo: session.undo)
        notice.judgeUndo = judgeUndo
        post(notice)
    }

    /// `edit` on the edit worker, off the main thread. A note says it is
    /// working when it takes longer than a moment; the usual note with Undo
    /// follows once it is saved.
    private func editInBackground(_ message: String, _ change: @escaping @Sendable (TripEdits.Session) -> Void) {
        editInBackground({ (_: TripEdits.Undo) -> String in message }, change)
    }

    /// `editInBackground` with a note that says what the edit did.
    private func editInBackground(_ message: @escaping @Sendable (TripEdits.Undo) -> String, _ change: @escaping @Sendable (TripEdits.Session) -> Void) {
        // The worker reads the store: whatever this context still holds
        // goes there first.
        if modelContext.hasChanges { modelContext.saveOrReport() }
        // The note and ⌘Z of the edit before would undo the wrong one while
        // this one runs: they go, and this edit's own come when it is saved.
        undoManager?.removeAllActions(withTarget: selection)
        notice = nil
        let container: ModelContainer = modelContext.container
        showWorking {
            let undo: TripEdits.Undo = await BackgroundTripEdits.edit(container: container, change)
            guard !undo.isEmpty else { return }
            post(TripNotice(message: message(undo), undo: undo))
        }
    }

    /// Runs `work`, showing "Working…" when it takes longer than a moment.
    private func showWorking(_ work: @escaping @MainActor () async -> Void) {
        let token = UUID()
        workingToken = token
        Task { @MainActor in
            let showing = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled, workingToken == token { isWorking = true }
            }
            await work()
            showing.cancel()
            if workingToken == token {
                workingToken = nil
                isWorking = false
            }
        }
    }

    /// Shows "Working…" while the chapters are found again after a change
    /// to the known places (`KnownPlaceStore.change`).
    private func showRegrouping(since previous: Task<Void, Never>?) {
        guard let regrouping = KnownPlaceStore.lastRegroup, regrouping != previous else { return }
        showWorking { await regrouping.value }
    }

    /// Puts one change back on the edit worker, after any edit still running.
    private func undoInBackground(_ undo: TripEdits.Undo) {
        let container: ModelContainer = modelContext.container
        Task { @MainActor in
            await BackgroundTripEdits.undo(undo, container: container)
        }
    }

    private func changeDates(_ target: ChapterTarget, start: Date, end: Date) {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { changeDates(target, start: start, end: end) } }
        // The other person's trip keeps the dates they gave it.
        if case let .trip(trip) = target, isReceivedNow(trip) { return }
        let session = TripEdits.Session(context: modelContext)
        guard case let .trip(trip) = target else {
            if case let .group(group) = target {
                let result = TripEdits.changeDates(of: group, start: start, end: end, session: session)
                post(TripNotice(message: String(localized: "Dates changed · \(result.joined) added · \(result.left) taken out"), undo: session.undo))
            }
            return
        }
        let outcome = TripEdits.changeDates(of: trip, start: start, end: end, session: session)
        var notice = TripNotice(
            message: String(localized: "Dates changed · \(outcome.joined) added · \(outcome.left) taken out"),
            undo: outcome.undo
        )
        let others = outcome.elsewhere.flatMap(\.itemIDs)
        if !others.isEmpty {
            let names = outcome.elsewhere.map { "“\($0.name)”" }.joined(separator: ", ")
            notice.offer = TripNotice.Offer(
                tripID: trip.id,
                text: String(localized: "Photos in these dates that belong to \(names): \(others.count)"),
                itemIDs: others
            )
        }
        post(notice)
    }

    private func createChapter(named name: String, type: ChapterType, symbol: String?, start: Date, end: Date) {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { createChapter(named: name, type: type, symbol: symbol, start: start, end: end) } }
        guard type == .trip else {
            let session = TripEdits.Session(context: modelContext)
            let group = TripEdits.createChapter(named: name, type: type, symbol: symbol, start: start, end: end, session: session)
            let count = TripEdits.memberIDs(of: group, context: modelContext).count
            post(TripNotice(message: String(localized: "New chapter · \(count) photos"), undo: session.undo))
            withAnimation(Motion.animation(Motion.open, reduceMotion: reduceMotion)) {
                selection.openTripID = Self.chapterID(group)
            }
            return
        }
        createTrip(named: name, start: start, end: end)
    }

    private func createTrip(named name: String, start: Date, end: Date) {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { createTrip(named: name, start: start, end: end) } }
        let session = TripEdits.Session(context: modelContext)
        let created = TripEdits.create(named: name, start: start, end: end, session: session)
        var notice = TripNotice(
            message: String(localized: "New chapter · \(created.outcome.joined) photos added"),
            undo: created.outcome.undo
        )
        let others = created.outcome.elsewhere.flatMap(\.itemIDs)
        if !others.isEmpty {
            let names = created.outcome.elsewhere.map { "“\($0.name)”" }.joined(separator: ", ")
            notice.offer = TripNotice.Offer(
                tripID: created.trip.id,
                text: String(localized: "Photos in these dates that belong to \(names): \(others.count)"),
                itemIDs: others
            )
        }
        post(notice)
        withAnimation(Motion.animation(Motion.open, reduceMotion: reduceMotion)) {
            selection.openTripID = created.trip.id
        }
    }

    private func adopt(_ notice: TripNotice) {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { adopt(notice) } }
        guard let offer = notice.offer, let trip = tripByID[offer.tripID] else { return }
        let session = TripEdits.Session(context: modelContext, continuing: notice.undo)
        TripEdits.add(offer.itemIDs, to: trip, session: session)
        post(TripNotice(message: String(localized: "Added to the trip"), undo: session.undo))
    }

    private func undo(_ notice: TripNotice) {
        undoManager?.removeAllActions(withTarget: selection)
        if modelContext.hasChanges { modelContext.saveOrReport() }
        undoInBackground(notice.undo)
        if let places = notice.placesBefore { KnownPlaceStore.save(places) }
        if let frequent = notice.frequentBefore { FrequentPlaceStore.save(frequent) }
        if let judged = notice.judgeUndo { judgeBook = judged.apply() }
        self.notice = nil
    }

    /// Shows the note and puts the change on ⌘Z, replacing the previous one.
    private func post(_ notice: TripNotice) {
        undoManager?.removeAllActions(withTarget: selection)
        let container: ModelContainer = modelContext.container
        let context = modelContext
        let undo = notice.undo
        let places = notice.placesBefore
        let frequent = notice.frequentBefore
        let judged = notice.judgeUndo
        undoManager?.registerUndo(withTarget: selection) { _ in
            MainActor.assumeIsolated {
                if context.hasChanges { context.saveOrReport() }
                Task { @MainActor in await BackgroundTripEdits.undo(undo, container: container) }
                if let places { KnownPlaceStore.save(places) }
                if let frequent { FrequentPlaceStore.save(frequent) }
                if let judged { judged.apply() }
            }
        }
        undoManager?.setActionName(notice.message)
        self.notice = notice
    }

    // MARK: Chapter kinds

    /// What starts a pass of finding places and judging chapters.
    private struct JudgePass: Equatable {
        let revision: Int
        let again: Int
        let manualOnly: Bool
    }

    /// Chapters whose kind the model couldn't judge, and why (its newest
    /// miss): they show the rules' kind until it is asked again and
    /// answers (12-05 review, item 7). Nothing while AI is off.
    private var judgeMisses: (count: Int, failure: AIFailure)? {
        guard ChapterJudgeMisses.isEnabled, aiEnabled, !requiresManualTriggerForAutomaticAI else { return nil }
        let misses = judgeBook.misses(among: trips.map(\.id))
        guard let newest = misses.values.max(by: { $0.at < $1.at }) else { return nil }
        return (misses.count, newest.failure)
    }

    /// When chapters the model missed are asked again by themselves.
    private var judgeAgainTimes: [Date] {
        guard ChapterJudgeMisses.isEnabled, aiEnabled, !requiresManualTriggerForAutomaticAI else { return [] }
        return judgeBook.askAgainTimes(among: trips.map(\.id))
    }

    /// True when a chapter the model missed came due after `started`: read
    /// from the book as saved, which the page's copy may not show yet.
    private func judgeCameDue(since started: Date) -> Bool {
        guard ChapterJudgeMisses.isEnabled, aiEnabled, !requiresManualTriggerForAutomaticAI else { return false }
        return ChapterJudgeStore.book().cameDue(among: trips.map(\.id), after: started, by: .now)
    }

    /// Trips the judge is not sure about and has not put off, newest first.
    /// The other person's trips are theirs to answer for.
    private var questionTrips: [Trip] {
        let now = Date.now
        return trips
            .filter { judgeBook.isQuestion($0.id, now: now) && !$0.items.isEmpty && !receivedTripIDs.contains($0.id) }
            .sorted { ($0.startDate ?? .distantPast) > ($1.startDate ?? .distantPast) }
    }

    private func question(for trip: Trip) -> ChapterQuestion {
        let items = trip.orderedItems
        let stills = items.filter { $0.kind != .video }
        let step = max(1, stills.count / 4)
        let photos = stride(from: 0, to: stills.count, by: step).prefix(4).map { stills[$0] }
        let verdict = judgeBook.verdict(for: trip.id) ?? ChapterVerdict(kind: .trip, confidence: .low, source: .rules)
        var options = [verdict.kind]
        for kind in verdict.alternatives + judgeBook.candidates where !options.contains(kind) {
            options.append(kind)
        }
        return ChapterQuestion(
            id: trip.id,
            place: ChapterEvidenceBuilder.placeName(of: items),
            photos: photos,
            photoIDs: items.map(\.id),
            facts: ChapterJudgeText.facts(days: shownDays(of: trip), verdict: verdict),
            verdict: verdict,
            options: options
        )
    }

    /// The chapter's days as its card counts them (see `ChapterDays`): from
    /// the chapter as the page laid it out, else from its photos' own days
    /// and its dates.
    private func shownDays(of trip: Trip) -> ChapterDays? {
        if let shown = document.trips.first(where: { (chapter: TimelineTrip) -> Bool in chapter.id == trip.id }) {
            return TripText.days(shown)
        }
        return TripText.days(trip)
    }

    /// "Later" on the banner: the questions wait a week.
    private func deferQuestions() {
        let ids = questionTrips.map(\.id)
        judgeBook = ChapterJudgeStore.change { book in
            for id in ids { book.deferQuestion(for: id, now: .now) }
        }
    }

    private func judgeState(for tripID: String) -> ChapterJudgeState? {
        guard let stored = judgeBook.verdicts[tripID], let kind = judgeBook.shownKind(for: tripID), kind != .daily else { return nil }
        let others = judgeBook.candidates.filter { $0 != kind }
        // "Daily life" takes the trip away: never offered on the other
        // person's trip.
        let daily: [ChapterKind] = receivedTripIDs.contains(tripID) ? [] : [.daily]
        return ChapterJudgeState(
            kind: kind,
            verdict: stored.verdict,
            action: judgeBook.action(for: tripID),
            // Nor is she asked to check its kind.
            showsCheck: daily.isEmpty ? false : judgeBook.showsCheck(tripID, now: .now),
            choices: Array(others.prefix(4)) + daily
        )
    }

    /// A trip the other person shared with this Mac. Read again here, not
    /// only from `receivedTripIDs`, so an edit right after launch, before
    /// the join offers are worked out, still leaves their trip alone.
    private func isReceivedNow(_ trip: Trip) -> Bool {
        if receivedTripIDs.contains(trip.id) { return true }
        guard TripRegrouping.isReceived(trip) else { return false }
        let sharing = SharingController.sharingOnThisMac(context: modelContext)
        return sharing.receivesShares && !sharing.tripIDs.contains(trip.id)
    }

    /// Judges the trips that need it, then settles the ones it is sure were
    /// ordinary days.
    private func judgeChapters(targetTrips: [Trip]? = nil, manual: Bool = false) async {
        guard !items.isEmpty else { return }
        // UI tests judge for real only with the test's own AI service.
        let arguments = ProcessInfo.processInfo.arguments
        guard !arguments.contains("-MomentsUITesting") || arguments.contains("-MomentsUITestJudgeWithAI") else {
            askAboutNewestChapterForUITests()
            return
        }
        #if DEBUG
        // The synthetic chapters leave the rules unsure: asking less, the
        // kinds they found show on the cards instead of as questions.
        if arguments.contains("-MomentsUITestJudgeAskLess"), judgeBook.askLevel != .less {
            judgeBook = ChapterJudgeStore.change { $0.askLevel = .less }
        }
        #endif
        await judge.run(
            trips: targetTrips ?? trips,
            places: KnownPlaceStore.book(),
            found: foundPlaces,
            store: store,
            manual: manual,
            pruneMissing: targetTrips == nil
        )
        guard !Task.isCancelled else { return }
        settleOrdinaryDays()
    }

    /// UI tests don't run the judge: with -MomentsUITestChapterQuestion the
    /// newest chapter becomes a question, so the asking sheet can be tested.
    private func askAboutNewestChapterForUITests() {
        guard ProcessInfo.processInfo.arguments.contains("-MomentsUITestChapterQuestion"),
              let newest = trips.filter({ !$0.items.isEmpty }).max(by: { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }),
              judgeBook.verdict(for: newest.id) == nil else { return }
        let verdict = ChapterVerdict(kind: .trip, confidence: .low, source: .rules)
        judgeBook = ChapterJudgeStore.change { $0.record(verdict, for: newest.id, signature: "ui-test", now: .now) }
    }

    /// Trips the judge is sure were ordinary days, from any pass: removed
    /// with one Undo when nobody touched them, asked about when someone did.
    /// One that is open, or waits behind another change's Undo, is left for
    /// the next look.
    private func settleOrdinaryDays() {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { settleOrdinaryDays() } }
        let candidates = ChapterJudgeStore.book().removals(among: trips.map(\.id))
        guard !candidates.isEmpty else {
            judgeBook = ChapterJudgeStore.book()
            return
        }
        let remembered = TripRegrouping.rememberedTripIDs(context: modelContext)
        let covered = Set(TripCoverChoice.decode(coverStore).keys)
        let locked = TripAssignmentLocks.lockedIDs()
        // From the saved settings too, so a shared trip is safe before
        // iCloud answers at launch.
        let shared = SharingController.sharingOnThisMac(context: modelContext)
        var remove: [Trip] = []
        var ask: [String] = []
        let byID = tripByID
        for id in candidates {
            guard let trip = byID[id] else { continue }
            let touched = TripRegrouping.isTouched(trip, remembered: remembered, covered: covered, locked: locked, sharing: shared)
                || trip.confirmedAt != nil
            if touched {
                ask.append(id)
            } else if selection.openTripID != id && notice == nil {
                remove.append(trip)
            }
        }
        if !ask.isEmpty { ChapterJudgeStore.change { $0.askInstead(ask) } }
        judgeBook = ChapterJudgeStore.book()
        guard !remove.isEmpty else { return }
        let session = TripEdits.Session(context: modelContext)
        // The judge's own change, not a hand correction.
        session.pauseCorrectionLog()
        for trip in remove { TripEdits.delete(trip, session: session) }
        var notice = TripNotice(message: String(localized: "\(remove.count) stretches were daily life, not chapters"), undo: session.undo)
        notice.judgeUndo = .ask(remove.map(\.id))
        post(notice)
    }

    /// The person's answer: the trip is that kind from now on, and days
    /// like it are judged by it. Ordinary days remove the trip, with Undo.
    /// False only when a typed kind could not be kept; a trip that is gone
    /// meanwhile needs no answer.
    @discardableResult
    private func setKind(_ tripID: String, _ kind: ChapterKind) -> Bool {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else {
            BackgroundTripEdits.whenIdle { _ = setKind(tripID, kind) }
            return true
        }
        guard let trip = tripByID[tripID], !trip.isDeleted,
              let evidence = ChapterJudgeEvidence.evidence(of: trip, places: placeBook, found: foundPlaces) else { return true }
        // Only the person who shared a trip takes it away.
        if kind == .daily, isReceivedNow(trip) { return true }
        let before = ChapterJudgeStore.book().entries(for: [tripID])
        var kept = false
        judgeBook = ChapterJudgeStore.change { kept = $0.decide(kind, for: trip.id, title: trip.effectiveName, evidence: evidence, now: .now) }
        guard kept else { return false }
        if kind == .daily {
            let name = trip.effectiveName
            if selection.openTripID == trip.id { closeTrip() }
            let session = TripEdits.Session(context: modelContext)
            TripEdits.delete(trip, session: session)
            var notice = TripNotice(message: String(localized: "“\(name)” is daily life now."), undo: session.undo)
            notice.judgeUndo = .restore(before)
            post(notice)
        }
        return true
    }

    /// "Right" on the check: the judge's kind is the person's too.
    private func confirmKind(_ trip: Trip) {
        guard let kind = judgeBook.shownKind(for: trip.id) else { return }
        setKind(trip.id, kind)
    }

    // MARK: Long stays

    /// Moves when the photos or the named places change.
    private var staysKey: Int {
        LongStayFinder.key(revision: store.photoPlaceRevision, book: placeBook)
    }

    /// Moves when what was found, the shelf's document or the visits made
    /// chapters of their own change.
    private var placeChaptersKey: Int {
        var hasher = Hasher()
        hasher.combine(documentKey)
        hasher.combine(staysKey)
        hasher.combine(finds.stays.count)
        for stay in finds.stays {
            hasher.combine(LongStayLayout.key(of: stay))
            hasher.combine(stay.photoIDs.count)
        }
        hasher.combine(finds.frequentPlaceIDs)
        hasher.combine(frequentBook.ownChapters)
        return hasher.finalize()
    }

    /// Looks for long stays once the photos settle; found ones come back
    /// at once.
    private func findStays() async {
        guard !items.isEmpty else {
            finds = PlaceChapterFinds()
            return
        }
        let key = staysKey
        if let cached = LongStayFinder.cached(key: key) {
            finds = cached
            return
        }
        // An import saves in steps; look once it is done.
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { return }
        // Nil when the photos changed meanwhile: the key moved with them, so
        // the next look is already on its way.
        guard let found = await LongStayFinder.find(store: store, key: key, book: placeBook), !Task.isCancelled else { return }
        finds = found
    }

    /// The stays and frequent places last built for the shelf now shown,
    /// with what was found for them, at the same moment as the shelf.
    private func restorePlaceChapters() {
        guard let cached = LongStayFinder.cached(key: staysKey) else { return }
        finds = cached
        guard let last = Self.lastPlaceChapters, last.key == placeChaptersKey else { return }
        longStays = last.stays
        frequentPlaces = last.places
    }

    /// The stays and frequent places as chapters, from the document the
    /// shelf shows.
    private func buildPlaceChapters() async {
        guard !finds.stays.isEmpty || !finds.frequentPlaceIDs.isEmpty, !document.trips.isEmpty else {
            longStays = []
            frequentPlaces = []
            return
        }
        let key = placeChaptersKey
        if let last = Self.lastPlaceChapters, last.key == key {
            longStays = last.stays
            frequentPlaces = last.places
            return
        }
        let found = finds
        // The city names from the photo replica off the main thread when it
        // can answer, else from the models here, as before.
        let groups: [[String]] = found.stays.map(\.photoIDs) + found.frequentPlaceIDs
        let names: [String]
        if let fromReplica: [String] = await PlacePhotoSource.cityNames(ofPhotoGroups: groups, store: store) {
            guard !Task.isCancelled else { return }
            names = fromReplica
        } else {
            let byID = store.itemsByID
            names = groups.map { (ids: [String]) -> String in
                KnownPlaceStore.cityName(of: ids.compactMap { (id: String) -> MediaItem? in byID[id] })
            }
        }
        let stayNames: [String] = Array(names.prefix(found.stays.count))
        let placeNames: [String] = Array(names.dropFirst(found.stays.count))
        let receivedIDs: Set<String> = found.receivedIDs
        let ownChapters = Set(frequentBook.ownChapters)
        let shown = document
        let radius: Double = TripSegmenter().awayRadiusMeters
        let calendar = Calendar.autoupdatingCurrent
        let built = await Task.detached(priority: .userInitiated) { () -> (stays: [LongStayChapter], places: [FrequentPlaceChapter]) in
            let stays: [LongStayChapter] = LongStayFinder.chapters(
                stays: found.stays,
                names: stayNames,
                document: shown,
                receivedIDs: receivedIDs,
                radiusMeters: radius,
                calendar: calendar
            )
            let outings = Set(stays.flatMap { (stay: LongStayChapter) -> [String] in stay.outings.map(\.id) })
            let places: [FrequentPlaceChapter] = LongStayFinder.frequentChapters(
                groups: found.frequentPlaceIDs,
                names: placeNames,
                home: found.home,
                document: shown,
                leftOut: outings.union(ownChapters),
                calendar: calendar
            )
            return (stays: stays, places: places)
        }.value
        guard !Task.isCancelled else { return }
        longStays = built.stays
        frequentPlaces = built.places
        Self.lastPlaceChapters = (key: key, stays: built.stays, places: built.places)
    }

    /// A visit to a frequent place back on the shelf as a chapter of its
    /// own, from now on. Undo puts it back in the place's card.
    private func makeOwnChapter(_ tripID: String) {
        let before = FrequentPlaceStore.change { (book: inout FrequentPlaceBook) in
            if !book.ownChapters.contains(tripID) { book.ownChapters.append(tripID) }
        }
        frequentBook = FrequentPlaceStore.book()
        var notice = TripNotice(message: String(localized: "A chapter of its own now"), undo: TripEdits.Undo())
        notice.frequentBefore = before
        post(notice)
    }

    /// The name a frequent place goes by; an empty one goes back to
    /// "Frequent place".
    private func renameFrequentPlace(_ place: FrequentPlaceChapter, _ name: String) {
        FrequentPlaceStore.change { (book: inout FrequentPlaceBook) in
            book.setLabel(name, near: place.centre, radiusMeters: TripSegmenter().frequentPlaceRadiusMeters)
        }
        frequentBook = FrequentPlaceStore.book()
    }

    /// The answer to "was this one trip?", for every stay photographed like
    /// a trip, now and later. One trip: each such stay becomes a trip over
    /// its days, with the trips made from it merged in. Undo takes it back.
    private func answerLongStays(_ answer: LongStayAnswer) {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { answerLongStays(answer) } }
        guard answer == .trip else {
            let before = KnownPlaceStore.change(context: nil) { $0.longStaysThatLookLikeTravel = .stay }
            placeBook = KnownPlaceStore.book()
            post(TripNotice(message: String(localized: "Kept as a long stay"), undo: TripEdits.Undo(), placesBefore: before))
            return
        }
        let session = TripEdits.Session(context: modelContext)
        LongStayFinder.makeTrips(
            of: longStays.filter(\.looksLikeTravel),
            tripsByID: tripByID,
            sharing: SharingController.sharingOnThisMac(context: modelContext),
            session: session
        )
        let before = KnownPlaceStore.change(context: nil) { $0.longStaysThatLookLikeTravel = .trip }
        placeBook = KnownPlaceStore.book()
        post(TripNotice(message: String(localized: "Stays like this are trips now"), undo: session.undo, placesBefore: before))
    }

    // MARK: Places

    /// A place the photos newly call home, asked about above the chapters
    /// once the person has named a place of their own.
    private var newPlace: FoundPlace? {
        guard !isConfirmingPlaces, placeBook.places.contains(where: { $0.role != .notTrip }) else { return nil }
        let unasked = placeBook.unasked(foundPlaces.map(\.candidate))
        return foundPlaces.first { place in
            place.candidate.isCurrent && unasked.contains { $0.centre == place.candidate.centre }
        }
    }

    /// Looks for the places the photos call home once the photos settle.
    /// The first time, before any place is named, they are asked about
    /// in one sheet.
    private func findPlaces() async {
        guard !items.isEmpty, !ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") else { return }
        // An import saves in steps; look once it is done.
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { return }
        let found = await KnownPlaceStore.findPlaces(store: store, book: KnownPlaceStore.book())
        guard !Task.isCancelled else { return }
        placeBook = KnownPlaceStore.book()
        foundPlaces = found
        let unasked = placeBook.unasked(found.map(\.candidate))
        guard !isConfirmingPlaces, !unasked.isEmpty,
              !placeBook.places.contains(where: { $0.role != .notTrip }) else { return }
        confirmingPlaces = Array(found.filter { place in unasked.contains { $0.centre == place.candidate.centre } }.prefix(5))
        isConfirmingPlaces = true
    }

    private func confirmPlaces(_ choices: [(FoundPlace, PlaceRole?)]) {
        let previous = KnownPlaceStore.lastRegroup
        KnownPlaceStore.change(context: modelContext) { book in
            for (place, role) in choices {
                if let role {
                    book.confirm(place.candidate, name: place.name, role: role, now: .now)
                } else {
                    book.decline(place.candidate.centre)
                }
            }
            book.markAsked(choices.map(\.0.candidate.centre))
        }
        showRegrouping(since: previous)
        placeBook = KnownPlaceStore.book()
        isConfirmingPlaces = false
    }

    /// The banner's answer: a work site, or `nil` to ask again only in Settings.
    private func answer(_ place: FoundPlace, role: PlaceRole?) {
        let previous = KnownPlaceStore.lastRegroup
        KnownPlaceStore.change(context: modelContext) { book in
            if let role { book.confirm(place.candidate, name: place.name, role: role, now: .now) }
            book.markAsked([place.candidate.centre])
        }
        showRegrouping(since: previous)
        placeBook = KnownPlaceStore.book()
    }

    /// "It was a trip": the place is no home, and its weeks become a trip.
    private func answerTrip(_ place: FoundPlace) {
        let previous = KnownPlaceStore.lastRegroup
        KnownPlaceStore.change(context: modelContext) { book in
            book.decline(place.candidate.centre)
            book.markAsked([place.candidate.centre])
        }
        showRegrouping(since: previous)
        placeBook = KnownPlaceStore.book()
        createTrip(named: place.name, start: place.candidate.firstDate, end: place.candidate.lastDate)
    }

    /// "October 10 – 12, 2026 · 86 photos", written as the chapter's card
    /// writes its dates and counts.
    private func notTripSummary(_ trip: Trip) -> String {
        var parts: [String] = []
        if let days = shownDays(of: trip) {
            parts.append(ChapterDateRange.text(days, locale: .autoupdatingCurrent))
        }
        parts.append(TripText.counts(trip.shownMedia))
        return parts.joined(separator: " · ")
    }

    /// The trip becomes daily life, or a chapter of the kind typed, and
    /// visits to its place can be remembered as no trip. One Undo puts it
    /// all back.
    private func markNotTrip(_ request: NotTripRequest, as choice: NotTripChoice, remember: Bool) {
        // Waits for edits still running on the edit worker.
        guard BackgroundTripEdits.isIdle else { return BackgroundTripEdits.whenIdle { markNotTrip(request, as: choice, remember: remember) } }
        let trip = request.trip
        let name = trip.effectiveName
        let dates = trip.items.compactMap(\.effectiveCaptureDate)
        closeTrip()
        let session = TripEdits.Session(context: modelContext)
        var chapterID: String?
        var message: String
        switch choice {
        case let .custom(label):
            if let start = trip.startDate ?? dates.min(), let end = trip.endDate ?? dates.max() {
                let group = TripEdits.createChapter(named: name, type: .custom(label), symbol: "tag", start: start, end: max(start, end), session: session)
                chapterID = Self.chapterID(group)
                message = String(localized: "“\(name)” is now a chapter of the kind “\(label)”.")
            } else {
                message = String(localized: "“\(name)” is daily life now.")
            }
        case .dailyLife:
            message = String(localized: "“\(name)” is daily life now.")
        }
        TripEdits.delete(trip, session: session)
        var placesBefore: KnownPlaceBook?
        if remember, let place = request.place {
            // Only what comes later: chapters already made stay as they are.
            placesBefore = KnownPlaceStore.change(context: nil) { $0.rememberNotTrip(name: place.name, centre: place.centre, now: .now) }
            message += " " + String(localized: "Visits to \(place.name) are no trip from now on.")
            placeBook = KnownPlaceStore.book()
        }
        post(TripNotice(message: message, undo: session.undo, placesBefore: placesBefore))
        if let chapterID {
            withAnimation(Motion.animation(Motion.open, reduceMotion: reduceMotion)) {
                selection.openTripID = chapterID
            }
        }
    }

    // MARK: Lookups

    /// Other trips, nearest in time first, for "Merge with".
    private func mergeCandidates(
        for trip: TimelineTrip,
        tripsByID: [String: Trip]? = nil,
        chapters: [TimelineTrip]? = nil
    ) -> [TripLink] {
        guard !trip.isUnsorted else { return [] }
        let anchor = trip.startDate ?? .distantPast
        // Indexed once: the filter below asks for every chapter.
        let byID: [String: Trip] = tripsByID ?? tripByID
        guard byID[trip.id] != nil else { return [] }
        // Two trips from the other Mac are theirs to merge.
        let isReceived = receivedTripIDs.contains(trip.id)
        return (chapters ?? allChapters)
            .filter { !$0.isUnsorted && $0.id != trip.id && byID[$0.id] != nil }
            .filter { !isReceived || !receivedTripIDs.contains($0.id) }
            .sorted { abs(($0.startDate ?? .distantPast).timeIntervalSince(anchor)) < abs(($1.startDate ?? .distantPast).timeIntervalSince(anchor)) }
            .prefix(8)
            .map { TripLink(id: $0.id, name: TripText.name($0)) }
    }

    /// Photos in no trip from the three days before and after the trip, by day.
    /// Runs the full-library date window scan off `@MainActor` so large libraries
    /// never block the main thread when landing on a chapter.
    private func daysAroundAsync(_ trip: TimelineTrip, tripsByID: [String: Trip]? = nil) async -> [TripNearbyDay] {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("chapter: days around", since: probeStarted) }
        #endif
        guard !trip.isUnsorted, let start = trip.startDate ?? trip.orderedItems.compactMap(\.date).min() else { return [] }
        let end = trip.endDate ?? start
        let calendar = Calendar.autoupdatingCurrent
        guard let from = calendar.date(byAdding: .day, value: -3, to: calendar.startOfDay(for: start)),
              let to = calendar.date(byAdding: .day, value: 4, to: calendar.startOfDay(for: end)) else { return [] }
        let first = calendar.startOfDay(for: start)
        let last = TripEdits.endOfDay(end, calendar: calendar)
        let isTrip = (tripsByID ?? tripByID)[trip.id] != nil
        let inside = trip.itemIDSet
        let photos: [MediaItem] = items
        let cachedDates: [Date?] = store.regularEffectiveDates()
        let regularIDs: [String] = store.regularIDs

        if cachedDates.count == photos.count, regularIDs.count == photos.count {
            let candidateIndices: [(index: Int, date: Date)] = await Task.detached(priority: .utility) {
                var matches: [(index: Int, date: Date)] = []
                for index in cachedDates.indices {
                    guard let date = cachedDates[index],
                          date.isOnOrAfter(from), date < to,
                          date < first || date > last else { continue }
                    matches.append((index: index, date: date))
                }
                return matches
            }.value
            guard !Task.isCancelled else { return [] }
            let livePhotos: [MediaItem] = items
            var datedByDay: [Date: [(date: Date, id: String)]] = [:]
            for match in candidateIndices where match.index < livePhotos.count {
                let item: MediaItem = livePhotos[match.index]
                let id = item.id
                let belongs: Bool = isTrip ? (item.trip == nil && item.tripID == nil) : !inside.contains(id)
                guard belongs else { continue }
                datedByDay[calendar.startOfDay(for: match.date), default: []].append((date: match.date, id: id))
            }
            return datedByDay.keys.sorted().map { (day: Date) -> TripNearbyDay in
                let dated = datedByDay[day, default: []].sorted { $0.date < $1.date }
                return TripNearbyDay(date: day, isBefore: day < first, itemIDs: dated.map(\.id))
            }
        }

        // Fallback when effective-date cache has not populated yet.
        var datedByDay: [Date: [(date: Date, item: MediaItem)]] = [:]
        for item in photos {
            guard let date = item.effectiveCaptureDate,
                  date.isOnOrAfter(from), date < to,
                  date < first || date > last else { continue }
            let belongs: Bool = isTrip ? (item.trip == nil && item.tripID == nil) : !inside.contains(item.id)
            guard belongs else { continue }
            datedByDay[calendar.startOfDay(for: date), default: []].append((date: date, item: item))
        }
        return datedByDay.keys.sorted().map { (day: Date) -> TripNearbyDay in
            let dated = datedByDay[day, default: []].sorted { $0.date < $1.date }
            return TripNearbyDay(date: day, isBefore: day < first, itemIDs: dated.map { $0.item.id })
        }
    }
}

/// What the Trips pages can change, handed down to the views that offer it.
struct TripActions {
    var changeDates: (ChapterTarget, Date, Date) -> Void
    /// Gathers the photos once and returns what given dates would do.
    var makePreview: (ChapterTarget) -> (Date, Date) -> TripEdits.Plan
    var addPhotos: ([String], ChapterTarget) -> Void
    /// Days by their `yyyy-MM-dd` key, as the page groups them.
    var removeDay: (String, ChapterTarget) -> Void
    var split: (String, Trip) -> Void
    /// The first trip merges into the second.
    var merge: (Trip, Trip) -> Void
    var delete: (ChapterTarget) -> Void
    var rename: (ChapterTarget, String) -> Void
    /// Opens "This is not a trip" for the trip.
    var notTrip: (Trip) -> Void
    var setCover: (String, String) -> Void
    /// Clears any manual cover choice and custom framing focus for a chapter.
    var resetCover: (String) -> Void = { _ in }
    /// True when the chapter has a manual cover photo or custom framing focus.
    var hasManualCover: (String) -> Bool = { _ in false }
    /// Returns the saved manual framing focus for `(chapterID, itemID)`, if any.
    var coverFocus: (String, String) -> CoverFocus? = { _, _ in nil }
    /// Persists a manual framing focus for `(chapterID, itemID)`.
    var setCoverFocus: (String, String, CoverFocus) -> Void = { _, _, _ in }
    /// What the chapter judge says about a trip, while it shows a kind.
    var judged: (String) -> ChapterJudgeState?
    /// The person picked the trip's kind.
    var setKind: (Trip, ChapterKind) -> Void
    /// The person said the judge's kind is right.
    var confirmKind: (Trip) -> Void
    /// This person's own photos join a trip the other person shared.
    var joinOwnPhotos: (JoinSuggestion) -> Void = { _ in }
    /// Not these photos: they are not offered for that trip again.
    var declineOwnPhotos: (JoinSuggestion) -> Void = { _ in }
    /// Review item 16: an import's photos of the same trip join a chapter
    /// the person touched.
    var joinNewPhotos: (SameTripImport.Offer) -> Void = { _ in }
    /// Not these photos: they are not offered for that chapter again.
    var declineNewPhotos: (SameTripImport.Offer) -> Void = { _ in }
    /// This person's photos leave a trip the other person shared.
    var takeOutOwnPhotos: (Trip) -> Void = { _ in }
    /// A trip the other person shared with this Mac.
    var isReceived: (String) -> Bool = { _ in false }
    /// Explicit manual AI trigger for one chapter (personal coding plans).
    var organizeChapterWithAI: ((TimelineTrip, Trip?) -> Void)? = nil
    /// Explicit manual cloud AI cover pick for one chapter (personal coding plans).
    var pickCoverWithAI: ((TimelineTrip) async -> Void)? = nil
}

/// A trip's kind as the chapter judge left it, for its page.
struct ChapterJudgeState {
    let kind: ChapterKind
    let verdict: ChapterVerdict
    let action: JudgeAction?
    let showsCheck: Bool
    /// The other kinds to change to, ordinary days last.
    let choices: [ChapterKind]
}

/// The stored chapter behind a card or page: a trip, or another kind.
enum ChapterTarget {
    case trip(Trip)
    case group(UserGroup)

    var type: ChapterType {
        switch self {
        // A trip shows what the chapter judge called it, once it is sure
        // enough or the person said so.
        case let .trip(trip): ChapterJudgeStore.shownType(for: trip.id) ?? .trip
        case let .group(group): group.chapterType
        }
    }

    var symbol: String {
        switch self {
        case .trip: type.defaultSymbol
        case let .group(group): group.chapterSymbol
        }
    }

    var name: String {
        switch self {
        case let .trip(trip): trip.effectiveName
        case let .group(group): group.name
        }
    }

    var startDate: Date? {
        switch self {
        case let .trip(trip): trip.startDate
        case let .group(group): group.chapterInfo.startDate
        }
    }

    var endDate: Date? {
        switch self {
        case let .trip(trip): trip.endDate
        case let .group(group): group.chapterInfo.endDate
        }
    }

    var trip: Trip? {
        if case let .trip(trip) = self { return trip }
        return nil
    }

    var freshnessDate: Date {
        switch self {
        case let .trip(trip): trip.updatedAt
        case let .group(group): group.createdAt
        }
    }
}

/// The last change to a trip, with its Undo and sometimes a question.
struct TripNotice: Identifiable {
    struct Offer {
        let tripID: String
        let text: String
        let itemIDs: [String]
    }

    let id = UUID()
    let message: String
    let undo: TripEdits.Undo
    var offer: Offer?
    /// The places as they were, when the change also named a place.
    var placesBefore: KnownPlaceBook?
    /// The frequent places' names and own chapters as they were.
    var frequentBefore: FrequentPlaceBook?
    /// What Undo changes in the chapter judge's book, when the judge or an
    /// answer to it removed the chapters.
    var judgeUndo: ChapterJudgeUndo?
}

/// Undo for the chapter judge: only the chapters the change was about, so
/// later answers about other chapters stay.
enum ChapterJudgeUndo {
    /// Chapters the judge removed come back as questions.
    case ask([String])
    /// The person's answer is taken back.
    case restore(ChapterJudgeBook.Entries)

    @MainActor
    @discardableResult
    func apply() -> ChapterJudgeBook {
        ChapterJudgeStore.change { book in
            switch self {
            case let .ask(ids): book.askInstead(ids)
            case let .restore(entries): book.restore(entries)
            }
        }
    }
}

/// A trip someone said is not a trip, with what the sheet shows.
struct NotTripRequest: Identifiable {
    let trip: Trip
    let summary: String
    /// Where its photos were taken, if they have locations.
    let place: (name: String, centre: GeoPoint)?

    var id: String { trip.id }
    var name: String { trip.effectiveName }
}

/// Photos in no trip from one day just before or after a trip.
struct TripNearbyDay: Identifiable {
    let date: Date
    let isBefore: Bool
    let itemIDs: [String]
    var id: Date { date }
}

/// A slim bar at the bottom of the page: what changed, Undo, and when
/// photos of other trips fall in the new dates, the offer to move them.
/// Shown while an edit runs off the main thread and takes a while.
private struct TripWorkingBar: View {
    var body: some View {
        WaitingIndicator(explanation: String(localized: "Working…"))
            .accessibilityIdentifier("trips.working")
    }
}

private struct TripNoticeBar: View {
    let notice: TripNotice
    let onUndo: () -> Void
    let onAdopt: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Paper.accent)
                Text(notice.message)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(2)
                    .accessibilityIdentifier("trips.notice")
                Spacer(minLength: 8)
                Button(String(localized: "Undo"), action: onUndo)
                    .accessibilityIdentifier("trips.notice.undo")
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Paper.muted)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Close"))
                .accessibilityLabel(String(localized: "Close"))
            }
            if let offer = notice.offer {
                HStack(spacing: 12) {
                    Text(offer.text)
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button(String(localized: "Move them here"), action: onAdopt)
                        .accessibilityIdentifier("trips.notice.adopt")
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 560)
        .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
        .shadow(color: Paper.shadow.opacity(0.06), radius: 1, y: 1)
        .shadow(color: Paper.shadow.opacity(0.12), radius: 14, y: 5)
        .padding(.horizontal, 16)
    }
}

// MARK: - Shelf

/// Which chapters the shelf shows while a Library filter or search is on.
enum ChapterShelfFilter {
    /// The chapters with at least one photo in `ids`; every chapter for `nil`.
    /// `alsoHolding` adds photos a card shows besides its own, by chapter id:
    /// the trips listed on a long stay's card.
    static func chapters(
        _ trips: [TimelineTrip],
        passing ids: Set<String>?,
        alsoHolding extra: [String: [String]] = [:]
    ) -> [TimelineTrip] {
        guard let ids else { return trips }
        return trips.filter { (trip: TimelineTrip) -> Bool in
            trip.orderedItems.contains { (item: TimelineItemSnapshot) -> Bool in ids.contains(item.id) }
                || (extra[trip.id] ?? []).contains { (id: String) -> Bool in ids.contains(id) }
        }
    }
}

/// Window chrome owned by the shelf (title, subtitle, +, Filter, Search),
/// mounted only while the shelf is active so `TripShelfView` can stay warm
/// underneath `TripDetailView` without duplicating toolbar or search controls.
private struct TripShelfChrome: View {
    @Binding var mode: ChaptersMode
    @Binding var selectedRecapYear: Int?
    let recapYears: [Int]
    let chapterCount: Int
    let onNew: () -> Void
    var onOrganizeWithAI: (() -> Void)? = nil
    var isOrganizingWithAI: Bool = false
    @AppStorage(LibraryFilterKeys.query) private var query = ""

    private var recapYearBinding: Binding<Int> {
        Binding(get: { selectedRecapYear ?? recapYears.first ?? 0 }, set: { selectedRecapYear = $0 })
    }

    var body: some View {
        Group {
            if mode == .shelf {
                Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
                    .modifier(LibrarySearchField(query: $query))
                    .navigationSubtitle(String(localized: "\(chapterCount) chapters"))
            } else {
                Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
                    .navigationSubtitle("")
            }
        }
        .navigationTitle(String(localized: "Chapters"))
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker(String(localized: "Chapters view", table: "Review"), selection: $mode) {
                    ForEach(ChaptersMode.allCases) { item in
                        Text(item.label)
                            .tag(item)
                            .accessibilityIdentifier("trips.mode.\(item.rawValue)")
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("trips.mode")
            }
            if mode == .shelf {
                if let onOrganizeWithAI {
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: onOrganizeWithAI) {
                            Label(String(localized: "Let AI organize chapters", table: "Settings"), systemImage: "sparkles")
                        }
                        .disabled(isOrganizingWithAI)
                        .help(String(localized: "Let AI organize chapters", table: "Settings"))
                        .accessibilityIdentifier("trips.aiOrganize")
                    }
                }
                // On Chapters, + starts a chapter, followed by Filter.
                ToolbarItem(placement: .primaryAction) {
                    Button(action: onNew) {
                        Label(String(localized: "New chapter"), systemImage: "plus")
                    }
                    .help(String(localized: "New chapter"))
                    .accessibilityIdentifier("trips.new")
                }
                ToolbarItem(placement: .primaryAction) {
                    LibraryFilterToolbarButton()
                }
            } else if recapYears.count > 1 {
                ToolbarItem(placement: .primaryAction) {
                    YearRecapYearPicker(years: recapYears, selection: recapYearBinding)
                }
            }
        }
        #if DEBUG
        .onAppear {
            // The shelf only shows once its cards are built, so coming
            // back from a chapter shows content as soon as it appears.
            PageProbe.shellReady(token: PageProbe.phaseToken)
            PageProbe.contentReady(token: PageProbe.phaseToken)
        }
        #endif
    }
}

/// Scrolls the warm shelf to the returning card only when that card is not
/// already visible in the viewport, avoiding any scroll jump on close.
private struct TripShelfReturnScroller: ViewModifier {
    let proxy: ScrollViewProxy
    @Environment(SelectionModel.self) private var selection
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    func body(content: Content) -> some View {
        content
            .onChange(of: selection.openTripID) { (old: String?, new: String?) in
                guard new == nil, let old else { return }
                if flight?.hasVisiblePrints(of: old) != true {
                    proxy.scrollTo(old, anchor: .center)
                }
            }
    }
}

private struct TripShelfView: View, Equatable {
    let renderToken: Int
    let trips: [TimelineTrip]
    let target: (String) -> ChapterTarget?
    let itemByID: [String: MediaItem]
    let covers: [String: String]
    let memories: [CollectionMemory]
    let joinOffers: [String: JoinSuggestion]
    let newPhotoOffers: [String: SameTripImport.Offer]
    let actions: TripActions
    /// The long stays among `trips`, by id.
    let stays: [String: LongStayChapter]
    /// Whether a stay photographed like a trip still asks if it was one.
    let asksAboutTravel: Bool
    /// The frequent places among `trips`, by id, and the names they go by.
    let frequent: [String: FrequentPlaceChapter]
    let frequentLabel: (FrequentPlaceChapter) -> String?
    var recapHint: YearRecapShelfHint? = nil
    var onOpenRecap: (Int) -> Void = { _ in }
    var onDismissRecapHint: (Int) -> Void = { _ in }
    var shareSuggestion: SmartShareSuggestion? = nil
    var onShareSuggestedTrip: (String) -> Void = { _ in }
    var onDismissShareSuggestion: (String) -> Void = { _ in }
    var onCompanionsResolved: ([String: [PeopleStripEntry]]) -> Void = { _ in }
    let onOpen: (TimelineTrip) -> Void
    /// Opens a chapter by its id: a trip listed under a long stay.
    let onOpenID: (String) -> Void
    let onAnswer: (LongStayAnswer) -> Void
    let onOwnChapter: (String) -> Void
    let onRename: (FrequentPlaceChapter, String) -> Void
    let onNew: () -> Void
    @Environment(SelectionModel.self) private var selection
    @Environment(LibraryStore.self) private var store
    @Query(sort: \Person.name) private var people: [Person]
    /// Who was on each chapter, by its id, worked out once per change to the
    /// chapters, the faces or the names, not by each card.
    @State private var companions: [String: [PeopleStripEntry]]?
    /// Last finished companion lookup, kept across sidebar visits like
    /// `TripsScreen.lastBuild` so returning from Footprints/Moments shows
    /// chapter faces on frame 0 without waiting for a fresh async task.
    @MainActor private static var lastCompanions: (serial: Int, key: Int, byTripID: [String: [PeopleStripEntry]])?

    @MainActor
    private static func cachedCompanions(serial: Int, key: Int) -> [String: [PeopleStripEntry]]? {
        guard let lastCompanions, lastCompanions.serial == serial, lastCompanions.key == key else { return nil }
        return lastCompanions.byTripID
    }

    static func == (lhs: TripShelfView, rhs: TripShelfView) -> Bool {
        lhs.renderToken == rhs.renderToken
    }

    /// At most this many faces on a card.
    static let companionLimit = 5

    private var companionsKey: Int {
        var hasher = Hasher()
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.refreshCount)
        // A newly picked key face shows on every chapter at once.
        hasher.combine(store.keyFaceRevision)
        for trip in trips {
            hasher.combine(trip.id)
            hasher.combine(trip.itemCount)
        }
        for person in people {
            hasher.combine(person.id)
            hasher.combine(person.name)
            hasher.combine(person.hidden)
        }
        return hasher.finalize()
    }

    /// While a Library filter or search is on, only the chapters with a
    /// photo that passes it.
    private var shownTrips: [TimelineTrip] {
        guard let ids = selection.filteredItemIDs else { return trips }
        let outings: [String: [String]] = stays.mapValues { (stay: LongStayChapter) -> [String] in stay.outingPhotoIDs }
        return ChapterShelfFilter.chapters(trips, passing: ids, alsoHolding: outings)
    }

    var body: some View {
        let shownTrips: [TimelineTrip] = self.shownTrips
        let resolvedCompanions: [String: [PeopleStripEntry]] = companions
            ?? Self.cachedCompanions(serial: store.serial, key: companionsKey)
            ?? [:]
        let tripMemoryByID: [String: String] = {
            var map: [String: String] = [:]
            for memory in memories where memory.scope == .trip && map[memory.scopeKey] == nil {
                map[memory.scopeKey] = memory.text
            }
            return map
        }()
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .center, spacing: 20) {
                    if let shareSuggestion, selection.filteredItemIDs == nil, !shownTrips.isEmpty {
                        SmartShareSuggestionBanner(
                            suggestion: shareSuggestion,
                            onShare: onShareSuggestedTrip,
                            onDismiss: onDismissShareSuggestion
                        )
                        .transition(.opacity)
                    }
                    if let recapHint, selection.filteredItemIDs == nil, !shownTrips.isEmpty {
                        YearRecapShelfHintBar(
                            hint: recapHint,
                            onOpen: onOpenRecap,
                            onDismiss: onDismissRecapHint
                        )
                        .transition(.opacity)
                    }
                    if shownTrips.isEmpty && selection.filteredItemIDs != nil {
                        PaperEmptyState(
                            symbol: "line.3.horizontal.decrease",
                            title: String(localized: "No matching chapters"),
                            message: String(localized: "Try changing your filters.")
                        ) {
                            Button(String(localized: "Clear filters")) {
                                LibraryFilterState.shared.clearFilters()
                            }
                            .accessibilityIdentifier("trips.clearFilters")
                        }
                        .padding(.top, 40)
                        .accessibilityIdentifier("trips.noMatches")
                    }
                    // Cards sit straight in the lazy stack so only visible ones
                    // are built.
                    ForEach(shownTrips) { trip in
                        if let stay = stays[trip.id] {
                            LongStayCard(
                                stay: stay,
                                covers: covers(for: trip),
                                outingCover: { outing in outingCover(for: outing, in: stay) },
                                companions: resolvedCompanions[trip.id] ?? [],
                                asksAboutTravel: asksAboutTravel,
                                onOpen: { onOpen(trip) },
                                onOpenOuting: onOpenID,
                                onAnswer: onAnswer
                            )
                            .id(trip.id)
                            .transition(.opacity)
                        } else if let place = frequent[trip.id] {
                            FrequentPlaceCard(
                                place: place,
                                label: frequentLabel(place),
                                covers: covers(for: trip),
                                companions: resolvedCompanions[trip.id] ?? [],
                                onOpen: { onOpen(trip) },
                                onOpenVisit: onOpenID,
                                onOwnChapter: onOwnChapter,
                                onRename: { (name: String) in onRename(place, name) }
                            )
                            .id(trip.id)
                            .transition(.opacity)
                        } else {
                            TripCoverCard(
                                trip: trip,
                                target: target(trip.id),
                                covers: covers(for: trip),
                                hasPhotosToPick: trip.hasAtLeastTwoItems(in: itemByID),
                                photos: { [itemByID] () -> [MediaItem] in trip.orderedItems.compactMap { itemByID[$0.id] } },
                                memory: tripMemoryByID[trip.id],
                                companions: resolvedCompanions[trip.id] ?? [],
                                joinOffer: joinOffers[trip.id],
                                newPhotoOffer: newPhotoOffers[trip.id],
                                actions: actions,
                                onOpen: { onOpen(trip) }
                            )
                            .id(trip.id)
                            .transition(.opacity)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, PaperMetrics.screenInset)
                .padding(.top, PaperMetrics.screenTopInset)
                .padding(.bottom, 32)
            }
            .scrollIndicators(.automatic)
            .background(Paper.canvas)
            .accessibilityIdentifier("trips.shelf")
            .overlay {
                // Photos, but none of them in a chapter: all daily life. The
                // + above makes one, and so does the button here.
                if shownTrips.isEmpty && selection.filteredItemIDs == nil {
                    PaperEmptyState(
                        symbol: "book.pages",
                        title: String(localized: "No chapters yet"),
                        message: String(localized: "These photos are all daily life; no days have become a chapter yet.")
                    ) {
                        Button(String(localized: "New chapter"), action: onNew)
                            .buttonStyle(.borderedProminent)
                            .tint(Paper.accent)
                            .accessibilityIdentifier("trips.empty.new")
                    }
                    .accessibilityIdentifier("trips.empty.everyday")
                }
            }
            .task(id: companionsKey) {
                let serial = store.serial
                let key = companionsKey
                if let cached = Self.cachedCompanions(serial: serial, key: key) {
                    companions = cached
                    onCompanionsResolved(cached)
                    return
                }
                var sets: [String: Set<String>] = [:]
                for trip in trips where !trip.isUnsorted {
                    sets[trip.id] = trip.itemIDSet
                }
                // Grouped off the main thread from the store's people index.
                let found: [String: [PeopleStripEntry]] = await PeopleStrip.companions(
                    in: sets,
                    store: store,
                    people: people,
                    limit: Self.companionLimit
                )
                guard !Task.isCancelled else { return }
                Self.lastCompanions = (serial: serial, key: key, byTripID: found)
                companions = found
                onCompanionsResolved(found)
            }
            .modifier(TripShelfReturnScroller(proxy: proxy))
        }
    }

    /// The chosen cover in front, if it is still in the trip, with Vision
    /// shortlist backing prints behind it (falling back to the usual picks).
    private func covers(for trip: TimelineTrip) -> [MediaItem] {
        Self.coverItems(
            for: trip,
            chosen: covers,
            itemByID: itemByID,
            shortlist: ChapterCoverStore.shortlist(for: trip.id)
        )
    }

    /// The chosen cover of an outing on a long stay's card, falling back to
    /// its automatic first cover.
    private func outingCover(for outing: LongStayOuting, in stay: LongStayChapter) -> MediaItem? {
        if let chosenID = covers[outing.id],
           stay.outingPhotoIDs.contains(chosenID),
           let chosen = itemByID[chosenID] {
            return chosen
        }
        return outing.coverItemID.flatMap { itemByID[$0] }
    }

    /// The card's prints, front first; the chapter's page opens with the
    /// front one as its cover. Backing prints draw from the Vision-ranked
    /// `shortlist` before falling back to `trip.covers`.
    static func coverItems(
        for trip: TimelineTrip,
        chosen: [String: String],
        itemByID: [String: MediaItem],
        shortlist: [String] = []
    ) -> [MediaItem] {
        let automatic = trip.covers.compactMap { itemByID[$0.id] }
        let ranked = shortlist.compactMap { id -> MediaItem? in
            guard trip.containsItem(id: id) else { return nil }
            return itemByID[id]
        }
        let backingPool: [MediaItem] = {
            var seen = Set<String>()
            var combined: [MediaItem] = []
            for item in ranked + automatic where seen.insert(item.id).inserted {
                combined.append(item)
            }
            return combined
        }()
        guard let chosenID = chosen[trip.id],
              trip.containsItem(id: chosenID),
              let chosenItem = itemByID[chosenID] else {
            return Array(backingPool.prefix(3))
        }
        return [chosenItem] + backingPool.filter { $0.id != chosenID }.prefix(2)
    }
}

/// One trip as a card in three parts: up to three photos laid on each other
/// like prints; the dates, the serif name, the route and the counts; and a small
/// drawn map of the route. One tone lighter than the page, no outline.
/// Narrow windows drop the map first, then shrink the prints.
private struct TripCoverCard: View {
    let trip: TimelineTrip
    let target: ChapterTarget?
    let covers: [MediaItem]
    /// Whether the chapter has two photos or more to pick a cover from.
    let hasPhotosToPick: Bool
    /// Every photo of the chapter, read only when the cover picker opens:
    /// a large chapter's list cost each card's render more than the card.
    let photos: () -> [MediaItem]
    let memory: String?
    /// Who was there, as small faces under the counts.
    let companions: [PeopleStripEntry]
    /// On a trip the other person shared: this person's own photos of it.
    let joinOffer: JoinSuggestion?
    /// On a chapter the person touched: an import's photos of the same trip.
    let newPhotoOffer: SameTripImport.Offer?
    let actions: TripActions
    let onOpen: () -> Void
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(SharingController.self) private var sharing: SharingController?
    @State private var isHovering = false
    @State private var isPickingCover = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous) }
    private var stops: [TripRouteStop] { trip.routeStops }
    private var type: ChapterType { target?.type ?? .trip }

    /// Trips and events show where; a celebration its date; other stretches
    /// of time how the photos spread over the days.
    private var hasSideView: Bool {
        if target?.trip != nil { return !stops.isEmpty }
        switch type {
        case .trip, .businessTrip, .homeVisit, .event: return !stops.isEmpty
        case .celebration: return trip.startDate != nil
        case .period, .custom: return trip.itemCount > 0
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(printScale: 0.8, showsMap: hasSideView)
            content(printScale: 0.8, showsMap: false)
            content(printScale: 0.62, showsMap: false)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: 880, alignment: .leading)
        .background(trip.isUnsorted ? Paper.well.opacity(0.6) : Paper.raised, in: shape)
        .overlay(alignment: .topTrailing) {
            if sharing?.isShared(tripID: trip.id) == true {
                SharedTripBadge().padding(8)
            }
        }
        .contentShape(shape)
        .onTapGesture(perform: onOpen)
        .shadow(color: Paper.shadow.opacity(isHovering ? 0.07 : 0.04), radius: 1, y: 1)
        .shadow(color: Paper.shadow.opacity(isHovering ? 0.08 : 0.03), radius: isHovering ? 12 : 6, y: isHovering ? 4 : 2)
        .onHover { hovering in
            withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) { isHovering = hovering }
        }
        .help(String(localized: "Open this chapter"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(TripText.name(trip)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
        .accessibilityIdentifier("trips.card.\(trip.id)")
        .contextMenu {
            if !trip.isUnsorted, let organize = actions.organizeChapterWithAI {
                Button {
                    organize(trip, target?.trip)
                } label: {
                    Label(String(localized: "Let AI organize this chapter", table: "Settings"), systemImage: "sparkles")
                }
            }
        }
    }

    private func content(printScale: CGFloat, showsMap: Bool) -> some View {
        HStack(alignment: .top, spacing: 22 * printScale) {
            prints(scale: printScale)

            VStack(alignment: .leading, spacing: 7) {
                if let span = TripText.dateSpan(trip, locale: locale) {
                    dates(span: span)
                }
                Text(TripText.name(trip))
                    .font(PaperType.title)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.bottom, 4)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .stroke(Paper.rule, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                            .frame(height: 1)
                    }
                    .accessibilityIdentifier("trips.card.name.\(trip.id)")
                if !trip.cityNames.isEmpty {
                    Text(trip.cityNames.joined(separator: " → "))
                        .font(.callout)
                        .foregroundStyle(Paper.ink)
                        .lineLimit(2)
                }
                Text(TripText.counts(trip))
                    .font(.caption)
                    .rollingDigits(trip.itemCount)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
                    .accessibilityIdentifier("trips.card.counts.\(trip.id)")
                CompanionFaces(entries: companions)
                    .padding(.top, 1)
                if let memory {
                    Text(memory)
                        .font(PaperType.comment.italic())
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                        .padding(.top, 2)
                }
                switch ChapterBannerQueue.cardOffer(
                    hasJoinOffer: joinOffer != nil,
                    hasNewPhotoOffer: newPhotoOffer != nil
                ) {
                case .joinOffer:
                    if let joinOffer {
                        SharedTripJoinOffer(
                            tripID: trip.id,
                            count: joinOffer.photoIDs.count,
                            onJoin: { actions.joinOwnPhotos(joinOffer) },
                            onDecline: { actions.declineOwnPhotos(joinOffer) }
                        )
                        .padding(.top, 4)
                    }
                case .newPhotoOffer:
                    if let newPhotoOffer {
                        SharedTripJoinOffer(
                            tripID: trip.id,
                            text: String(localized: "\(newPhotoOffer.count) new photos from these days"),
                            identifier: "trips.newPhotos",
                            onJoin: { actions.joinNewPhotos(newPhotoOffer) },
                            onDecline: { actions.declineNewPhotos(newPhotoOffer) }
                        )
                        .padding(.top, 4)
                    }
                case nil:
                    EmptyView()
                }
            }
            .padding(.top, 4)
            // A fixed ideal width lets ViewThatFits judge by the layout, not by how long the name is.
            .frame(minWidth: 210, idealWidth: 230, maxWidth: .infinity, alignment: .leading)

            if showsMap {
                sideView
                    .frame(width: 200, height: 148 * printScale / 0.8)
            }
        }
    }

    @ViewBuilder
    private var sideView: some View {
        if target?.trip != nil {
            TripRouteMap(stops: stops)
        } else {
            switch type {
            case .trip, .businessTrip, .homeVisit, .event:
                TripRouteMap(stops: stops)
            case .celebration:
                ChapterAnniversary(date: trip.startDate ?? .now)
            case .period, .custom:
                ChapterDensityStrip(trip: trip)
            }
        }
    }

    /// The prints. Each is its own choice: one behind comes to the front
    /// as the cover; the one in front opens every photo to pick from.
    @ViewBuilder
    private func prints(scale: CGFloat) -> some View {
        if trip.isUnsorted || !hasPhotosToPick {
            TripPrints(covers: covers, lifted: isHovering, scale: scale, flightID: trip.isUnsorted ? nil : trip.id)
                .frame(width: 262 * scale, height: 186 * scale)
        } else {
            TripPrints(
                covers: covers,
                lifted: isHovering,
                scale: scale,
                tripID: trip.id,
                onFront: { isPickingCover = true },
                onBack: { (item: MediaItem) in actions.setCover(trip.id, item.id) },
                flightID: trip.id
            )
            .frame(width: 262 * scale, height: 186 * scale)
            .popover(isPresented: $isPickingCover, arrowEdge: .trailing) {
                TripCoverPicker(
                    photos: photos(),
                    shortlistIDs: ChapterCoverStore.shortlist(for: trip.id),
                    memoryItemIDs: Set(trip.orderedItems.filter { !$0.memories.isEmpty }.map(\.id)),
                    current: covers.first?.id,
                    canResetToAutomatic: actions.hasManualCover(trip.id),
                    onPick: { item in
                        actions.setCover(trip.id, item.id)
                        isPickingCover = false
                    },
                    onReset: {
                        actions.resetCover(trip.id)
                        isPickingCover = false
                    },
                    onPickWithAI: actions.pickCoverWithAI.map { pick in
                        {
                            await pick(trip)
                            isPickingCover = false
                        }
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func dates(span: String) -> some View {
        let line = HStack(spacing: 6) {
            if type != .trip, let target {
                Label(type.label, systemImage: target.symbol)
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(Paper.accent)
                Text(verbatim: "·")
            }
            Text(TripText.dateLine(span: span, trip: trip))
        }
        .font(.caption)
        .foregroundStyle(Paper.muted)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        // The other person's trip keeps the dates they gave it.
        if let target, !actions.isReceived(trip.id) {
            TripDatesControl(
                startDate: target.startDate,
                endDate: target.endDate,
                photoDates: { trip.orderedItems.compactMap(\.date) },
                identifier: "trips.card.dates.\(trip.id)",
                makePreview: { actions.makePreview(target) },
                onApply: { actions.changeDates(target, $0, $1) }
            ) { line }
        } else {
            line
        }
    }
}

/// Up to three photos as prints with a white border, laid on each other and
/// each turned a little: the cover in front, one peeking out at the top left
/// and one at the bottom right. Hovering the card fans them slightly apart.
/// Given the actions, each print is a button of its own.
struct TripPrints: View {
    let covers: [MediaItem]
    let lifted: Bool
    var scale: CGFloat = 1
    var tripID: String? = nil
    /// The print in front was clicked.
    var onFront: (() -> Void)? = nil
    /// A print behind was clicked.
    var onBack: ((MediaItem) -> Void)? = nil
    /// The chapter these prints open, so its cover can grow out of them.
    var flightID: String? = nil

    private var isInteractive: Bool { onFront != nil }

    /// Where one print lies in the prints' frame, before turning.
    struct Placement: Equatable {
        /// Which of the covers.
        let index: Int
        let rect: CGRect
        let rotation: Double
    }

    /// The white border round each print.
    static let border: CGFloat = 6
    /// The size the prints' photos are read at; the cover starts from it too.
    static let thumbnailSize = (width: 400, height: 320)

    /// Back to front: the prints behind, then the one in front.
    static func placements(count: Int, lifted: Bool, scale: CGFloat) -> [Placement] {
        func place(_ index: Int, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, rotation: Double) -> Placement {
            Placement(index: index, rect: CGRect(x: x * scale, y: y * scale, width: width * scale, height: height * scale), rotation: rotation)
        }
        if count > 2 {
            return [
                place(1, x: lifted ? 1 : 4, y: lifted ? 4 : 6, width: 172, height: 136, rotation: lifted ? -4.5 : -3),
                place(2, x: lifted ? 89 : 86, y: lifted ? 46 : 44, width: 172, height: 136, rotation: lifted ? 4 : 2.5),
                place(0, x: 38, y: lifted ? 18 : 20, width: 186, height: 148, rotation: -1),
            ]
        } else if count > 1 {
            return [
                place(1, x: lifted ? 0 : 4, y: 6, width: 186, height: 150, rotation: lifted ? -4 : -2.5),
                place(0, x: 70, y: lifted ? 22 : 24, width: 192, height: 156, rotation: lifted ? 2.5 : 1.5),
            ]
        } else if count == 1 {
            return [place(0, x: 22, y: 10, width: 214, height: 164, rotation: -1.5)]
        }
        return []
    }

    var body: some View {
        let places: [Placement] = Self.placements(count: covers.count, lifted: lifted, scale: scale)
        ZStack(alignment: .topLeading) {
            if places.isEmpty {
                RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous)
                    .fill(Paper.well)
                    .overlay {
                        Image(systemName: "book.pages")
                            .font(.title2)
                            .foregroundStyle(Paper.muted)
                    }
                    .frame(width: 214 * scale, height: 164 * scale)
                    .offset(x: 22 * scale, y: 10 * scale)
            } else {
                ForEach(places, id: \.index) { (place: Placement) in
                    let item: MediaItem = covers[place.index]
                    let isFront: Bool = place.index == 0
                    clickable(
                        Self.printed(item),
                        help: isFront ? String(localized: "Choose the cover") : String(localized: "Set as cover"),
                        id: isFront ? "front" : (place.index == 1 ? "back" : "back2"),
                        itemID: item.id
                    ) {
                        if isFront { onFront?() } else { onBack?(item) }
                    }
                    .frame(width: place.rect.width, height: place.rect.height)
                    .rotationEffect(.degrees(place.rotation))
                    .offset(x: place.rect.minX, y: place.rect.minY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(TripPrintsFlightOpacity(flightID: flightID))
        .modifier(PrintsPlacementReport(flightID: flightID, covers: covers, lifted: lifted, scale: scale))
        .accessibilityElement(children: isInteractive ? .contain : .ignore)
        .accessibilityHidden(!isInteractive)
        .accessibilityIdentifier(tripID.map { "trips.cover.\($0)" } ?? "")
    }

    /// A print as a button when the card can change its cover; as it is
    /// otherwise.
    @ViewBuilder
    private func clickable(_ print: some View, help: String, id: String, itemID: String, action: @escaping () -> Void) -> some View {
        if isInteractive, let tripID {
            Button(action: action) { print.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help(help)
                .accessibilityLabel(help)
                .accessibilityValue(itemID)
                .accessibilityIdentifier("trips.cover.\(id).\(tripID)")
        } else {
            print
        }
    }

    static func printed(_ item: MediaItem) -> some View {
        ThumbnailView(item: item, width: thumbnailSize.width, height: thumbnailSize.height)
            .clipShape(Rectangle())
            .padding(border)
            .background {
                Rectangle()
                    .fill(Paper.printPaper)
                    .shadow(color: Paper.shadow.opacity(0.10), radius: 1, y: 1)
                    .shadow(color: Paper.shadow.opacity(0.12), radius: 6, y: 3)
            }
    }
}

/// Isolates `flight?.hiddenPrints` observation from `TripPrints.body` so
/// starting or landing a chapter flight never rebuilds the print stack of
/// every visible card on the shelf.
private struct TripPrintsFlightOpacity: ViewModifier {
    let flightID: String?
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    func body(content: Content) -> some View {
        let isFlying: Bool = flightID != nil && flight?.hiddenPrints == flightID
        content.opacity(isFlying ? 0 : 1)
    }
}

/// Tells the chapter flight where a card's prints are, without redrawing
/// anything as the shelf scrolls.
private struct PrintsPlacementReport: ViewModifier {
    let flightID: String?
    let covers: [MediaItem]
    let lifted: Bool
    let scale: CGFloat
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let flightID, let flight {
            content
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { frame in
                    flight.record(prints: frame, of: flightID, covers: covers, lifted: lifted, scale: scale)
                }
                .onChange(of: lifted) { (_: Bool, lifted: Bool) in
                    flight.updateLifted(lifted, of: flightID)
                }
                .onChange(of: covers.map(\.id)) { (_: [String], _: [String]) in
                    flight.updateCovers(covers, of: flightID)
                }
                .onDisappear { flight.forgetPrints(of: flightID) }
        } else {
            content
        }
    }
}

/// Opening a chapter: the shelf steps back (fades and shrinks a little)
/// while the chapter's page rises into place; closing, the page sinks away
/// and the shelf comes forward again.
///
/// The transitions carry no animation of their own: they play only inside
/// the animated change of a chapter click (`withAnimation(Motion.open)` /
/// `Motion.close`). Arriving from the sidebar, or the shelf replacing the
/// blank page once chapters are built, swaps at once, as the design asks
/// for page switches. With their own animation they ran on every such swap
/// and cost about 0.3 s of main-thread work per visit (batch probe 12-05).
enum ChapterMotion {
    /// How far the page travels as it comes and goes.
    static let rise = CGFloat(MotionTiming.chapterBodyRise)

    /// With Reduce Motion: a plain 0.2 s cross-fade, nothing moves. It keeps
    /// its own animation because the chapter clicks then change without one.
    static var fade: AnyTransition {
        AnyTransition.opacity.animation(Motion.fadeIn)
    }

    /// Leaving, the shelf fades and shrinks a little; coming back it only
    /// fades in, so the card the cover flies back onto stays still.
    static var shelf: AnyTransition {
        .asymmetric(insertion: .opacity, removal: AnyTransition.opacity.combined(with: .scale(scale: 0.97)))
    }

    /// Opening from the card: the page fades in and only its body rises
    /// (`ChapterBodyRise`), so the cover stays where the photo lands.
    static var pageUnderCover: AnyTransition {
        .asymmetric(insertion: .opacity, removal: page)
    }

    static var page: AnyTransition {
        AnyTransition.opacity.combined(with: .offset(y: rise))
    }
}

// MARK: - One trip

private struct TripDetailView: View {
    let trip: TimelineTrip
    /// The stored chapter, for changing it; `nil` for photos in no trip.
    let target: ChapterTarget?
    let otherTrips: [TripLink]
    /// Computed off frame 0 in `.task` after `TransitionFreezeGate` settles so
    /// opening a chapter never scans the library synchronously during the flight.
    let loadAround: (() async -> [TripNearbyDay])?
    let itemByID: [String: MediaItem]
    let memories: [CollectionMemory]
    let actions: TripActions
    /// Pre-seeded companions from `TripShelfView` for zero-jump Frame-0 faces.
    var initialCompanions: [PeopleStripEntry] = []
    /// Set when the chapter is a long stay: its outings show between its days.
    var stay: LongStayChapter? = nil
    /// "Long stay" or a frequent place's name, for chapters that are one.
    var kindLabel: (title: String, symbol: String)? = nil
    /// The photo at the top of the page, with the name and dates on it.
    var cover: MediaItem? = nil
    /// Set when the chapter is a place visited again and again: its days are
    /// its visits' days.
    var frequent: FrequentPlaceChapter? = nil
    var onOpenOuting: (String) -> Void = { (_: String) in }
    @Environment(LibraryStore.self) private var store
    @Environment(SelectionModel.self) private var selection
    @Environment(SharingController.self) private var sharing: SharingController?
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?
    @Environment(PhotoStackModel.self) private var stacks: PhotoStackModel?
    @Environment(\.modelContext) private var modelContext
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.translationCoordinator) private var translationCoordinator
    @State private var exportingBook = false
    @State private var showingSlideshow = false
    @State private var filmPanel: FilmPanel?
    @State private var filmSetupPopover = ClampedPopoverState()
    @State private var around: [TripNearbyDay] = []
    @State private var isPickingCover = false
    /// The picker opened from More while the cover is scrolled away.
    @State private var isPickingCoverFromMore = false
    @State private var isRepositioningCover = false
    /// True while `dateHeading` has scrolled into the transparent titlebar strip,
    /// so `trips.dates` never steals clicks from `window.back`.
    @State private var dateHeadingUnderTitleBar = false
    /// Chapter photo-memory replies fetched in one background batch off frame 0 (A-01).
    @State private var commentsByMemoryID: [String: [ChapterCommentSnapshot]] = [:]
    /// Real own and partner face thumbnails for the shared cover badge and memories (A-15, #8).
    @State private var ownFace: FaceObservation?
    @State private var partnerFace: FaceObservation?
    /// Manually pinned chapter epigraph reference from `LocalDecision` (C-10).
    @State private var epigraphRef: String?
    /// Whether the fresh-chapter gentle prompt was dismissed for this chapter (A-06).
    @State private var freshPromptDismissed = false
    /// Bumped when clicking the fresh-chapter prompt to focus the trip memory field.
    @State private var tripMemoryFocusToken = 0
    /// Most recently clicked pill in the long-chapter quick-jump anchor strip (A-05).
    @State private var activeJumpPillID: String?
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    private var canChangeCover: Bool {
        !trip.isUnsorted && cover != nil
    }

    private var hasPhotosToPickCover: Bool {
        trip.hasAtLeastTwoItems(in: itemByID)
    }

    private func coverPickerView() -> AnyView {
        let photos: [MediaItem] = trip.orderedItems.compactMap { itemByID[$0.id] }
        let memoryIDs: Set<String> = Set(trip.orderedItems.filter { !$0.memories.isEmpty }.map(\.id))
        return AnyView(
            TripCoverPicker(
                photos: photos,
                shortlistIDs: ChapterCoverStore.shortlist(for: trip.id),
                memoryItemIDs: memoryIDs,
                current: cover?.id,
                canResetToAutomatic: actions.hasManualCover(trip.id),
                onPick: { item in
                    actions.setCover(trip.id, item.id)
                    isPickingCover = false
                    isPickingCoverFromMore = false
                },
                onReset: {
                    actions.resetCover(trip.id)
                    isPickingCover = false
                    isPickingCoverFromMore = false
                },
                onPickWithAI: actions.pickCoverWithAI.map { pick in
                    {
                        await pick(trip)
                        isPickingCover = false
                        isPickingCoverFromMore = false
                    }
                }
            )
        )
    }

    /// With the cover in view, the picker opens from the cover's own button;
    /// read down the page, it opens in place under More and the page stays
    /// where it was (maple 2026-12-12, item 128).
    private func openCoverPicker() {
        if isRepositioningCover || flight?.coverUnderTitleBar == trip.id {
            isPickingCover = true
        } else {
            isPickingCoverFromMore = true
        }
    }

    private var aroundTaskKey: Int {
        var hasher = Hasher()
        hasher.combine(trip.id)
        hasher.combine(loadAround != nil)
        hasher.combine(store.photoPlaceRevision)
        hasher.combine(store.chapterSourcesRevision)
        return hasher.finalize()
    }

    /// Which days hold whose photos, derived from the already-grouped days and
    /// in-memory `itemByID` only for shared chapters (zero SwiftData relationship
    /// faults or calendar day-key formatting on frame 0 for local chapters).
    private var sharedDaysSummary: (own: Set<String>, othersLast: String?)? {
        guard model != nil, isTogether else { return nil }
        var own = Set<String>()
        var othersLast: String?
        for day in trip.days {
            guard let key = day.memoryKey else { continue }
            for place in day.places {
                for snapshot in place.items {
                    guard let item = itemByID[snapshot.id] else { continue }
                    if SharedTripJoining.isOthers(item) {
                        if othersLast.map({ $0 < key }) ?? true { othersLast = key }
                    } else {
                        own.insert(key)
                    }
                }
            }
        }
        return (own, othersLast)
    }

    /// A day of the chapter, or a trip made from the long stay, in date order.
    private enum Row: Identifiable {
        case day(TimelineDay)
        case outing(LongStayOuting)

        var id: String {
            switch self {
            case let .day(day): return day.id
            case let .outing(outing): return "outing." + outing.id
            }
        }
    }

    /// The days, with a long stay's outings placed before the first day
    /// after they began.
    private var rows: [Row] {
        guard let stay, !stay.outings.isEmpty else { return trip.days.map { (day: TimelineDay) -> Row in .day(day) } }
        var pending: [LongStayOuting] = stay.outings.sorted { (left: LongStayOuting, right: LongStayOuting) -> Bool in
            (left.startDate ?? .distantPast) < (right.startDate ?? .distantPast)
        }
        var rows: [Row] = []
        for day in trip.days {
            if let date = day.date {
                while let next = pending.first, let start = next.startDate, start < date {
                    rows.append(.outing(next))
                    pending.removeFirst()
                }
            }
            rows.append(.day(day))
        }
        rows += pending.map { (outing: LongStayOuting) -> Row in .outing(outing) }
        return rows
    }

    /// For a long stay, each month's days with photos, and its photos and
    /// videos.
    private var monthCounts: [String: (days: Int, media: MediaCounts)] {
        guard stay != nil else { return [:] }
        var counts: [String: (days: Int, media: MediaCounts)] = [:]
        for day in trip.days {
            guard let key = day.memoryKey else { continue }
            let month = String(key.prefix(7))
            let current = counts[month] ?? (days: 0, media: MediaCounts.zero)
            counts[month] = (days: current.days + 1, media: current.media + day.media)
        }
        return counts
    }

    /// "Day 3", counted as the chapter's days are (see `TripText.dayNumbers`).
    private var dayNumbers: [String: Int] {
        TripText.dayNumbers(trip, visits: frequent?.visitDays)
    }

    private var firstDatedDayID: String? { trip.days.first { $0.date != nil }?.id }

    /// The day and place memories (not the trip's own), by the day key they
    /// are written under, in the order `memories` holds them.
    private var memoriesByDay: [String: [CollectionMemory]] {
        var byKey: [String: [CollectionMemory]] = [:]
        for memory in memories where memory.scope != .trip {
            byKey[memory.scopeKey, default: []].append(memory)
        }
        return byKey
    }

    private var model: Trip? { target?.trip }

    /// The day as the page shows it: all of it, or only what passes the filters.
    private static func shown(_ day: TimelineDay, passing: Set<String>?) -> TimelineDay? {
        guard let passing else { return day }
        return day.passing(passing)
    }

    /// Recorded together: shared from this Mac, or by the other person.
    private var isTogether: Bool {
        model != nil && (isReceived || sharing?.isShared(tripID: trip.id) == true)
    }

    /// A trip the other person shared: its photos are theirs to move.
    private var isReceived: Bool { model != nil && actions.isReceived(trip.id) }

    /// A long chapter, like a summer, gets a heading at each new month.
    private var monthStarts: Set<String> { monthStarts(of: trip.days) }

    /// The first shown day of each month: with a filter on, a month whose
    /// first day is filtered out starts at its first day that is left.
    private func monthStarts(of days: [TimelineDay]) -> Set<String> {
        guard trip.datedDayCount > 45 || stay != nil else { return [] }
        var starts: Set<String> = []
        var previous: String?
        for day in days {
            guard let key = day.memoryKey else { continue }
            let month = String(key.prefix(7))
            if month != previous { starts.insert(day.id) }
            previous = month
        }
        return starts
    }

    /// Eligible chapters always show the Film button in the toolbar; before a
    /// relay is linked it opens a lightweight setup popover instead of hiding.
    private var canShowFilmButton: Bool {
        target != nil && !trip.isUnsorted
    }

    /// A chapter of one's own or a shared one can become a film once this
    /// Mac is linked to a film relay (Settings › Chapter Films).
    private var makesFilms: Bool {
        canShowFilmButton && FilmStudio.shared.link != nil
    }

    /// True when `FilmProgressBanner` actually has an active film status, ask,
    /// or problem to display for this chapter (so an empty film banner never
    /// blocks lower-priority single-slot banners in `ChapterBannerQueue`).
    private var hasActiveFilmBanner: Bool {
        guard makesFilms else { return false }
        let director = FilmDirector.shared
        return director.characters.waitingForYes
            || director.characterStage != nil
            || director.asks[FilmDirector.charactersID] != nil
            || director.asks[trip.id] != nil
            || director.stage(for: trip.id) != nil
            || director.problems[trip.id] != nil
            || director.problems[FilmDirector.charactersID] != nil
    }

    private var showsFreshPrompt: Bool {
        guard let target, kindLabel == nil else { return false }
        return ChapterFreshPrompt.shouldShow(
            trip: trip,
            collectionMemories: memories,
            freshnessDate: target.freshnessDate,
            isDismissed: freshPromptDismissed
        )
    }

    private var resolvedEpigraph: ChapterEpigraph? {
        ChapterEpigraphStore.resolve(ref: epigraphRef, trip: trip, collectionMemories: memories)
    }

    private var chapterCommentsKey: Int {
        var hasher = Hasher()
        hasher.combine(trip.id)
        hasher.combine(store.writtenTextRevision)
        return hasher.finalize()
    }

    private var partnerFaceKey: Int {
        var hasher = Hasher()
        hasher.combine(store.relationRevision)
        hasher.combine(store.keyFaceRevision)
        hasher.combine(store.photoFaceRevision)
        return hasher.finalize()
    }

    private func toggleEpigraph(_ ref: String) {
        _ = ChapterEpigraphStore.toggleEpigraph(ref, for: trip.id)
        epigraphRef = ChapterEpigraphStore.epigraphRef(for: trip.id)
    }

    /// The dates, which change when clicked: on the cover, or leading the
    /// page when there is no cover.
    @ViewBuilder
    private func dateHeading(onCover: Bool) -> some View {
        if let span = TripText.dateSpan(trip, locale: locale) {
            let heading = HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(span)
                    .font(onCover ? .callout.weight(.medium) : PaperType.title)
                    .foregroundStyle(onCover ? Color.white.opacity(0.92) : Paper.ink)
                if target != nil, !isReceived {
                    Image(systemName: "calendar")
                        .font(onCover ? .footnote : .callout)
                        .foregroundStyle(onCover ? Color.white.opacity(0.8) : Paper.accent)
                }
            }
            .shadow(color: onCover ? Paper.shadow.opacity(0.45) : .clear, radius: 3, y: 1)
            // The other person's trip keeps the dates they gave it.
            if let target, !isReceived {
                let titleBarClearance: CGFloat = onCover ? max(52, flight?.titleBarHeight ?? 52) : 0
                TripDatesControl(
                    startDate: target.startDate,
                    endDate: target.endDate,
                    photoDates: { trip.orderedItems.compactMap(\.date) },
                    identifier: "trips.dates",
                    makePreview: { actions.makePreview(target) },
                    onApply: { actions.changeDates(target, $0, $1) }
                ) { heading }
                .allowsHitTesting(!dateHeadingUnderTitleBar)
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.frame(in: .scrollView).minY < titleBarClearance
                } action: { under in
                    if dateHeadingUnderTitleBar != under {
                        dateHeadingUnderTitleBar = under
                    }
                }
            } else {
                heading
            }
        }
    }

    private var isPartnerNamedTitle: Bool {
        isReceived || (model?.updatedBy.map { !$0.isEmpty && !AuthorNames.isLocal($0) } ?? false)
    }

    var body: some View {
        #if DEBUG
        let _ = ScrollProbe.count("chapter.page.body")
        #endif
        let chapterGlossary = TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName)
        ScrollViewReader { scrollProxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
            // The card's print in front, grown into the page's cover.
            if let cover {
                TranslatedChapterCover(
                    trip: trip,
                    isPartnerNamedTitle: isPartnerNamedTitle,
                    summary: TripText.summaryLine(trip, visits: frequent?.visitDays),
                    glossary: chapterGlossary,
                    item: cover,
                    shared: isTogether,
                    ownFace: ownFace,
                    partnerFace: partnerFace,
                    myName: myName,
                    partnerName: partnerName,
                    entering: flight?.isEntering(trip.id) ?? false,
                    canChangeCover: canChangeCover,
                    canPickCover: hasPhotosToPickCover,
                    isPickingCover: $isPickingCover,
                    coverPickerContent: coverPickerView,
                    manualFocus: actions.coverFocus(trip.id, cover.id),
                    onSaveFocus: { focus in
                        actions.setCoverFocus(trip.id, cover.id, focus)
                    },
                    onRepositioningChange: { active in
                        isRepositioningCover = active
                    }
                ) {
                    dateHeading(onCover: true)
                }
                // A long stay's outing opens in place of the stay: a new cover.
                .id(trip.id)
            }
            VStack(alignment: .leading, spacing: 0) {
                // Single-slot priority banner queue (B-06): at most 1 banner above a chapter.
                let judged: ChapterJudgeState? = model.flatMap { actions.judged($0.id) }
                let detailSlot = ChapterBannerQueue.detailBanner(
                    hasFilmBanner: hasActiveFilmBanner,
                    showsKindCheck: judged?.showsCheck == true,
                    showsFreshPrompt: showsFreshPrompt
                )
                switch detailSlot {
                case .filmProgress:
                    FilmProgressBanner(chapterID: trip.id, title: TripText.name(trip), panel: $filmPanel) {
                        let container = modelContext.container
                        let trip = self.trip
                        Task { await FilmDirector.shared.retry(trip, container: container) }
                    }
                    .padding(.bottom, 16)
                case .kindCheck:
                    if let model, let judged {
                        ChapterCheckBar(
                            kind: judged.kind,
                            verdict: judged.verdict,
                            choices: judged.choices,
                            onRight: { actions.confirmKind(model) },
                            onChange: { actions.setKind(model, $0) }
                        )
                        .frame(maxWidth: 640, alignment: .leading)
                        .padding(.bottom, 16)
                    }
                case .freshPrompt:
                    ChapterFreshPromptBar(
                        onWrite: { tripMemoryFocusToken += 1 },
                        onDismiss: {
                            ChapterFreshPrompt.dismiss(for: trip.id)
                            freshPromptDismissed = true
                        }
                    )
                    .frame(maxWidth: 640, alignment: .leading)
                    .padding(.bottom, 16)
                case nil:
                    EmptyView()
                }
                if let epigraph = resolvedEpigraph {
                    ChapterEpigraphView(
                        epigraph: epigraph,
                        myName: myName,
                        partnerName: partnerName,
                        partnerFace: partnerFace,
                        onOpenPhoto: epigraph.photoID.map { photoID in { open(photoID) } },
                        onRemove: { toggleEpigraph(epigraph.ref) }
                    )
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(.bottom, 20)
                }
                HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    if let kindLabel {
                        Label(kindLabel.title, systemImage: kindLabel.symbol)
                            .font(.caption)
                            .foregroundStyle(Paper.accent)
                    }
                    // The trip's name is in the title bar and on the cover;
                    // without a cover its dates lead the page.
                    if cover == nil {
                        dateHeading(onCover: false)
                    }
                    HStack(spacing: 8) {
                        // On the cover when there is one.
                        if cover == nil {
                            Text(TripText.summaryLine(trip, visits: frequent?.visitDays))
                                .font(.caption)
                                .rollingDigits(trip.itemCount)
                                .foregroundStyle(Paper.muted)
                                .accessibilityIdentifier("trips.summary")
                        }
                        if let model, let judged {
                            ChapterKindTag(kind: judged.kind, verdict: judged.verdict, action: judged.action, choices: judged.choices) {
                                actions.setKind(model, $0)
                            }
                        }
                    }
                    if !trip.cityNames.isEmpty {
                        Text(trip.cityNames.joined(separator: " → "))
                            .font(.callout)
                            .foregroundStyle(Paper.ink)
                    }
                    // Who is in these photos; a face opens that person's photos.
                    ChapterPeopleRow(itemIDs: trip.itemIDSet, stackSpacing: 10, initialEntries: initialCompanions)
                    if !trip.isUnsorted && kindLabel == nil {
                        TripMemoryLines(
                            scope: .trip,
                            key: trip.id,
                            memories: memories.filter { $0.scope == .trip && $0.scopeKey == trip.id },
                            prompt: String(localized: "Write about these days…"),
                            identifier: "trips.memory.trip",
                            epigraphRef: epigraphRef,
                            onToggleEpigraph: toggleEpigraph,
                            focusRequestToken: tripMemoryFocusToken
                        )
                        .frame(maxWidth: 640, alignment: .leading)
                        .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The route, drawn small; a click opens the large map with
                // this chapter's photos.
                if !trip.routeStops.isEmpty {
                    MapZoomButton {
                        selection.showMap(title: TripText.name(trip), itemIDs: trip.itemIDSet)
                    } label: {
                        TripRouteMap(stops: trip.routeStops)
                            .frame(width: 220, height: 150)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Open the map"))
                    .accessibilityLabel(String(localized: "Open the map"))
                    .accessibilityIdentifier("trips.map")
                }
                }
                .padding(.bottom, 32)

                if makesFilms {
                    FilmPosterRow(chapterID: trip.id, title: TripText.name(trip), panel: $filmPanel)
                        .padding(.bottom, 32)
                }

                // While a filter or search is on, only the photos that pass it.
                let passing: Set<String>? = selection.filteredItemIDs
                let numbers: [String: Int] = dayNumbers
                if let jumpStrip = TripJumpStripAdapter.build(
                    trip: trip,
                    dayNumbers: numbers,
                    passing: passing,
                    locale: locale
                ) {
                    ChapterJumpStripView(
                        strip: jumpStrip,
                        selectedPillID: activeJumpPillID
                    ) { pill in
                        activeJumpPillID = pill.id
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            scrollProxy.scrollTo(pill.targetDayID, anchor: .top)
                        }
                    }
                    .padding(.bottom, 24)
                }

                // One lazy line per heading, journey and block of photos
                // (ChapterReadLines), so a long day is built as it scrolls
                // into view, not all at once.
                LazyVStack(alignment: .leading, spacing: 0) {
                    // Which days hold whose photos, read once for every day's menu.
                    let sharedDays = sharedDaysSummary
                    // Everything each day row looks up, worked out once for
                    // the page, not once per row.
                    let counts = monthCounts
                    let starts: Set<String> = passing.map { (ids: Set<String>) -> Set<String> in
                        monthStarts(of: trip.days.filter { (day: TimelineDay) -> Bool in day.places.contains { $0.items.contains { ids.contains($0.id) } } })
                    } ?? monthStarts
                    let firstDated: String? = firstDatedDayID
                    let dayMemories: [String: [CollectionMemory]] = memoriesByDay
                    let noMatches: Bool = passing.map { trip.itemIDSet.isDisjoint(with: $0) } ?? false
                    if noMatches {
                        PaperEmptyState(
                            symbol: "line.3.horizontal.decrease",
                            title: String(localized: "No matching photos"),
                            message: String(localized: "Try changing your filters.")
                        ) {
                            Button(String(localized: "Clear filters")) {
                                LibraryFilterState.shared.clearFilters()
                            }
                            .accessibilityIdentifier("trips.detail.clearFilters")
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("trips.detail.noMatches")
                    }
                    ChapterReadList(
                        entries: rows.compactMap { (row: Row) -> ChapterReadList.Entry? in
                            switch row {
                            case let .outing(outing):
                                return passing == nil ? .outing(outing) : nil
                            case let .day(whole):
                                guard let day: TimelineDay = Self.shown(whole, passing: passing) else { return nil }
                                let month: ChapterReadList.Month? = starts.contains(day.id) ? day.date.map { (date: Date) -> ChapterReadList.Month in
                                    ChapterReadList.Month(date: date, counts: day.memoryKey.flatMap { (key: String) -> (days: Int, media: MediaCounts)? in counts[String(key.prefix(7))] })
                                } : nil
                                return .day(ChapterReadList.DayEntry(
                                    day: day,
                                    month: month,
                                    number: numbers[day.id],
                                    memories: day.memoryKey.flatMap { (key: String) -> [CollectionMemory]? in dayMemories[key] } ?? [],
                                    actions: dayActions(for: day, sharedDays: sharedDays, firstDatedDayID: firstDated)
                                ))
                            }
                        },
                        leadingSpace: noMatches,
                        itemByID: itemByID,
                        onOpen: open,
                        onOpenOuting: onOpenOuting,
                        currentCoverID: cover?.id,
                        onSetCover: trip.isUnsorted ? nil : { itemID in actions.setCover(trip.id, itemID) },
                        commentsByMemoryID: commentsByMemoryID,
                        partnerFace: partnerFace,
                        epigraphRef: epigraphRef,
                        onToggleEpigraph: trip.isUnsorted ? nil : toggleEpigraph
                    )
                }

                if let target, !around.isEmpty {
                    TripAroundSection(days: around, isTrip: model != nil, itemByID: itemByID) { day in
                        actions.addPhotos(day.itemIDs, target)
                    }
                    .padding(.top, 48)
                }
            }
            .padding(.horizontal, PaperMetrics.screenInset)
            .padding(.top, cover == nil ? PaperMetrics.screenTopInset : 22)
            // design-allow: spacing-scale room under the last day for the notice bar at the bottom
            .padding(.bottom, 80)
            #if DEBUG
            .onAppear { PageProbe.contentReady(token: PageProbe.phaseToken) }
            #endif
            .modifier(ChapterBodyRise(entering: cover != nil && flight?.isEntering(trip.id) == true))
            }
        }
        .scrollDisabled(isRepositioningCover)
        .onChange(of: isRepositioningCover) { _, active in
            if active && isPickingCover {
                isPickingCover = false
            }
        }
        .scrollIndicators(.automatic)
        // The cover starts at the window's top edge, under the title bar.
        .ignoresSafeArea(.container, edges: cover == nil ? [] : .top)
        .background(Paper.canvas)
        // The title bar holds the trip's name; double-click it to rename.
        // While the cover is under it, the name is on the cover instead.
        // Isolated so flipping `coverUnderTitleBar` never re-runs `TripDetailView.body`.
        .modifier(ChapterCoverWindowTitle(
            tripID: trip.id,
            hasCover: cover != nil,
            name: TripText.name(trip),
            compactLine: TripWindowTitle.compactLine(trip, visits: frequent?.visitDays, locale: locale),
            target: target,
            rename: actions.rename
        ))
        // The window's back button returns to the shelf, or to where the
        // chapter was opened from.
        .toolbar {
            if !trip.orderedItems.isEmpty {
                ToolbarItem {
                    ChapterSlideshowToolbarButton { showingSlideshow = true }
                }
            }
            if canShowFilmButton {
                ToolbarItem {
                    FilmToolbarButton(chapterID: trip.id, panel: $filmPanel, setupPopover: filmSetupPopover)
                }
            }
            ToolbarItem {
                LibraryFilterToolbarButton()
            }
            if let model, let sharing, sharing.canOfferSharing {
                ToolbarItem {
                    TripShareButton(tripID: model.id, tripName: TripText.name(trip))
                }
            }
            if let target {
                ToolbarItem {
                    TrailingMenuButton(
                        identifier: "trips.more",
                        help: String(localized: "Merge, make a book or delete"),
                        style: .toolbar
                    ) {
                        if !trip.orderedItems.isEmpty {
                            TrailingMenuItem.action(
                                title: String(localized: "Play Slideshow", table: "Review"),
                                systemImage: "play.fill",
                                identifier: "trips.more.slideshow"
                            ) {
                                showingSlideshow = true
                            }
                            TrailingMenuItem.divider
                        }
                        if !trip.isUnsorted, let organize = actions.organizeChapterWithAI {
                            TrailingMenuItem.action(
                                title: String(localized: "Let AI organize this chapter", table: "Settings"),
                                systemImage: "sparkles",
                                identifier: "trips.more.aiOrganize"
                            ) {
                                organize(trip, model)
                            }
                            TrailingMenuItem.divider
                        }
                        if canChangeCover {
                            if hasPhotosToPickCover {
                                TrailingMenuItem.action(
                                    title: String(localized: "Change Cover…"),
                                    systemImage: "photo",
                                    identifier: "trips.more.changeCover"
                                ) {
                                    openCoverPicker()
                                }
                            }
                            if actions.hasManualCover(trip.id) {
                                TrailingMenuItem.action(
                                    title: String(localized: "Use automatic cover"),
                                    systemImage: "arrow.counterclockwise",
                                    identifier: "trips.more.resetCover"
                                ) {
                                    actions.resetCover(trip.id)
                                }
                            }
                            if hasPhotosToPickCover || actions.hasManualCover(trip.id) {
                                TrailingMenuItem.divider
                            }
                        }
                        TrailingMenuItem.action(
                            title: String(localized: "Make a Memory Book…"),
                            systemImage: "book.closed",
                            identifier: "trips.exportBook"
                        ) {
                            exportingBook = true
                        }
                        TrailingMenuItem.divider
                        if let model, !otherTrips.isEmpty {
                            TrailingMenuItem.sectionHeader(String(localized: "Merge with"))
                            otherTrips.map { other in
                                TrailingMenuItem.action(
                                    title: other.name,
                                    identifier: "trips.merge.\(other.id)"
                                ) {
                                    merge(other, into: model)
                                }
                            }
                        }
                        if let model, isReceived {
                            // Her photos go back to a trip of her own; his stay.
                            TrailingMenuItem.action(
                                title: String(localized: "Take my photos out"),
                                isEnabled: model.items.contains { !SharedTripJoining.isOthers($0) },
                                systemImage: "arrow.uturn.backward",
                                identifier: "trips.takeOut"
                            ) {
                                actions.takeOutOwnPhotos(model)
                            }
                            TrailingMenuItem.divider
                        } else if let model {
                            TrailingMenuItem.action(
                                title: String(localized: "This is not a trip…"),
                                systemImage: "minus.circle",
                                identifier: "trips.nottrip"
                            ) {
                                actions.notTrip(model)
                            }
                            TrailingMenuItem.divider
                        }
                        if isReceived {
                            // Only the person who shared the trip deletes it.
                            TrailingMenuItem.action(
                                title: String(localized: "\(AuthorNames.label(isOwn: false)) shared this chapter; only they can delete it"),
                                isEnabled: false,
                                identifier: "trips.delete"
                            )
                        } else {
                            // The other person's chapter is theirs to delete (issue #28).
                            TrailingMenuItem.action(
                                title: String(localized: "Delete this chapter"),
                                isEnabled: TripWindowTitle.isRenamable(target),
                                isDestructive: true,
                                systemImage: "trash",
                                identifier: "trips.delete"
                            ) {
                                actions.delete(target)
                            }
                        }
                    } label: {
                        Label(String(localized: "More"), systemImage: "ellipsis")
                    }
                    .popover(isPresented: $isPickingCoverFromMore, arrowEdge: .bottom) {
                        coverPickerView()
                    }
                }
            }
        }
        .sheet(isPresented: $exportingBook) {
            MemoryBookSheet(
                trip: trip,
                title: TripText.name(trip),
                startDate: target?.startDate,
                endDate: target?.endDate,
                visits: frequent?.visitDays.visits ?? []
            )
                .modelContext(modelContext)
        }
        .modifier(FilmPanels(trip: trip, title: TripText.name(trip), itemByID: itemByID, panel: $filmPanel, setupPopover: filmSetupPopover))
        .modifier(ChapterSlideshowHost(
            isPresented: $showingSlideshow,
            trip: trip,
            title: TripText.name(trip),
            dateSpan: TripText.dateSpan(trip, locale: locale),
            coverID: cover?.id,
            itemByID: itemByID,
            collectionMemories: memories,
            isTogether: isTogether,
            myName: myName,
            partnerName: partnerName
        ))
        .task(id: trip.id) {
            epigraphRef = ChapterEpigraphStore.epigraphRef(for: trip.id)
            freshPromptDismissed = ChapterFreshPrompt.isDismissed(for: trip.id)
            activeJumpPillID = nil
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            if makesFilms { FilmDirector.shared.follow() }
            if let coordinator = translationCoordinator, coordinator.isAutoTranslateEnabled {
                let items = ChapterTranslationSupport.prewarmItems(
                    trip: trip,
                    memories: memories,
                    isReceived: isPartnerNamedTitle,
                    glossary: chapterGlossary
                )
                if !items.isEmpty { _ = await coordinator.prewarmChapter(items, waitForTransition: false) }
            }
        }
        .task(id: chapterCommentsKey) {
            let memoryIDs = Set(trip.orderedItems.flatMap {
                $0.unmaskedMemories(surface: .chapterRead).map(\.memoryID).filter { !$0.isEmpty }
            })
            guard !memoryIDs.isEmpty else {
                commentsByMemoryID = [:]
                return
            }
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            let container = modelContext.container
            let fetched = await ChapterCommentSnapshot.fetchGrouped(for: memoryIDs, container: container)
            guard !Task.isCancelled else { return }
            commentsByMemoryID = fetched
        }
        .task(id: partnerFaceKey) {
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            async let resolvedOwn = PartnerAvatarResolver.resolve(role: .me, store: store)
            async let resolvedPartner = PartnerAvatarResolver.resolve(role: .partner, store: store)
            let (me, partner) = await (resolvedOwn, resolvedPartner)
            guard !Task.isCancelled else { return }
            ownFace = me
            partnerFace = partner
        }
        .task(id: aroundTaskKey) {
            guard let loadAround else {
                around = []
                return
            }
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            let found = await loadAround()
            guard !Task.isCancelled else { return }
            around = found
        }
        #if DEBUG
        .onAppear {
            PageProbe.shellReady(token: PageProbe.phaseToken)
        }
        #endif
        }
    }

    /// A day can only lose this person's own photos, so a day holding only
    /// the other person's has no menu; a split never leaves the other
    /// person's photos behind.
    private func dayActions(
        for day: TimelineDay,
        sharedDays: (own: Set<String>, othersLast: String?)?,
        firstDatedDayID: String?
    ) -> TripDayActions? {
        guard let target, day.date != nil, let key = day.memoryKey else { return nil }
        if let sharedDays, sharedDays.othersLast != nil || isReceived, !sharedDays.own.contains(key) { return nil }
        let cutsOthers = sharedDays?.othersLast.map { key <= $0 } ?? false
        return TripDayActions(
            remove: { actions.removeDay(key, target) },
            split: day.id == firstDatedDayID || model == nil || isReceived || cutsOthers ? nil : { if let model { actions.split(key, model) } }
        )
    }

    private func merge(_ link: TripLink, into model: Trip) {
        guard let other = try? modelContext.fetch(FetchDescriptor<Trip>()).first(where: { $0.id == link.id }) else { return }
        actions.merge(other, model)
    }

    /// A photo opens in the large viewer, paging through the whole trip.
    private func open(_ itemID: String) {
        selection.select(itemID)
        selection.openViewer(itemID, in: trip.orderedItems.map(\.id))
    }
}

/// What a day inside a trip offers in its menu.
struct TripDayActions {
    let remove: () -> Void
    /// `nil` on the first day, which cannot start a new trip.
    let split: (() -> Void)?
}

/// Adapts a `TimelineTrip` and its localized day numbers into the pure
/// `ChapterJumpStrip` model (`A-05` Option 1).
enum TripJumpStripAdapter {
    static func build(
        trip: TimelineTrip,
        dayNumbers: [String: Int],
        passing: Set<String>? = nil,
        locale: Locale = .current
    ) -> ChapterJumpStrip? {
        let visibleDays: [TimelineDay] = if let passing {
            trip.days.compactMap { $0.passing(passing) }
        } else {
            trip.days
        }
        let inputs: [ChapterJumpStrip.DayInput] = visibleDays.map { day in
            let number = dayNumbers[day.id]
            let dayLabel: String
            if let number {
                dayLabel = String(localized: "Day \(number)")
            } else if let date = day.date {
                dayLabel = date.formatted(.dateTime.month(.abbreviated).day().locale(locale))
            } else {
                dayLabel = String(localized: "Date to add")
            }
            let placeLabels = day.places.compactMap { place in
                ChapterJumpStrip.resolvePlaceLabel(cityName: place.cityName, placeName: place.name)
            }
            return ChapterJumpStrip.DayInput(
                dayID: day.id,
                dayLabel: dayLabel,
                dayNumber: number,
                placeLabels: placeLabels
            )
        }
        return ChapterJumpStrip.build(days: inputs)
    }
}

/// Restrained warm-paper horizontal quick-jump anchor strip shown beneath the
/// chapter hero/route summary on long chapters (`>= 10` days OR `>= 3` cities).
private struct ChapterJumpStripView: View {
    let strip: ChapterJumpStrip
    let selectedPillID: String?
    let onSelect: (ChapterJumpStrip.Pill) -> Void
    @State private var hoveredPillID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                ForEach(strip.pills) { pill in
                    let isSelected = selectedPillID == pill.id
                    let isHovered = hoveredPillID == pill.id
                    Button {
                        onSelect(pill)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            if pill.kind == .city {
                                Image(systemName: "mappin")
                                    .font(.caption)
                                    .foregroundStyle(isSelected ? Paper.accent : Paper.muted)
                            }
                            Text(verbatim: pill.title)
                                .font(pill.kind == .day ? .callout.monospacedDigit() : .callout)
                                .fontWeight(isSelected ? .medium : .regular)
                                .foregroundStyle(isSelected ? Paper.accent : Paper.ink)
                            if let subtitle = pill.subtitle, !subtitle.isEmpty {
                                Text(verbatim: "·")
                                    .font(.caption)
                                    .foregroundStyle(isSelected ? Paper.accent.opacity(0.6) : Paper.muted.opacity(0.7))
                                Text(verbatim: subtitle)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(isSelected ? Paper.accent.opacity(0.85) : Paper.muted)
                            }
                        }
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            isSelected
                                ? Paper.accent.opacity(0.10)
                                : (isHovered ? Paper.wellHover : Paper.raised),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Paper.accent.opacity(isSelected ? 0.28 : 0), lineWidth: 1)
                        )
                        .shadow(color: Paper.shadow.opacity(isSelected ? 0 : 0.04), radius: 1, y: 1)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredPillID = hovering ? pill.id : (hoveredPillID == pill.id ? nil : hoveredPillID)
                    }
                    .accessibilityLabel(pill.displayLabel)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier(pill.accessibilityIdentifier)
                }
            }
            .padding(.vertical, 2)
        }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: hoveredPillID)
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: selectedPillID)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ChapterJumpStrip.stripAccessibilityIdentifier)
    }
}

/// The days just before and after the trip whose photos are in no trip,
/// each with a button to add it.
private struct TripAroundSection: View {
    let days: [TripNearbyDay]
    /// Around a trip: photos in no trip. Around another chapter: photos not in it.
    let isTrip: Bool
    let itemByID: [String: MediaItem]
    let onAdd: (TripNearbyDay) -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(isTrip ? LocalizedStringKey("Around this trip") : LocalizedStringKey("Around this chapter"))
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                Text(isTrip ? LocalizedStringKey("Photos from the days just before and after that are in no trip.") : LocalizedStringKey("Photos from the days just before and after."))
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
            }
            ForEach(days) { day in
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(day.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().locale(locale))
                            .font(.callout)
                            .foregroundStyle(Paper.ink)
                        Text(day.isBefore ? String(localized: "chapter.around.before", defaultValue: "Before") : String(localized: "chapter.around.after", defaultValue: "After"))
                            .font(.caption2)
                            .foregroundStyle(Paper.muted)
                    }
                    .frame(width: 92, alignment: .leading)
                    HStack(spacing: 4) {
                        ForEach(day.itemIDs.prefix(6), id: \.self) { id in
                            if let item = itemByID[id] {
                                ThumbnailView(item: item, width: 44, height: 44)
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous))
                            }
                        }
                        if day.itemIDs.count > 6 {
                            Text(verbatim: "+\(day.itemIDs.count - 6)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Paper.muted)
                                .padding(.leading, 4)
                        }
                    }
                    .accessibilityHidden(true)
                    Spacer(minLength: 8)
                    Button {
                        onAdd(day)
                    } label: {
                        Label(isTrip ? String(localized: "Add to trip") : String(localized: "Add"), systemImage: "plus")
                    }
                    .accessibilityIdentifier("trips.around.add.\(TripAroundSection.key(day.date))")
                }
                .padding(10)
                .background(Paper.well.opacity(0.6), in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            }
        }
        .frame(maxWidth: 720, alignment: .leading)
    }

    static func key(_ date: Date) -> String {
        let parts = Calendar.autoupdatingCurrent.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// One day of a chapter: its heading ("Day 2", or the date), its memory
/// line, then its places and travel.
/// The chapter's days as one flat run of lazy lines (`ChapterReadLines`):
/// a day's heading, each journey, each place's heading and each block of
/// photos is a line of its own, so only what scrolls into view is built.
/// Its body is a `ForEach`, so the lines sit directly in the page's
/// `LazyVStack`.
struct ChapterReadList: View {
    struct Month {
        let date: Date
        let counts: (days: Int, media: MediaCounts)?
    }

    struct DayEntry {
        let day: TimelineDay
        let month: Month?
        let number: Int?
        let memories: [CollectionMemory]
        let actions: TripDayActions?
    }

    enum Entry {
        case outing(LongStayOuting)
        case day(DayEntry)
    }

    let entries: [Entry]
    /// Something (the no-matches note) comes before the first line.
    let leadingSpace: Bool
    let itemByID: [String: MediaItem]
    let onOpen: (String) -> Void
    let onOpenOuting: (String) -> Void
    var currentCoverID: String? = nil
    var onSetCover: ((String) -> Void)? = nil
    var commentsByMemoryID: [String: [ChapterCommentSnapshot]] = [:]
    var partnerFace: FaceObservation? = nil
    var epigraphRef: String? = nil
    var onToggleEpigraph: ((String) -> Void)? = nil
    @Environment(PhotoStackModel.self) private var stacks
    @Environment(\.locale) private var locale

    /// What the lines point back to.
    private struct Plan {
        var lines: [ChapterReadLines.Line] = []
        var days: [String: DayEntry] = [:]
        var outings: [String: LongStayOuting] = [:]
        var places: [String: TimelinePlace] = [:]
        var blocks: [String: [ChapterEditorialLayout.Block]] = [:]
        var travels: [String: TimelineTravel] = [:]
    }

    private static func key(_ dayID: String, _ eventID: String) -> String { dayID + "|" + eventID }

    private var plan: Plan {
        var plan = Plan()
        var rows: [ChapterReadLines.Row] = []
        rows.reserveCapacity(entries.count)
        for entry in entries {
            switch entry {
            case let .outing(outing):
                plan.outings[outing.id] = outing
                rows.append(.outing(id: outing.id))
            case let .day(dayEntry):
                let day = dayEntry.day
                plan.days[day.id] = dayEntry
                let events: [ChapterReadLines.Event] = day.events.map { event in
                    switch event {
                    case let .travel(travel):
                        plan.travels[Self.key(day.id, travel.id)] = travel
                        return .travel(id: travel.id)
                    case let .place(place):
                        let key = Self.key(day.id, place.id)
                        let blocks = TripPlaceBlock.blocks(for: place, stacks: stacks)
                        plan.places[key] = place
                        plan.blocks[key] = blocks
                        return .place(id: place.id, blockIDs: blocks.map(\.id))
                    }
                }
                rows.append(.day(ChapterReadLines.Day(id: day.id, startsMonth: dayEntry.month != nil, events: events)))
            }
        }
        plan.lines = ChapterReadLines.lines(rows, leadingSpace: leadingSpace)
        return plan
    }

    var body: some View {
        let plan = plan
        ForEach(plan.lines) { line in
            lineView(line, plan: plan)
                .padding(.top, line.topPadding)
                // A day's first line has the day's id: the jump strip
                // scrolls to it.
                .id(line.id)
        }
    }

    @ViewBuilder
    private func lineView(_ line: ChapterReadLines.Line, plan: Plan) -> some View {
        switch line.kind {
        case let .outing(id):
            if let outing = plan.outings[id] {
                LongStayOutingLine(outing: outing) { onOpenOuting(outing.id) }
            }
        case let .month(dayID):
            if let month = plan.days[dayID]?.month {
                monthHeading(month)
            }
        case let .dayHeading(dayID):
            if let entry = plan.days[dayID] {
                TripDayHeading(
                    day: entry.day,
                    number: entry.number,
                    memories: entry.memories,
                    dayActions: entry.actions,
                    epigraphRef: epigraphRef,
                    onToggleEpigraph: onToggleEpigraph
                )
            }
        case let .travel(dayID, travelID):
            if let travel = plan.travels[Self.key(dayID, travelID)] {
                TripTravelRow(travel: travel)
            }
        case let .placeHeading(dayID, placeID):
            if let place = plan.places[Self.key(dayID, placeID)] {
                TripPlaceHeading(place: place)
            }
        case let .block(dayID, placeID, index):
            let key = Self.key(dayID, placeID)
            if let blocks = plan.blocks[key], blocks.indices.contains(index) {
                TripPlaceBlock(
                    block: blocks[index],
                    itemByID: itemByID,
                    onOpen: onOpen,
                    currentCoverID: currentCoverID,
                    onSetCover: onSetCover,
                    commentsByMemoryID: commentsByMemoryID,
                    partnerFace: partnerFace,
                    epigraphRef: epigraphRef,
                    onToggleEpigraph: onToggleEpigraph
                )
            }
        }
    }

    /// "October 2026", and for a long stay how much of it has photos.
    private func monthHeading(_ month: Month) -> some View {
        HStack(spacing: 6) {
            Text(month.date, format: .dateTime.month(.wide).year().locale(locale))
                .textCase(.uppercase)
            if let counts = month.counts {
                Text(verbatim: "· \(LongStayText.monthLine(days: counts.days, media: counts.media))")
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(Paper.muted)
    }
}

/// A day's heading on the chapter page: its number and date, its counts and
/// menu, and what was written about it. Its places follow as lines of their
/// own (`ChapterReadList`).
struct TripDayHeading: View {
    let day: TimelineDay
    let number: Int?
    let memories: [CollectionMemory]
    /// Inside a trip: take the day out, or start a new trip from it.
    var dayActions: TripDayActions? = nil
    /// Pinned chapter epigraph reference and toggle callback (C-10).
    var epigraphRef: String? = nil
    var onToggleEpigraph: ((String) -> Void)? = nil
    @Environment(\.locale) private var locale

    var body: some View {
        #if DEBUG
        let _ = ScrollProbe.count("chapter.dayHeading.body")
        #endif
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let number {
                    Text(String(localized: "Day \(number)"))
                        .font(PaperType.title)
                        .foregroundStyle(Paper.ink)
                        .accessibilityIdentifier("trips.day.number.\(day.memoryKey ?? day.id)")
                    if let date = day.date {
                        Text(date, format: .dateTime.weekday(.wide).month(.wide).day().year().locale(locale))
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                    }
                } else if let date = day.date {
                    Text(date, format: .dateTime.weekday(.wide).month(.wide).day().locale(locale))
                        .font(PaperType.title)
                        .foregroundStyle(Paper.ink)
                    Text(date, format: .dateTime.year().locale(locale))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                } else {
                    Text("Date to add")
                        .font(PaperType.title)
                        .foregroundStyle(Paper.muted)
                }
                Spacer()
                Text(TripText.counts(day.media))
                    .font(.caption)
                    .rollingDigits(day.media.photos + day.media.videos)
                    .foregroundStyle(Paper.muted)
                if let dayActions {
                    TrailingMenuButton(
                        identifier: "trips.day.menu.\(day.memoryKey ?? day.id)",
                        accessibilityLabel: String(localized: "Change this day"),
                        help: String(localized: "Change this day"),
                        style: .borderless
                    ) {
                        TrailingMenuItem.action(
                            title: String(localized: "Take this day out of the trip"),
                            action: dayActions.remove
                        )
                        if let split = dayActions.split {
                            TrailingMenuItem.action(
                                title: String(localized: "Start a new trip from this day"),
                                action: split
                            )
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(Paper.muted)
                            .frame(minWidth: 24, minHeight: 22)
                            .contentShape(Rectangle())
                    }
                }
            }

            if let key = day.memoryKey {
                TripMemoryLines(
                    scope: .day,
                    key: key,
                    memories: memories,
                    prompt: String(localized: "Write about this day…"),
                    identifier: "trips.memory.day.\(key)",
                    epigraphRef: epigraphRef,
                    onToggleEpigraph: onToggleEpigraph
                )
                .frame(maxWidth: 640, alignment: .leading)
            }
        }
    }
}

/// A place's heading on the chapter page: its name (which lists its photos
/// in the Library), its town and the time. Its blocks follow as lines of
/// their own (`ChapterReadList`).
struct TripPlaceHeading: View {
    let place: TimelinePlace
    @Environment(SelectionModel.self) private var selection
    @Environment(\.locale) private var locale
    @State private var isHovering = false

    private var placeName: String { place.name ?? String(localized: "Unknown place") }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "mappin")
                .font(.caption)
                .foregroundStyle(Paper.accent)
            // The place's name lists its photos on their own in the Library.
            Button {
                selection.showInLibrary(place.itemIDs, title: placeName)
            } label: {
                Text(placeName)
                    .font(.headline)
                    .foregroundStyle(isHovering ? Paper.accent : Paper.ink)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(isHovering ? Paper.wellHover : Color.clear, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .help(String(localized: "Show these photos in Moments"))
            .accessibilityIdentifier("trips.place.\(place.id)")
            if let city = place.cityName, city != place.name {
                Text(city)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
            }
            Spacer(minLength: 8)
            if let date = place.date {
                Text(date, format: .dateTime.hour().minute().locale(locale))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Paper.muted)
            }
        }
    }
}

/// One block of a place on the chapter page: a photo shown large with its
/// memories, or a grid of photos.
struct TripPlaceBlock: View {
    let block: ChapterEditorialLayout.Block
    let itemByID: [String: MediaItem]
    let onOpen: (String) -> Void
    /// The chapter's current cover photo ID, for the photo context menu.
    var currentCoverID: String? = nil
    /// Sets a photo as the chapter's cover from its context menu.
    var onSetCover: ((String) -> Void)? = nil
    /// Pre-fetched photo-memory replies grouped by `memoryID` (A-01).
    var commentsByMemoryID: [String: [ChapterCommentSnapshot]] = [:]
    /// Real partner face thumbnail for partner-authored memories/replies (A-15).
    var partnerFace: FaceObservation? = nil
    /// Pinned chapter epigraph reference and toggle callback (C-10).
    var epigraphRef: String? = nil
    var onToggleEpigraph: ((String) -> Void)? = nil
    @Environment(SelectionModel.self) private var selection
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    private let columns = [GridItem(.adaptive(minimum: 128, maximum: 200), spacing: 8, alignment: .top)]

    /// The place's blocks: a burst shows once, as a stack with its cover,
    /// and a photo with memories stands on its own between grids.
    static func blocks(for place: TimelinePlace, stacks: PhotoStackModel) -> [ChapterEditorialLayout.Block] {
        let byID = Dictionary(place.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shownItems: [(item: TimelineItemSnapshot, count: Int)] = stacks.collapse(place.items.map(\.id)).compactMap { entry in
            byID[entry.id].map { ($0, entry.isStack ? entry.count : 1) }
        }
        return ChapterEditorialLayout.blocks(
            shownItems: shownItems,
            allPlaceItems: place.items
        ) { itemID in
            stacks.stack(containing: itemID)?.memberIDs ?? [itemID]
        }
    }

    var body: some View {
        #if DEBUG
        let _ = ScrollProbe.count("chapter.placeBlock.body")
        #endif
        switch block {
        case let .featured(entry):
            featuredBlock(entry)
        case let .gallery(entries):
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(entries, id: \.item.id) { shown in
                    photoTile(shown.item, stackCount: shown.count, featured: false)
                }
            }
        }
    }

    /// Magazine editorial Featured block (A-01 Option 1A): larger showcase
    /// photo paired directly with its anchored dual-author serif memories and
    /// inline threaded replies.
    private func featuredBlock(_ entry: ChapterEditorialLayout.FeaturedEntry) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 20) {
                photoTile(entry.item, stackCount: entry.stackCount, featured: true)
                    .frame(width: 320)
                featuredMemoryColumn(entry)
                    .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 12) {
                photoTile(entry.item, stackCount: entry.stackCount, featured: true)
                    .frame(maxWidth: 420)
                featuredMemoryColumn(entry)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .background(Paper.raised, in: shape)
        .shadow(color: Paper.shadow.opacity(0.05), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("trips.featured.\(entry.item.id)")
    }

    private func featuredMemoryColumn(_ entry: ChapterEditorialLayout.FeaturedEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(entry.memories) { memory in
                let refID = memory.memoryID.isEmpty ? memory.id : memory.memoryID
                let ref = ChapterEpigraphStore.photoRef(refID)
                let display = ChapterFeaturedMemoryDisplay.resolve(memory, among: entry.memories)
                let isEpigraph = display.allowsEpigraph && epigraphRef == ref
                let authorLabel = AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName)
                let accent = memory.isOwn ? Paper.accent : Paper.partner
                let threads = display.showsComments
                    ? (commentsByMemoryID[memory.memoryID].map(ChapterCommentThread.threads) ?? [])
                    : []

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 6) {
                        if !memory.isOwn {
                            PartnerAvatarView(face: partnerFace, name: authorLabel, size: 18)
                        }
                        if isEpigraph {
                            Image(systemName: "quote.opening")
                                .font(.caption)
                                .foregroundStyle(accent)
                                .accessibilityHidden(true)
                        }
                        Text(authorLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(accent)
                        Spacer(minLength: 4)
                    }
                    if display.isMasked {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "envelope")
                                .font(.caption)
                                .foregroundStyle(Paper.partner)
                                .inlineIcon()
                                .accessibilityHidden(true)
                            Text(display.text)
                                .font(.caption)
                                .foregroundStyle(Paper.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("trips.featuredMemory.masked.\(refID)")
                    } else if memory.isOwn {
                        Text(display.text)
                            .font(PaperType.memory)
                            .foregroundStyle(Paper.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        TranslatedTextBlock(
                            itemID: refID,
                            text: display.text,
                            author: .partner,
                            glossary: TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName),
                            presentation: .expanded,
                            font: PaperType.memory,
                            foregroundStyle: Paper.ink,
                            accessibilityIDPrefix: "trips.featuredMemory.\(refID)"
                        )
                    }

                    if !threads.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(threads) { thread in
                                inlineCommentRow(thread.root, photoID: entry.item.id)
                                ForEach(thread.replies) { reply in
                                    inlineCommentRow(reply, photoID: entry.item.id)
                                        .padding(.leading, 12)
                                }
                            }
                        }
                        .padding(.top, 2)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(Paper.rule)
                                .frame(width: 2)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { onOpen(entry.item.id) }
                .contextMenu {
                    Button { onOpen(entry.item.id) } label: {
                        Label(String(localized: "Open photo"), systemImage: "photo")
                    }
                    if display.allowsEpigraph, let onToggleEpigraph {
                        Divider()
                        Button {
                            onToggleEpigraph(ref)
                        } label: {
                            Label(
                                isEpigraph
                                    ? String(localized: "Remove Chapter Epigraph")
                                    : String(localized: "Set as Chapter Epigraph"),
                                systemImage: isEpigraph ? "star.slash" : "star"
                            )
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func inlineCommentRow(_ comment: ChapterCommentSnapshot, photoID: String) -> some View {
        ChapterInlineCommentRow(
            comment: comment,
            photoID: photoID,
            partnerFace: partnerFace,
            myName: myName,
            partnerName: partnerName,
            onOpen: onOpen
        )
    }

    static func photoAccessibilityLabel(title: String, kindRaw: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return kindRaw == MediaKind.video.rawValue ? String(localized: "Video") : String(localized: "Photo")
    }

    private func photoTile(_ item: TimelineItemSnapshot, stackCount: Int, featured: Bool) -> some View {
        Button { onOpen(item.id) } label: {
            thumbnail(for: item, stackCount: stackCount, featured: featured)
        }
        .buttonStyle(.plain)
        .help(String(localized: "Open photo"))
        .accessibilityLabel(Self.photoAccessibilityLabel(title: item.title, kindRaw: item.kindRaw))
        .accessibilityIdentifier("trips.photo.\(item.id)")
        // Outside the button, so the count is its own element.
        .overlay(alignment: .bottomTrailing) {
            if stackCount > 1 {
                StackCountBadge(count: stackCount)
                    .accessibilityIdentifier("trips.stack.\(item.id)")
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            Button { onOpen(item.id) } label: {
                Label(String(localized: "Open photo"), systemImage: "photo")
            }
            if let onSetCover {
                Divider()
                if item.id == currentCoverID {
                    Button {} label: {
                        Label(String(localized: "Current cover"), systemImage: "checkmark")
                    }
                    .disabled(true)
                } else {
                    Button { onSetCover(item.id) } label: {
                        Label(String(localized: "Set as cover"), systemImage: "photo.on.rectangle")
                    }
                }
            }
        }
    }

    private func thumbnail(for item: TimelineItemSnapshot, stackCount: Int, featured: Bool) -> some View {
        #if DEBUG
        ScrollProbe.count("chapter.photoTile")
        #endif
        let shape = RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
        let selected = selection.isSelected(item.id)
        let targetWidth = featured ? 640 : 400
        let targetHeight = featured ? 480 : 300
        return Group {
            if let media = itemByID[item.id] {
                ThumbnailView(item: media, width: targetWidth, height: targetHeight)
            } else {
                shape.fill(Paper.well)
            }
        }
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .clipShape(shape)
        // Rows here are close together: thin edges, like the dense Library grid.
        .stackedPaper(stackCount, isCompact: !featured, cornerRadius: PaperRadius.photo)
        .overlay(shape.strokeBorder(Paper.accent.opacity(selected ? 0.85 : 0), lineWidth: 2))
        .overlay(alignment: .bottomLeading) {
            if item.kindRaw == MediaKind.video.rawValue {
                if let durationText = LibraryMediaDurationFormat.text(for: itemByID[item.id]?.duration) {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.caption2)
                        Text(verbatim: durationText)
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Paper.shadow.opacity(0.45), in: Capsule())
                    .padding(6)
                } else {
                    Image(systemName: "video.fill")
                        .font(.caption)
                        .foregroundStyle(.white)
                        .shadow(color: Paper.shadow.opacity(0.35), radius: 2)
                        .padding(6)
                }
            } else if item.kindRaw == MediaKind.live.rawValue {
                Image(systemName: "livephoto")
                    .font(.caption)
                    .foregroundStyle(.white)
                    .shadow(color: Paper.shadow.opacity(0.35), radius: 2)
                    .padding(6)
            }
        }
        .contentShape(shape)
    }
}

struct TripTravelRow: View {
    let travel: TimelineTravel
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "arrow.triangle.swap")
                .foregroundStyle(Paper.accent)
            Text(travel.fromName ?? String(localized: "Unknown place"))
            Image(systemName: "arrow.right")
                .font(.caption2)
                .foregroundStyle(Paper.muted)
            Text(travel.toName ?? String(localized: "Unknown place"))
            Spacer(minLength: 8)
            Text(distanceLabel(travel.distanceMeters))
                .font(.caption.monospacedDigit())
        }
        .font(.caption)
        .foregroundStyle(Paper.muted)
        .paperWell()
        .accessibilityElement(children: .combine)
    }

    private func distanceLabel(_ meters: Double) -> String {
        let formatter = MeasurementFormatter()
        formatter.locale = locale
        formatter.unitStyle = .short
        formatter.unitOptions = .naturalScale
        return formatter.string(from: Measurement(value: meters, unit: UnitLength.meters))
    }
}

/// The trip's dates, shown as the label and changed in a popover: pick a
/// start and an end, see which photos would join or leave, then Apply.
/// Nothing changes until Apply; Escape or clicking away cancels.
private struct TripDatesControl<Content: View>: View {
    let startDate: Date?
    let endDate: Date?
    let photoDates: () -> [Date]
    let identifier: String
    let makePreview: () -> (Date, Date) -> TripEdits.Plan
    let onApply: (Date, Date) -> Void
    @ViewBuilder let label: () -> Content
    @State private var isEditing = false

    var body: some View {
        Button {
            isEditing = true
        } label: {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Change the dates"))
        .accessibilityIdentifier(identifier)
        .popover(isPresented: $isEditing, arrowEdge: .bottom) {
            let dates: [Date] = photoDates()
            TripDatesEditor(
                opened: ChapterDatesDraft.opening(
                    start: startDate,
                    end: endDate,
                    photoDates: dates,
                    today: .now,
                    calendar: .current
                ),
                photoDates: dates,
                makePreview: makePreview,
                onClose: { isEditing = false },
                onApply: onApply
            )
        }
    }
}

/// The popover's pickers. They hold their own dates, made with the popover
/// from the chapter's days, so the first frame already shows those days.
/// (Set from the button instead, the end picker, held to "not before the
/// start", kept showing the moment the page was built, not the chapter's
/// last day.)
private struct TripDatesEditor: View {
    /// The days the popover opened on: Apply stays off until one changes.
    let opened: ChapterDatesDraft
    let photoDates: [Date]
    let makePreview: () -> (Date, Date) -> TripEdits.Plan
    let onClose: () -> Void
    let onApply: (Date, Date) -> Void
    @State private var start: Date
    @State private var end: Date
    /// Made when the popover opens, so the preview follows the pickers cheaply.
    @State private var preview: ((Date, Date) -> TripEdits.Plan)?

    init(
        opened: ChapterDatesDraft,
        photoDates: [Date],
        makePreview: @escaping () -> (Date, Date) -> TripEdits.Plan,
        onClose: @escaping () -> Void,
        onApply: @escaping (Date, Date) -> Void
    ) {
        self.opened = opened
        self.photoDates = photoDates
        self.makePreview = makePreview
        self.onClose = onClose
        self.onApply = onApply
        _start = State(initialValue: opened.start)
        _end = State(initialValue: opened.end)
    }

    private var calendar: Calendar { .current }

    var body: some View {
        let plan = preview?(start, max(start, end)) ?? TripEdits.Plan()
        let elsewhere = plan.elsewhere.values.reduce(0) { $0 + $1.count }
        return VStack(alignment: .leading, spacing: 14) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    PaperFormLabel(String(localized: "Starts"))
                    DatePicker("", selection: $start, displayedComponents: .date)
                        .labelsHidden()
                        .accessibilityIdentifier("trips.dates.start")
                }
                GridRow {
                    PaperFormLabel(String(localized: "Ends"))
                    DatePicker("", selection: $end, in: start..., displayedComponents: .date)
                        .labelsHidden()
                        .accessibilityIdentifier("trips.dates.end")
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                if plan.joining.isEmpty && plan.leaving.isEmpty {
                    Text("No photos change")
                } else {
                    Text(String(localized: "Will add \(plan.joining.count) · will take out \(plan.leaving.count)"))
                }
                if elsewhere > 0 {
                    Text(String(localized: "\(elsewhere) in other chapters stay there"))
                        .foregroundStyle(Paper.muted)
                }
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(Paper.ink)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("trips.dates.preview")
            HStack {
                Button(String(localized: "Use photo dates")) {
                    if let first = photoDates.min(), let last = photoDates.max() {
                        start = first
                        end = last
                    }
                }
                .disabled(photoDates.isEmpty)
                Spacer(minLength: 16)
                Button(String(localized: "Cancel")) { onClose() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("trips.dates.cancel")
                Button(String(localized: "Apply")) {
                    onClose()
                    onApply(start, max(start, end))
                }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(!opened.differs(start: start, end: end, calendar: calendar))
                .accessibilityIdentifier("trips.dates.apply")
            }
        }
        .padding(16)
        .frame(minWidth: 320)
        .onAppear {
            if preview == nil { preview = makePreview() }
        }
    }
}

/// Isolates `flight?.coverUnderTitleBar` observation from `TripDetailView.body`
/// so opening, scrolling past the cover, or closing never re-evaluates the
/// whole chapter detail page.
private struct ChapterCoverWindowTitle: ViewModifier {
    let tripID: String
    let hasCover: Bool
    let name: String
    let compactLine: String?
    let target: ChapterTarget?
    let rename: (ChapterTarget, String) -> Void
    @Environment(ChapterFlight.self) private var flight: ChapterFlight?

    func body(content: Content) -> some View {
        content.modifier(TripWindowTitle(
            name: name,
            compactLine: compactLine,
            onCover: hasCover && flight?.coverUnderTitleBar == tripID,
            target: target,
            rename: rename
        ))
    }
}

/// The window title is the trip's name, editable in place like a document
/// title; photos in no trip get a plain title.
struct TripWindowTitle: ViewModifier {
    let name: String
    /// Under the name once the cover has scrolled away: "Nov 27 – Dec 1 · 5 days".
    let compactLine: String?
    /// The cover is under the title bar: the bar shows no name.
    let onCover: Bool
    let target: ChapterTarget?
    let rename: (ChapterTarget, String) -> Void

    func body(content: Content) -> some View {
        if let target, Self.isRenamable(target) {
            content.navigationTitle(Binding(
                get: { onCover ? Self.blank : name },
                set: { (new: String) in if !onCover, !new.trimmingCharacters(in: .whitespaces).isEmpty { rename(target, new) } }
            ))
            .navigationSubtitle(subtitle)
        } else {
            content.navigationTitle(onCover ? Self.blank : name)
                .navigationSubtitle(subtitle)
        }
    }

    /// No title over the cover. An empty one would show the window's own
    /// ("Moments"), so it is a space.
    static let blank = " "

    private var subtitle: String {
        if onCover { return "" }
        if let target, !Self.isRenamable(target) { return Self.subtitle(for: target) }
        return compactLine ?? Self.subtitle(for: target)
    }

    /// The dates and the days, counted as the page counts them: a place
    /// visited again and again counts its visits' days.
    static func compactLine(_ trip: TimelineTrip, visits: VisitDays? = nil, locale: Locale) -> String? {
        guard let span = TripText.dateSpan(trip, locale: locale) else { return nil }
        guard let visits else { return TripText.dateLine(span: span, trip: trip) }
        return visits.count > 0 ? "\(span) · \(TripText.words(.days(visits.count)))" : span
    }

    /// A chapter the other person made is theirs to rename (issue #28).
    static func isRenamable(_ target: ChapterTarget) -> Bool {
        if case let .group(group) = target { return UserGroupRuleEngine.canEdit(group) }
        return true
    }

    /// Under the title: the kind of chapter, or, on the other person's
    /// chapter, that only they can rename it.
    static func subtitle(for target: ChapterTarget?) -> String {
        guard let target else { return String(localized: "Chapters") }
        guard isRenamable(target) else {
            return String(localized: "\(AuthorNames.label(isOwn: false)) made this chapter; only they can rename it")
        }
        return target.type.label
    }
}

/// A trip a Timeline day belongs to.
struct TripLink: Identifiable, Hashable {
    let id: String
    let name: String
}

// MARK: - Text

enum TripText {
    static func name(_ trip: TimelineTrip) -> String {
        if trip.isUnsorted || trip.name == "Unsorted memories" { return String(localized: "Not in a chapter") }
        return trip.name
    }

    /// The chapter's days on the calendar (see `TimelineTrip.chapterDays`).
    static func days(_ trip: TimelineTrip, calendar: Calendar = .current) -> ChapterDays? {
        trip.chapterDays(calendar: calendar)
    }

    /// A stored chapter's days, for a page without the chapter as the
    /// Chapters page laid it out: the first and last of its shown photos'
    /// own days, widened by its dates (see `ChapterDays`).
    static func days(_ trip: Trip, calendar: Calendar = .current) -> ChapterDays? {
        let keys: [String] = trip.items.compactMap { (item: MediaItem) -> String? in
            Trip.isShown(item) ? PhotoNoteDay.key(for: item) : nil
        }
        let photoDays: [Date] = [keys.min(), keys.max()].compactMap { (key: String?) -> Date? in
            key.flatMap { (day: String) -> Date? in TripEdits.dayStart(day, calendar: calendar) }
        }
        return ChapterDays(start: trip.startDate, end: trip.endDate, photoDays: photoDays, calendar: calendar)
    }

    /// "February 1 – 7, 2000", written as every page writes a run of days
    /// (see `ChapterDateRange`).
    static func dateSpan(_ trip: TimelineTrip, locale: Locale) -> String? {
        guard let days = days(trip) else { return nil }
        return ChapterDateRange.text(days, locale: locale)
    }

    /// "February 1 – 7, 2000 · 7 days"
    static func dateLine(span: String, trip: TimelineTrip) -> String {
        guard let days = days(trip) else { return span }
        return "\(span) · \(words(.days(days.count)))"
    }

    /// The chapter's days, places, photos and videos (see `ChapterSummary`).
    /// A place visited again and again counts only its visits' days, as its
    /// card does.
    static func summary(_ trip: TimelineTrip, visits: VisitDays? = nil) -> ChapterSummary {
        ChapterSummary(days: visits?.count ?? days(trip)?.count ?? 0, places: trip.placeCount, media: trip.media)
    }

    /// "7 days · 1 place · 13 photos · 2 videos", for the chapter page.
    static func summaryLine(_ trip: TimelineTrip, visits: VisitDays? = nil) -> String {
        line(summary(trip, visits: visits).parts)
    }

    /// Each day's number on the chapter page, by the day's id: calendar days
    /// from the chapter's first day, as its day count counts them (with
    /// photos on the 1st and the 3rd, the 3rd is day 3); for a place visited
    /// again and again, on through its visits' days only.
    static func dayNumbers(_ trip: TimelineTrip, visits: VisitDays? = nil, calendar: Calendar = .current) -> [String: Int] {
        let chapter: ChapterDays? = visits == nil ? days(trip, calendar: calendar) : nil
        var numbers: [String: Int] = [:]
        for day in trip.days {
            guard let date = day.date else { continue }
            if let visits {
                numbers[day.id] = visits.number(of: date)
            } else if let chapter {
                numbers[day.id] = chapter.number(of: date)
            }
        }
        return numbers
    }

    /// "13 photos · 2 videos"; videos only when there are any, photos only
    /// when there are any or nothing else.
    static func counts(_ trip: TimelineTrip) -> String {
        counts(trip.media)
    }

    static func counts(_ media: MediaCounts) -> String {
        line(ChapterSummary.mediaParts(media))
    }

    /// The parts in words, joined with " · ".
    static func line(_ parts: [ChapterSummary.Part]) -> String {
        parts.map(words).joined(separator: " · ")
    }

    static func words(_ part: ChapterSummary.Part) -> String {
        switch part {
        case let .days(count): return String(localized: "\(count) days")
        case let .places(count): return String(localized: "\(count) places")
        case let .photos(count): return String(localized: "\(count) photos")
        case let .videos(count): return String(localized: "\(count) videos")
        }
    }
}

// MARK: - Single-Slot Chapter Banner Queue (B-06)

/// Enforces at most one banner at a time on the Chapters shelf, on each
/// chapter card, and at the top of a chapter detail page.
enum ChapterBannerQueue {
    enum ShelfBannerSlot: Equatable {
        case newPlace
        case judgeProgress
        case judgeMiss
        case chapterQuestions
        case shareSuggestion
    }

    enum DetailBannerSlot: Equatable {
        case filmProgress
        case kindCheck
        case freshPrompt
    }

    enum CardOfferSlot: Equatable {
        case joinOffer
        case newPhotoOffer
    }

    static func shelfBanner(
        hasNewPlace: Bool,
        isJudgeRunning: Bool,
        hasJudgeMisses: Bool,
        hasChapterQuestions: Bool,
        hasShareSuggestion: Bool = false
    ) -> ShelfBannerSlot? {
        if hasNewPlace { return .newPlace }
        if isJudgeRunning { return .judgeProgress }
        if hasJudgeMisses { return .judgeMiss }
        if hasChapterQuestions { return .chapterQuestions }
        if hasShareSuggestion { return .shareSuggestion }
        return nil
    }

    static func detailBanner(
        hasFilmBanner: Bool,
        showsKindCheck: Bool,
        showsFreshPrompt: Bool
    ) -> DetailBannerSlot? {
        if hasFilmBanner { return .filmProgress }
        if showsKindCheck { return .kindCheck }
        if showsFreshPrompt { return .freshPrompt }
        return nil
    }

    static func cardOffer(
        hasJoinOffer: Bool,
        hasNewPhotoOffer: Bool
    ) -> CardOfferSlot? {
        if hasJoinOffer { return .joinOffer }
        if hasNewPhotoOffer { return .newPhotoOffer }
        return nil
    }
}

// MARK: - Fresh-Chapter Gentle Prompt (A-06)

enum ChapterFreshPrompt {
    static let keyPrefix = "moments.trip.freshPromptDismissed."
    static let createdFreshWindowDays: TimeInterval = 14 * 86_400
    static let recentTripWindowDays: TimeInterval = 30 * 86_400

    static func key(for tripID: String) -> String {
        keyPrefix + tripID
    }

    static func isDismissed(for tripID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> Bool {
        defaults.bool(forKey: key(for: tripID))
    }

    static func dismiss(for tripID: String, defaults: any DecisionStore = LibraryDecisions.shared) {
        defaults.set(true, forKey: key(for: tripID))
    }

    static func hasWrittenMemories(trip: TimelineTrip, collectionMemories: [CollectionMemory]) -> Bool {
        let dayKeys = Set(trip.days.compactMap(\.memoryKey))
        let hasCollectionMemory = collectionMemories.contains { memory in
            let nonEmpty = !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard nonEmpty else { return false }
            if memory.scope == .trip { return memory.scopeKey == trip.id }
            return dayKeys.contains(memory.scopeKey)
        }
        if hasCollectionMemory { return true }
        return trip.orderedItems.contains { item in
            item.memories.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
    }

    static func shouldShow(
        trip: TimelineTrip,
        collectionMemories: [CollectionMemory],
        freshnessDate: Date?,
        isDismissed: Bool,
        now: Date = .now
    ) -> Bool {
        guard !trip.isUnsorted, !isDismissed else { return false }
        guard !hasWrittenMemories(trip: trip, collectionMemories: collectionMemories) else { return false }
        let createdRecently = freshnessDate.map { now.timeIntervalSince($0) <= createdFreshWindowDays } ?? false
        let happenedRecently = (trip.endDate ?? trip.startDate).map { now.timeIntervalSince($0) <= recentTripWindowDays } ?? false
        return createdRecently || happenedRecently
    }
}

private struct ChapterFreshPromptBar: View {
    let onWrite: () -> Void
    let onDismiss: () -> Void
    @State private var isHoveringWrite = false
    @State private var isHoveringDismiss = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onWrite) {
                HStack(spacing: 8) {
                    Image(systemName: "pencil.line")
                        .font(.callout)
                        .foregroundStyle(Paper.accent)
                    Text(String(localized: "Write a few words while it’s fresh…"))
                        .font(PaperType.comment)
                        .foregroundStyle(Paper.ink)
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(isHoveringWrite ? Paper.wellHover : Color.clear, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringWrite = $0 }
            .accessibilityIdentifier("trips.freshPrompt.write")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(isHoveringDismiss ? Paper.ink : Paper.muted)
                    .frame(width: 24, height: 24)
                    .background(isHoveringDismiss ? Paper.wellHover : Color.clear, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringDismiss = $0 }
            .help(String(localized: "Dismiss"))
            .accessibilityLabel(String(localized: "Dismiss"))
            .accessibilityIdentifier("trips.freshPrompt.dismiss")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .shadow(color: Paper.shadow.opacity(0.05), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("trips.freshPrompt")
    }
}

// MARK: - Manual Starred Chapter Epigraph Pull-Quote (C-10)

struct ChapterEpigraph: Equatable {
    let ref: String
    let text: String
    let isOwn: Bool
    let photoID: String?
}

/// Persists the single manually starred epigraph per chapter via `LocalDecision`
/// (`moments.trip.epigraph.<tripID>`). Never auto-extracts quotes.
enum ChapterEpigraphStore {
    static let keyPrefix = "moments.trip.epigraph."

    static func key(for tripID: String) -> String {
        keyPrefix + tripID
    }

    static func collectionRef(_ memoryID: String) -> String {
        "collection:\(memoryID)"
    }

    static func photoRef(_ memoryID: String) -> String {
        "photo:\(memoryID)"
    }

    static func epigraphRef(for tripID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> String? {
        guard let raw = defaults.string(forKey: key(for: tripID))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    static func setEpigraph(_ ref: String?, for tripID: String, defaults: any DecisionStore = LibraryDecisions.shared) {
        let storageKey = key(for: tripID)
        if let ref = ref?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty {
            defaults.set(ref, forKey: storageKey)
        } else {
            defaults.removeObject(forKey: storageKey)
        }
    }

    @discardableResult
    static func toggleEpigraph(_ ref: String, for tripID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> Bool {
        if epigraphRef(for: tripID, defaults: defaults) == ref {
            setEpigraph(nil, for: tripID, defaults: defaults)
            return false
        }
        setEpigraph(ref, for: tripID, defaults: defaults)
        return true
    }

    /// Resolves ONLY an explicitly pinned memory reference; returns `nil` when
    /// nothing is pinned or the referenced memory no longer exists.
    static func resolve(
        ref: String?,
        trip: TimelineTrip,
        collectionMemories: [CollectionMemory],
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> ChapterEpigraph? {
        guard let ref, !ref.isEmpty else { return nil }
        if ref.hasPrefix("collection:") {
            let targetID = String(ref.dropFirst("collection:".count))
            let dayKeys = Set(trip.days.compactMap(\.memoryKey))
            guard let memory = collectionMemories.first(where: { candidate in
                candidate.id == targetID
                    && (candidate.scope == .trip ? candidate.scopeKey == trip.id : dayKeys.contains(candidate.scopeKey))
            }) else { return nil }
            let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ChapterEpigraph(
                ref: ref,
                text: trimmed,
                isOwn: AuthorNames.isLocal(memory.authorAccountID),
                photoID: nil
            )
        }
        if ref.hasPrefix("photo:") {
            let targetID = String(ref.dropFirst("photo:".count))
            for item in trip.orderedItems {
                for snippet in item.memories where (snippet.memoryID.isEmpty ? snippet.id : snippet.memoryID) == targetID {
                    guard !item.isMasked(snippet, surface: .chapterRead, enabled: ritualsEnabled) else { return nil }
                    let trimmed = snippet.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    return ChapterEpigraph(
                        ref: ref,
                        text: trimmed,
                        isOwn: snippet.isOwn,
                        photoID: item.id
                    )
                }
            }
        }
        return nil
    }
}

private struct ChapterEpigraphView: View {
    let epigraph: ChapterEpigraph
    let myName: String
    let partnerName: String
    let partnerFace: FaceObservation?
    let onOpenPhoto: (() -> Void)?
    let onRemove: () -> Void

    var body: some View {
        let accent = epigraph.isOwn ? Paper.accent : Paper.partner
        let author = AuthorNames.label(isOwn: epigraph.isOwn, myName: myName, partnerName: partnerName)
        HStack(alignment: .top, spacing: 14) {
            Rectangle()
                .fill(accent.opacity(0.65))
                .frame(width: 2)
                .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 6) {
                    Text(verbatim: "“")
                        .font(PaperType.title)
                        .foregroundStyle(accent.opacity(0.5))
                        .accessibilityHidden(true)
                    Text(epigraph.text)
                        .font(PaperType.title.italic())
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    if !epigraph.isOwn {
                        PartnerAvatarView(face: partnerFace, name: author, size: 16)
                    }
                    Text(verbatim: "— \(author)")
                        .font(.caption)
                        .foregroundStyle(accent)
                }
                .padding(.leading, 16)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .shadow(color: Paper.shadow.opacity(0.05), radius: 8, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .onTapGesture { onOpenPhoto?() }
        .contextMenu {
            if let onOpenPhoto {
                Button(action: onOpenPhoto) {
                    Label(String(localized: "Open photo"), systemImage: "photo")
                }
                Divider()
            }
            Button(action: onRemove) {
                Label(String(localized: "Remove Chapter Epigraph"), systemImage: "star.slash")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("trips.epigraph")
    }
}

// MARK: - Editorial Featured Blocks & Threaded Replies (A-01 Option 1A)

struct ChapterCommentSnapshot: Identifiable, Equatable, Sendable {
    let id: String
    let memoryID: String
    let parentCommentID: String?
    let text: String
    let isOwn: Bool
    let createdAt: Date

    nonisolated static func fetchGrouped(
        for memoryIDs: Set<String>,
        container: ModelContainer
    ) async -> [String: [ChapterCommentSnapshot]] {
        guard !memoryIDs.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            let context = ModelContext(container)
            let rows = (try? context.fetch(FetchDescriptor<Comment>())) ?? []
            var grouped: [String: [ChapterCommentSnapshot]] = [:]
            for row in rows where memoryIDs.contains(row.memoryID) {
                let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                grouped[row.memoryID, default: []].append(ChapterCommentSnapshot(
                    id: row.id,
                    memoryID: row.memoryID,
                    parentCommentID: row.parentCommentID,
                    text: trimmed,
                    isOwn: AuthorNames.isLocal(row.authorAccountID),
                    createdAt: row.createdAt
                ))
            }
            return grouped
        }.value
    }
}

struct ChapterCommentThread: Identifiable, Equatable {
    let root: ChapterCommentSnapshot
    let replies: [ChapterCommentSnapshot]
    var id: String { root.id }

    static func threads(_ comments: [ChapterCommentSnapshot]) -> [ChapterCommentThread] {
        let byID = Dictionary(comments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func rootID(of comment: ChapterCommentSnapshot) -> String {
            var current = comment
            var seen: Set<String> = [comment.id]
            while let parentID = current.parentCommentID, let parent = byID[parentID], seen.insert(parentID).inserted {
                current = parent
            }
            return current.id
        }
        let ordered = comments.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        var replies: [String: [ChapterCommentSnapshot]] = [:]
        var roots: [ChapterCommentSnapshot] = []
        for comment in ordered {
            let root = rootID(of: comment)
            if root == comment.id {
                roots.append(comment)
            } else {
                replies[root, default: []].append(comment)
            }
        }
        return roots.map { ChapterCommentThread(root: $0, replies: replies[$0.id] ?? []) }
    }
}

/// Resolved display state for one photo memory in `TripsScreen.featuredMemoryColumn`,
/// backed by `BlindBoxVisibility` (`BlindBoxRules`) on `.chapterRead`.
struct ChapterFeaturedMemoryDisplay: Equatable, Sendable {
    let isMasked: Bool
    let text: String
    let showsComments: Bool
    let allowsEpigraph: Bool

    static func resolve(
        _ memory: TimelineMemorySnippet,
        among siblings: [TimelineMemorySnippet],
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> ChapterFeaturedMemoryDisplay {
        if BlindBoxVisibility.shouldMask(
            memory,
            among: siblings,
            surface: .chapterRead,
            enabled: ritualsEnabled
        ) {
            return ChapterFeaturedMemoryDisplay(
                isMasked: true,
                text: BlindBoxVisibility.sealedPartnerPlaceholder,
                showsComments: false,
                allowsEpigraph: false
            )
        }
        return ChapterFeaturedMemoryDisplay(
            isMasked: false,
            text: memory.text,
            showsComments: true,
            allowsEpigraph: true
        )
    }
}

/// Splits a place's photos into editorial runs: photos with authored memories
/// promote to Featured blocks, while unwritten photos stay in compact gallery rows.
enum ChapterEditorialLayout {
    struct FeaturedEntry: Identifiable, Equatable {
        let item: TimelineItemSnapshot
        let stackCount: Int
        let memories: [TimelineMemorySnippet]
        var id: String { item.id }
    }

    struct GalleryItem: Identifiable, Equatable {
        let item: TimelineItemSnapshot
        let count: Int
        var id: String { item.id }
    }

    enum Block: Identifiable, Equatable {
        case featured(FeaturedEntry)
        case gallery([GalleryItem])

        var id: String {
            switch self {
            case let .featured(entry): return "featured.\(entry.id)"
            case let .gallery(items): return "gallery.\(items.first?.id ?? "")"
            }
        }
    }

    static func blocks(
        shownItems: [(item: TimelineItemSnapshot, count: Int)],
        allPlaceItems: [TimelineItemSnapshot],
        stackMembers: (String) -> [String] = { [$0] }
    ) -> [Block] {
        let placeByID = Dictionary(allPlaceItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [Block] = []
        var pendingGallery: [GalleryItem] = []

        func flushGallery() {
            guard !pendingGallery.isEmpty else { return }
            result.append(.gallery(pendingGallery))
            pendingGallery = []
        }

        for shown in shownItems {
            let memberIDs = shown.count > 1 ? stackMembers(shown.item.id) : [shown.item.id]
            var seenMemoryKeys = Set<String>()
            var authoredMemories: [TimelineMemorySnippet] = []
            for memberID in memberIDs {
                let candidate = placeByID[memberID] ?? (memberID == shown.item.id ? shown.item : nil)
                guard let candidate else { continue }
                for snippet in candidate.memories {
                    let trimmed = snippet.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let dedupKey = snippet.memoryID.isEmpty ? snippet.id : snippet.memoryID
                    if seenMemoryKeys.insert(dedupKey).inserted {
                        authoredMemories.append(snippet)
                    }
                }
            }
            if !authoredMemories.isEmpty {
                flushGallery()
                result.append(.featured(FeaturedEntry(
                    item: shown.item,
                    stackCount: shown.count,
                    memories: authoredMemories
                )))
            } else {
                pendingGallery.append(GalleryItem(item: shown.item, count: shown.count))
            }
        }
        flushGallery()
        return result
    }
}
