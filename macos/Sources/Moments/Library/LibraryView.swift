import AppKit
import MomentsCore
import Foundation
import SwiftUI
import SwiftData
import QuartzCore

private enum LibraryScrollTarget {
    static func section(_ id: String) -> String { "section:\(id)" }
    static func item(_ id: String) -> String { "item:\(id)" }
}

#if DEBUG
/// The part names and values `groupingKey` was last built from, so the probe
/// can say which input moved. Main-actor only: it is read and written from the
/// library's `.task`.
@MainActor
private enum LibraryRegroupProbe {
    static var last: [String: Int] = [:]
    /// The parts of the last pass that started, finished or not.
    static var lastStarted: [String: Int] = [:]
    /// Set by each body evaluation and cleared by a block queued on the main
    /// queue at the same time: still set when the regroup task starts, the
    /// task was started inside that update, before the queue ran again.
    static var bodyUpdatePending = false

    static func noteBody() {
        bodyUpdatePending = true
        DispatchQueue.main.async { bodyUpdatePending = false }
    }
}

/// What the Library page's body read differently from its last evaluation,
/// so the page probe can say what made SwiftUI ask for it again ("nothing
/// tracked moved": a query fetched again with the same rows, or a parent).
/// Only values the body reads anyway, so counting adds no dependency.
@MainActor
private enum LibraryBodyProbe {
    static var last: [String: Int] = [:]

    static func note(_ parts: [(String, Int)]) {
        var moved: [String] = []
        for part in parts where last[part.0] != part.1 { moved.append(part.0) }
        for part in parts { last[part.0] = part.1 }
        let cause: String = moved.isEmpty ? "nothing tracked moved" : moved.joined(separator: " + ")
        PageProbe.tally("body: library page (" + cause + ")")
    }
}

#endif

/// Each trip's shown name by id (the first trip with an id wins, as before),
/// and a key over every trip's id, name and own name, in id order.
struct LibraryTripNames: Equatable {
    let key: Int
    let names: [String: String]
    let realNames: [String: String]

    @MainActor
    init(trips: [Trip]) {
        _ = PrivateChapterNameStore.shared.revision
        let sharing = SharingController.current
        var hasher = Hasher()
        var names: [String: String] = [:]
        var realNames: [String: String] = [:]
        names.reserveCapacity(trips.count)
        realNames.reserveCapacity(trips.count)
        for trip in trips {
            let shown = PrivateChapterNamePolicy.displayTitle(for: trip, sharing: sharing)
            hasher.combine(trip.id)
            hasher.combine(trip.name)
            hasher.combine(trip.overrideName)
            hasher.combine(shown)
            if names[trip.id] == nil {
                names[trip.id] = shown
                realNames[trip.id] = trip.effectiveName
            }
        }
        key = hasher.finalize()
        self.names = names
        self.realNames = realNames
    }

    /// Every trip in id order, as `LibraryRowsWatcher`'s query holds them.
    @MainActor
    static func trips(in context: ModelContext) -> [Trip] {
        (try? context.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\Trip.id)]))) ?? []
    }
}

/// Rows the Library reads, in its queries' order, with a key over the
/// fields it reads from them. Two are equal when their keys are and they
/// hold the same models: a row deleted and put back (an undo) is a new model
/// with the same fields, and the deleted one must not be kept.
struct LibraryKeyedRows<Row: PersistentModel>: Equatable {
    let key: Int
    let rows: [Row]

    static func == (left: LibraryKeyedRows<Row>, right: LibraryKeyedRows<Row>) -> Bool {
        left.key == right.key && left.rows.count == right.rows.count
            && zip(left.rows, right.rows).allSatisfy { (pair: (Row, Row)) -> Bool in pair.0 === pair.1 }
    }
}

extension LibraryKeyedRows where Row == CollectionMemory {
    /// Day and trip memories: the ones each section shows are matched again
    /// when one is added, removed, moved or edited.
    @MainActor
    init(sectionMemories memories: [CollectionMemory]) {
        var hasher = Hasher()
        hasher.combine(memories.count)
        for memory in memories {
            hasher.combine(memory.id)
            hasher.combine(memory.scopeKey)
            hasher.combine(memory.updatedAt)
        }
        self.init(key: hasher.finalize(), rows: memories)
    }

    /// Every day and trip memory, oldest first, as the watcher's query.
    /// Memories written in the same instant may come in another order than
    /// the query's; their key then moves once at the watcher's first write,
    /// which only matches the sections' memories again.
    @MainActor
    static func sectionMemories(in context: ModelContext) -> LibraryKeyedRows<CollectionMemory> {
        let memories: [CollectionMemory] = (try? context.fetch(FetchDescriptor<CollectionMemory>(sortBy: [SortDescriptor(\CollectionMemory.createdAt)]))) ?? []
        return LibraryKeyedRows<CollectionMemory>(sectionMemories: memories)
    }
}

extension LibraryKeyedRows where Row == UserGroup {
    /// What someone changed about bursts (covers, unstacked, photos taken
    /// out): bursts fold again when one changes.
    @MainActor
    init(stackRecords records: [UserGroup]) {
        var hasher = Hasher()
        for record in records {
            hasher.combine(record.id)
            hasher.combine(record.rulesData)
        }
        self.init(key: hasher.finalize(), rows: records)
    }

    /// Every stack record, as the watcher's query.
    @MainActor
    static func stackRecords(in context: ModelContext) -> LibraryKeyedRows<UserGroup> {
        let records: [UserGroup] = (try? context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate<UserGroup> { $0.kindRaw == "stack" }, sortBy: [SortDescriptor(\UserGroup.id)]))) ?? []
        return LibraryKeyedRows<UserGroup>(stackRecords: records)
    }
}

extension LibraryKeyedRows where Row == Person {
    /// People rows for search indexing, kept in `LibraryRowsWatcher` so
    /// saving a person never triggers a full `LibraryView` body refresh.
    @MainActor
    init(people: [Person]) {
        var hasher = Hasher()
        hasher.combine(people.count)
        for person in people {
            hasher.combine(person.id)
            hasher.combine(person.name)
            hasher.combine(person.hidden)
        }
        self.init(key: hasher.finalize(), rows: people)
    }

    @MainActor
    static func people(in context: ModelContext) -> LibraryKeyedRows<Person> {
        let rows: [Person] = (try? context.fetch(FetchDescriptor<Person>(sortBy: [SortDescriptor(\Person.name)]))) ?? []
        return LibraryKeyedRows<Person>(people: rows)
    }
}

extension LibraryKeyedRows where Row == PlaceNote {
    /// Place notes shown under photo rows, kept in `LibraryRowsWatcher`.
    @MainActor
    init(placeNotes notes: [PlaceNote]) {
        var hasher = Hasher()
        hasher.combine(notes.count)
        for note in notes {
            hasher.combine(note.id)
            hasher.combine(note.placeKey)
            hasher.combine(note.updatedAt)
        }
        self.init(key: hasher.finalize(), rows: notes)
    }

    @MainActor
    static func placeNotes(in context: ModelContext) -> LibraryKeyedRows<PlaceNote> {
        let notes: [PlaceNote] = (try? context.fetch(FetchDescriptor<PlaceNote>())) ?? []
        return LibraryKeyedRows<PlaceNote>(placeNotes: notes)
    }

    /// Groups non-empty place notes by normalized place key once so every
    /// print cell resolves its place description in O(1).
    @MainActor
    static func indexedByKey(_ notes: [PlaceNote]) -> [String: [PlaceNote]] {
        var grouped: [String: [PlaceNote]] = [:]
        for note in notes where !note.text.isEmpty {
            grouped[note.placeKey, default: []].append(note)
        }
        return grouped
    }
}

/// Reply counts per memory ID, kept in `LibraryRowsWatcher` so print cells
/// never mount per-cell SwiftData `@Query<Comment>` controllers while zooming
/// or scrolling.
struct LibraryCommentCounts: Equatable {
    let key: Int
    let countsByMemoryID: [String: Int]

    @MainActor
    init(comments: [Comment]) {
        var counts: [String: Int] = [:]
        counts.reserveCapacity(comments.count)
        for comment in comments {
            counts[comment.memoryID, default: 0] += 1
        }
        var hasher = Hasher()
        hasher.combine(counts.count)
        for id in counts.keys.sorted() {
            hasher.combine(id)
            hasher.combine(counts[id] ?? 0)
        }
        self.key = hasher.finalize()
        self.countsByMemoryID = counts
    }
}

/// Snapshot of the last displayed Library grid kept on `LibraryViewState`
/// across sidebar switches, so returning to Library renders immediately on
/// frame 1 when no photo was added or removed meanwhile.
struct LibraryDisplayedRegroup {
    let key: Int
    let storeSerial: Int
    let liveItemsGeneration: Int
    let memoriesKey: Int
    let personIndex: [String: Set<String>]
    let itemByID: [String: MediaItem]
    let sections: [LibrarySection]
    let unfoldedSectionItems: [String: [String]]
    let stackCounts: [String: Int]
    let visibleCount: Int
    let sectionItems: [String: [MediaItem]]
    let sectionDayKeys: [String: Set<String>]
    let sectionMemories: [String: [CollectionMemory]]
}

/// Keeps what the Library groups and labels its sections by in
/// `LibraryViewState`: the trips' names, the day and trip memories, the
/// stack records, people and place notes. It draws nothing. These queries
/// are fetched again after almost every save (an import's, a face scan's)
/// with nothing changed; reading them here rather than in the Library's
/// body means such a refresh runs only this small body, and the Library's
/// only when a key moved.
struct LibraryRowsWatcher: View {
    let state: LibraryViewState
    @Query(sort: \Trip.id) private var trips: [Trip]
    @Query(sort: \CollectionMemory.createdAt) private var memories: [CollectionMemory]
    @Query(filter: #Predicate<UserGroup> { $0.kindRaw == "stack" }, sort: \UserGroup.id) private var stackRecords: [UserGroup]
    @Query(sort: \Person.name) private var people: [Person]
    @Query private var placeNotes: [PlaceNote]
    @Query private var comments: [Comment]

    var body: some View {
        let names = LibraryTripNames(trips: trips)
        let sectionMemories = LibraryKeyedRows<CollectionMemory>(sectionMemories: memories)
        let records = LibraryKeyedRows<UserGroup>(stackRecords: stackRecords)
        let peopleRows = LibraryKeyedRows<Person>(people: people)
        let placeNoteRows = LibraryKeyedRows<PlaceNote>(placeNotes: placeNotes)
        let commentCounts = LibraryCommentCounts(comments: comments)
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: names, initial: true) { _, next in
                if state.tripNames != next { state.tripNames = next }
            }
            .onChange(of: sectionMemories, initial: true) { _, rows in
                if state.sectionMemories != rows { state.sectionMemories = rows }
            }
            .onChange(of: records, initial: true) { _, rows in
                if state.stackRecords != rows { state.stackRecords = rows }
            }
            .onChange(of: peopleRows, initial: true) { _, rows in
                if state.people != rows { state.people = rows }
            }
            .onChange(of: placeNoteRows, initial: true) { _, rows in
                if state.placeNotes != rows {
                    state.placeNotes = rows
                    state.placeNotesByKey = LibraryKeyedRows<PlaceNote>.indexedByKey(rows.rows)
                }
            }
            .onChange(of: commentCounts, initial: true) { _, counts in
                if state.commentCounts != counts { state.commentCounts = counts }
            }
            // The state outlives windows. While none is open nothing keeps
            // these, and rows deleted meanwhile (by sync) must not be read
            // when one opens again: the Library then fetches them itself
            // until this watcher writes them.
            .onAppear {
                state.rowsWatcherCount += 1
                // Put back what a window closing meanwhile dropped.
                if state.tripNames == nil { state.tripNames = names }
                if state.sectionMemories == nil { state.sectionMemories = sectionMemories }
                if state.stackRecords == nil { state.stackRecords = records }
                if state.people == nil { state.people = peopleRows }
                if state.placeNotes == nil {
                    state.placeNotes = placeNoteRows
                    state.placeNotesByKey = LibraryKeyedRows<PlaceNote>.indexedByKey(placeNoteRows.rows)
                }
                if state.commentCounts == nil { state.commentCounts = commentCounts }
            }
            .onDisappear {
                state.rowsWatcherCount = max(state.rowsWatcherCount - 1, 0)
                guard state.rowsWatcherCount == 0 else { return }
                state.tripNames = nil
                state.sectionMemories = nil
                state.stackRecords = nil
                state.people = nil
                state.placeNotes = nil
                state.placeNotesByKey = [:]
                state.commentCounts = nil
                state.lastDisplayedRegroup = nil
                state.lastPublishedIDsKey = nil
            }
    }
}

/// What a finished regroup pass needs from the store's photos, put together
/// with the pass off the main thread: the grid's models by id and by section
/// (looked up in a `LibraryLiveItems` snapshot, no model property read) and
/// the id lists the page hands on. `generation` is the snapshot's, which the
/// page compares with the store's before using any of it. Only references
/// cross threads here, never a model's values, so the photo replica (the
/// route for reading photo fields off the main thread) is not needed.
private struct LibraryRegroupModels: @unchecked Sendable {
    let itemByID: [String: MediaItem]
    let sectionItems: [String: [MediaItem]]
    let unfoldedSectionItems: [String: [String]]
    let gridSections: [[String]]
    let orderedItemIDs: [String]
    let viewerItemIDs: [String]
    let generation: Int

    init(_ output: LibraryRegroupEngine.Output, lookup: LibraryLiveItems) {
        var itemByID: [String: MediaItem] = [:]
        itemByID.reserveCapacity(output.visibleIDs.count)
        for id in output.visibleIDs {
            if let model: MediaItem = lookup.item(id: id) { itemByID[id] = model }
        }
        var sectionItems: [String: [MediaItem]] = [:]
        sectionItems.reserveCapacity(output.sections.count)
        for section in output.sections {
            sectionItems[section.id] = section.itemIDs.compactMap { (id: String) -> MediaItem? in itemByID[id] }
        }
        // The first section with an id wins, as `Dictionary(_:uniquingKeysWith:)`
        // keeping the first did.
        var unfolded: [String: [String]] = [:]
        unfolded.reserveCapacity(output.unfolded.count)
        for section in output.unfolded where unfolded[section.id] == nil { unfolded[section.id] = section.itemIDs }
        let gridSections: [[String]] = output.sections.map { (section: LibrarySection) -> [String] in section.itemIDs }
        self.itemByID = itemByID
        self.sectionItems = sectionItems
        self.unfoldedSectionItems = unfolded
        self.gridSections = gridSections
        self.orderedItemIDs = gridSections.flatMap { (ids: [String]) -> [String] in ids }
        self.viewerItemIDs = output.unfolded.flatMap { (section: LibrarySection) -> [String] in section.itemIDs }
        self.generation = lookup.generation
    }
}

/// What a regroup pass lends its background task, and what the task hands
/// back. The store's id map (`LibraryLiveItems`) is only read there, and the
/// page takes it back with the models the task looked up on the main thread
/// once the task is done, so a model is never freed off the main thread,
/// whether the task's closure or its stored result is destroyed there. The
/// photos' facts (`LibraryPhotoFactsSnapshot`, no models) are taken by the
/// task as soon as it starts, so the cache's facts are shared no longer than
/// it takes to put the lists together.
private final class LibraryRegroupLoan: @unchecked Sendable {
    private(set) var items: LibraryLiveItems?
    private var photos: LibraryPhotoFactsSnapshot?
    /// Set by the background task, read on the main thread after it.
    var models: LibraryRegroupModels?

    init(items: LibraryLiveItems, photos: LibraryPhotoFactsSnapshot) {
        self.items = items
        self.photos = photos
    }

    /// The photos' facts, once: called by the background task.
    func takePhotos() -> LibraryPhotoFactsSnapshot? {
        let taken: LibraryPhotoFactsSnapshot? = photos
        photos = nil
        return taken
    }

    /// The models looked up, if any; empties the loan.
    func end() -> LibraryRegroupModels? {
        let found: LibraryRegroupModels? = models
        models = nil
        items = nil
        photos = nil
        return found
    }
}

/// One snapshot per window. Never serve the previous viewer's titles
/// while SwiftUI delivers a change to the search accessory.
@MainActor
@Observable
final class LibraryAutocompleteCache {
    struct Revision: Equatable {
        private let stateID: ObjectIdentifier
        private let storeID: ObjectIdentifier
        private let peopleAndChapters: Int
        private let places: Int
        private let locale: Locale

        @MainActor
        init(state: LibraryViewState, store: LibraryStore, locale: Locale) {
            stateID = ObjectIdentifier(state)
            storeID = ObjectIdentifier(store)
            peopleAndChapters = state.autocompleteRevision
            // LibraryStore.PlaceRead includes corrections, parents and coordinates.
            places = store.placeRevision
            self.locale = locale
        }
    }

    private var revision: Revision?
    @ObservationIgnored private var snapshot: [SearchAutocomplete.Candidate] = []
    // A redraw unrelated to search can reuse the last ranking. Only publishing
    // a new revision should invalidate the view, never reading a query.
    @ObservationIgnored private var last: (query: String, results: [SearchSuggestion])?

    func refresh(for next: Revision, build: () -> [SearchAutocomplete.Candidate]) {
        guard revision != next else { return }
        snapshot = build()
        last = nil
        revision = next
    }

    func candidates(for current: Revision) -> [SearchAutocomplete.Candidate] {
        revision == current ? snapshot : []
    }

    func suggestions(for query: String, revision: Revision) -> [SearchSuggestion] {
        guard revision == self.revision else { return [] }
        if let last, last.query == query { return last.results }
        let results = SearchAutocomplete.suggestions(for: query, candidates: snapshot)
        last = (query, results)
        return results
    }
}

struct LibraryView: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(ImportController.self) private var importController
    @Environment(PhotoStackModel.self) private var stacks
    @Environment(LibraryStore.self) private var store
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // The library's photos, screenshots, faces and places come from the shared
    // store, which fetches them once for every page.
    private var regularItems: [MediaItem] { store.regularItems }
    private var screenshotItems: [MediaItem] { store.screenshotItems }
    @Environment(\.locale) private var locale
    @State private var autocomplete = LibraryAutocompleteCache()
    /// Memories and place overrides, fetched again when the store's
    /// `libraryRowsRevision` moved: a fetch also refreshes rows another
    /// context saved, which a query's models would still show as before.
    @State private var rowsMemo = LibraryRowsMemo()
    private var memoryRecords: [Memory] { rowsMemo.rows(revision: store.libraryRowsRevision, context: modelContext).memories }
    private var placeOverrides: [PlaceOverride] { rowsMemo.rows(revision: store.libraryRowsRevision, context: modelContext).overrides }
    /// People rows for search indexing, kept in `LibraryRowsWatcher` so
    /// `LibraryView` holds no `@Query<Person>` controller.
    private var people: [Person] {
        (state.people ?? LibraryKeyedRows<Person>.people(in: modelContext)).rows
    }
    /// What someone changed about bursts: covers, unstacked, photos taken
    /// out; kept by `LibraryRowsWatcher`.
    private var stackRecordRows: LibraryKeyedRows<UserGroup> {
        state.stackRecords ?? LibraryKeyedRows<UserGroup>.stackRecords(in: modelContext)
    }
    private var stackRecords: [UserGroup] { stackRecordRows.rows }
    /// The place notes every section's photos show, kept in
    /// `LibraryRowsWatcher` so `LibraryView` holds no `@Query<PlaceNote>`.
    private var placeNoteRows: LibraryKeyedRows<PlaceNote> {
        state.placeNotes ?? LibraryKeyedRows<PlaceNote>.placeNotes(in: modelContext)
    }
    private var placeNotes: [PlaceNote] { placeNoteRows.rows }
    /// Day and trip memories, shown under the sections that match them; kept
    /// by `LibraryRowsWatcher`.
    private var sectionMemoryRows: LibraryKeyedRows<CollectionMemory> {
        state.sectionMemories ?? LibraryKeyedRows<CollectionMemory>.sectionMemories(in: modelContext)
    }
    private var collectionMemories: [CollectionMemory] { sectionMemoryRows.rows }

    let state: LibraryViewState
    private let launchState = LibraryLaunchDefaultsState.shared

    /// The search field, and the filters behind the toolbar's Filter button,
    /// read through `state.filters` (`LibraryFilterState.shared`, key-filtered)
    /// so unrelated `UserDefaults` writes never invalidate `LibraryView.body`.
    private var query: String { state.filters.query }
    private var typeRaw: String { state.filters.typeRaw }
    private var fromDateInterval: Double { state.filters.fromDateInterval }
    private var toDateInterval: Double { state.filters.toDateInterval }
    private var placeFilterID: String { state.filters.placeFilterID }
    private var tripFilterKey: String { state.filters.tripFilterKey }
    private var memoryFilterRaw: String { state.filters.memoryFilterRaw }
    private var personFilterID: String { state.filters.personFilterID }

    private var queryBinding: Binding<String> {
        Binding(
            get: { state.filters.query },
            set: { setQuery($0) }
        )
    }

    private func setQuery(_ next: String) {
        if state.filters.query != next { state.filters.query = next }
    }

    /// Active sort mode while a search query is typed (`Relevance` surfaces
    /// title/place/person hits first; `Time` restores chronological chapters).
    @State private var searchSortOrder: LibrarySearchSortOrder = .relevance
    /// Per-window Moments browse mode (`grid` or `calendar`), remembered across switches.
    @SceneStorage(MomentsBrowseMode.sceneStorageKey) private var browseModeRaw: String = MomentsBrowseMode.grid.rawValue
    private var browseMode: MomentsBrowseMode { MomentsBrowseMode(rawValue: browseModeRaw) ?? .grid }
    private var effectiveBrowseMode: MomentsBrowseMode { browseMode.effectiveMode(hasLibraryScope: selection.libraryScope != nil) }
    private var browseModeBinding: Binding<MomentsBrowseMode> {
        Binding(get: { browseMode }, set: { browseModeRaw = $0.rawValue })
    }
    /// Dynamic relation filter for the People strip (only shown when named
    /// people count is >= `PersonRelationFilter.minimumNamedPeople`).
    @State private var peopleRelationFilter: PersonRelationFilter = .all

    @State private var cachedSections: [LibrarySection] = []
    /// Each section's photos before stacks were folded.
    @State private var cachedUnfoldedSectionItems: [String: [String]] = [:]
    /// Photos behind each stacked cell, by the id the cell shows.
    @State private var cachedStackCounts: [String: Int] = [:]
    @State private var cachedItemByID: [String: MediaItem] = [:]
    @State private var cachedVisibleCount = 0
    /// Whether `cachedSections` was built for a narrowed person/place scope, so
    /// the people strip waits until the unscoped sections finish regrouping.
    @State private var cachedHasScope = false
    @State private var hasGrouped = false
    @State private var cachedPersonIndex: [String: Set<String>] = [:]
    /// Each section's day-memory keys, built once with the sections.
    @State private var cachedSectionDayKeys: [String: Set<String>] = [:]
    /// Each section's photos, looked up once per regroup instead of on every redraw.
    @State private var cachedSectionItems: [String: [MediaItem]] = [:]
    /// Each section's memories, worked out in `regroup()` with those day keys,
    /// and again only when the memories themselves change, instead of by every
    /// section on each render.
    @State private var cachedSectionMemories: [String: [CollectionMemory]] = [:]
    /// When pre-seeded from `state.lastDisplayedRegroup` on sidebar return,
    /// guards against rendering stale models if `store.liveItemsGeneration`
    /// or `store.serial` moved while away.
    @State private var preseededIdentity: (storeSerial: Int, liveItemsGeneration: Int, key: Int, memoriesKey: Int)?

    /// What one full `regroup()` computes from its inputs, as plain values, so
    /// a later visit can show the same result without walking the photos again.
    private struct LibraryRegroupResult {
        let personIndex: [String: Set<String>]
        let itemByID: [String: MediaItem]
        let sections: [LibrarySection]
        let unfoldedSectionItems: [String: [String]]
        let stackCounts: [String: Int]
        let visibleCount: Int
        let gridSections: [[String]]
        let orderedItemIDs: [String]
        let viewerItemIDs: [String]
        let sectionItems: [String: [MediaItem]]
        let sectionDayKeys: [String: Set<String>]
        let publishedIDs: Set<String>
        /// The ids of `filtered`, for the focused-id check on the hit path.
        let filteredIDs: Set<String>
        /// The sections before bursts were folded, for `patchRegroup`.
        let unfolded: [LibrarySection]
        /// What this regroup was built from besides the photos, the store's
        /// photo revision and the stack model's generation, so a later save
        /// that only moved a few photos can be patched in.
        let baseKey: Int
        let photoFaceRevision: Int
        let stackGeneration: Int
    }

    /// The last finished regroups, newest first, kept across visits to the
    /// page: SwiftUI drops the page's `@State` when it is left, but what it
    /// built stays valid as long as `groupingKey` is unchanged. More than one
    /// is kept so going back from a person's or a place's photos to all of
    /// them (and opening the same person again) shows the grid at once
    /// instead of rebuilding the whole Library.
    @MainActor private static var recentRegroups: [(key: Int, result: LibraryRegroupResult)] = []
    private static let recentRegroupLimit = 3

    /// The newest finished regroup; the only one a small save is patched into.
    @MainActor private static var lastRegroup: (key: Int, result: LibraryRegroupResult)? {
        get { recentRegroups.first }
        set {
            guard let newValue else {
                recentRegroups = []
                return
            }
            recentRegroups.removeAll { (entry: (key: Int, result: LibraryRegroupResult)) -> Bool in entry.key == newValue.key }
            recentRegroups.insert(newValue, at: 0)
            if recentRegroups.count > recentRegroupLimit {
                recentRegroups.removeLast(recentRegroups.count - recentRegroupLimit)
            }
        }
    }

    init(state: LibraryViewState) {
        self.state = state
        if let saved = state.lastDisplayedRegroup {
            _cachedSections = State(initialValue: saved.sections)
            _cachedUnfoldedSectionItems = State(initialValue: saved.unfoldedSectionItems)
            _cachedStackCounts = State(initialValue: saved.stackCounts)
            _cachedItemByID = State(initialValue: saved.itemByID)
            _cachedVisibleCount = State(initialValue: saved.visibleCount)
            _hasGrouped = State(initialValue: true)
            _cachedPersonIndex = State(initialValue: saved.personIndex)
            _cachedSectionDayKeys = State(initialValue: saved.sectionDayKeys)
            _cachedSectionItems = State(initialValue: saved.sectionItems)
            _cachedSectionMemories = State(initialValue: saved.sectionMemories)
            _preseededIdentity = State(initialValue: (
                storeSerial: saved.storeSerial,
                liveItemsGeneration: saved.liveItemsGeneration,
                key: saved.key,
                memoriesKey: saved.memoriesKey
            ))
            let preseedShowsPeople = !state.peopleEntries.isEmpty
                && !LibraryFilterKeys.criteria(
                    query: state.filters.query,
                    typeRaw: state.filters.typeRaw,
                    fromDateInterval: state.filters.fromDateInterval,
                    toDateInterval: state.filters.toDateInterval,
                    placeFilterID: state.filters.placeFilterID,
                    tripFilterKey: state.filters.tripFilterKey,
                    memoryFilterRaw: state.filters.memoryFilterRaw,
                    personFilterID: state.filters.personFilterID
                ).isFiltered
            state.pinchSnapshot = LibraryPinchSnapshot(
                sections: saved.sections,
                itemByID: saved.itemByID,
                stackCounts: saved.stackCounts,
                sectionDayKeys: saved.sectionDayKeys,
                sectionMemories: saved.sectionMemories,
                showsPeopleStrip: preseedShowsPeople,
                visiblePeopleEntries: state.peopleEntries,
                showsPeopleRelationFilter: PersonRelationFilter.shouldShow(
                    namedPeopleCount: state.peopleEntries.filter { $0.personID != nil }.count
                ),
                peopleRelationFilter: .all
            )
        }
    }

    /// One person's or one place's photos (a face or a place name was
    /// clicked) show all of them: only the search narrows those, and the
    /// filters wait, with their Filter button hidden, for the way back.
    private var criteria: LibraryFilterCriteria {
        if selection.libraryScope != nil { return LibraryFilterCriteria(searchText: query) }
        return LibraryFilterKeys.criteria(
            query: query,
            typeRaw: typeRaw,
            fromDateInterval: fromDateInterval,
            toDateInterval: toDateInterval,
            placeFilterID: placeFilterID,
            tripFilterKey: tripFilterKey,
            memoryFilterRaw: memoryFilterRaw,
            personFilterID: personFilterID
        )
    }

    /// How long the search waits after a letter for the next one.
    static let typingPause: Duration = .milliseconds(200)

    /// The search text of the previous regroup asked for, finished or not:
    /// each key pressed is then one letter away from it, however fast the
    /// typing.
    @MainActor private static var lastSeenQuery: String?

    /// True for one letter typed or deleted: a pasted word, a cleared field
    /// and every other change regroup at once.
    @MainActor static func waitsForTyping(query: String, previous: String?) -> Bool {
        guard !query.isEmpty, let previous, previous != query else { return false }
        return abs(query.count - previous.count) <= 1
    }

    /// Whether a memory written, edited or removed can change the grouping:
    /// only through the memory filter (has / has no memory).
    nonisolated static func regroupsOnMemories(memoryFilterRaw: String) -> Bool {
        (LibraryMemoryFilter(rawValue: memoryFilterRaw) ?? .all) != .all
    }

    /// The chips' choices, hashed the same way for the regroup key and the probe.
    private func combineFilters(into hasher: inout Hasher) {
        hasher.combine(query)
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hasher.combine(searchSortOrder)
        }
        hasher.combine(typeRaw)
        hasher.combine(fromDateInterval)
        hasher.combine(toDateInterval)
        hasher.combine(placeFilterID)
        hasher.combine(tripFilterKey)
        hasher.combine(memoryFilterRaw)
        hasher.combine(personFilterID)
    }

    /// Screenshots are imported but stay out of the Library's photos.
    private var items: [MediaItem] { regularItems }

    /// All live photos (`regularItems + screenshotItems`), read directly from
    /// `store.items` to avoid allocating and ARC-retaining 50,000 references
    /// on every regroup.
    private var allItems: [MediaItem] { store.items }

    /// What the stack model is handed, without hashing each photo: the
    /// store's running key over exactly the live photos this page passes
    /// (`regularItems + screenshotItems` is `store.items`), and that count.
    private var stackPhotosKey: Int { store.stackFieldsKey }
    private var stackPhotoCount: Int { store.items.count }

    /// One order for everyone: chapters as sections, the other photos by
    /// month, newest first.
    private var grouping: LibraryGrouping { .story }

    /// A stacked cell stands for every photo in its burst, as in Photos.
    private func deletionScope(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.flatMap { id -> [String] in
            if (cachedStackCounts[id] ?? 1) > 1, let stack = stacks.stack(containing: id) { return stack.memberIDs }
            return [id]
        }
        .filter { seen.insert($0).inserted }
    }

    private var personIDsByMediaID: [String: Set<String>] {
        cachedPersonIndex
    }

    /// A lightweight query signature for the cached regroup. Memory presence,
    /// trip/place names, and overrides come from their own queries so this
    /// token never faults `item.memories` for every media item during a render.
    private var groupingKey: Int {
        groupingKey(includingPhotos: true)
    }

    /// The trips' shown names, as `LibraryRowsWatcher` keeps them; read
    /// from the trips themselves only until a window's watcher first writes
    /// them, which then finds the same. They are dropped when the last
    /// window closes, so a window opened later starts from the trips too.
    private var tripNames: LibraryTripNames {
        if let names = state.tripNames { return names }
        return LibraryTripNames(trips: LibraryTripNames.trips(in: modelContext))
    }

    /// Without the photos, `groupingKey` minus `store.photoFaceRevision`:
    /// what decides whether a save that moved only some photos can be patched
    /// into the last regroup.
    private func groupingKey(includingPhotos: Bool) -> Int {
        #if DEBUG
        ScrollProbe.count("library.groupingKey")
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("library: grouping key", since: probeStarted) }
        #endif
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(store.isInitialLoadInProgress)
        combineFilters(into: &hasher)
        hasher.combine(selection.libraryScope?.itemIDs)
        // All photos and faces the pages group by, as one revision.
        if includingPhotos { hasher.combine(store.photoFaceRevision) }
        // A place filter and a search read place names.
        if !query.isEmpty || !placeFilterID.isEmpty { hasher.combine(store.placeRevision) }
        // A search also reads people's names and relations, and what was
        // written anywhere (comments, notes, day, trip and place memories),
        // which change without touching a photo; a change of those alone
        // regroups only then. A person saved (renamed, hidden) moves
        // `writtenTextRevision` too, so no person is read here: the body
        // would then run again on every refresh of one.
        if !query.isEmpty {
            hasher.combine(store.relationRevision)
            hasher.combine(store.writtenTextRevision)
            hasher.combine(store.groupSourcesRevision)
        }
        // Trip names head sections; keying on them (not on every trip save)
        // lets moving a photo to a trip be patched in. Kept by
        // `LibraryRowsWatcher`, not read from the trips here.
        hasher.combine(tripNames.key)
        // Place overrides, and memories while the memory filter is on, as
        // the store's revisions of them (moved by every save that touched
        // one) instead of every row's fields read through its model on each
        // body evaluation. With the filter off a memory changes no section
        // or order: its photo's cell shows it from the model, and a search
        // is keyed on written text above. So writing a memory no longer
        // regroups the whole page.
        hasher.combine(store.placeOverrideRowsRevision)
        if Self.regroupsOnMemories(memoryFilterRaw: memoryFilterRaw) { hasher.combine(store.libraryRowsRevision) }
        // Bursts regroup when someone changes a stack or new analysis arrives.
        hasher.combine(stacks.generation)
        hasher.combine(stackRecordRows.key)
        return hasher.finalize()
    }

    #if DEBUG
    /// The same inputs `groupingKey` hashes, kept apart by where they come
    /// from, so the page probe can name the one that moved.
    private var groupingKeyParts: [(String, Int)] {
        var filters = Hasher()
        combineFilters(into: &filters)
        filters.combine(selection.libraryScope?.itemIDs)
        let readsPlaceNames: Bool = !query.isEmpty || !placeFilterID.isEmpty
        // Only with a search, as `groupingKey`: reading the revisions here
        // would make the body depend on them.
        var writtenText: Int = -1
        if !query.isEmpty {
            var written = Hasher()
            written.combine(store.writtenTextRevision)
            written.combine(store.groupSourcesRevision)
            writtenText = written.finalize()
        }
        return [
            ("filters", filters.finalize()),
            ("store.photoFaceRevision", store.photoFaceRevision),
            ("store.placeRevision", readsPlaceNames ? store.placeRevision : -1),
            ("written text", writtenText),
            ("store.placeOverrideRowsRevision", store.placeOverrideRowsRevision),
            ("store.libraryRowsRevision", Self.regroupsOnMemories(memoryFilterRaw: memoryFilterRaw) ? store.libraryRowsRevision : -1),
            ("trips", tripNames.key),
            ("stacks.generation", stacks.generation),
            ("stack records", stackRecordRows.key)
        ]
    }

    /// Cheap values the body itself reads on every evaluation (through
    /// `groupingKey` and `memoriesKey`), for `LibraryBodyProbe`. Nothing read
    /// only inside a closure or on some paths (the grid's sections, the
    /// selection, `people`, `placeNotes`): reading it here would make the
    /// body depend on it, and reading a query fetches it.
    private var bodyProbeParts: [(String, Int)] {
        var filters = Hasher()
        combineFilters(into: &filters)
        return [
            ("filters", filters.finalize()),
            ("scope", selection.libraryScope?.itemIDs.count ?? -1),
            ("store.photoFaceRevision", store.photoFaceRevision),
            ("store.placeOverrideRowsRevision", store.placeOverrideRowsRevision),
            ("stacks.generation", stacks.generation),
            ("trip names", tripNames.key),
            ("stack records", stackRecordRows.key),
            ("collection memories", sectionMemoryRows.key),
            // A static counter, observed by nobody: every new grid moves it.
            ("grid generation", Self.gridGeneration)
        ]
    }
    #endif
    /// The memories a section can show, so they are matched again when one is
    /// added, edited or removed outside `regroup()`. The sections and their day
    /// keys are not hashed: `regroup()` does that match itself, in the same
    /// update as the sections, and hashing every section id here repeated that
    /// work on every body evaluation.
    private var memoriesKey: Int { sectionMemoryRows.key }

    var body: some View {
        #if DEBUG
        // How often SwiftUI asks for it, per probe phase, and what moved.
        let _ = PageProbe.tally("body: library page")
        let _ = LibraryBodyProbe.note(bodyProbeParts)
        let _ = PageProbe.noteBodyChanges { () -> Void in Self._printChanges() }
        let _ = LibraryRegroupProbe.noteBody()
        #endif
        Group {
            if !store.isInitialLoadInProgress && LibraryLaunchState.shouldShowImportFlow(hasCompletedFirstLaunch: launchState.firstLaunchCompleted, itemCount: store.items.count) {
                FirstLaunchImportView {
                    importController.chooseFolder()
                }
            } else {
                libraryContent
            }
        }
        .background(LibraryPalette.content)
        #if DEBUG
        // Tests wait here for a folder import to end, on the first-launch
        // screen as well as over the photos.
        .background(alignment: .topTrailing) { ImportFinishedProbe() }
        #endif
        .endsTextEditingOnOutsideClick()
        .onChange(of: store.items.count, initial: true) { _, count in
            if count > 0 { launchState.firstLaunchCompleted = true }
        }
        #if DEBUG
        .onAppear {
            PageProbe.shellReady(token: PageProbe.phaseToken)
        }
        #endif
        .task(id: groupingKey) {
            if store.isInitialLoadInProgress { return }
            #if DEBUG
            let probeToken = PageProbe.phaseToken
            PageProbe.tally(LibraryRegroupProbe.bodyUpdatePending ? "library: regroup task started inside the update" : "library: regroup task started on its own turn")
            #endif
            // Fast path when returning via the sidebar with an already
            // pre-seeded grid that matches `groupingKey` and the live store.
            let currentKey: Int = groupingKey
            if let preseeded = preseededIdentity,
               preseeded.key == currentKey,
               preseeded.storeSerial == store.serial,
               preseeded.liveItemsGeneration == store.liveItemsGeneration,
               preseeded.memoriesKey == memoriesKey {
                preseededIdentity = nil
                Self.lastSeenQuery = query
                if let cached = Self.recentRegroups.first(where: { (entry: (key: Int, result: LibraryRegroupResult)) -> Bool in entry.key == currentKey }) {
                    Self.lastRegroup = cached
                    publishSelectionIfNeeded(result: cached.result, key: currentKey)
                }
                restoreScrollAfterLeavingScope()
                #if DEBUG
                PageProbe.tally("regroup step: reused last regroup", seconds: 0)
                PageProbe.contentReady(token: probeToken)
                #endif
                return
            }
            // While someone types, a pass starts only once they pause: each
            // letter cancels the wait of the one before. Noted at once, so a
            // pass cancelled before it runs still counts its letter.
            let waits: Bool = Self.waitsForTyping(query: query, previous: Self.lastSeenQuery)
            Self.lastSeenQuery = query
            // SwiftUI may start this task inside the update that moved the
            // key, and then what the pass reads before it first waits (people,
            // trips through the search index, the stack model, the probe's
            // own checks) counted as read by the body: a later refresh of any
            // of them, after almost every save, ran the body and the whole
            // grid again. After the first grid, the pass starts on the next
            // turn of the main thread instead. The first grid is still built
            // at once (see `regroup()`), and the reads of that pass go with
            // the next body evaluation.
            if hasGrouped {
                await Task.yield()
                guard !Task.isCancelled else { return }
            }
            #if DEBUG
            let parts: [(String, Int)] = groupingKeyParts
            #endif
            if waits {
                try? await Task.sleep(for: Self.typingPause)
                guard !Task.isCancelled else { return }
            }
            #if DEBUG
            // After the pause, so the tally is the regroup's own time.
            let started: CFTimeInterval = CACurrentMediaTime()
            let movedSinceStart: [String] = parts.filter { (part: (String, Int)) -> Bool in
                LibraryRegroupProbe.lastStarted[part.0] != part.1
            }.map { (part: (String, Int)) -> String in part.0 }
            for part in parts { LibraryRegroupProbe.lastStarted[part.0] = part.1 }
            PageProbe.event("library: regroup starts (" + movedSinceStart.joined(separator: " + ") + ")")
            #endif
            let wasScoped: Bool = cachedHasScope
            let gridBefore: Int = Self.gridGeneration
            let isFirstGrid: Bool = !hasGrouped
            await regroup()
            guard !Task.isCancelled else {
                #if DEBUG
                PageProbe.event("library: regroup cancelled")
                #endif
                return
            }
            // Only once the new sections are on screen: a pass overtaken
            // before it showed anything leaves the way back to the next one.
            if Self.gridGeneration != gridBefore { restoreScrollAfterLeavingScope(leftScope: wasScoped) }
            #if DEBUG
            PageProbe.contentReady(token: probeToken)
            PageProbe.event(String(format: "library: regroup shown (%.0f ms)", (CACurrentMediaTime() - started) * 1000))
            let previous: [String: Int] = LibraryRegroupProbe.last
            var changed: [String] = []
            for part in parts where previous[part.0] != part.1 {
                changed.append(part.0)
            }
            if previous.isEmpty { changed = ["first"] }
            var current: [String: Int] = [:]
            for part in parts { current[part.0] = part.1 }
            LibraryRegroupProbe.last = current
            let cause: String = changed.isEmpty ? "no part changed" : changed.joined(separator: " + ")
            PageProbe.tally("library regroup: " + cause, seconds: CACurrentMediaTime() - started)
            #endif
            if isFirstGrid { await warmPhotoFacts() }
        }
        .onChange(of: memoriesKey) { _, _ in
            // A note can be added or edited without a regroup, so the match is
            // redone here; the first build is covered by regroup() itself.
            let memories: [String: [CollectionMemory]] = LibrarySectionMemories.make(
                sections: cachedSections,
                dayKeysBySection: cachedSectionDayKeys,
                memories: collectionMemories
            )
            applySectionMemories(memories)
            if hasGrouped { recordDisplayedRegroup(key: groupingKey) }
        }
    }

    /// The page opens straight on its photos: a row of the people in them,
    /// then the photos, newest chapter first. While it shows only some photos
    /// (a face or a place name was clicked) a heading says whose or where, and
    /// one button goes back to all of them.
    private var libraryContent: some View {
        VStack(spacing: 0) {
            if let scope = selection.libraryScope {
                LibraryScopeHeading(scope: scope, photoCount: cachedVisibleCount)
            }
            if !criteria.searchText.isEmpty {
                searchAccessoryBar
            }
            if selection.libraryScope == nil {
                LibraryActiveFiltersBar()
            }
            LibraryJoiningShareBanner()
            ImportStatusView()
                .padding(.horizontal, PaperMetrics.screenInset)
                .padding(.vertical, 7)
            MissingFolderRows()
                .padding(.horizontal, PaperMetrics.screenInset)
                .padding(.bottom, 7)
            if !hasGrouped || (preseededIdentity != nil && (preseededIdentity?.storeSerial != store.serial || preseededIdentity?.liveItemsGeneration != store.liveItemsGeneration)) {
                ZStack {
                    Color.clear
                    WaitingIndicator()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if cachedSections.isEmpty {
                emptyState
            } else if effectiveBrowseMode == .calendar {
                CalendarBrowseView(
                    visibleItemIDs: state.viewerItemIDs,
                    rebuildKey: calendarRebuildKey,
                    itemByID: cachedItemByID,
                    memories: memoryRecords,
                    dayMemories: collectionMemories
                ) { photoID, dayPhotoIDs in
                    selection.openViewer(photoID, in: dayPhotoIDs)
                }
            } else {
                results
            }
        }
        // New photos Moments adds by itself float over the photos rather
        // than push them down (AutomaticPhotosImportBar).
        .overlay(alignment: .bottom) { AutomaticPhotosImportBar() }
        // Tests read the count here; people see it in the title bar.
        .background(alignment: .topLeading) {
            Text(String(cachedVisibleCount))
                .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityValue(String(cachedVisibleCount))
                .accessibilityIdentifier("library.photoCount")
        }
        #if DEBUG
        // Tests read which section the Library returns to.
        .background(alignment: .topTrailing) {
            // Never empty: an empty text has no accessibility element.
            Text(verbatim: "top")
                .font(.system(size: 1)) // design-allow: font-size 给测试读的隐形文字
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityValue(state.topSectionScrollID ?? "")
                .accessibilityIdentifier("library.topSection")
        }
        #endif
        .background { LibraryPeopleIndexer(state: state) }
        .onChange(of: state.peopleEntries.map(\.id)) { _, _ in
            refreshPinchSnapshot()
        }
        .onChange(of: peopleRelationFilter) { _, _ in
            refreshPinchSnapshot()
        }
        #if DEBUG
        .onAppear {
            MacCoupleRitualsUITestSeeder.seedIfRequested(context: modelContext)
            MacVoiceUITestSeeder.seedIfRequested(context: modelContext)
        }
        #endif
        .task { if VoiceMemoriesFlag.isEnabled { MacVoiceSession.shared.refreshVoicePresence(in: modelContext) } }
        .reportsLibraryGridColumns(to: state)
        .toolbar {
            if effectiveBrowseMode.showsZoomControl {
                ToolbarItem(placement: .primaryAction) { LibraryZoomControl(state: state) }
            }
            if selection.libraryScope == nil {
                LibraryBrowseModeToolbarContent(selection: browseModeBinding, state: state, effectiveBrowseMode: effectiveBrowseMode)
            }
        }
        .modifier(LibrarySearchField(query: queryBinding))
        .navigationTitle(String(localized: "page.moments", defaultValue: "Moments"))
        .modifier(LibrarySelectionSubtitle(idle: String(localized: "\(cachedVisibleCount) photos")))
    }

    @ViewBuilder
    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Headings and section grids space themselves (LibrarySectionView).
                LazyVStack(alignment: .leading, spacing: 0) {
                    // The people in these photos, before the photos: it
                    // scrolls away with them. Not while only some photos show,
                    // nor on the brief frame after leaving a scope before the
                    // unscoped sections have replaced the scoped ones.
                    if selection.libraryScope == nil && !cachedHasScope && !criteria.isFiltered {
                        VStack(alignment: .leading, spacing: 0) {
                            peopleSectionHeader
                            LibraryPeopleStrip(entries: visiblePeopleEntries)
                                .id("library.people.top")
                        }
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                            if height > 0 {
                                state.peopleStripTopHeight = height
                            }
                        }
                    }
                    ForEach(cachedSections) { section in
                        LibrarySectionView(
                            section: section,
                            items: cachedSectionItems[section.id] ?? section.itemIDs.compactMap { cachedItemByID[$0] },
                            itemByID: cachedItemByID,
                            state: state,
                            stackCounts: cachedStackCounts,
                            memories: cachedSectionMemories[section.id] ?? [],
                            placeNotesByKey: state.placeNotes != nil ? state.placeNotesByKey : LibraryKeyedRows<PlaceNote>.indexedByKey(placeNotes),
                            dayKeys: cachedSectionDayKeys[section.id] ?? []
                        )
                    }
                }
                // The memory being typed floats above every photo and heading.
                .overlayPreferenceValue(FloatingMemoryAnchor.self) { anchor in
                    GeometryReader { proxy in
                        if let anchor, anchor.id == state.floatingMemoryItemID, let item = cachedItemByID[anchor.id] {
                            let line = proxy[anchor.bounds]
                            MemoryEditor(item: item, state: state, floats: true)
                                .frame(width: line.width, height: line.height)
                                .offset(x: line.minX, y: line.minY)
                        }
                    }
                }
                // One shared date-editor popover for whichever time button was clicked.
                .libraryDateEditorPopover(state: state, itemByID: cachedItemByID)
                .scrollTargetLayout()
                .padding(.horizontal, PaperMetrics.screenInset)
                .padding(.vertical, 24)
                .libraryMarqueeSelection(state: state, selection: selection)
            }
            .scrollIndicators(.visible)
            // The scroll view opens at the section that was at the top when
            // the user left, in its first layout. Scrolling there after
            // onAppear showed the top first and then jumped.
            .scrollPosition(
                // Written only when the top section really changes: the scroll
                // view reports it on every layout, and each write would
                // rebuild the whole Library while the sidebar moves. Not
                // while a rubber band scrolls the grid: each write put the
                // grid back at the heading it had just passed. And never
                // nil (a section's photos at the top), which did the same;
                // the last heading is where the Library opens again.
                id: Binding(get: { state.topSectionScrollID }, set: { id in
                    guard let id, !state.marquee.isDragging, !state.isCanvasPinching, state.topSectionScrollID != id else { return }
                    state.topSectionScrollID = id
                    // Where all photos were left, for the way back from a
                    // person's or a place's photos. Ignore the stale frame
                    // right after leaving a scope before regroup() replaces
                    // the scoped sections.
                    if selection.libraryScope == nil, !cachedHasScope, state.pendingScopeReturnScrollID == nil {
                        state.unscopedTopSectionScrollID = id
                    }
                }),
                anchor: .top
            )
            // Pinching the trackpad zooms the grid like − and + (LibraryPinch).
            .libraryPinchZoom(state: state, proxy: proxy, scrollID: LibraryScrollTarget.item)
            .libraryGridInteraction(state: state, proxy: proxy)
            .environment(\.photoDeletionScope, deletionScope)
            .onChange(of: selection.focusedItemID) { _, _ in
                revealRequestedSelectionIfNeeded(in: cachedSections, using: proxy)
            }
            .onChange(of: state.appearedRevealItemID) { _, appeared in
                guard let appeared, appeared == state.pendingRevealItemID else { return }
                // Let the grid finish laying out the card before centring it.
                DispatchQueue.main.async {
                    finishReveal(of: appeared, using: proxy, selection: selection, state: state)
                }
            }
            .onChange(of: state.scopeReturnScrollTarget) { _, target in
                guard let target else { return }
                // After the new sections are laid out.
                DispatchQueue.main.async {
                    proxy.scrollTo(target, anchor: .top)
                    state.scopeReturnScrollTarget = nil
                }
            }
            .onChange(of: selection.shouldRevealSelectionInLibrary) { _, shouldReveal in
                guard shouldReveal else { return }
                revealRequestedSelectionIfNeeded(in: cachedSections, using: proxy)
            }
            .task(id: revealTrigger) {
                guard selection.shouldRevealSelectionInLibrary else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                revealRequestedSelectionIfNeeded(in: cachedSections, using: proxy)
            }
            .onAppear {
                if selection.shouldRevealSelectionInLibrary {
                    revealRequestedSelectionIfNeeded(in: cachedSections, using: proxy)
                }
            }
        }
    }

    /// A chip is on, besides any search.
    private var hasChipFilters: Bool {
        var withoutSearch = criteria
        withoutSearch.searchText = ""
        return withoutSearch.isFiltered
    }

    private var calendarRebuildKey: Int {
        CalendarRebuildIdentity.key(
            gridGeneration: Self.gridGeneration,
            memoriesKey: memoriesKey,
            libraryRowsRevision: store.libraryRowsRevision,
            placeRevision: store.placeRevision
        )
    }

    private var emptyState: some View {
        let isFiltered = criteria.isFiltered || selection.libraryScope != nil
        return PaperEmptyState(
            symbol: isFiltered ? "magnifyingglass" : "photo.on.rectangle",
            title: isFiltered ? String(localized: "No matching photos") : String(localized: "No photos yet"),
            message: !isFiltered ? String(localized: "Add a photo or import a folder to begin.")
                : hasChipFilters ? String(localized: "Try changing your filters.")
                : String(localized: "Try other words.")
        ) {
            if !isFiltered {
                VStack(spacing: 12) {
                    Button {
                        importController.chooseFolder()
                    } label: {
                        Label(String(localized: "Import Folder…"), systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LibraryPalette.accent)
                    .accessibilityIdentifier("library.importFolder")
                    Button {
                        NotificationCenter.default.post(name: .momentsShowPhotosImport, object: nil)
                    } label: {
                        Label(String(localized: "Import from Apple Photos…"), systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("library.importPhotos")
                }
            } else if hasChipFilters {
                Button(String(localized: "Clear filters")) {
                    LibraryFilterState.shared.clearFilters()
                }
                .buttonStyle(.borderedProminent)
                .tint(LibraryPalette.accent)
                .accessibilityIdentifier("library.empty.clearFilters")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Runs after each regroup: once all photos are back on screen, the
    /// Library scrolls to where they were left. Set with the new sections,
    /// in the same update, so the scroll view finds that section.
    private func restoreScrollAfterLeavingScope(leftScope: Bool = false) {
        guard selection.libraryScope == nil else {
            // Another scope was opened before the way back finished.
            state.pendingScopeReturnScrollID = nil
            return
        }
        let showsPeopleStrip: Bool = !state.peopleEntries.isEmpty && !criteria.isFiltered
        guard let id = state.pendingScopeReturnScrollID else {
            // Returning to All Photos from the top: clear the scoped section id
            // so `.scrollPosition` does not keep the first section pinned above
            // the newly restored row of faces.
            if leftScope, showsPeopleStrip {
                state.topSectionScrollID = nil
                state.scopeReturnScrollTarget = "library.people.top"
            }
            return
        }
        state.pendingScopeReturnScrollID = nil
        // Only an anchor these photos still have: a section or a photo.
        let isSection: Bool = cachedSections.contains { (section: LibrarySection) -> Bool in
            LibraryScrollTarget.section(section.id) == id
        }
        let itemPrefix: String = LibraryScrollTarget.item("")
        let isPhoto: Bool = id.hasPrefix(itemPrefix) && cachedItemByID[String(id.dropFirst(itemPrefix.count))] != nil
        guard isSection || isPhoto else { return }
        // If the user left from the very top and the row of faces sits above
        // the first section, scroll to the row of faces so it stays in view.
        let isFirstSection: Bool = cachedSections.first.map { LibraryScrollTarget.section($0.id) == id } ?? false
        if isFirstSection && showsPeopleStrip {
            state.topSectionScrollID = nil
            state.scopeReturnScrollTarget = "library.people.top"
        } else {
            state.topSectionScrollID = id
            // The scroll view may already hold this id (a place's section is
            // often the one that was at the top), so it is told to scroll too.
            state.scopeReturnScrollTarget = id
        }
    }

    private func regroup() async {
        // Taken before anything is read: these are the inputs this pass uses,
        // and a change during it must not be stored under a newer key.
        let key = groupingKey
        let baseKey: Int = groupingKey(includingPhotos: false)
        let photoFaceRevision: Int = store.photoFaceRevision
        if let cached = Self.recentRegroups.first(where: { (entry: (key: Int, result: LibraryRegroupResult)) -> Bool in entry.key == key }) {
            // Reused: it becomes the newest again, the one a save patches.
            Self.lastRegroup = cached
            // Nothing changed since the last finished regroup: show it at
            // once, without the filter passes or the sections.
            show(cached.result, key: key)
            #if DEBUG
            PageProbe.tally("regroup step: reused last regroup", seconds: 0)
            #endif
            return
        }
        if let cached = Self.lastRegroup,
           patchRegroup(cached.result, key: key, baseKey: baseKey, photoFaceRevision: photoFaceRevision) {
            return
        }
        // A search finds photos by everything written about them and by
        // who is in them, from an index kept up to date a few photos at a
        // time, not read again per keystroke. With nothing typed, the index
        // is read in slices so it is ready for the first word.
        let personIndex: [String: Set<String>] = currentPersonIndex()
        let searchResult: LibrarySearchIndex.SearchMatchResult? = LibrarySearchIndex.matchingResult(
            query: criteria.searchText,
            store: store,
            people: people,
            personIndex: personIndex,
            context: modelContext
        )
        let searchMatches: Set<String>? = searchResult?.ids
        let relevanceScores: [String: Int]? = (searchSortOrder == .relevance) ? searchResult?.scores : nil
        if searchMatches == nil {
            LibrarySearchIndex.warmUp(store: store, people: people, personIndex: personIndex, context: modelContext)
        }
        // Small libraries build their first grid synchronously on the main
        // thread as the window opens so frame-1 keyboard focus lands in the
        // grid. Large libraries (> 2,000 photos) always build off the main
        // thread so launch never stalls for 500+ ms on the first regroup.
        if (hasGrouped || store.regularIDs.count > 2_000),
           await regroupOffMainThread(key: key, baseKey: baseKey, photoFaceRevision: photoFaceRevision, personIndex: personIndex, searchMatches: searchMatches, relevanceScores: relevanceScores) {
            return
        }
        guard !Task.isCancelled else { return }
        if !hasGrouped,
           regroupFirstGridFromFacts(key: key, baseKey: baseKey, photoFaceRevision: photoFaceRevision, personIndex: personIndex, searchMatches: searchMatches, relevanceScores: relevanceScores) {
            return
        }
        regroupOnMainThread(key: key, baseKey: baseKey, photoFaceRevision: photoFaceRevision, personIndex: personIndex, searchMatches: searchMatches, relevanceScores: relevanceScores)
    }

    /// Reads every photo's facts once the first grid is up, a slice at a
    /// time, so the first background pass (often the first letter typed)
    /// does not have to.
    private func warmPhotoFacts() async {
        // Only read: the lists are not put together.
        _ = await LibraryPhotoFactsCache.shared.factsSnapshot(
            store: store,
            memories: memoryRecords,
            overrides: placeOverrides,
            favoritesMatter: criteria.favoritesOnly
        )
    }

    /// When the new sections differ from the shown ones only by a photo or
    /// two just deleted: the slide, under which those cells fade and shrink
    /// while the rest move into the gap. Every write that shapes the grid
    /// (sections, their items, stack counts) goes through `withSlide`, so
    /// they land in one animated update.
    private func removalSlide(to sections: [LibrarySection]) -> Animation? {
        guard LibraryRemoval.isExpecting else { return nil }
        return LibraryRemoval.animation(
            old: cachedSections.map(\.itemIDs),
            new: sections.map(\.itemIDs),
            reduceMotion: reduceMotion
        )
    }

    private func withSlide(_ slide: Animation?, _ write: () -> Void) {
        if let slide {
            withAnimation(slide, write)
        } else {
            write()
        }
    }

    /// Shows a finished regroup: the reused one, or one the background pass
    /// just built. What does not come from the result is rebuilt exactly as
    /// the full path does.
    private func show(_ result: LibraryRegroupResult, key: Int) {
        preseededIdentity = nil
        cachedPersonIndex = result.personIndex
        cachedItemByID = result.itemByID
        let slide: Animation? = removalSlide(to: result.sections)
        withSlide(slide) {
            cachedSections = result.sections
            cachedStackCounts = result.stackCounts
            cachedSectionItems = result.sectionItems
        }
        cachedUnfoldedSectionItems = result.unfoldedSectionItems
        cachedVisibleCount = result.visibleCount
        cachedHasScope = selection.libraryScope != nil
        state.setGridSections(result.gridSections, orderedItemIDs: result.orderedItemIDs, viewerItemIDs: result.viewerItemIDs, scope: selection.libraryScope?.title)
        hasGrouped = true
        Self.gridGeneration &+= 1
        // The stack model is shared with the other pages, so it is handed
        // the photos again; it does nothing when nothing changed.
        stacks.update(
            items: allItems,
            decisions: stackRecords,
            photosKey: stackPhotosKey,
            photoCount: stackPhotoCount,
            storePhotos: store.liveStackPhotoList()
        )
        if result.sectionDayKeys != cachedSectionDayKeys {
            cachedSectionDayKeys = result.sectionDayKeys
        }
        // Memories are not in the key, so they are matched again.
        let memories: [String: [CollectionMemory]] = LibrarySectionMemories.make(
            sections: result.sections,
            dayKeysBySection: result.sectionDayKeys,
            memories: collectionMemories
        )
        applySectionMemories(memories)
        recordDisplayedRegroup(key: key)
        publishSelectionIfNeeded(result: result, key: key)
    }

    /// Publishes `selection.visibleItemIDs` only when the published set
    /// actually changed, avoiding an O(50,000) `Set ==` comparison when
    /// returning to the same unfiltered library.
    private func publishSelectionIfNeeded(result: LibraryRegroupResult, key: Int) {
        var pubHasher = Hasher()
        pubHasher.combine(store.serial)
        pubHasher.combine(result.photoFaceRevision)
        combineFilters(into: &pubHasher)
        pubHasher.combine(result.publishedIDs.count)
        let publishedKey: Int = pubHasher.finalize()
        if state.lastPublishedIDsKey != publishedKey || selection.visibleItemIDs == nil {
            if selection.visibleItemIDs != result.publishedIDs { selection.visibleItemIDs = result.publishedIDs }
            state.lastPublishedIDsKey = publishedKey
        }
        if selection.libraryFiltersActive != criteria.isFiltered { selection.libraryFiltersActive = criteria.isFiltered }
        trimSelectionToVisible()
        if let focus = selection.focusedItemID,
           !result.filteredIDs.contains(focus),
           !selection.shouldRevealSelectionInLibrary {
            selection.focusedItemID = selection.selectedItemIDs.first
        }
    }

    private func recordDisplayedRegroup(key: Int) {
        state.lastDisplayedRegroup = LibraryDisplayedRegroup(
            key: key,
            storeSerial: store.serial,
            liveItemsGeneration: store.liveItemsGeneration,
            memoriesKey: memoriesKey,
            personIndex: cachedPersonIndex,
            itemByID: cachedItemByID,
            sections: cachedSections,
            unfoldedSectionItems: cachedUnfoldedSectionItems,
            stackCounts: cachedStackCounts,
            visibleCount: cachedVisibleCount,
            sectionItems: cachedSectionItems,
            sectionDayKeys: cachedSectionDayKeys,
            sectionMemories: cachedSectionMemories
        )
        refreshPinchSnapshot()
    }

    private func refreshPinchSnapshot() {
        let showsPeople = selection.libraryScope == nil && !cachedHasScope && !criteria.isFiltered && !state.peopleEntries.isEmpty
        if !showsPeople { state.peopleStripTopHeight = 0 }
        state.pinchSnapshot = LibraryPinchSnapshot(
            sections: cachedSections,
            itemByID: cachedItemByID,
            stackCounts: cachedStackCounts,
            sectionDayKeys: cachedSectionDayKeys,
            sectionMemories: cachedSectionMemories,
            showsPeopleStrip: showsPeople,
            visiblePeopleEntries: visiblePeopleEntries,
            showsPeopleRelationFilter: showsPeopleRelationFilter,
            peopleRelationFilter: peopleRelationFilter
        )
    }

    /// The person index for the store's faces, worked out again only when
    /// photos or faces moved.
    @MainActor private static var personIndexMemo: (store: ObjectIdentifier, revision: Int, index: [String: Set<String>])?

    private func currentPersonIndex() -> [String: Set<String>] {
        let id = ObjectIdentifier(store)
        if let memo = Self.personIndexMemo, memo.store == id, memo.revision == store.photoFaceRevision {
            return memo.index
        }
        let index: [String: Set<String>] = store.personIDsByPhoto()
        Self.personIndexMemo = (store: id, revision: store.photoFaceRevision, index: index)
        return index
    }

    /// The full regroup with the filters and sections worked out on a
    /// background thread from each photo's cached facts. The main thread only
    /// reads the photos that changed, asks the search index, folds bursts and
    /// shows the result. False when the filters ask for something only the
    /// main-thread pass knows; true once the result is shown, or when this
    /// pass was overtaken by a newer one.
    private func regroupOffMainThread(
        key: Int,
        baseKey: Int,
        photoFaceRevision: Int,
        personIndex: [String: Set<String>],
        searchMatches: Set<String>?,
        relevanceScores: [String: Int]? = nil
    ) async -> Bool {
        #if DEBUG
        var stepStarted: CFTimeInterval = CACurrentMediaTime()
        let step: (String) -> Void = { (name: String) -> Void in
            PageProbe.tally("regroup step: " + name, seconds: CACurrentMediaTime() - stepStarted)
            stepStarted = CACurrentMediaTime()
        }
        #endif
        let currentCriteria: LibraryFilterCriteria = criteria
        guard LibraryRegroupEngine.canRun(criteria: currentCriteria, searchMatches: searchMatches) else { return false }
        let gridAtStart: Int = Self.gridGeneration
        let editMarkAtStart: LibraryStore.PhotoEditMark = store.photoEditMark
        let scopeIDs: Set<String>? = selection.libraryScope?.itemIDs
        let editingItemID: String? = state.focusedMemoryItemID
        // The stack model is shared with the other pages and lives on the
        // main actor; its index is a plain value the background pass folds by.
        let stackIndex = stacks.update(
            items: allItems,
            decisions: stackRecords,
            photosKey: stackPhotosKey,
            photoCount: stackPhotoCount,
            storePhotos: store.liveStackPhotoList()
        )
        #if DEBUG
        step("stacks update")
        #endif
        // Read on the main thread (only the photos that changed); the two
        // lists of every photo's facts are put together by the background
        // task, which takes them from the loan, so nothing here holds them.
        // The photos the grid shows are looked up there too, in the store's
        // id map as it is now (no await until the task starts); used only if
        // the map is the same when the pass is back (`makeResult`).
        guard let loan: LibraryRegroupLoan = await LibraryPhotoFactsCache.shared.factsSnapshot(
            store: store,
            memories: memoryRecords,
            overrides: placeOverrides,
            favoritesMatter: currentCriteria.favoritesOnly
        ).map({ (photos: LibraryPhotoFactsSnapshot) -> LibraryRegroupLoan in
            LibraryRegroupLoan(items: store.liveItems(), photos: photos)
        }) else { return true }
        #if DEBUG
        step("photo facts")
        PageProbe.event("library: photo facts ready")
        #endif
        let input: LibraryRegroupEngine.Input = regroupInput(
            facts: (regular: [], screenshots: []),
            criteria: currentCriteria,
            scopeIDs: scopeIDs,
            editingItemID: editingItemID,
            personIndex: personIndex,
            searchMatches: searchMatches,
            stackIndex: stackIndex
        )
        #if DEBUG
        step("background input")
        let backgroundStarted: CFTimeInterval = CACurrentMediaTime()
        #endif
        // A pass still running for other filters is stopped: nobody will see
        // it. One for the same filters runs on, so a library that keeps
        // changing (an import) still gets each finished pass shown.
        let cancellation = LibraryRegroupEngine.Cancellation()
        if let running = Self.runningPass, running.baseKey != baseKey { running.cancellation.cancel() }
        Self.runningPass = (baseKey: baseKey, cancellation: cancellation)
        let bestMatchesTitle = String(localized: "Best matches")
        let finished: LibraryRegroupEngine.Output? = await Task.detached(priority: .userInitiated) {
            () -> LibraryRegroupEngine.Output? in
            // A pass already overtaken does not put the lists together.
            guard !cancellation.isCancelled, let facts = loan.takePhotos()?.facts() else { return nil }
            let filled: LibraryRegroupEngine.Input = input.with(items: facts.regular, screenshots: facts.screenshots)
            guard var output: LibraryRegroupEngine.Output = LibraryRegroupEngine.run(filled, cancellation: cancellation) else { return nil }
            if let relevanceScores, !relevanceScores.isEmpty {
                var dateByID: [String: Date] = [:]
                var videoIDs = Set<String>()
                var dayKeyByID: [String: String] = [:]
                for item in facts.regular {
                    if let d = item.captureDate { dateByID[item.id] = d }
                    if item.kindRaw == MediaKind.video.rawValue { videoIDs.insert(item.id) }
                    if let dk = item.dayKey { dayKeyByID[item.id] = dk }
                }
                for item in facts.screenshots {
                    if let d = item.captureDate { dateByID[item.id] = d }
                    if item.kindRaw == MediaKind.video.rawValue { videoIDs.insert(item.id) }
                    if let dk = item.dayKey { dayKeyByID[item.id] = dk }
                }
                output = Self.applyingSearchRelevance(
                    to: output,
                    scores: relevanceScores,
                    captureDateByID: dateByID,
                    videoIDs: videoIDs,
                    dayKeyByID: dayKeyByID,
                    stackIndex: input.stackIndex,
                    sectionTitle: bestMatchesTitle
                )
            }
            if let items: LibraryLiveItems = loan.items {
                loan.models = LibraryRegroupModels(output, lookup: items)
            }
            return output
        }.value
        let lookedUp: LibraryRegroupModels? = loan.end()
        if Self.runningPass?.cancellation === cancellation { Self.runningPass = nil }
        #if DEBUG
        // Wall time of the background pass; the main thread was free meanwhile.
        PageProbe.tally("regroup background pass", seconds: CACurrentMediaTime() - backgroundStarted)
        stepStarted = CACurrentMediaTime()
        #endif
        guard let output = finished else { return true }
        // Overtaken: shown only when just the photos moved since it started,
        // none of them was removed, and no newer pass was shown, so the grid
        // keeps up while an import adds photos.
        let isCurrent: Bool = !Task.isCancelled && groupingKey == key
        if !isCurrent {
            #if DEBUG
            PageProbe.tally("regroup step: overtaken pass", seconds: 0)
            #endif
            guard groupingKey(includingPhotos: false) == baseKey, Self.gridGeneration == gridAtStart else { return true }
            // A photo it shows that was removed meanwhile would still be
            // named in the grid and the viewer's list; the newer pass shows
            // that change. A photo added meanwhile is not in it, so is fine.
            guard let edited = store.photosEdited(since: editMarkAtStart) else { return true }
            let namesRemovedPhoto: Bool = edited.contains { (id: String) -> Bool in
                store.liveItem(id: id) == nil
                    && (output.filteredIDs.contains(id) || output.publishedIDs.contains(id) || output.visibleIDs.last == id)
            }
            guard !namesRemovedPhoto else { return true }
        }

        let result: LibraryRegroupResult = makeResult(
            output,
            personIndex: personIndex,
            baseKey: baseKey,
            photoFaceRevision: photoFaceRevision,
            models: lookedUp
        )
        show(result, key: key)
        Self.lastRegroup = (key: key, result: result)
        #if DEBUG
        step("show")
        #endif
        return true
    }

    /// The input of the facts pass: the facts, the filters and what the
    /// main actor holds (scope, the photo being edited, chapter names,
    /// places). The background pass hands in no facts and fills them in
    /// itself (`Input.with`).
    private func regroupInput(
        facts: (regular: [LibraryPhotoFacts], screenshots: [LibraryPhotoFacts]),
        criteria currentCriteria: LibraryFilterCriteria,
        scopeIDs: Set<String>?,
        editingItemID: String?,
        personIndex: [String: Set<String>],
        searchMatches: Set<String>?,
        stackIndex: PhotoStackIndex
    ) -> LibraryRegroupEngine.Input {
        let tripNames: [String: String] = self.tripNames.names
        let authorIDs = currentCriteria.memoryFilter.needsAuthorSplit
            ? LibraryRegroupEngine.authorMemoryMediaIDs(from: memoryRecords)
            : nil
        return LibraryRegroupEngine.Input(
            items: facts.regular,
            screenshots: facts.screenshots,
            scopeIDs: scopeIDs,
            criteria: currentCriteria,
            editingItemID: editingItemID,
            personIDsByMediaID: personIndex,
            searchMatches: searchMatches,
            places: LibraryPhotoFactsCache.shared.places,
            tripNames: tripNames,
            stackIndex: stackIndex,
            calendar: .current,
            ownMemoryMediaIDs: authorIDs?.own,
            partnerMemoryMediaIDs: authorIDs?.partner
        )
    }

    /// A finished facts pass as the page shows it: only the photos the grid
    /// shows are looked up, by id, in the store. `models` were looked up off
    /// the main thread with the pass, in the store's id map as it was when
    /// the pass started: used when that map is still the one the store
    /// answers from, else everything is looked up again here.
    private func makeResult(
        _ output: LibraryRegroupEngine.Output,
        personIndex: [String: Set<String>],
        baseKey: Int,
        photoFaceRevision: Int,
        models offMain: LibraryRegroupModels? = nil
    ) -> LibraryRegroupResult {
        let models: LibraryRegroupModels
        if let offMain, offMain.generation == store.liveItemsGeneration {
            models = offMain
            #if DEBUG
            PageProbe.tally("regroup step: photos looked up off the main thread")
            #endif
        } else {
            #if DEBUG
            let started: CFTimeInterval = CACurrentMediaTime()
            defer { PageProbe.job("library: photos looked up on the main thread", since: started) }
            #endif
            models = LibraryRegroupModels(output, lookup: store.liveItems())
        }
        return LibraryRegroupResult(
            personIndex: personIndex,
            itemByID: models.itemByID,
            sections: output.sections,
            unfoldedSectionItems: models.unfoldedSectionItems,
            stackCounts: output.stackCounts,
            visibleCount: output.visibleIDs.count,
            gridSections: models.gridSections,
            orderedItemIDs: models.orderedItemIDs,
            viewerItemIDs: models.viewerItemIDs,
            sectionItems: models.sectionItems,
            sectionDayKeys: output.sectionDayKeys,
            publishedIDs: output.publishedIDs,
            filteredIDs: output.filteredIDs,
            unfolded: output.unfolded,
            baseKey: baseKey,
            photoFaceRevision: photoFaceRevision,
            stackGeneration: stacks.generation
        )
    }

    /// The first grid from each photo's facts, at once on the main thread
    /// (see `regroup`). The facts come from the photo replica's records
    /// when it answers, so the photos' models are not read; they stay for
    /// the background passes after it. False when the filters ask for
    /// something only the model pass knows (`LibraryRegroupEngine.canRun`),
    /// or when the facts would have to come from the models
    /// (`LibraryPhotoFactsCache.factsNow`).
    private func regroupFirstGridFromFacts(
        key: Int,
        baseKey: Int,
        photoFaceRevision: Int,
        personIndex: [String: Set<String>],
        searchMatches: Set<String>?,
        relevanceScores: [String: Int]? = nil
    ) -> Bool {
        let currentCriteria: LibraryFilterCriteria = criteria
        guard LibraryRegroupEngine.canRun(criteria: currentCriteria, searchMatches: searchMatches) else { return false }
        #if DEBUG
        var stepStarted: CFTimeInterval = CACurrentMediaTime()
        let step: (String) -> Void = { (name: String) -> Void in
            PageProbe.tally("regroup step: first grid " + name, seconds: CACurrentMediaTime() - stepStarted)
            stepStarted = CACurrentMediaTime()
        }
        #endif
        guard let facts = LibraryPhotoFactsCache.shared.factsNow(
            store: store,
            memories: memoryRecords,
            overrides: placeOverrides,
            favoritesMatter: currentCriteria.favoritesOnly
        ) else {
            #if DEBUG
            PageProbe.tally("regroup step: first grid on the models (unsaved edit, or too many photos without a record)")
            #endif
            return false
        }
        #if DEBUG
        step("photo facts")
        #endif
        let stackIndex = stacks.update(
            items: allItems,
            decisions: stackRecords,
            photosKey: stackPhotosKey,
            photoCount: stackPhotoCount,
            storePhotos: store.liveStackPhotoList()
        )
        #if DEBUG
        step("stacks update")
        #endif
        let input: LibraryRegroupEngine.Input = regroupInput(
            facts: facts,
            criteria: currentCriteria,
            scopeIDs: selection.libraryScope?.itemIDs,
            editingItemID: state.focusedMemoryItemID,
            personIndex: personIndex,
            searchMatches: searchMatches,
            stackIndex: stackIndex
        )
        guard var output = LibraryRegroupEngine.run(input) else { return false }
        if let relevanceScores, !relevanceScores.isEmpty {
            var dateByID: [String: Date] = [:]
            var videoIDs = Set<String>()
            var dayKeyByID: [String: String] = [:]
            for item in facts.regular {
                if let d = item.captureDate { dateByID[item.id] = d }
                if item.kindRaw == MediaKind.video.rawValue { videoIDs.insert(item.id) }
                if let dk = item.dayKey { dayKeyByID[item.id] = dk }
            }
            for item in facts.screenshots {
                if let d = item.captureDate { dateByID[item.id] = d }
                if item.kindRaw == MediaKind.video.rawValue { videoIDs.insert(item.id) }
                if let dk = item.dayKey { dayKeyByID[item.id] = dk }
            }
            output = Self.applyingSearchRelevance(
                to: output,
                scores: relevanceScores,
                captureDateByID: dateByID,
                videoIDs: videoIDs,
                dayKeyByID: dayKeyByID,
                stackIndex: stackIndex,
                sectionTitle: String(localized: "Best matches")
            )
        }
        #if DEBUG
        step("pass")
        #endif
        let result: LibraryRegroupResult = makeResult(output, personIndex: personIndex, baseKey: baseKey, photoFaceRevision: photoFaceRevision)
        show(result, key: key)
        Self.lastRegroup = (key: key, result: result)
        #if DEBUG
        step("show")
        #endif
        return true
    }

    /// Counts each time the grid was set, by any path, so an overtaken pass
    /// is shown only when nothing was shown since it started.
    @MainActor private static var gridGeneration = 0
    /// The background pass in flight and the filters it was started for.
    @MainActor private static var runningPass: (baseKey: Int, cancellation: LibraryRegroupEngine.Cancellation)?

    /// The full regroup on the main thread, for filters the background pass
    /// does not cover (possible screenshots, tags, a search the index could
    /// not answer).
    private func regroupOnMainThread(
        key: Int,
        baseKey: Int,
        photoFaceRevision: Int,
        personIndex: [String: Set<String>],
        searchMatches: Set<String>?,
        relevanceScores: [String: Int]? = nil
    ) {
        #if DEBUG
        var stepStarted: CFTimeInterval = CACurrentMediaTime()
        let step: (String) -> Void = { (name: String) -> Void in
            PageProbe.tally("regroup step: " + name, seconds: CACurrentMediaTime() - stepStarted)
            stepStarted = CACurrentMediaTime()
        }
        #endif
        // `allItems` builds a new array each time it is read. Photos a batch
        // removed are left out until its last slice rebuilds the lists.
        let all = allItems.filter { !store.isRemovedPendingRebuild($0.id) }
        #if DEBUG
        step("allItems")
        #endif
        cachedPersonIndex = personIndex
        // A scope from another screen narrows the grid only; the published
        // ids below stay on the regular filters so the maps do not shrink.
        // Between the slices of a large batch the lists still hold photos
        // it removed; those must not be read.
        let liveItems: [MediaItem] = items.filter { !store.isRemovedPendingRebuild($0.id) }
        let scopedItems = selection.libraryScope.map { scope in
            liveItems.filter { scope.itemIDs.contains($0.id) }
        } ?? liveItems
        #if DEBUG
        step("scope")
        #endif
        // One call for all three results, so each photo is tested once.
        let passes = LibraryFilterEngine.regroupPasses(
            scopedItems: scopedItems,
            allItems: all,
            hasScope: selection.libraryScope != nil,
            criteria: criteria,
            editingItemID: state.focusedMemoryItemID,
            personIDsByMediaID: personIndex,
            searchMatches: searchMatches
        )
        #if DEBUG
        step("filter passes")
        #endif
        let filtered = passes.filtered
        let visible = passes.visible
        let visibleByID: [String: MediaItem] = passes.visibleByID()
        cachedItemByID = visibleByID
        #if DEBUG
        step("item by id")
        #endif
        // A burst is one cell showing its cover, and counts as one photo.
        let stackIndex = stacks.update(
            items: all,
            decisions: stackRecords,
            photosKey: stackPhotosKey,
            photoCount: stackPhotoCount,
            storePhotos: store.liveStackPhotoList()
        )
        #if DEBUG
        step("stacks update")
        #endif
        let unfolded: [LibrarySection]
        if let relevanceScores, !relevanceScores.isEmpty {
            let dateByID: [String: Date] = visibleByID.compactMapValues { (item: MediaItem) -> Date? in item.effectiveCaptureDate }
            let orderedIDs = Self.relevanceOrderedIDs(
                itemIDs: visible.map(\.id),
                scores: relevanceScores,
                captureDateByID: dateByID
            )
            let videoCount = visible.filter { $0.kind == .video }.count
            unfolded = orderedIDs.isEmpty ? [] : [
                LibrarySection(
                    id: "search.relevance",
                    title: String(localized: "Best matches"),
                    itemIDs: orderedIDs,
                    startDate: nil,
                    endDate: nil,
                    videoCount: videoCount
                )
            ]
        } else {
            unfolded = LibraryFilterEngine.sections(forVisibleItems: visible, by: grouping, sortOrder: .newestFirst)
        }
        #if DEBUG
        step("sections")
        #endif
        let folded = LibraryFilterEngine.folding(unfolded, with: stackIndex)
        #if DEBUG
        step("folding")
        #endif
        let slide: Animation? = removalSlide(to: folded.sections)
        withSlide(slide) {
            cachedSections = folded.sections
            cachedStackCounts = folded.stackCounts
        }
        cachedUnfoldedSectionItems = Dictionary(unfolded.map { ($0.id, $0.itemIDs) }, uniquingKeysWith: { first, _ in first })
        cachedVisibleCount = visible.count
        cachedHasScope = selection.libraryScope != nil
        let gridSections: [[String]] = cachedSections.map(\.itemIDs)
        let orderedItemIDs: [String] = gridSections.flatMap { $0 }
        let viewerItemIDs: [String] = unfolded.flatMap(\.itemIDs)
        state.setGridSections(gridSections, orderedItemIDs: orderedItemIDs, viewerItemIDs: viewerItemIDs, scope: selection.libraryScope?.title)
        preseededIdentity = nil
        hasGrouped = true
        Self.gridGeneration &+= 1
        #if DEBUG
        step("publish sections")
        #endif
        // Day memories are matched per section; reading every photo's day in
        // the section's body repeated that pass on each render.
        var sectionDayKeys: [String: Set<String>] = [:]
        sectionDayKeys.reserveCapacity(cachedSections.count)
        var sectionItemsByID: [String: [MediaItem]] = [:]
        sectionItemsByID.reserveCapacity(cachedSections.count)
        for section in cachedSections {
            let sectionItems: [MediaItem] = section.itemIDs.compactMap { cachedItemByID[$0] }
            sectionItemsByID[section.id] = sectionItems
            let keys: Set<String> = Set(sectionItems.compactMap { PhotoNoteDay.key(for: $0) })
            sectionDayKeys[section.id] = keys
        }
        withSlide(slide) { cachedSectionItems = sectionItemsByID }
        #if DEBUG
        step("section items + day keys")
        #endif
        // Matched here, with the sections and their day keys, so both caches
        // land in this one update instead of the section list being built
        // again after an onChange sees the new day keys.
        let memories: [String: [CollectionMemory]] = LibrarySectionMemories.make(
            sections: cachedSections,
            dayKeysBySection: sectionDayKeys,
            memories: collectionMemories
        )
        #if DEBUG
        step("memories match")
        #endif
        if sectionDayKeys != cachedSectionDayKeys {
            cachedSectionDayKeys = sectionDayKeys
        }
        applySectionMemories(memories)
        #if DEBUG
        step("apply memories")
        #endif
        let publishedVisible = passes.publishedIDs
        if selection.visibleItemIDs != publishedVisible { selection.visibleItemIDs = publishedVisible }
        if selection.libraryFiltersActive != criteria.isFiltered { selection.libraryFiltersActive = criteria.isFiltered }
        trimSelectionToVisible()
        if let focus = selection.focusedItemID,
           !filtered.contains(where: { $0.id == focus }),
           !selection.shouldRevealSelectionInLibrary {
            selection.focusedItemID = selection.selectedItemIDs.first
        }
        #if DEBUG
        step("selection")
        #endif
        // Stored last, under the key taken before anything was read, so only a
        // finished regroup is ever reused.
        let result = LibraryRegroupResult(
            personIndex: personIndex,
            itemByID: cachedItemByID,
            sections: cachedSections,
            unfoldedSectionItems: cachedUnfoldedSectionItems,
            stackCounts: cachedStackCounts,
            visibleCount: cachedVisibleCount,
            gridSections: gridSections,
            orderedItemIDs: orderedItemIDs,
            viewerItemIDs: viewerItemIDs,
            sectionItems: sectionItemsByID,
            sectionDayKeys: sectionDayKeys,
            publishedIDs: passes.publishedIDs,
            filteredIDs: Set(filtered.map(\.id)),
            unfolded: unfolded,
            baseKey: baseKey,
            photoFaceRevision: photoFaceRevision,
            stackGeneration: stacks.generation
        )
        recordDisplayedRegroup(key: key)
        Self.lastRegroup = (key: key, result: result)
    }

    /// A save that moved only a few photos (a place name found, a time zone
    /// repaired) is patched into the last regroup: only the sections those
    /// photos left or joined are built, folded and read again. Every other
    /// input must be what the last regroup used, no filter or scope may be
    /// on, and the store must name the photos; otherwise this returns false
    /// and the full regroup runs. `LibrarySectionPatchTests` hold the
    /// sections to a full rebuild.
    private func patchRegroup(
        _ old: LibraryRegroupResult,
        key: Int,
        baseKey: Int,
        photoFaceRevision: Int
    ) -> Bool {
        guard old.baseKey == baseKey,
              old.photoFaceRevision != photoFaceRevision,
              !criteria.isFiltered,
              selection.libraryScope == nil,
              old.visibleCount == items.count,
              let changed = store.changedPhotoIDs(sincePhotoFaceRevision: old.photoFaceRevision),
              changed.count <= Self.patchLimit
        else { return false }
        #if DEBUG
        let started: CFTimeInterval = CACurrentMediaTime()
        #endif
        let all = allItems
        // The stack model is shared; a change in its folding is a full regroup.
        let stackIndex = stacks.update(
            items: all,
            decisions: stackRecords,
            photosKey: stackPhotosKey,
            photoCount: stackPhotoCount,
            storePhotos: store.liveStackPhotoList()
        )
        guard stacks.generation == old.stackGeneration else { return false }

        // Only photos the grid shows; a trashed or screenshot photo that
        // changed is not in any section.
        var itemByID: [String: MediaItem] = old.itemByID
        var shownChanged = Set<String>()
        for id in changed where itemByID[id] != nil {
            guard let model = store.itemsByID[id] else { return false }
            itemByID[id] = model
            shownChanged.insert(id)
        }
        guard let patch = LibrarySectionPatch.sections(
            old.unfolded,
            itemByID: itemByID,
            changedIDs: shownChanged,
            grouping: grouping,
            sortOrder: .newestFirst
        ) else { return false }
        let folded = LibrarySectionPatch.folding(
            unfolded: patch.sections,
            oldFolded: old.sections,
            oldStackCounts: old.stackCounts,
            affectedIDs: patch.affectedIDs,
            with: stackIndex
        )

        cachedPersonIndex = old.personIndex
        cachedItemByID = itemByID
        let slide: Animation? = removalSlide(to: folded.sections)
        withSlide(slide) { cachedSections = folded.sections }
        var unfoldedItems: [String: [String]] = old.unfoldedSectionItems
        for id in patch.affectedIDs { unfoldedItems[id] = nil }
        for section in patch.sections where patch.affectedIDs.contains(section.id) {
            unfoldedItems[section.id] = section.itemIDs
        }
        cachedUnfoldedSectionItems = unfoldedItems
        withSlide(slide) { cachedStackCounts = folded.stackCounts }
        cachedVisibleCount = old.visibleCount
        cachedHasScope = false
        let gridSections: [[String]] = folded.sections.map(\.itemIDs)
        let orderedItemIDs: [String] = gridSections.flatMap { $0 }
        let viewerItemIDs: [String] = patch.sections.flatMap(\.itemIDs)
        state.setGridSections(gridSections, orderedItemIDs: orderedItemIDs, viewerItemIDs: viewerItemIDs)
        preseededIdentity = nil
        hasGrouped = true
        Self.gridGeneration &+= 1
        var sectionItemsByID: [String: [MediaItem]] = old.sectionItems
        var sectionDayKeys: [String: Set<String>] = old.sectionDayKeys
        for id in patch.affectedIDs {
            sectionItemsByID[id] = nil
            sectionDayKeys[id] = nil
        }
        for section in folded.sections where patch.affectedIDs.contains(section.id) {
            let sectionItems: [MediaItem] = section.itemIDs.compactMap { itemByID[$0] }
            sectionItemsByID[section.id] = sectionItems
            sectionDayKeys[section.id] = Set(sectionItems.compactMap { PhotoNoteDay.key(for: $0) })
        }
        withSlide(slide) { cachedSectionItems = sectionItemsByID }
        let memories: [String: [CollectionMemory]] = LibrarySectionMemories.make(
            sections: folded.sections,
            dayKeysBySection: sectionDayKeys,
            memories: collectionMemories
        )
        if sectionDayKeys != cachedSectionDayKeys {
            cachedSectionDayKeys = sectionDayKeys
        }
        applySectionMemories(memories)
        // No photo came or went and no filter is on, so the published and
        // filtered ids are the last regroup's.
        if selection.visibleItemIDs != old.publishedIDs { selection.visibleItemIDs = old.publishedIDs }
        if selection.libraryFiltersActive != criteria.isFiltered { selection.libraryFiltersActive = criteria.isFiltered }
        trimSelectionToVisible()
        if let focus = selection.focusedItemID,
           !old.filteredIDs.contains(focus),
           !selection.shouldRevealSelectionInLibrary {
            selection.focusedItemID = selection.selectedItemIDs.first
        }
        let result = LibraryRegroupResult(
            personIndex: old.personIndex,
            itemByID: itemByID,
            sections: folded.sections,
            unfoldedSectionItems: unfoldedItems,
            stackCounts: folded.stackCounts,
            visibleCount: old.visibleCount,
            gridSections: gridSections,
            orderedItemIDs: orderedItemIDs,
            viewerItemIDs: viewerItemIDs,
            sectionItems: sectionItemsByID,
            sectionDayKeys: sectionDayKeys,
            publishedIDs: old.publishedIDs,
            filteredIDs: old.filteredIDs,
            unfolded: patch.sections,
            baseKey: baseKey,
            photoFaceRevision: photoFaceRevision,
            stackGeneration: stacks.generation
        )
        recordDisplayedRegroup(key: key)
        Self.lastRegroup = (key: key, result: result)
        #if DEBUG
        // The count in the milliseconds column: one "ms" per patched photo.
        PageProbe.tally("regroup patched photos", seconds: Double(shownChanged.count) / 1_000)
        PageProbe.tally("regroup patched", seconds: CACurrentMediaTime() - started)
        #endif
        return true
    }

    /// More changed photos than this regroup in full: patching that many
    /// sections is no cheaper.
    private static let patchLimit = 2_000

    /// Writes newly matched section memories, but only when the ids a section
    /// shows differ. A regroup that finds the same memories must not redraw the
    /// section list, which at 20,000 photos is the whole page.
    private func applySectionMemories(_ memories: [String: [CollectionMemory]]) {
        guard !LibrarySectionMemories.sameIDs(cachedSectionMemories, memories) else { return }
        cachedSectionMemories = memories
    }

    /// Drops from the selection what the grid no longer shows. Written only
    /// when something leaves it: the selection is observed by every photo
    /// on screen (its frame, marks, menu), and an assignment that kept every
    /// id still made each of them draw again after every regroup.
    private func trimSelectionToVisible() {
        let visible: Set<String> = selection.visibleItemIDs ?? []
        guard !selection.selectedItemIDs.isSubset(of: visible) else { return }
        selection.selectedItemIDs.formIntersection(visible)
    }

    private func revealRequestedSelectionIfNeeded(in sections: [LibrarySection], using proxy: ScrollViewProxy) {
        guard selection.shouldRevealSelectionInLibrary,
              let focus = selection.focusedItemID else { return }

        guard let target = sections.first(where: { $0.itemIDs.contains(focus) }) else {
            // A shot inside a stack (Show in Library from the viewer): the
            // stack's cell stands for it.
            if let cell = stacks.stack(containing: focus)?.memberIDs.first(where: { cachedStackCounts[$0] != nil }) {
                selection.select(cell)
            }
            return
        }
        guard state.pendingRevealItemID != focus else { return }
        state.pendingRevealItemID = focus
        state.appearedRevealItemID = nil
        // Bring the section start into view so the lazy grid builds its cards;
        // the card's onAppear then triggers the final centring scroll. The
        // scroll-position binding gets the same section so its restore of
        // the previous position cannot win over the reveal.
        state.topSectionScrollID = LibraryScrollTarget.section(target.id)
        proxy.scrollTo(LibraryScrollTarget.section(target.id), anchor: .top)
        let selectionModel = selection
        let viewState = state
        // Fallback for a card that is already built and so never re-appears.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard viewState.pendingRevealItemID == focus else { return }
            finishReveal(of: focus, using: proxy, selection: selectionModel, state: viewState)
        }
    }

    private func finishReveal(of itemID: String, using proxy: ScrollViewProxy, selection: SelectionModel, state: LibraryViewState) {
        let target = LibraryScrollTarget.item(itemID)
        if reduceMotion {
            proxy.scrollTo(target, anchor: .center)
        } else {
            withAnimation(Motion.move) { proxy.scrollTo(target, anchor: .center) }
        }
        state.pendingRevealItemID = nil
        state.appearedRevealItemID = nil
        selection.shouldRevealSelectionInLibrary = false
    }

    /// Moves when a reveal is asked for, the photo in focus changes, or a
    /// grid is set (`gridGeneration`, moved by every write of the sections).
    /// It hashed every section's photo ids before, on each evaluation of the
    /// page's body: 50,000 ids on a large library, many times after an import.
    private var revealTrigger: Int {
        var hasher = Hasher()
        hasher.combine(selection.shouldRevealSelectionInLibrary)
        hasher.combine(selection.focusedItemID)
        hasher.combine(Self.gridGeneration)
        hasher.combine(cachedSections.count)
        return hasher.finalize()
    }

    // MARK: Search relevance & restrained entity autocomplete (A-08 + C-08)

    /// Restrained single-row bar shown only while a search query is active:
    /// up to 4 matching entity pills (`Person`, `PersonRelation`, `Place`,
    /// `Chapter`) on the leading side and a compact `Relevance | Time`
    /// segmented switcher on the trailing side.
    private var searchAccessoryBar: some View {
        let revision = LibraryAutocompleteCache.Revision(state: state, store: store, locale: locale)
        let suggestions = autocomplete.suggestions(for: query, revision: revision)
        return HStack(spacing: 12) {
            if !suggestions.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(suggestions) { suggestion in
                            Button {
                                setQuery(suggestion.queryText)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: Self.suggestionSymbol(for: suggestion.kind))
                                        .font(.caption)
                                        .foregroundStyle(Paper.accent)
                                    Text(verbatim: suggestion.title)
                                        .font(.caption)
                                        .foregroundStyle(Paper.ink)
                                        .lineLimit(1)
                                    if let subtitle = suggestion.subtitle, !subtitle.isEmpty {
                                        Text(verbatim: subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(Paper.muted)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Paper.well, in: Capsule())
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .help(suggestion.queryText)
                            .accessibilityIdentifier("library.search.suggestion.\(suggestion.id)")
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.never)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("library.search.suggestions")
            }

            Spacer(minLength: 8)

            Picker(String(localized: "Search order"), selection: $searchSortOrder) {
                ForEach(LibrarySearchSortOrder.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel(String(localized: "Search order"))
            .accessibilityIdentifier("library.search.sort")
        }
        .padding(.horizontal, PaperMetrics.screenInset)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .onChange(of: revision, initial: true) { _, next in
            autocomplete.refresh(for: next) {
                let names = tripNames
                return Self.buildAutocompleteCandidates(
                    peopleEntries: state.peopleEntries, places: store.places,
                    tripNames: names.names, realTripNames: names.realNames
                )
            }
        }
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: suggestions)
    }

    private static func suggestionSymbol(for kind: SearchSuggestion.Kind) -> String {
        switch kind {
        case .person: return "person.fill"
        case .relation: return "heart.fill"
        case .place: return "mappin.and.ellipse"
        case .chapter: return "book.closed.fill"
        }
    }

    /// Builds entity autocomplete candidates from named people, active
    /// relations, known places, and chapters.
    static func buildAutocompleteCandidates(
        peopleEntries: [PeopleStripEntry],
        places: [Place],
        tripNames: [String: String],
        realTripNames: [String: String] = [:]
    ) -> [SearchAutocomplete.Candidate] {
        var candidates: [SearchAutocomplete.Candidate] = []
        var activeRelations = Set<PersonRelationFilter>()

        // 1. Named people
        for entry in peopleEntries {
            guard let personID = entry.personID,
                  let rawName = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty
            else { continue }
            var terms: [String] = []
            var subtitle: String? = nil
            if let relation = entry.relation {
                let label = PeopleRelationStore.label(relation)
                subtitle = label
                terms.append(label)
                terms.append(contentsOf: relation.searchWords)
                terms.append(contentsOf: relation.wordBoundarySearchWords)
                for filter in PersonRelationFilter.allCases where filter != .all && filter.matches(relation) {
                    activeRelations.insert(filter)
                }
            }
            candidates.append(SearchAutocomplete.Candidate(
                id: "person.\(personID)",
                kind: .person,
                title: rawName,
                subtitle: subtitle,
                queryText: rawName,
                matchTerms: terms,
                weight: entry.photoCount,
                personID: personID
            ))
        }

        // 2. Active relation categories present in this library
        if activeRelations.contains(.family) {
            let title = String(localized: "Family")
            candidates.append(SearchAutocomplete.Candidate(
                id: "relation.family",
                kind: .relation,
                title: title,
                subtitle: String(localized: "People"),
                queryText: title,
                matchTerms: ["家人", "family", "familie", "父母", "爸爸", "妈妈"],
                weight: 50
            ))
        }
        if activeRelations.contains(.meAndPartner) {
            let title = String(localized: "Sweetheart")
            candidates.append(SearchAutocomplete.Candidate(
                id: "relation.sweetheart",
                kind: .relation,
                title: title,
                subtitle: String(localized: "People"),
                queryText: title,
                matchTerms: ["恋人", "sweetheart", "partner", "partnerin", "wife", "husband"],
                weight: 60
            ))
        }
        if activeRelations.contains(.friends) {
            let title = String(localized: "Friends")
            candidates.append(SearchAutocomplete.Candidate(
                id: "relation.friends",
                kind: .relation,
                title: title,
                subtitle: String(localized: "People"),
                queryText: title,
                matchTerms: ["朋友", "闺蜜", "friend", "friends", "bestie", "freund", "freunde"],
                weight: 40
            ))
        }

        // 3. Places (deduplicated by folded display name)
        var seenPlaces = Set<String>()
        for place in places {
            guard let name = PlaceDisplayName.resolvedName(of: place)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty
            else { continue }
            let folded = SearchFolding.fold(name)
            guard !folded.isEmpty, seenPlaces.insert(folded).inserted else { continue }
            var terms = PlaceDisplayName.allNames(of: place)
            if let lat = place.latitude, let lon = place.longitude, let offline = OfflinePlaces.shipped {
                terms += offline.searchNames(at: GeoPoint(latitude: lat, longitude: lon))
            }
            candidates.append(SearchAutocomplete.Candidate(
                id: "place.\(place.id)",
                kind: .place,
                title: name,
                subtitle: String(localized: "Place"),
                queryText: name,
                matchTerms: terms,
                weight: 25
            ))
        }

        // 4. Chapters / trips
        var seenChapters = Set<String>()
        for (tripID, rawTitle) in tripNames {
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let folded = SearchFolding.fold(title)
            guard !folded.isEmpty, seenChapters.insert(folded).inserted else { continue }
            var matchTerms: [String] = []
            if let real = realTripNames[tripID]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !real.isEmpty, real != title {
                matchTerms.append(real)
            }
            candidates.append(SearchAutocomplete.Candidate(
                id: "chapter.\(tripID)",
                kind: .chapter,
                title: title,
                subtitle: String(localized: "Chapter"),
                queryText: title,
                matchTerms: matchTerms,
                weight: 15
            ))
        }

        return candidates
    }

    // MARK: People relation filter capsules (C-09)

    private var namedPeopleCount: Int {
        state.peopleEntries.filter { $0.personID != nil }.count
    }

    private var showsPeopleRelationFilter: Bool {
        PersonRelationFilter.shouldShow(namedPeopleCount: namedPeopleCount)
    }

    private var visiblePeopleEntries: [PeopleStripEntry] {
        guard showsPeopleRelationFilter else { return state.peopleEntries }
        return Self.filteredPeopleEntries(state.peopleEntries, by: peopleRelationFilter)
    }

    static func filteredPeopleEntries(
        _ entries: [PeopleStripEntry],
        by filter: PersonRelationFilter
    ) -> [PeopleStripEntry] {
        guard filter != .all else { return entries }
        return entries.filter { entry in
            entry.personID != nil && filter.matches(entry.relation)
        }
    }

    @ViewBuilder
    private var peopleSectionHeader: some View {
        if showsPeopleRelationFilter {
            HStack(spacing: 8) {
                ForEach(PersonRelationFilter.allCases) { filter in
                    let isSelected = peopleRelationFilter == filter
                    Button {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            peopleRelationFilter = filter
                        }
                    } label: {
                        Text(Self.relationFilterTitle(filter))
                            .font(.caption)
                            .foregroundStyle(isSelected ? Paper.accent : Paper.ink)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? Paper.accent.opacity(0.10) : Paper.well,
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("library.people.filter.\(filter.rawValue)")
                }
                Spacer(minLength: 0)
            }
            .padding(.bottom, 10)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("library.people.relationFilter")
        }
    }

    private static func relationFilterTitle(_ filter: PersonRelationFilter) -> String {
        switch filter {
        case .all: return String(localized: "All")
        case .meAndPartner: return String(localized: "Me & Sweetheart")
        case .family: return String(localized: "Family")
        case .friends: return String(localized: "Friends")
        }
    }

    // MARK: Relevance ordering helper (A-08)

    nonisolated static func relevanceOrderedIDs(
        itemIDs: [String],
        scores: [String: Int],
        captureDateByID: [String: Date]
    ) -> [String] {
        var seen = Set<String>()
        var unique: [String] = []
        unique.reserveCapacity(itemIDs.count)
        for id in itemIDs where seen.insert(id).inserted {
            unique.append(id)
        }
        return unique.sorted { lhs, rhs in
            let leftScore = scores[lhs] ?? 0
            let rightScore = scores[rhs] ?? 0
            if leftScore != rightScore { return leftScore > rightScore }
            let leftDate = captureDateByID[lhs] ?? .distantPast
            let rightDate = captureDateByID[rhs] ?? .distantPast
            if leftDate != rightDate { return leftDate > rightDate }
            return lhs < rhs
        }
    }

    nonisolated private static func applyingSearchRelevance(
        to output: LibraryRegroupEngine.Output,
        scores: [String: Int],
        captureDateByID: [String: Date],
        videoIDs: Set<String>,
        dayKeyByID: [String: String],
        stackIndex: PhotoStackIndex,
        sectionTitle: String
    ) -> LibraryRegroupEngine.Output {
        let allIDs = output.unfolded.flatMap(\.itemIDs)
        guard !allIDs.isEmpty else { return output }
        let ordered = relevanceOrderedIDs(
            itemIDs: allIDs,
            scores: scores,
            captureDateByID: captureDateByID
        )
        let videoCount = ordered.filter { videoIDs.contains($0) }.count
        let section = LibrarySection(
            id: "search.relevance",
            title: sectionTitle,
            itemIDs: ordered,
            startDate: nil,
            endDate: nil,
            videoCount: videoCount
        )
        let unfolded = [section]
        let folded = LibraryFilterEngine.folding(unfolded, with: stackIndex)
        var sectionDayKeys: [String: Set<String>] = [:]
        for foldedSection in folded.sections {
            sectionDayKeys[foldedSection.id] = Set(foldedSection.itemIDs.compactMap { dayKeyByID[$0] })
        }
        return LibraryRegroupEngine.Output(
            filteredIDs: output.filteredIDs,
            visibleIDs: output.visibleIDs,
            publishedIDs: output.publishedIDs,
            unfolded: unfolded,
            sections: folded.sections,
            stackCounts: folded.stackCounts,
            sectionDayKeys: sectionDayKeys
        )
    }
}

/// Sort mode for active search results in the Library (`A-08`).
enum LibrarySearchSortOrder: String, CaseIterable, Identifiable, Sendable {
    case relevance
    case time

    var id: String { rawValue }

    var title: String {
        switch self {
        case .relevance: return String(localized: "Relevance")
        case .time: return String(localized: "Time")
        }
    }
}

/// The page an empty library opens on: what Moments is for and the two ways
/// to bring photos in. While photos come in, the page's line says what is
/// happening, the import's own progress (the same as over the photos) takes
/// the buttons' place, and both buttons rest below it until the import ends
/// (review item 1). A folder stopped or not imported keeps its line here, with
/// Resume or Try Again.
private struct FirstLaunchImportView: View {
    let importAction: () -> Void
    @Environment(SharingController.self) private var sharing: SharingController?
    @Environment(ImportController.self) private var folders
    @Environment(PhotosImportController.self) private var photos

    var body: some View {
        let running: ImportController.Line.Entry? = folders.line.running
        let photosImporting: Bool = photos.state == .importing
        VStack(spacing: 20) {
            if let sharing {
                JoiningShareRow(sharing: sharing, waitsAfterJoined: true)
            }
            PaperPlaneMark()
            Text(String(localized: "Bring your photos into Moments"))
                .font(PaperType.hero)
                .foregroundStyle(LibraryPalette.ink)
            Text(subtitle(running: running, photosImporting: photosImporting))
                .multilineTextAlignment(.center)
                .foregroundStyle(LibraryPalette.muted)
                .frame(maxWidth: 400)
                .accessibilityIdentifier("library.firstLaunch.line")
            if let running {
                FolderImportProgressRow(running: running, showsMessage: false, barWidth: 240, font: .body)
            } else if photosImporting {
                photosProgressRow
            }
            if running != nil || photosImporting {
                HStack(spacing: 10) {
                    importPhotosButton
                    importFolderButton
                }
                .disabled(true)
            } else {
                // A folder stopped or not imported, or how an Apple Photos
                // import ended, with Resume or Try Again.
                let showsFolders: Bool = FolderImportStatusRows.hasContent(folders)
                let showsPhotos: Bool = PhotosImportStatusRows.hasContent(photos)
                if showsFolders || showsPhotos {
                    VStack(alignment: .leading, spacing: 4) {
                        if showsFolders { FolderImportStatusRows() }
                        if showsPhotos { PhotosImportStatusRows() }
                    }
                }
                importPhotosButton
                importFolderButton
                Text(String(
                    localized: "Got a shared link from your partner? Open it to join. Libraries on the same Apple Account sync automatically.",
                    table: "MainWindow"
                ))
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(LibraryPalette.muted)
                .frame(maxWidth: 400)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
                .shadow(color: Paper.shadow.opacity(0.05), radius: 6, y: 2)
                .padding(.top, 8)
                .accessibilityIdentifier("library.firstLaunch.hint")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.firstLaunch")
    }

    /// What the page is for; while photos come in, what is happening to them.
    private func subtitle(running: ImportController.Line.Entry?, photosImporting: Bool) -> String {
        if running != nil {
            let progress: ImportProgress = folders.progress
            if progress.phase == .readingMetadata {
                return String(localized: "Reading the dates and places of your photos; they'll show up here once they're read.")
            }
            if !progress.message.isEmpty { return progress.message }
        } else if photosImporting, !photos.progress.message.isEmpty {
            return photos.progress.message
        } else if !folders.line.leftOut.isEmpty || !folders.line.failed.isEmpty {
            // A folder brought nothing in: the line above the buttons says
            // why (review item 3).
            return String(localized: "Moments is still empty. You can choose another folder.")
        }
        return String(localized: "Import your photos, write a line under any of them, and look back on them chapter by chapter.")
    }

    private var importFolderButton: some View {
        Button(action: importAction) {
            Label(String(localized: "Import Folder…"), systemImage: "folder.badge.plus")
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("library.importFolder")
    }

    private var importPhotosButton: some View {
        Button {
            NotificationCenter.default.post(name: .momentsShowPhotosImport, object: nil)
        } label: {
            Label(String(localized: "Import from Apple Photos…"), systemImage: "photo.on.rectangle")
        }
        .buttonStyle(.borderedProminent)
        .tint(LibraryPalette.accent)
        .accessibilityIdentifier("library.importPhotos")
    }

    /// An Apple Photos import, laid out as a folder's: the bar, how far it
    /// is, and Cancel; its words are the page's line above.
    private var photosProgressRow: some View {
        let progress: ImportProgress = photos.progress
        return HStack(spacing: 10) {
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
                    .frame(width: 240)
            } else {
                WaitingLine()
            }
            if progress.total > 0 {
                Text("\(progress.completed)/\(progress.total)")
                    .rollingDigits(progress.completed)
                    .foregroundStyle(LibraryPalette.muted)
            }
            Button("Cancel") { photos.cancel() }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("photosImport.cancel")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photosImport.progress")
    }
}

/// Hosts `JoiningShareRow` over an existing library so a Mac that already has
/// local photos still shows join progress and failure/retry when opening an
/// invitation link, without making `LibraryView.body` observe `SharingController`.
private struct LibraryJoiningShareBanner: View {
    @Environment(SharingController.self) private var sharing: SharingController?

    var body: some View {
        if let sharing,
           sharing.joining != nil,
           JoiningShareRow.shouldShow(joining: sharing.joining, phase: sharing.phase, waitsAfterJoined: false) {
            JoiningShareRow(sharing: sharing, waitsAfterJoined: false)
                .padding(.horizontal, PaperMetrics.screenInset)
                .padding(.top, 10)
        }
    }
}

/// After the partner opens an invitation link: joining (and, on an empty
/// library, until the first shared photos arrive), or why it failed.
struct JoiningShareRow: View {
    let sharing: SharingController
    var waitsAfterJoined = true

    static func shouldShow(
        joining: SharingController.Joining?,
        phase: SharingController.Phase,
        waitsAfterJoined: Bool
    ) -> Bool {
        if case .failed = joining { return true }
        return isWaiting(joining: joining, phase: phase, waitsAfterJoined: waitsAfterJoined)
    }

    static func isWaiting(
        joining: SharingController.Joining?,
        phase: SharingController.Phase,
        waitsAfterJoined: Bool
    ) -> Bool {
        joining == .inProgress || (waitsAfterJoined && phase == .shared(isOwner: false))
    }

    private var isWaiting: Bool {
        Self.isWaiting(joining: sharing.joining, phase: sharing.phase, waitsAfterJoined: waitsAfterJoined)
    }

    var body: some View {
        if case .failed(let reason) = sharing.joining {
            VStack(spacing: 6) {
                Label(String(localized: "Couldn't join the shared chapters"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(LibraryPalette.ink)
                if let reason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(LibraryPalette.muted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                }
                HStack(spacing: 14) {
                    Button(String(localized: "Try Again")) {
                        Task { await sharing.retryJoining() }
                    }
                    .accessibilityIdentifier("library.joinShare.retry")
                    SendDiagnosticsButton(hasStore: true, asLink: true)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("library.joinShare.failed")
        } else if isWaiting {
            HStack(spacing: 8) {
                // design-allow: raw-spinner 定稿样稿里的一行：转圈和说明并排，不是等待浮层
                ProgressView().controlSize(.small)
                Text(String(localized: "Joining the shared chapters. The photos appear here in a moment."))
                    .foregroundStyle(LibraryPalette.ink)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("library.joinShare.waiting")
        }
    }
}

private struct LibrarySectionView: View {
    let section: LibrarySection
    let items: [MediaItem]
    let itemByID: [String: MediaItem]
    let state: LibraryViewState
    var stackCounts: [String: Int] = [:]
    /// The section's memories and the place notes its photos show, matched and
    /// queried once by the page instead of by every section.
    var memories: [CollectionMemory] = []
    var placeNotesByKey: [String: [PlaceNote]] = [:]
    /// The days its photos are on, each the photo's own day (`PhotoNoteDay`).
    var dayKeys: Set<String> = []

    @Environment(SelectionModel.self) private var selection
    @Environment(SharingController.self) private var sharing: SharingController?
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var renameForMeRequest: PrivateChapterNamePolicy.SheetRequest?

    private var sectionTripID: String? {
        section.id.hasPrefix("trip:") ? String(section.id.dropFirst("trip:".count)) : nil
    }

    private var sectionRealTitle: String? {
        guard let tripID = sectionTripID, section.id != "trip:unassigned" else { return nil }
        return items.first(where: { $0.trip?.id == tripID })?.trip?.effectiveName
    }

    private var sectionGreyLine: String? {
        guard let tripID = sectionTripID, let realTitle = sectionRealTitle else { return nil }
        return PrivateChapterNamePolicy.greyLine(
            tripID: tripID,
            realTitle: realTitle,
            sharing: sharing,
            ownerDisplayName: partnerName
        )
    }

    private func selectSection() {
        selection.select(section.itemIDs, focus: section.itemIDs.first)
    }

    /// The heading and the section's grid are children of the Library's lazy
    /// stack. The grid reads `state.gridColumns` in `LibrarySectionGrid` so a
    /// zoom step change never rebuilds section headers.
    var body: some View {
        #if DEBUG
        // How often SwiftUI asks for it, per probe phase.
        let _ = PageProbe.tally("body: library section")
        #endif
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                // Like a moment title in Photos: click selects the section's
                // photos, and the menu goes to the trip or the map. A trip's
                // name also changes in place on double-click.
                HStack(spacing: 0) {
                    if let tripID = sectionTripID, section.id != "trip:unassigned" {
                        EditableTripTitle(tripID: tripID, title: section.title, onClick: selectSection)
                            .accessibilityAction(named: Text(String(localized: "Select these photos"))) { selectSection() }
                    } else {
                        Button { selectSection() } label: {
                            Text(section.title)
                                .font(PaperType.title)
                                .foregroundStyle(LibraryPalette.ink)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Select these photos"))
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("library.section.\(section.id)")
                .contextMenu {
                    Button(String(localized: "Select these photos")) { selectSection() }
                    if let tripID = sectionTripID, section.id != "trip:unassigned" {
                        Button(String(localized: "Open Chapter")) { selection.showTrip(tripID) }
                        if let realTitle = sectionRealTitle,
                           PrivateChapterNamePolicy.canShowMenuItem(for: tripID, sharing: sharing) {
                            Button(String(localized: "Rename for me…", table: "MainWindow")) {
                                renameForMeRequest = PrivateChapterNamePolicy.SheetRequest(id: tripID, realTitle: realTitle)
                            }
                            .accessibilityIdentifier("library.section.renameForMe.\(tripID)")
                        }
                    }
                }
                .sheet(item: $renameForMeRequest) { request in
                    PrivateChapterNameSheet(tripID: request.id, realTitle: request.realTitle)
                }
                Text(dateSpan)
                    .font(.caption)
                    .foregroundStyle(LibraryPalette.muted)
                    .accessibilityIdentifier("library.heading.dates.\(section.id)")
                // A chapter's photos lead to the chapter: its days, places,
                // people and map.
                if let tripID = sectionTripID, section.id != "trip:unassigned" {
                    Button { selection.showTrip(tripID) } label: {
                        Image(systemName: "book.pages")
                            .font(.caption)
                            .foregroundStyle(LibraryPalette.muted)
                            .frame(width: 22, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Open Chapter"))
                    .accessibilityLabel(String(localized: "Open Chapter"))
                    .accessibilityIdentifier("library.chapter-link.\(tripID)")
                }
                // Who is in these photos.
                if !state.peopleEntries.isEmpty {
                    LibrarySectionFaces(sectionID: section.id, itemIDs: section.itemIDs, state: state)
                }
                Spacer()
                Text(TripText.counts(section.media))
                    .font(.caption)
                    .rollingDigits(section.media.photos + section.media.videos)
                    .foregroundStyle(LibraryPalette.muted)
                    .accessibilityIdentifier("library.heading.counts.\(section.id)")
            }

            if let sectionGreyLine, let tripID = sectionTripID {
                Text(sectionGreyLine)
                    .font(.caption)
                    .foregroundStyle(LibraryPalette.muted)
                    .lineLimit(1)
                    .accessibilityIdentifier("library.section.realName.\(tripID)")
            }

            CollectionMemoryLines(memories: memories)
        }
        .padding(.bottom, 12)
        .id(LibraryScrollTarget.section(section.id))

        LibrarySectionGrid(
            sectionID: section.id,
            itemIDs: section.itemIDs,
            itemByID: itemByID,
            state: state,
            stackCounts: stackCounts,
            placeNotesByKey: placeNotesByKey
        )
    }

    /// Space between one section's grid and the next heading.
    static let sectionSpacing: CGFloat = 34

    /// The days the section's photos are on, from the first to the last, each
    /// the photo's own day as a chapter's card counts it (see `ChapterDays`),
    /// written as every page writes a run of days (`ChapterDateRange`).
    private var dateSpan: String {
        let calendar: Calendar = .current
        let photoDays: [Date] = [dayKeys.min(), dayKeys.max()].compactMap { (key: String?) -> Date? in
            key.flatMap { (day: String) -> Date? in TripEdits.dayStart(day, calendar: calendar) }
        }
        if let days = ChapterDays(start: nil, end: nil, photoDays: photoDays, calendar: calendar) {
            return ChapterDateRange.text(days, locale: .autoupdatingCurrent)
        }
        guard let start = section.startDate else { return String(localized: "Undated") }
        return ChapterDateRange.text(from: start, to: section.endDate ?? start, locale: .autoupdatingCurrent, calendar: calendar)
    }
}

/// Shared environment references hoisted once by `LibrarySectionGrid` so
/// individual `LibraryPhotoCellContent`s avoid 9+ per-cell `@Environment`
/// subscriptions across dense grids.
struct LibraryPhotoMenuContext {
    let selection: SelectionModel
    let flight: ViewerFlight?
    let stacks: PhotoStackModel
    let modelContext: ModelContext
    let undoManager: UndoManager?
    let deletionScope: ([String]) -> [String]
    let reduceMotion: Bool
}

/// Section-shared reference bag passed into each `LibraryPinchHydratedCell`
/// so SwiftUI's AttributeGraph stores and diffs one pointer instead of 15
/// copied fields (dictionaries, closures, flags) per grid cell.
private final class LibraryGridCellContext {
    let itemByID: [String: MediaItem]
    let noteService: PhotoNoteService
    let placeNotesByKey: [String: [PlaceNote]]
    let isCompact: Bool
    let hasActiveOrganizing: Bool
    let hasActiveReminders: Bool
    let hasPlaceFixes: Bool
    let onPlaceClick: (String) -> Void
    let menuContext: LibraryPhotoMenuContext
    let probeToken: UInt64?

    init(
        itemByID: [String: MediaItem],
        noteService: PhotoNoteService,
        placeNotesByKey: [String: [PlaceNote]],
        isCompact: Bool,
        hasActiveOrganizing: Bool,
        hasActiveReminders: Bool,
        hasPlaceFixes: Bool,
        onPlaceClick: @escaping (String) -> Void,
        menuContext: LibraryPhotoMenuContext,
        probeToken: UInt64?
    ) {
        self.itemByID = itemByID
        self.noteService = noteService
        self.placeNotesByKey = placeNotesByKey
        self.isCompact = isCompact
        self.hasActiveOrganizing = hasActiveOrganizing
        self.hasActiveReminders = hasActiveReminders
        self.hasPlaceFixes = hasPlaceFixes
        self.onPlaceClick = onPlaceClick
        self.menuContext = menuContext
        self.probeToken = probeToken
    }
}

/// Owns the `state.gridColumns` dependency for a section's grid so pinch and
/// slider zoom changes update only the grid without re-evaluating headers.
private struct LibrarySectionGrid: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(ViewerFlight.self) private var flight: ViewerFlight?
    @Environment(LibraryStore.self) private var store
    @Environment(PhotoNoteService.self) private var noteService
    @Environment(PhotoStackModel.self) private var stacks
    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager
    @Environment(\.photoDeletionScope) private var deletionScope
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let sectionID: String
    let itemIDs: [String]
    let itemByID: [String: MediaItem]
    let state: LibraryViewState
    let stackCounts: [String: Int]
    let placeNotesByKey: [String: [PlaceNote]]

    private var columnCount: Int { max(1, state.gridColumns) }
    private var size: LibraryThumbnailSize { LibraryThumbnailSize(columns: columnCount) }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: size.spacing, alignment: .top), count: columnCount)
    }

    var body: some View {
        let menuContext = LibraryPhotoMenuContext(
            selection: selection,
            flight: flight,
            stacks: stacks,
            modelContext: modelContext,
            undoManager: undoManager,
            deletionScope: deletionScope,
            reduceMotion: reduceMotion
        )
        let cellContext = LibraryGridCellContext(
            itemByID: itemByID,
            noteService: noteService,
            placeNotesByKey: placeNotesByKey,
            isCompact: size.isCompact,
            hasActiveOrganizing: !noteService.runningNoteIDs.isEmpty,
            hasActiveReminders: !noteService.reminders.isEmpty,
            hasPlaceFixes: !noteService.placeFixes.isEmpty,
            onPlaceClick: { name in
                PlaceClue.showPhotos(at: name, store: store, selection: selection)
            },
            menuContext: menuContext,
            probeToken: pageProbePhaseToken
        )
        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: size.rowSpacing) {
            // The places a pinch left empty, so its photo keeps its column.
            ForEach(0..<(state.gridLead?.blanks(in: sectionID, columns: columnCount) ?? 0), id: \.self) { _ in
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
            // Iterate plain `String` IDs instead of `@Model MediaItem` so
            // SwiftUI's `ForEach` never fires SwiftData's `@Model` keypath
            // getter across hundreds of items on every grid update.
            ForEach(itemIDs, id: \.self) { itemID in
                LibraryPinchHydratedCell(
                    itemID: itemID,
                    stackCount: stackCounts[itemID] ?? 1,
                    state: state,
                    context: cellContext
                )
                // Plays only inside the slide after a delete.
                .transition(LibraryRemoval.cellTransition)
            }
        }
        #if DEBUG
        .modifier(ResizeProbeGridWidth(columns: columnCount))
        #endif
        .viewerZoomSourceGrid()
        .padding(.bottom, LibrarySectionView.sectionSpacing)
    }
}

/// Single-cell gate wrapper used behind the opaque pinch canvas so each
/// settle dehydrate/hydrate tick touches only 1 mounted cell. When
/// dehydrated, `.onAppear`/`.onDisappear` on the placeholder records the exact
/// set of materialized items in `LazyVGrid` (including prefetched rows) with
/// zero modifier overhead on normal hydrated cells.
private struct LibraryPinchHydratedCell: View {
    let itemID: String
    let stackCount: Int
    let state: LibraryViewState
    let context: LibraryGridCellContext

    var body: some View {
        let gate = state.pinchGate(for: itemID)
        if gate.isHydrated, let item = context.itemByID[itemID] {
            if context.isCompact {
                CompactLibraryPhotoCell(
                    item: item,
                    itemID: itemID,
                    stackCount: stackCount,
                    state: state,
                    context: context
                )
            } else {
                LibraryPhotoCellContent(
                    selection: context.menuContext.selection,
                    flight: context.menuContext.flight,
                    reduceMotion: context.menuContext.reduceMotion,
                    item: item,
                    state: state,
                    placeNotesByKey: context.placeNotesByKey,
                    isCompact: false,
                    isOrganizing: context.hasActiveOrganizing && context.noteService.isOrganizing(item),
                    hasNotOrganizedReminder: context.hasActiveReminders && context.noteService.reminder(for: item) != nil,
                    hasAIPlaceFix: context.hasPlaceFixes && context.noteService.placeFix(for: item) != nil,
                    onPlaceClick: context.onPlaceClick,
                    stackCount: stackCount,
                    menuContext: context.menuContext,
                    probeToken: context.probeToken
                )
            }
        } else {
            Color.clear
                .frame(height: state.pinchPlaceholderHeight(for: itemID))
                .id(LibraryScrollTarget.item(itemID))
                .onAppear { state.pinchMountedPlaceholders.insert(itemID) }
                .onDisappear { state.pinchMountedPlaceholders.remove(itemID) }
        }
    }
}

/// Lean 5-property compact cell used for dense grids (`columns > 5`) so
/// SwiftUI's AttributeGraph never unpacks print-only dictionaries/closures or
/// mounts print mat / background zoom-source wrappers across 100+ cells.
private struct CompactLibraryPhotoCell: View {
    let item: MediaItem
    let itemID: String
    let stackCount: Int
    let state: LibraryViewState
    let context: LibraryGridCellContext

    var body: some View {
        #if DEBUG
        let _ = PageProbe.tally("body: photo cell")
        #endif
        let menu = context.menuContext
        Button {
            click(selection: menu.selection)
        } label: {
            ThumbnailView(
                item: item,
                width: 280,
                height: 280,
                probeToken: context.probeToken,
                preferBestCached: false
            )
                .aspectRatio(1, contentMode: .fit)
                .modifier(ConditionalStackedPaper(stackCount: stackCount, isCompact: true))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.photo.\(itemID)")
        .modifier(LibraryPhotoSelectionAccessibility(itemID: itemID, selection: menu.selection))
        .id(LibraryScrollTarget.item(itemID))
        .libraryMarqueeTarget(itemID, marquee: state.marquee, revealState: state)
        .overlay(alignment: .topLeading) {
            LibraryPhotoSelectionOverlay(
                selection: menu.selection,
                flight: menu.flight,
                hover: nil,
                reduceMotion: menu.reduceMotion,
                itemID: itemID,
                isCompact: true
            )
        }
        .modifier(LibraryPhotoCornerBadges(item: item, stackCount: stackCount, isCompact: true))
        .contextMenu {
            LibraryPhotoMenuContent(
                item: item,
                state: state,
                stackCount: stackCount,
                selection: menu.selection,
                stacks: menu.stacks,
                modelContext: menu.modelContext,
                undoManager: menu.undoManager,
                deletionScope: menu.deletionScope,
                open: { showInfo in open(selection: menu.selection, showInfo: showInfo) }
            )
        }
    }

    private func click(selection: SelectionModel) {
        let event = NSApp.currentEvent
        let isMouse = event?.type == .leftMouseUp || event?.type == .leftMouseDown
        if isMouse, (event?.clickCount ?? 1) >= 2 {
            open(selection: selection, showInfo: false)
            return
        }
        if NSApp.keyWindow?.firstResponder is NSTextView {
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        let flags = event?.modifierFlags ?? []
        selection.click(itemID, command: flags.contains(.command), shift: flags.contains(.shift), order: state.orderedItemIDs)
    }

    private func open(selection: SelectionModel, showInfo: Bool) {
        selection.select(itemID)
        selection.anchorItemID = itemID
        selection.openViewer(itemID, in: state.viewerItemIDs, showInfo: showInfo)
    }
}

/// One photo in the grid. Its body never reads the selection: the parts
/// that show it (frame, marks, menu, accessibility) are small views and
/// modifiers of their own, so a rubber-band drag that selects a row redraws
/// those, not every photo on screen.
struct LibraryPhotoCell: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(ViewerFlight.self) private var flight: ViewerFlight?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: MediaItem
    let state: LibraryViewState
    var placeNotesByKey: [String: [PlaceNote]] = [:]
    /// The smallest zoom levels: a dense grid of photos only; place, memory
    /// and note are read and written in the large viewer.
    var isCompact = false
    var isOrganizing = false
    var hasNotOrganizedReminder = false
    var hasAIPlaceFix = false
    var onPlaceClick: (String) -> Void = { _ in }
    /// More than one: the cell is a burst, shown as a stack with its cover.
    var stackCount = 1
    /// Hoisted menu dependencies supplied by `LibrarySectionGrid` to avoid
    /// per-cell `@Environment` subscriptions on every grid item.
    var menuContext: LibraryPhotoMenuContext? = nil
    /// The page probe phase this cell was built in (DEBUG only).
    var probeToken: UInt64? = nil

    var body: some View {
        LibraryPhotoCellContent(
            selection: menuContext?.selection ?? selection,
            flight: menuContext?.flight ?? flight,
            reduceMotion: menuContext?.reduceMotion ?? reduceMotion,
            item: item,
            state: state,
            placeNotesByKey: placeNotesByKey,
            isCompact: isCompact,
            isOrganizing: isOrganizing,
            hasNotOrganizedReminder: hasNotOrganizedReminder,
            hasAIPlaceFix: hasAIPlaceFix,
            onPlaceClick: onPlaceClick,
            stackCount: stackCount,
            menuContext: menuContext,
            probeToken: probeToken
        )
    }
}

/// Environment-free cell body used directly by `LibrarySectionGrid` so dense
/// grids pay zero per-cell `@Environment` subscription overhead.
private struct LibraryPhotoCellContent: View {
    let selection: SelectionModel
    let flight: ViewerFlight?
    let reduceMotion: Bool
    let item: MediaItem
    let state: LibraryViewState
    let placeNotesByKey: [String: [PlaceNote]]
    let isCompact: Bool
    let isOrganizing: Bool
    let hasNotOrganizedReminder: Bool
    let hasAIPlaceFix: Bool
    let onPlaceClick: (String) -> Void
    let stackCount: Int
    let menuContext: LibraryPhotoMenuContext?
    let probeToken: UInt64?

    var body: some View {
        #if DEBUG
        // How often SwiftUI asks for it, per probe phase.
        let _ = PageProbe.tally("body: photo cell")
        #endif
        Group {
            if isCompact {
                photoTile
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    photoTile
                    PhotoPlaceLine(item: item, state: state, placeNotesByKey: placeNotesByKey, onPlaceClick: onPlaceClick)
                    // The other person's memories, then the one ruled line where
                    // your own is written and changed.
                    PhotoMemories(
                        item: item,
                        state: state,
                        isOrganizing: isOrganizing,
                        hasNotOrganizedReminder: hasNotOrganizedReminder
                    )
                }
            }
        }
        // No hover handler here. With one on every lazily built photo, a
        // trip heading scrolling in under a held rubber band sent SwiftUI's
        // layout round and round and the app stopped answering.
        .modifier(LibraryPhotoMenuHost(item: item, state: state, stackCount: stackCount, menuContext: menuContext, open: open))
    }

    private var photoTile: some View {
        Button {
            click()
        } label: {
            // One thumbnail in the dense grid and as a print, so when
            // a pinch crosses from one to the other the picture stays
            // and only its frame and mat change.
            ThumbnailView(
                item: item,
                width: isCompact ? 280 : 560,
                height: isCompact ? 280 : 420,
                probeToken: probeToken
            )
                .aspectRatio(isCompact ? 1 : 1.33, contentMode: .fit)
                .viewerZoomSource(item.id, selection: selection, flight: flight)
                .modifier(PrintMatModifier(isCompact: isCompact))
                .modifier(ConditionalStackedPaper(stackCount: stackCount, isCompact: isCompact))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.photo.\(item.id)")
        .modifier(LibraryPhotoSelectionAccessibility(itemID: item.id, selection: selection))
        .id(LibraryScrollTarget.item(item.id))
        .libraryMarqueeTarget(item.id, marquee: state.marquee, revealState: state)
        // Selected accent frame + top-leading select circle share a single
        // overlay and single SelectionModel subscription (EmptyView when unselected
        // in compact grids).
        .overlay(alignment: .topLeading) {
            LibraryPhotoSelectionOverlay(
                selection: selection,
                flight: nil,
                hover: isCompact ? nil : state.marquee.hover,
                reduceMotion: reduceMotion,
                itemID: item.id,
                isCompact: isCompact
            )
        }
        // Outside the button, so the count and media kind are their own
        // elements for VoiceOver and tests; clicks pass through.
        .modifier(LibraryPhotoCornerBadges(item: item, stackCount: stackCount, isCompact: isCompact))
    }

    /// One click selects, a second click on the only selected photo
    /// deselects it, Command and Shift extend; a double click opens it.
    private func click() {
        let event = NSApp.currentEvent
        // clickCount exists only on mouse events; a keyboard press of the
        // button (Full Keyboard Access, VoiceOver) is a single click.
        let isMouse = event?.type == .leftMouseUp || event?.type == .leftMouseDown
        if isMouse, (event?.clickCount ?? 1) >= 2 {
            open(showInfo: false)
            return
        }
        // A click on a photo ends note editing, so the keys that follow move
        // through the grid instead of typing into the note.
        if NSApp.keyWindow?.firstResponder is NSTextView {
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        let flags = event?.modifierFlags ?? []
        selection.click(item.id, command: flags.contains(.command), shift: flags.contains(.shift), order: state.orderedItemIDs)
    }

    private func open(showInfo: Bool = false) {
        selection.select(item.id)
        selection.anchorItemID = item.id
        selection.openViewer(item.id, in: state.viewerItemIDs, showInfo: showInfo)
    }
}

/// Applies the 5 pt print white mat and warm two-layer drop shadow only in
/// print mode, leaving compact cells free of extra padding/background nodes.
private struct PrintMatModifier: ViewModifier {
    let isCompact: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isCompact {
            content
        } else {
            content
                .padding(5)
                // A print's white mat, lifted by a warm two-layer shadow.
                // The mat casts it, not the photo: a shadow over the
                // whole cell is redrawn offscreen while the grid scrolls.
                .background {
                    Rectangle().fill(
                        Paper.printPaper
                            .shadow(.drop(color: Paper.shadow.opacity(0.08), radius: 1, y: 1))
                            .shadow(.drop(color: Paper.shadow.opacity(0.10), radius: 8, y: 5))
                    )
                }
        }
    }
}

/// Combined accent selection border, top-leading select circle, and (in
/// compact cells) focused viewer zoom-source tracker sharing one
/// `SelectionModel` observation per cell (`EmptyView` when unselected &
/// unfocused in compact grids, or on print cards until hovered / multi-selected).
private struct LibraryPhotoSelectionOverlay: View {
    let selection: SelectionModel
    let flight: ViewerFlight?
    let hover: LibraryCardHover?
    let reduceMotion: Bool
    let itemID: String
    let isCompact: Bool

    var body: some View {
        #if DEBUG
        let _ = PageProbe.tally("body: photo marks")
        #endif
        let isSelected = selection.isSelected(itemID)
        let tracksFlight = flight != nil && selection.focusedItemID == itemID
        // Print cards stay completely uncluttered at rest; hollow circles appear
        // only when hovering a card or during multi-selection (Product #5).
        let showsUnselectedCircle = !isCompact && !isSelected
            && (selection.selectedItemIDs.count > 1 || hover?.hoveredItemID == itemID)
        if isSelected || tracksFlight {
            ZStack(alignment: .topLeading) {
                if tracksFlight, let flight {
                    Color.clear
                        .allowsHitTesting(false)
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            flight.setCell(itemID, frame: frame)
                        }
                        .onDisappear { flight.setCell(itemID, frame: nil) }
                }
                if isSelected {
                    // design-allow: corner-radius 冲印的白边是直角
                    RoundedRectangle(cornerRadius: isCompact ? PaperRadius.photo : 0, style: .continuous)
                        .strokeBorder(LibraryPalette.accent, lineWidth: 3)
                        .allowsHitTesting(false)
                    selectCircle(isSelected: true)
                } else if showsUnselectedCircle {
                    selectCircle(isSelected: false)
                }
            }
        } else if showsUnselectedCircle {
            selectCircle(isSelected: false)
        }
    }

    private func selectCircle(isSelected: Bool) -> some View {
        Button {
            selection.click(itemID, command: true)
        } label: {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(isCompact ? .body : .title3)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, isSelected ? LibraryPalette.accent : Paper.shadow.opacity(0.45))
                .shadow(color: Paper.shadow.opacity(0.35), radius: 2)
                .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSelected ? String(localized: "Deselect", table: "MainWindow") : String(localized: "Select"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("library.selectCircle.\(itemID)")
        .padding(isCompact ? 6 : 11)
    }
}

private struct LibraryPhotoSelectionAccessibility: ViewModifier {
    let itemID: String
    let selection: SelectionModel

    func body(content: Content) -> some View {
        let isSelected = selection.isSelected(itemID)
        content
            .accessibilityValue(isSelected ? String(localized: "Selected") : String(localized: "Not selected"))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Skips `.stackedPaper`'s background ZStack for ordinary non-stacked photos.
private struct ConditionalStackedPaper: ViewModifier {
    let stackCount: Int
    let isCompact: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if stackCount > 1 {
            content.stackedPaper(stackCount, isCompact: isCompact, cornerRadius: isCompact ? PaperRadius.photo : 0)
        } else {
            content
        }
    }
}

/// Mounts bottom-corner stack/video/Live Photo overlays only when present.
private struct LibraryPhotoCornerBadges: ViewModifier {
    let item: MediaItem
    let stackCount: Int
    let isCompact: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if stackCount <= 1 && item.kind == .photo {
            content
        } else {
            content
                .overlay(alignment: .bottomTrailing) {
                    if stackCount > 1 {
                        StackCountBadge(count: stackCount, isCompact: isCompact)
                            .accessibilityIdentifier("library.stack.\(item.id)")
                            .padding(isCompact ? 0 : 5)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if item.kind != .photo {
                        mediaKindBadge
                            .padding(isCompact ? 7 : 12)
                            .allowsHitTesting(false)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(mediaKindAccessibilityLabel)
                            .accessibilityIdentifier("library.kind.\(item.kind.rawValue).\(item.id)")
                    }
                }
        }
    }

    private var mediaKindAccessibilityLabel: String {
        if item.kind == .video {
            let label = String(localized: "Video", table: "MainWindow")
            if let durationText = LibraryMediaDurationFormat.text(for: item.duration) {
                return "\(label), \(durationText)"
            }
            return label
        }
        return String(localized: "Live Photo")
    }

    @ViewBuilder
    private var mediaKindBadge: some View {
        if item.kind == .video, let durationText = LibraryMediaDurationFormat.text(for: item.duration) {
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
        } else {
            Image(systemName: item.kind == .video ? "video.fill" : "livephoto")
                .font(.caption)
                .foregroundStyle(.white)
                .shadow(color: Paper.shadow.opacity(0.4), radius: 2)
        }
    }
}

/// Uses the grid's hoisted menu context when available, falling back to
/// reading `@Environment` for standalone `LibraryPhotoCell` hosts (tests).
private struct LibraryPhotoMenuHost: ViewModifier {
    let item: MediaItem
    let state: LibraryViewState
    let stackCount: Int
    let menuContext: LibraryPhotoMenuContext?
    let open: (_ showInfo: Bool) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if let ctx = menuContext {
            content.contextMenu {
                LibraryPhotoMenuContent(
                    item: item,
                    state: state,
                    stackCount: stackCount,
                    selection: ctx.selection,
                    stacks: ctx.stacks,
                    modelContext: ctx.modelContext,
                    undoManager: ctx.undoManager,
                    deletionScope: ctx.deletionScope,
                    open: open
                )
            }
        } else {
            content.modifier(LibraryPhotoMenu(item: item, state: state, stackCount: stackCount, open: open))
        }
    }
}

/// A photo's context menu.
private struct LibraryPhotoMenu: ViewModifier {
    @Environment(SelectionModel.self) private var selection
    @Environment(PhotoStackModel.self) private var stacks
    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager
    @Environment(\.photoDeletionScope) private var deletionScope
    let item: MediaItem
    let state: LibraryViewState
    let stackCount: Int
    let open: (_ showInfo: Bool) -> Void

    func body(content: Content) -> some View {
        content
            .contextMenu {
                LibraryPhotoMenuContent(
                    item: item,
                    state: state,
                    stackCount: stackCount,
                    selection: selection,
                    stacks: stacks,
                    modelContext: modelContext,
                    undoManager: undoManager,
                    deletionScope: deletionScope,
                    open: open
                )
            }
    }
}

private struct LibraryPhotoMenuContent: View {
    let item: MediaItem
    let state: LibraryViewState
    let stackCount: Int
    let selection: SelectionModel
    let stacks: PhotoStackModel
    let modelContext: ModelContext
    let undoManager: UndoManager?
    let deletionScope: ([String]) -> [String]
    let open: (_ showInfo: Bool) -> Void

    var body: some View {
        Button {
            open(false)
        } label: {
            Label(String(localized: "Open"), systemImage: "arrow.up.left.and.arrow.down.right")
        }
        Button {
            open(true)
        } label: {
            Label(String(localized: "Show Info"), systemImage: "info.circle")
        }
        if stackCount > 1, let stack = stacks.stack(containing: item.id) {
            Button {
                stacks.unstack(stack, context: modelContext, undoManager: undoManager)
            } label: {
                Label(String(localized: "Unstack"), systemImage: "square.stack.3d.up.slash")
            }
        }
        Button {
            selection.adjustDateAndTime(for: item.id)
        } label: {
            Label(
                selection.isSelected(item.id) && selection.selectedItemIDs.count > 1
                    ? String(localized: "Adjust Date and Time of \(selection.selectedItemIDs.count) Photos…")
                    : String(localized: "Adjust Date and Time…"),
                systemImage: "calendar.badge.clock"
            )
        }
        Button {
            selection.setLocation(for: item.id)
        } label: {
            Label(
                selection.isSelected(item.id) && selection.selectedItemIDs.count > 1
                    ? String(localized: "Set Location of \(selection.selectedItemIDs.count) Photos…")
                    : String(localized: "Set Location…"),
                systemImage: "mappin.and.ellipse"
            )
        }
        if let tripID = item.tripID {
            Button {
                selection.showTrip(tripID)
            } label: {
                Label(String(localized: "Open Chapter"), systemImage: "book.pages")
            }
        }
        if item.kind != .video, item.deletedAt == nil {
            Button {
                selection.postcardItemID = item.id
            } label: {
                Label(String(localized: "Make Postcard"), systemImage: "photo.artframe")
            }
        }
        Divider()
        Button(role: .destructive) {
            // The whole selection when this photo is in it, else just this one.
            let shown = selection.isSelected(item.id)
                ? state.orderedItemIDs.filter(selection.selectedItemIDs.contains)
                : [item.id]
            PhotoDeletion.request(deletionScope(shown.isEmpty ? [item.id] : shown), confirm: true, selection: selection, context: modelContext, undoManager: undoManager)
        } label: {
            Label(String(localized: "Delete from Moments"), systemImage: "trash")
        }
        .disabled(!RecentlyDeleted.canDelete(item))
    }
}

/// The other person's words. In the grid (`!isLarge`) renders at most two lines
/// of clean translation with zero buttons or footnotes; in expanded views
/// (`isLarge`) renders `TranslatedTextBlock` with the quiet footnote, context
/// menu, and `InkReveal` handoff.
private struct PartnerMemoryText: View {
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    let memoryID: String
    let text: String
    let isLarge: Bool
    var glossary: TranslationGlossary = .empty
    var translationContext: (() -> TranslationContext)? = nil

    var body: some View {
        let key: String = InkReveal.memoryKey(memoryID)
        TranslatedTextBlock(
            itemID: memoryID,
            text: text,
            author: .partner,
            glossary: glossary,
            presentation: isLarge ? .expanded : .compact(lineLimit: MemoryEditor.gridLines),
            font: PaperType.memory,
            foregroundStyle: LibraryPalette.ink,
            lineSpacing: isLarge ? 2 : 0,
            inkRevealKey: (isLarge || selection?.viewerRequest == nil) ? key : nil,
            textSelectionEnabled: isLarge,
            translationContext: translationContext,
            accessibilityIDPrefix: "library.memory.other.\(memoryID)"
        )
    }
}

/// Every memory on a photo, oldest first, from both people: the other
/// person's read-only, then your own in the one field where you write.
/// Names show once someone else has written on the photo, so a photo with
/// only your words reads as before.
struct PhotoMemories: View {
    let item: MediaItem
    let state: LibraryViewState
    /// The viewer's column: a box of several lines instead of a ruled line.
    var isLarge = false
    /// Supplied by `LibrarySectionGrid` so idle grid cells avoid per-cell
    /// `@Environment(PhotoNoteService.self)` subscriptions.
    var isOrganizing: Bool? = nil
    var hasNotOrganizedReminder: Bool? = nil
    /// When set in the viewer (e.g. opened from Partner Activity), expands and
    /// focuses the reply composer for the matching memory once.
    var autoFocusReply: Bool = false
    /// Called once `autoFocusReply` is consumed so subsequent `⌘I` toggles do
    /// not reopen the reply composer.
    var onConsumeAutoFocusReply: (() -> Void)? = nil
    /// Named people known in the viewer/library context, protected from
    /// translation alongside `myName` and `partnerName`.
    var personNames: [String] = []
    var onVoiceInteractionChanged: ((Bool) -> Void)? = nil

    var body: some View {
        let allMemories = item.memories
        let own = allMemories.filter(\.isOwn).max { $0.updatedAt < $1.updatedAt }
        let ownID = own?.id
        let others: [Memory] = allMemories.isEmpty ? [] : allMemories
            .filter { $0.id != ownID && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let autoReplyID: String? = autoFocusReply
            ? PhotoInfoPanel.autoReplyTargetMemoryID(orderedMemories: others + (own.map { [$0] } ?? []))
            : nil
        if others.isEmpty {
            ownSection(own: own, showsNames: false, autoReplyMemoryID: autoReplyID)
        } else {
            PhotoMemoriesWithOthers(
                item: item,
                state: state,
                own: own,
                others: others,
                isLarge: isLarge,
                autoReplyMemoryID: autoReplyID,
                onConsumeAutoFocusReply: onConsumeAutoFocusReply,
                personNames: personNames,
                onVoiceInteractionChanged: onVoiceInteractionChanged
            )
        }
    }

    @ViewBuilder
    private func ownSection(own: Memory?, showsNames: Bool, autoReplyMemoryID: String?) -> some View {
        if isLarge {
            let ritualsEnabled = MacCoupleRitualPolicy.isEnabled
            VStack(alignment: .leading, spacing: 2) {
                if VoiceMemoriesFlag.isEnabled {
                    MacPartnerVoiceSection(mediaIDs: [item.id], showsPartnerHeader: true, partnerName: AuthorNames.label(isOwn: false), glossary: TranslationGlossary.fromAuthorNames(myName: "", partnerName: "", personNames: personNames)).padding(.bottom, 6)
                }
                if let own {
                    if ritualsEnabled {
                        MacOwnMemoryBylineRow(own: own, showsNames: showsNames, ownName: "")
                    } else {
                        MemoryByline(memory: own, showsName: showsNames, name: "")
                    }
                }
                MemoryEditor(item: item, state: state, isLarge: true)
                    .modifier(MacOwnMemoryVoiceModifier(targetMediaID: item.id, mediaIDs: [item.id], onInteractionChanged: onVoiceInteractionChanged))
                if ritualsEnabled {
                    MacRevealTogetherControls(
                        item: item,
                        ownMemory: own,
                        others: [],
                        draftText: state.draft(for: item)
                    )
                }
                // Why the AI couldn't organize what was written here, once
                // for each reason (12-05 review, item 5).
                AINotOrganizedLine(item: item)
                if let own {
                    MemoryComments(
                        memory: own,
                        isLarge: true,
                        autoFocusReply: autoReplyMemoryID == own.id,
                        onConsumeAutoFocusReply: autoReplyMemoryID == own.id ? onConsumeAutoFocusReply : nil,
                        coarsePlaceName: item.effectivePlaceName,
                        personNames: personNames
                    )
                        .padding(.leading, 12)
                }
            }
        } else {
            let hasByline = own.map { showsNames || !$0.revisions.isEmpty } ?? false
            let watchedCounts = state.commentCounts
            let commentCount = own.map { watchedCounts?.countsByMemoryID[$0.id] ?? 0 } ?? 0
            let needsFallbackComments = own != nil && watchedCounts == nil
            let showReminder = hasNotOrganizedReminder ?? false
            if !hasByline && !showReminder && commentCount == 0 && !needsFallbackComments {
                GridMemoryLine(item: item, state: state, ownMemory: own, isOrganizing: isOrganizing ?? false)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    if let own, hasByline {
                        MemoryByline(memory: own, showsName: showsNames, name: "")
                    }
                    GridMemoryLine(item: item, state: state, ownMemory: own, isOrganizing: isOrganizing ?? false)
                    if showReminder || hasNotOrganizedReminder == nil {
                        AINotOrganizedLine(item: item)
                    }
                    if let own {
                        if commentCount > 0 {
                            MemoryCommentsPopoverButton(memory: own, count: commentCount)
                        } else if needsFallbackComments {
                            MemoryComments(memory: own, isLarge: false)
                        }
                    }
                }
            }
        }
    }
}

/// Only built when a photo also has another person's (or older) memories, so
/// ordinary grid photos never register `@AppStorage` observers for author names.
private struct PhotoMemoriesWithOthers: View {
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var blindBoxCommitTrigger = 0
    let item: MediaItem
    let state: LibraryViewState
    let own: Memory?
    let others: [Memory]
    let isLarge: Bool
    var autoReplyMemoryID: String? = nil
    var onConsumeAutoFocusReply: (() -> Void)? = nil
    var personNames: [String] = []
    var onVoiceInteractionChanged: ((Bool) -> Void)? = nil

    private var translationGlossary: TranslationGlossary {
        TranslationGlossary.fromAuthorNames(
            myName: myName,
            partnerName: partnerName,
            personNames: personNames
        )
    }

    @ViewBuilder
    private func memoryText(_ memory: Memory) -> some View {
        if memory.isOwn {
            Text(memory.text)
                .font(.system(.body, design: .serif))
                .foregroundStyle(LibraryPalette.ink)
                .lineLimit(isLarge ? nil : MemoryEditor.gridLines)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("library.memory.other.\(memory.id)")
        } else {
            let coarsePlace = item.effectivePlaceName
            let targetMemoryID = memory.id
            let photoID = item.id
            PartnerMemoryText(
                memoryID: memory.id,
                text: memory.text,
                isLarge: isLarge,
                glossary: translationGlossary,
                translationContext: isLarge ? {
                    let replies = (try? modelContext.fetch(
                        FetchDescriptor<Comment>(
                            predicate: #Predicate { $0.memoryID == targetMemoryID },
                            sortBy: [SortDescriptor(\Comment.createdAt)]
                        )
                    )) ?? []
                    return CloudAITranslationEngine.makePhotoContext(
                        forPhotoID: photoID,
                        replies: replies.map {
                            CloudAITranslationEngine.SamePhotoReply(
                                id: $0.id,
                                mediaID: photoID,
                                text: $0.text,
                                createdAt: $0.createdAt
                            )
                        },
                        authorRoleDescription: "partner memory",
                        coarsePlaceName: coarsePlace
                    )
                } : nil
            )
        }
    }

    var body: some View {
        let showsNames = others.contains { !$0.isOwn }
        let ritualsEnabled = MacCoupleRitualPolicy.isEnabled
        let surface: MemoryDisplaySurface = isLarge ? .detail : .gridPreview
        let isAnsweringBlindBox = MacCoupleRitualPolicy.isAnsweringBlindBox(own: own, others: others, enabled: ritualsEnabled)
        let showsOpenedTogether = isLarge && MacCoupleRitualPolicy.showsOpenedTogetherBadge(own: own, others: others, enabled: ritualsEnabled)
        VStack(alignment: .leading, spacing: 8) {
            if showsOpenedTogether {
                MacOpenedTogetherBadge(itemID: item.id)
            }
            ForEach(others, id: \.id) { memory in
                let masked = MacCoupleRitualPolicy.shouldMaskPartner(memory, own: own, surface: surface, enabled: ritualsEnabled)
                VStack(alignment: .leading, spacing: 2) {
                    if masked {
                        if showsNames {
                            Text(name(isOwn: memory.isOwn))
                                .font(.caption)
                                .foregroundStyle(Paper.partner)
                                .lineLimit(1)
                        }
                        if isLarge {
                            MacBlindBoxVeilCard(memoryID: memory.id, partnerName: name(isOwn: false))
                        } else {
                            MacGridBlindBoxPreview(memoryID: memory.id)
                        }
                    } else {
                        MemoryByline(memory: memory, showsName: showsNames, name: name(isOwn: memory.isOwn))
                        memoryText(memory)
                        if isLarge, ritualsEnabled, !memory.isOwn {
                            MacPartnerMemoryStampsView(memoryID: memory.id)
                        }
                        // Comments grow right under the memory (issue #28).
                        gridOrLargeComments(memory)
                            .padding(.leading, isLarge ? 12 : 0)
                    }
                }
            }
            if isLarge, VoiceMemoriesFlag.isEnabled {
                MacPartnerVoiceSection(mediaIDs: [item.id], showsPartnerHeader: !showsNames, partnerName: name(isOwn: false), glossary: translationGlossary, isSealed: isAnsweringBlindBox)
            }
            VStack(alignment: .leading, spacing: 2) {
                if isLarge, ritualsEnabled {
                    MacOwnMemoryBylineRow(own: own, showsNames: showsNames, ownName: name(isOwn: true), partnerName: name(isOwn: false))
                } else if let own {
                    MemoryByline(memory: own, showsName: showsNames, name: name(isOwn: true))
                } else if showsNames {
                    Text(name(isOwn: true))
                        .font(.caption)
                        .foregroundStyle(LibraryPalette.accent)
                        .lineLimit(1)
                }
                if isLarge {
                    MemoryEditor(
                        item: item,
                        state: state,
                        isLarge: true,
                        deferAutosaveUntilCommit: isAnsweringBlindBox,
                        customPrompt: isAnsweringBlindBox
                            ? String(localized: "Write your memory, then open together…", table: "MainWindow")
                            : nil,
                        commitTrigger: blindBoxCommitTrigger
                    )
                    .modifier(MacOwnMemoryVoiceModifier(targetMediaID: item.id, mediaIDs: [item.id], onInteractionChanged: onVoiceInteractionChanged))
                    if ritualsEnabled {
                        MacRevealTogetherControls(
                            item: item,
                            ownMemory: own,
                            others: others,
                            draftText: state.draft(for: item),
                            onSaveAndOpenTogether: { blindBoxCommitTrigger &+= 1 }
                        )
                    }
                } else {
                    GridMemoryLine(item: item, state: state, ownMemory: own)
                }
                // Why the AI couldn't organize what was written here, once
                // for each reason (12-05 review, item 5).
                AINotOrganizedLine(item: item)
                if let own {
                    gridOrLargeComments(own)
                        .padding(.leading, isLarge ? 12 : 0)
                }
            }
        }
    }

    @ViewBuilder
    private func gridOrLargeComments(_ memory: Memory) -> some View {
        if isLarge {
            MemoryComments(
                memory: memory,
                isLarge: true,
                autoFocusReply: autoReplyMemoryID == memory.id,
                onConsumeAutoFocusReply: autoReplyMemoryID == memory.id ? onConsumeAutoFocusReply : nil,
                coarsePlaceName: item.effectivePlaceName,
                personNames: personNames
            )
        } else if let watchedCounts = state.commentCounts {
            if let count = watchedCounts.countsByMemoryID[memory.id], count > 0 {
                MemoryCommentsPopoverButton(memory: memory, count: count)
            }
        } else {
            MemoryComments(memory: memory, isLarge: false)
        }
    }

    private func name(isOwn: Bool) -> String {
        AuthorNames.label(isOwn: isOwn, myName: myName, partnerName: partnerName)
    }
}

/// Attaches the floating-card anchor only for the single cell currently open
/// in the floating card, so scrolling cells carry no anchor preference node.
private struct FloatingMemoryAnchorModifier: ViewModifier {
    let itemID: String
    let isActive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isActive {
            content.anchorPreference(key: FloatingMemoryAnchor.self, value: .bounds) { bounds in
                FloatingMemoryAnchor.Line(id: itemID, bounds: bounds)
            }
        } else {
            content
        }
    }
}

/// Lightweight read-only ruled line under a grid photo. Avoids instantiating a
/// `MemoryEditor` (AppKit `NSTextField` / AutoLayout / `@FocusState` / save
/// tasks), per-cell `@State`, or per-cell `@Environment` observers for every
/// cell entering the viewport during zooming or scrolling; clicking the line
/// lazily mounts the floating `MemoryEditor` card in its place.
struct GridMemoryLine: View {
    let item: MediaItem
    let state: LibraryViewState
    var ownMemory: Memory? = nil
    var storedText: String? = nil
    var isOrganizing = false

    /// Activates the floating `MemoryEditor` for `item` and returns the frozen
    /// text used to hold the row height steady while editing.
    @discardableResult
    static func activateEditing(for item: MediaItem, in state: LibraryViewState) -> String {
        let draft = state.draft(for: item)
        state.floatingMemoryLayoutText = draft
        state.memoryLineFocusedID = item.id
        state.focusedMemoryItemID = item.id
        state.floatingMemoryItemID = item.id
        return draft
    }

    /// Resolves the text shown by a static grid line (an unsaved draft takes
    /// precedence over the stored memory).
    static func displayedText(itemID: String, storedText: String?, drafts: [String: String]) -> String {
        if drafts.isEmpty { return storedText ?? "" }
        return drafts[itemID] ?? storedText ?? ""
    }

    var body: some View {
        let draft = Self.displayedText(itemID: item.id, storedText: ownMemory?.text ?? storedText, drafts: state.memoryDrafts)
        let isFloatingHere = state.floatingMemoryItemID == item.id
        let sized = isFloatingHere ? (state.floatingMemoryLayoutText ?? draft) : draft
        let lineButton = Button(action: beginEditing) {
            Group {
                if isFloatingHere {
                    Text(verbatim: sized.isEmpty ? " " : sized)
                        .lineLimit(MemoryEditor.gridLines)
                        .opacity(0)
                } else if draft.isEmpty {
                    Text(String(localized: "Write a memory…")).foregroundStyle(LibraryPalette.muted.opacity(0.65)).lineLimit(1)
                } else {
                    Text(verbatim: draft).foregroundStyle(LibraryPalette.ink).lineLimit(MemoryEditor.gridLines)
                }
            }
            .font(.system(.body, design: .serif))
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(FloatingMemoryAnchorModifier(itemID: item.id, isActive: isFloatingHere))
        .overlay(alignment: .topTrailing) {
            if !isFloatingHere && isOrganizing {
                AIOrganizingMark()
                    .allowsHitTesting(false)
            }
        }
        .help(String(localized: "Write what happened, how it felt, where it was. It is saved as you type. Option-Return starts a new line."))
        .accessibilityLabel(String(localized: "Your memory of this photo"))
        .accessibilityValue(Text(verbatim: draft))
        .accessibilityIdentifier("library.memory.\(item.id)")
        .accessibilityHidden(isFloatingHere)

        return Group {
            if VoiceMemoriesFlag.isEnabled {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if !isFloatingHere { MacVoiceGridBadge(mediaID: item.id) }
                    lineButton
                }
            } else {
                lineButton
            }
        }
        .padding(.vertical, 4)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(LibraryPalette.rule)
                .frame(height: 1)
                .opacity(isFloatingHere ? 0 : 1)
        }
    }

    private func beginEditing() {
        _ = Self.activateEditing(for: item, in: state)
        let id = item.id
        let state = state
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard state.floatingMemoryItemID == id, !state.floatingMemoryHasFocus else { return }
            state.floatingMemoryItemID = nil
            state.floatingMemoryLayoutText = nil
            if state.memoryLineFocusedID == id { state.memoryLineFocusedID = nil }
            if state.focusedMemoryItemID == id { state.focusedMemoryItemID = nil }
        }
    }
}

/// Where the grid line whose memory is open in the floating card sits.
struct FloatingMemoryAnchor: PreferenceKey {
    struct Line {
        let id: String
        let bounds: Anchor<CGRect>
    }

    static let defaultValue: Line? = nil

    static func reduce(value: inout Line?, nextValue: () -> Line?) {
        value = value ?? nextValue()
    }
}

/// `MemoryFieldChrome` for the viewer's column only.
private struct LargeMemoryFieldChrome: ViewModifier {
    let isLarge: Bool
    let isFocused: Bool
    let reduceMotion: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isLarge {
            content.modifier(MemoryFieldChrome(isLarge: true, isFocused: isFocused, reduceMotion: reduceMotion))
        } else {
            content
        }
    }
}

/// The one field under a photo: this person's own memory, written and
/// changed in place like a caption in Photos. It saves while typing, and
/// again on Return or when the field is left; emptying it removes the
/// memory. Option-Return starts a new line, Escape ends typing. Unless AI is
/// turned off, the words added while editing go to it afterwards; while it
/// reads them a small "organizing" mark sits at the field's corner, and
/// what it adds shows where it belongs (the place line, the day or trip),
/// marked AI with an Undo. The words themselves are never changed.
struct MemoryEditor: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(PhotoNoteService.self) private var service
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let item: MediaItem
    let state: LibraryViewState
    var isLarge = false
    /// The floating card over the grid (see `floatingMemoryItemID`).
    var floats = false
    /// Suppresses mid-typing debounced autosave while answering a partner's
    /// blind-box memory so pausing mid-sentence never prematurely unseals it.
    var deferAutosaveUntilCommit = false
    /// Optional placeholder override (e.g. when answering a blind-box memory).
    var customPrompt: String? = nil
    /// Incrementing commits the current draft immediately (used by "Save & Open Together").
    var commitTrigger = 0
    @State private var saveTask: Task<Void, Never>?
    @State private var baseline: LibraryMemorySnapshot?
    @State private var wasEdited = false
    /// The text when typing began, to hand only new words to the AI.
    @State private var textAtFocus: String?
    @State private var savedCount = 0
    /// The words before this sitting are already in the edit history.
    @State private var keptPreviousText = false
    /// Keeps the autosaves on this Mac until the field is left.
    @State private var box = WritingBox()
    @FocusState private var isFocused: Bool

    /// Only ever this person's own: the other person's memories are shown
    /// read-only by `PhotoMemories` and never edited here.
    private var storedMemory: Memory? {
        item.ownMemory
    }

    private var shouldDeferAutosave: Bool {
        if deferAutosaveUntilCommit { return true }
        guard MacCoupleRitualPolicy.isEnabled else { return false }
        let partnerMemories = item.memories.filter { !$0.isOwn }
        return MacCoupleRitualPolicy.isAnsweringBlindBox(own: storedMemory, others: partnerMemories, enabled: true)
    }

    private var textBinding: Binding<String> {
        Binding(
            get: { state.draft(for: item) },
            set: { newValue in
                guard newValue != state.draft(for: item) else { return }
                if !wasEdited || state.memoryDrafts[item.id] == nil {
                    // Without a draft the field shows what the library holds,
                    // perhaps newer words from elsewhere: those are edited now.
                    if wasEdited, storedMemory?.text != baseline?.text {
                        keptPreviousText = false
                        box.found(storedMemory?.text, isShown: true)
                    }
                    baseline = storedMemory.map(LibraryMemorySnapshot.init(memory:))
                    wasEdited = true
                }
                takeOverBox()
                box.typed(stored: storedMemory?.text)
                state.setDraft(newValue, for: item)
                if !shouldDeferAutosave {
                    scheduleSave(newValue)
                }
            }
        )
    }

    /// Lines a memory shows under a photo in the grid; the rest ends in "…".
    static let gridLines = 2
    /// Lines the floating card grows to while typing; beyond, it scrolls.
    static let typingLines = 8

    /// The words the grid line is sized by. Frozen while its card is open,
    /// so the photos below never move under the words being written; the
    /// row takes its new height once, when typing ends.
    @State private var layoutText: String?
    /// Near the bottom of the window the card grows upward, over this
    /// photo, instead of past the window's edge.
    @State private var floatsUp = false

    @ViewBuilder
    var body: some View {
        #if DEBUG
        // How often SwiftUI asks for it, per probe phase.
        let _ = PageProbe.tally("body: memory editor")
        #endif
        if isLarge {
            field
        } else if floats {
            card
        } else {
            gridLine
        }
    }

    /// This line's memory is open in the floating card.
    private var isFloatingHere: Bool { !floats && state.floatingMemoryItemID == item.id }

    /// The ruled line under a photo. The memory is drawn as text, at most
    /// two lines with "…", and a grid row is as tall as its longest one.
    /// The field lies on top with its words invisible (the text shows
    /// them); focusing it opens the floating card in its place.
    private var gridLine: some View {
        let draft = state.draft(for: item)
        let sized = isFloatingHere ? (layoutText ?? draft) : draft
        return Text(verbatim: sized.isEmpty ? " " : sized)
            .font(.system(.body, design: .serif))
            .foregroundStyle(LibraryPalette.ink)
            .lineLimit(Self.gridLines)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .opacity(isFloatingHere || draft.isEmpty ? 0 : 1)
            .accessibilityHidden(true)
            .anchorPreference(key: FloatingMemoryAnchor.self, value: .bounds) { bounds in
                isFloatingHere ? FloatingMemoryAnchor.Line(id: item.id, bounds: bounds) : nil
            }
            .overlay(alignment: .topLeading) {
                field
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(isFloatingHere ? 0 : 1)
                    .accessibilityHidden(isFloatingHere)
            }
            .padding(.vertical, 4)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(LibraryPalette.rule)
                    .frame(height: 1)
                    .opacity(isFloatingHere ? 0 : 1)
            }
            .onChange(of: isFloatingHere) { _, floating in
                if !floating { layoutText = nil }
            }
    }

    /// The card a grid memory is typed in, laid over the page at its line:
    /// it grows downward over the photos below, which never move, or upward
    /// near the bottom of the window.
    private var card: some View {
        Color.clear
            .overlay(alignment: floatsUp ? .bottomLeading : .topLeading) {
                field
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Self.cardInset.width)
                    .padding(.vertical, Self.cardInset.height)
                    .background {
                        RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
                            .fill(Paper.raised)
                            .shadow(color: Paper.shadow.opacity(0.18), radius: 8, y: 3)
                            .background { cardPlacement }
                    }
                    .padding(.horizontal, -Self.cardInset.width)
                    .padding(.vertical, -Self.cardInset.height)
            }
    }

    private static let cardInset = CGSize(width: 8, height: 6)

    /// Decides, when typing starts, whether the card has room to grow
    /// downward inside the window.
    private var cardPlacement: some View {
        GeometryReader { proxy in
            Color.clear.onAppear {
                floatsUp = Self.floatsUpward(proxy.frame(in: .global), in: NSApp.keyWindow)
            }
        }
    }

    /// Window geometry for `MemoryCardPlacement`; `frame` is in the
    /// window's content coordinates (origin top left), as SwiftUI's global
    /// space is on the Mac.
    static func floatsUpward(_ frame: CGRect, in window: NSWindow?) -> Bool {
        guard let window, let content = window.contentView else { return false }
        let height = content.bounds.height
        let layout = window.contentLayoutRect
        let lineHeight = NSFont.preferredFont(forTextStyle: .body).boundingRectForFont.height
        return MemoryCardPlacement.growsUpward(
            lineTop: frame.minY,
            lineBottom: frame.maxY,
            visibleTop: height - layout.maxY,
            visibleBottom: height - layout.minY,
            cardHeight: Double(CGFloat(typingLines) * lineHeight + cardInset.height * 2)
        )
    }

    private var field: some View {
        TextField("", text: textBinding, prompt: Text(customPrompt ?? String(localized: "Write a memory…")), axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(.body, design: .serif))
            // In the grid the text under the field shows the words until
            // typing starts.
            .foregroundStyle(isLarge || floats || state.draft(for: item).isEmpty ? LibraryPalette.ink : Color.clear)
            .lineLimit(isLarge ? 4...20 : (floats ? 1...Self.typingLines : 1...Self.gridLines))
            .focused($isFocused)
            .padding(.bottom, isLarge && VoiceMemoriesFlag.isEnabled ? 20 : 0)
            // The viewer's box; the grid draws its line and card itself.
            .modifier(LargeMemoryFieldChrome(isLarge: isLarge, isFocused: isFocused, reduceMotion: reduceMotion))
            // Return ends typing and Option-Return inserts a line break (the
            // vertical field's own behavior), so Return that confirms an input
            // method's candidate never ends half-typed words.
            .onSubmit { isFocused = false }
            .onExitCommand { isFocused = false }
            .help(String(localized: "Write what happened, how it felt, where it was. It is saved as you type. Option-Return starts a new line."))
            .accessibilityLabel(String(localized: "Your memory of this photo"))
            .accessibilityIdentifier("library.memory.\(item.id)")
            .overlay(alignment: .topTrailing) {
                ZStack(alignment: .topTrailing) {
                    TransientCheckmark(trigger: savedCount, label: String(localized: "Saved"))
                    // An overlay, so the grid row never changes height.
                    if service.isOrganizing(item) && !isFocused {
                        AIOrganizingMark()
                    }
                }
                .allowsHitTesting(false)
            }
            .onAppear {
                if floats {
                    // The card takes the focus only from its own line: when
                    // a click has already moved it elsewhere (a photo, the
                    // viewer), the card closes again instead of stealing it.
                    if state.memoryLineFocusedID == item.id {
                        isFocused = true
                        // Next-tick retry in case the newly mounted TextField
                        // had not attached its NSView responder yet on frame 1.
                        let id = item.id
                        DispatchQueue.main.async {
                            if state.floatingMemoryItemID == id, state.memoryLineFocusedID == id, !state.floatingMemoryHasFocus {
                                isFocused = true
                            }
                        }
                    }
                } else if state.focusedMemoryItemID == item.id, !isFloatingHere {
                    // A grid line whose card is open leaves the focus to the card.
                    isFocused = true
                }
            }
            .onChange(of: state.focusedMemoryItemID) { _, focusedID in
                if isLarge, focusedID == item.id, !isFocused {
                    isFocused = true
                }
            }
            .onChange(of: commitTrigger) { _, _ in
                if isFocused {
                    isFocused = false
                } else {
                    finishEditing()
                }
            }
            .onChange(of: isFocused) { _, focused in
                if !isLarge, !floats {
                    // The grid line only opens the card, which takes the
                    // focus; words typed before it did are saved here.
                    if focused {
                        layoutText = state.draft(for: item)
                        state.memoryLineFocusedID = item.id
                        state.focusedMemoryItemID = item.id
                        state.floatingMemoryItemID = item.id
                    } else {
                        if state.memoryLineFocusedID == item.id { state.memoryLineFocusedID = nil }
                        if isFloatingHere { handOverToCard() } else { finishEditing() }
                        closeCardUnlessFocused()
                    }
                    return
                }
                if floats {
                    state.floatingMemoryHasFocus = focused
                    if focused, state.memoryLineFocusedID == item.id {
                        state.memoryLineFocusedID = nil
                    }
                }
                if !focused, floats, state.floatingMemoryItemID == item.id {
                    state.floatingMemoryItemID = nil
                    state.floatingMemoryLayoutText = nil
                }
                if focused {
                    state.focusedMemoryItemID = item.id
                    textAtFocus = state.draft(for: item)
                    keptPreviousText = false
                } else {
                    if state.focusedMemoryItemID == item.id {
                        state.focusedMemoryItemID = nil
                    }
                    finishEditing()
                }
            }
            .savesBeforeQuit(when: wasEdited || isFocused) { saveBeforeQuit() }
            .onDisappear {
                finishEditing()
                // The grid line goes away while its card is open only when
                // the card goes too, and the card clears both itself.
                guard !isFloatingHere else { return }
                if floats, state.floatingMemoryItemID == item.id {
                    state.floatingMemoryItemID = nil
                    state.floatingMemoryLayoutText = nil
                    state.floatingMemoryHasFocus = false
                    if state.memoryLineFocusedID == item.id { state.memoryLineFocusedID = nil }
                }
                if state.focusedMemoryItemID == item.id { state.focusedMemoryItemID = nil }
            }
    }

    /// The line handed the focus on, to its card or elsewhere. When the card
    /// has not taken it a moment later, nobody is typing this memory: close
    /// the card, so the viewer's arrows and Esc are not held by a stale one.
    private func closeCardUnlessFocused() {
        let id = item.id
        let state = state
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let isOver: Bool = !state.floatingMemoryHasFocus && state.memoryLineFocusedID != id
            if isOver || state.floatingMemoryItemID != id {
                state.takeHandedOver(for: id)?.left()
            }
            guard state.floatingMemoryItemID == id, isOver else { return }
            state.floatingMemoryItemID = nil
            state.floatingMemoryLayoutText = nil
            if state.focusedMemoryItemID == id { state.focusedMemoryItemID = nil }
        }
    }

    /// Returns `false` when `CoupleRitualsFlag` is on and the author's saved
    /// memory is sealed waiting for the partner (`BlindBoxState.waitingForPartner`),
    /// preventing AI organize from emitting unsealed synced `PhotoNote`,
    /// `CollectionMemory`, or `PlaceNote` rows that would spoil the blind box.
    static func shouldOrganizeAddedWords(
        storedMemory: Memory?,
        hasPartnerWrittenMemory: Bool,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> Bool {
        guard ritualsEnabled, let storedMemory, storedMemory.isSealedUntilBothWritten else { return true }
        let state = BlindBoxRules.evaluate(BlindBoxInput(
            ownText: storedMemory.text,
            partnerText: hasPartnerWrittenMemory ? "partner" : nil,
            ownSealed: true,
            partnerSealed: false
        ))
        return state != .waitingForPartner
    }

    /// The card of this line takes the focus, and the person writes on there:
    /// what the line got is saved as at a pause.
    private func handOverToCard() {
        let text = state.draft(for: item)
        guard wasEdited, !shouldDeferAutosave, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return finishEditing()
        }
        saveTask?.cancel()
        if persist(text, isPause: true) { wasEdited = false }
        state.handOver(box, for: item.id)
        box = WritingBox()
    }

    private func takeOverBox() {
        if floats, let handed = state.takeHandedOver(for: item.id) { box = handed }
    }

    /// Saves now and, when words were added, hands them to the AI.
    private func finishEditing() {
        saveTask?.cancel()
        takeOverBox()
        // A draft this field never typed belongs to the other field showing
        // the same photo (grid and viewer), which saves it itself.
        guard wasEdited else { return box.left() }
        let text = state.draft(for: item)
        // No "Saved" mark (or AI step) when the save failed: the strip says so.
        // The library still holds the half sentence of the last pause then, so
        // the box keeps it here.
        guard persist(text) else { return }
        box.left()
        guard let before = textAtFocus else { return }
        textAtFocus = nil
        guard before.trimmingCharacters(in: .whitespacesAndNewlines) != text.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        savedCount += 1
        if Self.shouldOrganizeAddedWords(
            storedMemory: storedMemory,
            hasPartnerWrittenMemory: item.hasPartnerWrittenMemory
        ) {
            service.organize(PhotoNoteService.addedWords(from: before, to: text), for: item, context: modelContext)
        }
    }

    /// Quitting saves the words like leaving the field does, but leaves the
    /// AI step alone: there is no time for it, and the person may still
    /// choose not to quit.
    private func saveBeforeQuit() {
        saveTask?.cancel()
        takeOverBox()
        guard !wasEdited || persist(state.draft(for: item)) else { return }
        box.left()
    }

    private func scheduleSave(_ newText: String) {
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled else { return }
            persist(newText, isPause: true)
        }
    }

    /// False only when saving failed; the words then stay in the field.
    @discardableResult
    private func persist(_ newText: String, isPause: Bool = false) -> Bool {
        let memory = storedMemory
        let stored = memory.map(LibraryMemorySnapshot.init(memory:))
        if let stored, !stored.isAuthoredByCurrentUser { return true }
        let isEmpty = newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isEmpty, isPause || box.unseenWords != nil {
            // At a pause the draft stays, so the field stays empty.
            switch box.pausedEmpty(memory, baseline: baseline) {
            case .keep:
                if !isPause { state.clearDraft(for: item) }
                return true
            case .putBack:
                baseline = memory.map(LibraryMemorySnapshot.init(memory:))
                guard modelContext.saveOrReport() else { return false }
                if !isPause { state.clearDraft(for: item) }
                return true
            case .remove:
                break
            }
        }
        let decision = LibraryMemoryPersistence.decision(
            draft: newText,
            wasEdited: wasEdited,
            baseline: baseline,
            stored: stored
        )

        var savedMemory: Memory?
        var earlierVersion: MemoryRevision?
        defer {
            keptPreviousText = LibraryMemoryPersistence.previousTextKept(after: decision, alreadyKept: keptPreviousText)
        }
        switch decision {
        case .noChange:
            // The words may be in the context from a save that failed while
            // typing: write them now, or keep the draft and say so.
            if modelContext.hasChanges, !modelContext.saveOrReport() { return false }
            state.clearDraft(for: item)
            return true
        case .conflict:
            guard let memory, stored?.isAuthoredByCurrentUser == true else {
                // Emptied here and deleted elsewhere: an empty draft must not
                // hide a memory that comes later.
                if isEmpty { state.clearDraft(for: item) }
                return true
            }
            if isEmpty {
                // Never a blank memory, and never newer words deleted unseen.
                guard WritingBox.isUnchanged(memory, since: baseline) else {
                    state.clearDraft(for: item)
                    return true
                }
                modelContext.delete(memory)
                break
            }
            // Keep the version that arrived while this editor was open. The
            // current user's draft becomes the live text, while the losing
            // text remains available through the revision history.
            let version = MemoryRevision(
                text: memory.text,
                editedBy: memory.updatedBy ?? MomentsAccount.localID,
                baseRevision: memory.revision,
                reason: "conflict",
                memory: memory
            )
            modelContext.insert(version)
            earlierVersion = version
            if memory.text != baseline?.text { box.found(memory.text) }
            memory.text = newText
            memory.updatedAt = .edited(after: memory.updatedAt)
            memory.updatedBy = MomentsAccount.localID
            memory.revision += 1
            savedMemory = memory
        case .delete:
            guard let memory else { return true }
            if MacCoupleRitualPolicy.isEnabled {
                CoupleRitualDraftState.shared.clearPendingSeal(for: item.id)
            }
            modelContext.delete(memory)
        case .update:
            guard let memory else { return true }
            if baseline != nil, LibraryMemoryPersistence.keepsPreviousText(previous: memory.text, new: newText, alreadyKept: keptPreviousText) {
                let version = MemoryRevision(
                    text: memory.text,
                    editedBy: memory.updatedBy ?? MomentsAccount.localID,
                    editedAt: memory.updatedAt,
                    baseRevision: memory.revision,
                    reason: "edit",
                    memory: memory
                )
                modelContext.insert(version)
                earlierVersion = version
                keptPreviousText = true
            }
            if baseline == nil, memory.text != newText {
                let version = MemoryRevision(
                    text: memory.text,
                    editedBy: memory.updatedBy ?? MomentsAccount.localID,
                    baseRevision: memory.revision,
                    reason: "late-arriving-memory",
                    memory: memory
                )
                modelContext.insert(version)
                earlierVersion = version
                box.found(memory.text)
            }
            memory.text = newText
            memory.updatedAt = .edited(after: memory.updatedAt)
            memory.updatedBy = MomentsAccount.localID
            memory.revision += 1
            savedMemory = memory
        case .insert:
            let sealed = MacCoupleRitualPolicy.isEnabled && CoupleRitualDraftState.shared.consumePendingSeal(for: item.id)
            let newMemory = Memory(
                text: newText,
                author: .me,
                authorAccountID: MomentsAccount.localID,
                updatedBy: MomentsAccount.localID,
                mediaItem: item,
                sealedUntilBothWritten: sealed ? true : nil
            )
            modelContext.insert(newMemory)
            savedMemory = newMemory
        }

        // The change is in the context either way, so it is the new baseline
        // (a later edit is not mistaken for someone else's). On failure the
        // draft stays in LibraryViewState, so nothing typed is lost.
        baseline = savedMemory.map(LibraryMemorySnapshot.init(memory:))
        if let savedMemory {
            let key = SyncRecordKey(.memory, savedMemory.id)
            if isPause { box.willSave([key]) }
            if let earlierVersion { box.willKeep(SyncRecordKey(.memoryRevision, earlierVersion.id), of: key) }
        }
        guard modelContext.saveOrReport() else { return false }
        state.clearDraft(for: item)
        return true
    }
}

/// The Library's memories and place overrides, fetched once per store
/// revision of them. A reference, so reading it from `body` changes no state.
@MainActor
final class LibraryRowsMemo {
    private var revision: Int?
    private var memories: [Memory] = []
    private var overrides: [PlaceOverride] = []

    func rows(revision: Int, context: ModelContext) -> (memories: [Memory], overrides: [PlaceOverride]) {
        if self.revision != revision {
            #if DEBUG
            let probeStarted: CFTimeInterval = CACurrentMediaTime()
            defer { PageProbe.job("library: fetch memories and overrides", since: probeStarted) }
            #endif
            // A failed fetch keeps what was read before and tries again next time.
            if let memories = try? context.fetch(FetchDescriptor<Memory>(sortBy: [SortDescriptor(\Memory.updatedAt)])),
               let overrides = try? context.fetch(FetchDescriptor<PlaceOverride>(sortBy: [SortDescriptor(\PlaceOverride.id)])) {
                self.memories = memories
                self.overrides = overrides
                self.revision = revision
            }
        }
        return (memories: memories, overrides: overrides)
    }
}

/// Isolates Grid | Calendar placement from `LibraryView.body`: keeps approved `.principal` on wide windows and falls back to `.automatic` only when narrow widths need room for Search.
private struct LibraryBrowseModeToolbarContent: ToolbarContent {
    @Binding var selection: MomentsBrowseMode
    let state: LibraryViewState
    let effectiveBrowseMode: MomentsBrowseMode

    var body: some ToolbarContent {
        let showsZoom = effectiveBrowseMode.showsZoomControl
        if LibraryZoomControl.usesPrincipalBrowseMode(forWindowWidth: state.windowWidth, showsZoomControl: showsZoom) {
            ToolbarItem(placement: .principal) {
                LibraryBrowseModePicker(selection: $selection, compact: false)
            }
        } else {
            ToolbarItem(placement: .automatic) {
                LibraryBrowseModePicker(selection: $selection, compact: LibraryZoomControl.usesCompactBrowseModeSegments(forWindowWidth: state.windowWidth, showsZoomControl: showsZoom))
            }
        }
    }
}

private struct LibraryBrowseModePicker: View {
    @Binding var selection: MomentsBrowseMode
    let compact: Bool

    var body: some View {
        Picker(String(localized: "View mode", table: "MainWindow"), selection: $selection) {
            if compact {
                Label(String(localized: "Grid", table: "MainWindow"), systemImage: "square.grid.2x2").labelStyle(.iconOnly).tag(MomentsBrowseMode.grid)
                Label(String(localized: "Calendar", table: "MainWindow"), systemImage: "calendar").labelStyle(.iconOnly).tag(MomentsBrowseMode.calendar)
            } else {
                Text(String(localized: "Grid", table: "MainWindow")).tag(MomentsBrowseMode.grid)
                Text(String(localized: "Calendar", table: "MainWindow")).tag(MomentsBrowseMode.calendar)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("library.browseMode")
        .id(compact)
    }
}
