import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The Library's regroup off the main thread (`LibraryRegroupEngine` on
/// `LibraryPhotoFacts`) must give what the main-thread pass gives
/// (`LibraryFilterEngine.regroupPasses` and `sections` on the models), and
/// `LibraryPhotoFactsCache` must read again only the photos that changed.
/// All data is synthetic.
@MainActor
final class LibraryRegroupEngineTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private let day: TimeInterval = 86_400

    /// Kept for the length of a test, so its main context stays valid.
    private var container: ModelContainer?

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    private struct Fixture {
        let all: [MediaItem]
        let regular: [MediaItem]
        let screenshots: [MediaItem]
        let places: [Place]
        let trips: [Trip]
        let personIDsByMediaID: [String: Set<String>]
        let stackIndex: PhotoStackIndex
    }

    /// 60 synthetic photos over three months: screenshots, videos,
    /// favorites, memories, two chapters, a place tree with a renamed
    /// place, corrections on single photos, a few photos without a date,
    /// people and one burst.
    private func makeFixture(context: ModelContext) throws -> Fixture {
        let city = Place(id: "city-1", name: "Synthetic Town", kind: .city)
        let area = Place(id: "area-1", name: "Synthetic Area", kind: .area, parent: city)
        let spot = Place(id: "spot-1", name: "Spot abc123", kind: .spot, parent: area)
        let other = Place(id: "spot-2", name: "Synthetic Beach", kind: .spot)
        let places: [Place] = [city, area, spot, other]
        for place in places { context.insert(place) }
        context.insert(PlaceOverride(placeID: other.id, nameOverride: "Renamed Beach", place: other))

        let first = Trip(id: "trip-1", name: "Synthetic Trip")
        let second = Trip(id: "trip-2", name: "Second Trip")
        context.insert(first)
        context.insert(second)

        var all: [MediaItem] = []
        var regular: [MediaItem] = []
        var screenshots: [MediaItem] = []
        var people: [String: Set<String>] = [:]
        for index in 0..<60 {
            let isScreenshot: Bool = index % 9 == 0
            let kind: MediaKind = index % 5 == 0 ? .video : .photo
            let date: Date? = index % 17 == 4 ? nil : base.addingTimeInterval(Double(index) * day * 1.5)
            let place: Place? = [spot, area, other, nil, city][index % 5]
            let trip: Trip? = (10..<18).contains(index) ? first : ((30..<34).contains(index) ? second : nil)
            let item = MediaItem(
                id: "photo-\(index)",
                captureDate: date,
                kind: kind,
                isScreenshot: isScreenshot,
                place: place,
                trip: trip
            )
            context.insert(item)
            all.append(item)
            if isScreenshot { screenshots.append(item) } else { regular.append(item) }
            if index % 4 == 1 { people[item.id, default: []].insert("person-a") }
            if index % 6 == 2 { people[item.id, default: []].insert("person-b") }
        }
        for index in stride(from: 0, to: 60, by: 3) {
            all[index].setFavorite(true, context: context)
        }
        for index in [1, 9, 12, 19, 28, 37, 44, 51] {
            context.insert(Memory(text: "Synthetic memory \(index)", mediaItem: all[index]))
        }
        for (index, name) in [(7, "Edited place"), (23, "  Family lunch  "), (41, "Synthetic Town")] {
            context.insert(PlaceOverride(mediaID: all[index].id, nameOverride: name, mediaItem: all[index]))
        }
        try context.save()

        let stack = PhotoStack(id: "stack-1", memberIDs: ["photo-24", "photo-25", "photo-26"], coverID: "photo-25", isCoverChosen: false)
        return Fixture(
            all: all,
            regular: regular,
            screenshots: screenshots,
            places: places,
            trips: [first, second],
            personIDsByMediaID: people,
            stackIndex: PhotoStackIndex([stack])
        )
    }

    private func engineInput(
        _ fixture: Fixture,
        scope: Set<String>? = nil,
        criteria: LibraryFilterCriteria,
        editingItemID: String? = nil,
        searchMatches: Set<String>? = nil
    ) -> LibraryRegroupEngine.Input {
        let formatter: DateFormatter = LibraryRegroupEngine.makeMonthFormatter()
        var places: [String: LibraryPlaceFacts] = [:]
        for place in fixture.places { places[place.id] = LibraryPlaceFacts(place: place) }
        var tripNames: [String: String] = [:]
        for trip in fixture.trips { tripNames[trip.id] = trip.effectiveName }
        return LibraryRegroupEngine.Input(
            items: fixture.regular.map { LibraryPhotoFacts(item: $0, monthFormatter: formatter) },
            screenshots: fixture.screenshots.map { LibraryPhotoFacts(item: $0, monthFormatter: formatter) },
            scopeIDs: scope,
            criteria: criteria,
            editingItemID: editingItemID,
            personIDsByMediaID: fixture.personIDsByMediaID,
            searchMatches: searchMatches,
            places: places,
            tripNames: tripNames,
            stackIndex: fixture.stackIndex,
            calendar: .current
        )
    }

    /// The engine against the main-thread pass on the same photos.
    private func assertSameAsMainThread(
        _ fixture: Fixture,
        scope: Set<String>? = nil,
        criteria: LibraryFilterCriteria,
        editingItemID: String? = nil,
        searchMatches: Set<String>? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        // The page hands over its regular photos, also for the Screenshots
        // segment; the screenshots only count for the maps then.
        let scopedItems: [MediaItem] = scope.map { scope in fixture.regular.filter { scope.contains($0.id) } } ?? fixture.regular
        let passes = LibraryFilterEngine.regroupPasses(
            scopedItems: scopedItems,
            allItems: fixture.all,
            hasScope: scope != nil,
            criteria: criteria,
            editingItemID: editingItemID,
            personIDsByMediaID: fixture.personIDsByMediaID,
            searchMatches: searchMatches
        )
        let oldSections: [LibrarySection] = LibraryFilterEngine.sections(forVisibleItems: passes.visible, by: .story, sortOrder: .newestFirst)
        let oldFolded = LibraryFilterEngine.folding(oldSections, with: fixture.stackIndex)

        let input: LibraryRegroupEngine.Input = engineInput(fixture, scope: scope, criteria: criteria, editingItemID: editingItemID, searchMatches: searchMatches)
        guard let output = LibraryRegroupEngine.run(input) else {
            XCTFail("a pass nobody cancelled returned nothing", file: file, line: line)
            return
        }

        XCTAssertEqual(output.filteredIDs, Set(passes.filtered.map(\.id)), "filtered differs", file: file, line: line)
        XCTAssertEqual(output.visibleIDs, passes.visible.map(\.id), "visible differs", file: file, line: line)
        XCTAssertEqual(output.publishedIDs, passes.publishedIDs, "published differs", file: file, line: line)
        XCTAssertEqual(output.unfolded, oldSections, "sections differ", file: file, line: line)
        XCTAssertEqual(output.sections, oldFolded.sections, "folded sections differ", file: file, line: line)
        XCTAssertEqual(output.stackCounts, oldFolded.stackCounts, "stack counts differ", file: file, line: line)

        // What the other pages narrow to (`LibraryFilterPublisher`): the
        // store's photos, screenshots included, through the published pass.
        if scope == nil {
            let published: [MediaItem] = LibraryFilterEngine.publishedItems(
                fixture.all,
                by: criteria,
                personIDsByMediaID: fixture.personIDsByMediaID,
                searchMatches: searchMatches
            )
            let publishedInput = LibraryRegroupEngine.Input(
                items: input.items,
                screenshots: [],
                scopeIDs: nil,
                criteria: criteria,
                editingItemID: nil,
                personIDsByMediaID: input.personIDsByMediaID,
                searchMatches: searchMatches,
                places: input.places,
                tripNames: [:],
                stackIndex: .empty,
                calendar: .current
            )
            XCTAssertEqual(LibraryRegroupEngine.publishedIDs(publishedInput), Set(published.map(\.id)), "other pages' ids differ", file: file, line: line)
        }
    }

    // MARK: Same result as the main-thread pass

    func testNoFilter() throws {
        let fixture = try makeFixture(context: try makeContext())
        assertSameAsMainThread(fixture, criteria: .default)
        let output = try XCTUnwrap(LibraryRegroupEngine.run(engineInput(fixture, criteria: .default)))
        XCTAssertTrue(output.sections.contains { $0.id == "trip:trip-1" })
        XCTAssertTrue(output.sections.contains { $0.id == "month:unknown" })
        XCTAssertEqual(output.stackCounts["photo-25"], 3)
    }

    func testFavoritesVideosAndScreenshots() throws {
        let fixture = try makeFixture(context: try makeContext())
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(mediaType: .favorite))
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(mediaType: .video))
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(mediaType: .screenshot))
    }

    func testScope() throws {
        let fixture = try makeFixture(context: try makeContext())
        let scope = Set(fixture.regular.prefix(15).map(\.id))
        assertSameAsMainThread(fixture, scope: scope, criteria: .default)
        assertSameAsMainThread(fixture, scope: scope, criteria: LibraryFilterCriteria(mediaType: .favorite))
    }

    func testMemoryFiltersKeepThePhotoBeingEdited() throws {
        let fixture = try makeFixture(context: try makeContext())
        var hasMemory = LibraryFilterCriteria()
        hasMemory.memoryFilter = .hasMemory
        assertSameAsMainThread(fixture, criteria: hasMemory)
        // "photo-3" has no memory, so only editing it keeps it.
        assertSameAsMainThread(fixture, criteria: hasMemory, editingItemID: "photo-3")
        let output = try XCTUnwrap(LibraryRegroupEngine.run(engineInput(fixture, criteria: hasMemory, editingItemID: "photo-3")))
        XCTAssertEqual(output.visibleIDs.last, "photo-3")

        var noMemory = LibraryFilterCriteria()
        noMemory.memoryFilter = .noMemory
        assertSameAsMainThread(fixture, criteria: noMemory, editingItemID: "photo-1")
    }

    func testPlaceFilterOfEveryKind() throws {
        let fixture = try makeFixture(context: try makeContext())
        let ids: [String] = [
            "city-1", "area-1", "spot-1", "spot-2",
            PlaceNames.optionPrefix + PlaceNames.key("Synthetic Town"),
            PlaceNames.optionPrefix + PlaceNames.key("Synthetic Area"),
            PlaceNames.optionPrefix + PlaceNames.key("Renamed Beach"),
            PlaceNames.optionPrefix + PlaceNames.key("Synthetic Beach"),
            PlaceNames.optionPrefix + PlaceNames.key("Family lunch"),
            PlaceNames.optionPrefix + PlaceNames.key("Edited place"),
            "override:Edited place",
            "override:Family lunch",
            "override:Synthetic Beach",
            "override:Spot abc123",
        ]
        for id in ids {
            assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(placeID: id))
        }
    }

    func testDatesTripsPeopleAndSearch() throws {
        let fixture = try makeFixture(context: try makeContext())
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(fromDate: base.addingTimeInterval(day * 10), toDate: base.addingTimeInterval(day * 40)))
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(toDate: base.addingTimeInterval(day * 20)))
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(tripKey: "trip-1"))
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(personID: "person-a"))
        let matches: Set<String> = ["photo-1", "photo-2", "photo-13", "photo-31", "photo-45", "photo-27"]
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(searchText: "synthetic"), searchMatches: matches)
        assertSameAsMainThread(fixture, criteria: LibraryFilterCriteria(mediaType: .favorite, searchText: "synthetic"), searchMatches: matches)
    }

    func testOnlyTheLibraryOwnFiltersRunOffTheMainThread() {
        XCTAssertTrue(LibraryRegroupEngine.canRun(criteria: .default, searchMatches: nil))
        XCTAssertFalse(LibraryRegroupEngine.canRun(criteria: LibraryFilterCriteria(searchText: "x"), searchMatches: nil))
        XCTAssertTrue(LibraryRegroupEngine.canRun(criteria: LibraryFilterCriteria(searchText: "x"), searchMatches: []))
        XCTAssertFalse(LibraryRegroupEngine.canRun(criteria: LibraryFilterCriteria(tagID: "tag"), searchMatches: nil))
    }

    func testACancelledPassReturnsNothing() throws {
        let fixture = try makeFixture(context: try makeContext())
        let cancellation = LibraryRegroupEngine.Cancellation()
        XCTAssertNotNil(LibraryRegroupEngine.run(engineInput(fixture, criteria: .default), cancellation: cancellation))
        cancellation.cancel()
        XCTAssertNil(LibraryRegroupEngine.run(engineInput(fixture, criteria: .default), cancellation: cancellation))
    }

    // MARK: Search waits for a pause in typing

    func testOnlyOneLetterTypedWaits() {
        XCTAssertFalse(LibraryView.waitsForTyping(query: "a", previous: nil), "the first regroup never waits")
        XCTAssertTrue(LibraryView.waitsForTyping(query: "a", previous: ""))
        XCTAssertTrue(LibraryView.waitsForTyping(query: "ab", previous: "a"))
        XCTAssertTrue(LibraryView.waitsForTyping(query: "a", previous: "ab"), "a letter deleted")
        XCTAssertFalse(LibraryView.waitsForTyping(query: "", previous: "ab"), "a cleared field shows everything at once")
        XCTAssertFalse(LibraryView.waitsForTyping(query: "beach", previous: ""), "a pasted word")
        XCTAssertFalse(LibraryView.waitsForTyping(query: "ab", previous: "ab"), "another filter changed")
    }

    // MARK: The facts cache reads only what changed

    private func startStore(_ context: ModelContext) -> LibraryStore {
        let store = LibraryStore()
        store.start(context: context)
        return store
    }

    private func saveAndWait(_ context: ModelContext, _ store: LibraryStore) async throws {
        let refreshes: Int = store.refreshCount
        try context.save()
        let deadline: Date = Date().addingTimeInterval(3)
        while Date() < deadline, store.refreshCount <= refreshes {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(store.refreshCount, refreshes, "the store never applied the save")
    }

    private func facts(
        _ cache: LibraryPhotoFactsCache,
        _ store: LibraryStore,
        _ context: ModelContext
    ) async throws -> [String: LibraryPhotoFacts] {
        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
        let overrides: [Moments.PlaceOverride] = try context.fetch(FetchDescriptor<Moments.PlaceOverride>())
        let result = await cache.facts(store: store, memories: memories, overrides: overrides, favoritesMatter: false)
        let unwrapped = try XCTUnwrap(result)
        var byID: [String: LibraryPhotoFacts] = [:]
        for facts in unwrapped.regular + unwrapped.screenshots { byID[facts.id] = facts }
        XCTAssertEqual(unwrapped.regular.map(\.id), store.regularIDs)
        XCTAssertEqual(unwrapped.screenshots.map(\.id), store.screenshotIDs)
        return byID
    }

    func testFirstCallReadsEveryPhotoAndTheNextNone() async throws {
        let context = try makeContext()
        let fixture = try makeFixture(context: context)
        let store = startStore(context)
        let cache = LibraryPhotoFactsCache()

        let first = try await facts(cache, store, context)
        XCTAssertEqual(first.count, fixture.all.count)
        XCTAssertEqual(cache.readCount, fixture.all.count)

        _ = try await facts(cache, store, context)
        XCTAssertEqual(cache.readCount, fixture.all.count, "nothing changed, so nothing is read")
    }

    func testWritingAMemoryReadsThatPhotoOnly() async throws {
        let context = try makeContext()
        let fixture = try makeFixture(context: context)
        let store = startStore(context)
        let cache = LibraryPhotoFactsCache()
        let before = try await facts(cache, store, context)
        XCTAssertEqual(before["photo-2"]?.hasWrittenMemory, false)
        let reads: Int = cache.readCount

        context.insert(Memory(text: "Synthetic new memory", mediaItem: fixture.all[2]))
        try await saveAndWait(context, store)
        let after = try await facts(cache, store, context)
        XCTAssertEqual(cache.readCount - reads, 1)
        XCTAssertEqual(after["photo-2"]?.hasWrittenMemory, true)
    }

    func testCorrectingAPlaceOrADateReadsThatPhotoOnly() async throws {
        let context = try makeContext()
        let fixture = try makeFixture(context: context)
        let store = startStore(context)
        let cache = LibraryPhotoFactsCache()
        _ = try await facts(cache, store, context)
        var reads: Int = cache.readCount

        context.insert(PlaceOverride(mediaID: "photo-5", nameOverride: "Synthetic Corner", mediaItem: fixture.all[5]))
        try await saveAndWait(context, store)
        var after = try await facts(cache, store, context)
        XCTAssertEqual(cache.readCount - reads, 1)
        XCTAssertEqual(after["photo-5"]?.placeOverrideName, "Synthetic Corner")
        reads = cache.readCount

        let moved: Date = base.addingTimeInterval(-40 * day)
        fixture.all[8].captureDate = moved
        try await saveAndWait(context, store)
        after = try await facts(cache, store, context)
        XCTAssertEqual(cache.readCount - reads, 1)
        XCTAssertEqual(after["photo-8"]?.captureDate, fixture.all[8].effectiveCaptureDate)
        XCTAssertEqual(after["photo-8"]?.monthKey, LibraryRegroupEngine.makeMonthFormatter().string(from: fixture.all[8].effectiveCaptureDate ?? moved))
    }

    func testADeletedPhotoIsLeftOutWithoutReading() async throws {
        let context = try makeContext()
        let fixture = try makeFixture(context: context)
        let store = startStore(context)
        let cache = LibraryPhotoFactsCache()
        _ = try await facts(cache, store, context)
        let reads: Int = cache.readCount

        context.delete(fixture.all[10])
        try await saveAndWait(context, store)
        let after = try await facts(cache, store, context)
        XCTAssertNil(after["photo-10"])
        XCTAssertEqual(after.count, fixture.all.count - 1)
        XCTAssertEqual(cache.readCount, reads)
    }

    /// A batch too big for one apply removes its photos in its first slice
    /// and rebuilds the lists only after its last; in between the store
    /// still names the removed photo, and the cache must skip it unread.
    func testAPhotoRemovedInASlicedBatchIsNeverRead() async throws {
        let context = try makeContext()
        let fixture = try makeFixture(context: context)
        let store = startStore(context)
        let cache = LibraryPhotoFactsCache()
        _ = try await facts(cache, store, context)

        let removedID: String = fixture.regular[3].id
        context.delete(fixture.regular[3])
        for index in 0...(LibraryStore.maximumBatchSize + 1) {
            context.insert(MediaItem(id: "extra-\(index)", captureDate: base.addingTimeInterval(Double(index))))
        }
        try context.save()
        let deadline: Date = Date().addingTimeInterval(5)
        while Date() < deadline, !store.isRemovedPendingRebuild(removedID) {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(store.isRemovedPendingRebuild(removedID), "the batch was not applied in slices")
        XCTAssertTrue(store.regularIDs.contains(removedID), "the lists are rebuilt only after the last slice")
        XCTAssertNil(store.liveItem(id: removedID))

        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
        let overrides: [Moments.PlaceOverride] = try context.fetch(FetchDescriptor<Moments.PlaceOverride>())
        let midBatchResult = await cache.facts(store: store, memories: memories, overrides: overrides, favoritesMatter: false)
        let midBatch = try XCTUnwrap(midBatchResult)
        XCTAssertFalse(midBatch.regular.contains { $0.id == removedID })

        let settled: Date = Date().addingTimeInterval(10)
        while Date() < settled, store.isRemovedPendingRebuild(removedID) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(store.regularIDs.contains(removedID))
    }

    // MARK: Facts from the photo replica's records

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// With the replica current, every photo comes from its record, and each
    /// fact is the one its model gives.
    func testFactsFromRecordsAreTheModelsFacts() async throws {
        let wasEnabled: Bool = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasEnabled }
        let context: ModelContext = try makeContext()
        let fixture: Fixture = try makeFixture(context: context)
        let store: LibraryStore = startStore(context)
        let ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready, "the replica never became current")

        let cache = LibraryPhotoFactsCache()
        let fromRecords: [String: LibraryPhotoFacts] = try await facts(cache, store, context)
        XCTAssertEqual(cache.readFromRecordsCount, fixture.all.count, "every photo came from its record")
        let formatter: DateFormatter = LibraryRegroupEngine.makeMonthFormatter()
        for item in fixture.all {
            XCTAssertEqual(fromRecords[item.id], LibraryPhotoFacts(item: item, monthFormatter: formatter), item.id)
        }
    }

    /// The first grid's read, at once: the same facts as the sliced read,
    /// every photo from its record while the replica is current, and from
    /// the models while an edit is not saved.
    func testFactsReadAtOnceAreTheSlicedReadsFacts() async throws {
        let wasEnabled: Bool = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasEnabled }
        let context: ModelContext = try makeContext()
        let fixture: Fixture = try makeFixture(context: context)
        let store: LibraryStore = startStore(context)
        let ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready, "the replica never became current")
        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
        let overrides: [Moments.PlaceOverride] = try context.fetch(FetchDescriptor<Moments.PlaceOverride>())

        let atOnce = LibraryPhotoFactsCache()
        let now = try XCTUnwrap(atOnce.factsNow(store: store, memories: memories, overrides: overrides, favoritesMatter: false))
        XCTAssertEqual(atOnce.readFromRecordsCount, fixture.all.count, "every photo came from its record")
        XCTAssertEqual(now.regular.map(\.id), store.regularIDs)
        XCTAssertEqual(now.screenshots.map(\.id), store.screenshotIDs)
        let sliced: [String: LibraryPhotoFacts] = try await facts(LibraryPhotoFactsCache(), store, context)
        for facts in now.regular + now.screenshots {
            XCTAssertEqual(facts, sliced[facts.id], facts.id)
        }
        // Kept: the background pass after the first grid reads nothing.
        let readBefore: Int = atOnce.readCount
        _ = try await facts(atOnce, store, context)
        XCTAssertEqual(atOnce.readCount, readBefore)

        // Not saved: kept facts may not show the edit, so nothing is read
        // at once and the grid's own pass on the models runs instead.
        let redated: MediaItem = fixture.regular[3]
        redated.captureDate = base.addingTimeInterval(-500 * day)
        XCTAssertTrue(store.hasUnsavedEdits)
        let readBeforeEdit: Int = atOnce.readCount
        XCTAssertNil(atOnce.factsNow(store: store, memories: memories, overrides: overrides, favoritesMatter: false))
        XCTAssertEqual(atOnce.readCount, readBeforeEdit)
        try context.save()
    }

    /// Without the photo replica every photo is read from its model: at
    /// once only up to the limit, else nothing is read.
    func testFactsReadAtOnceFromTheModelsStopAtTheLimit() async throws {
        let wasEnabled: Bool = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = false
        defer { PhotoReplica.isEnabled = wasEnabled }
        let context: ModelContext = try makeContext()
        let fixture: Fixture = try makeFixture(context: context)
        let store: LibraryStore = startStore(context)
        let listed: Bool = await waitUntil { () -> Bool in !store.itemIDs.isEmpty }
        XCTAssertTrue(listed, "the store never listed the photos")
        XCTAssertFalse(store.photoReplica.answersRecords)
        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
        let overrides: [Moments.PlaceOverride] = try context.fetch(FetchDescriptor<Moments.PlaceOverride>())
        let count: Int = store.regularIDs.count + store.screenshotIDs.count
        XCTAssertEqual(count, fixture.all.count)
        let cache = LibraryPhotoFactsCache()
        XCTAssertNil(cache.factsNow(store: store, memories: memories, overrides: overrides, favoritesMatter: false, modelReadLimit: count - 1))
        XCTAssertEqual(cache.readCount, 0, "over the limit, nothing is read")
        let now = try XCTUnwrap(cache.factsNow(store: store, memories: memories, overrides: overrides, favoritesMatter: false, modelReadLimit: count))
        XCTAssertEqual(now.regular.map(\.id), store.regularIDs)
        XCTAssertEqual(cache.readFromRecordsCount, 0)
    }

    /// An edit not saved yet shows in the model, not in the record: the
    /// photos are read from their models. A saved edit the replica has not
    /// read yet is read from the model too, from the moment it is saved.
    func testEditsTheRecordsDoNotHoldYetAreReadFromTheModels() async throws {
        let wasEnabled: Bool = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasEnabled }
        let context: ModelContext = try makeContext()
        let fixture: Fixture = try makeFixture(context: context)
        let store: LibraryStore = startStore(context)
        var ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready, "the replica never became current")
        let cache = LibraryPhotoFactsCache()
        let before: [String: LibraryPhotoFacts] = try await facts(cache, store, context)
        XCTAssertEqual(before["photo-2"]?.hasWrittenMemory, false)
        var fromRecords: Int = cache.readFromRecordsCount

        // Not saved: the memory stamps forget the photo, and it is read from its model.
        context.insert(Memory(text: "Synthetic memory, not saved yet", mediaItem: fixture.all[2]))
        XCTAssertTrue(store.hasUnsavedEdits)
        let unsaved: [String: LibraryPhotoFacts] = try await facts(cache, store, context)
        XCTAssertEqual(unsaved["photo-2"]?.hasWrittenMemory, true)
        XCTAssertEqual(cache.readFromRecordsCount, fromRecords, "read from the model while the edit is not saved")
        try await saveAndWait(context, store)
        ready = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready, "the replica never read the saved memory")

        // Saved, and read before the replica has read it (its read is held,
        // so this does not race the replica; the store has applied the save,
        // so its photo order does not change while the facts are read).
        store.photoReplica.holdsReads = true
        let moved: Date = base.addingTimeInterval(-40 * day)
        fixture.all[8].captureDate = moved
        try await saveAndWait(context, store)
        XCTAssertFalse(store.hasUnsavedEdits)
        let fresh = LibraryPhotoFactsCache()
        let saved: [String: LibraryPhotoFacts] = try await facts(fresh, store, context)
        XCTAssertEqual(saved["photo-8"]?.captureDate, fixture.all[8].effectiveCaptureDate)
        XCTAssertEqual(fresh.readFromRecordsCount, fixture.all.count - 1, "only the saved photo came from its model")
        fromRecords = fresh.readFromRecordsCount

        // Once the replica has read it, a photo forgotten again comes from its record.
        store.photoReplica.holdsReads = false
        ready = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready, "the replica never read the saved date")
        fresh.reset()
        let later: [String: LibraryPhotoFacts] = try await facts(fresh, store, context)
        XCTAssertEqual(later["photo-8"], saved["photo-8"])
        XCTAssertEqual(fresh.readFromRecordsCount - fromRecords, fixture.all.count)
    }

    /// An edit made while a read waits between two slices sends the rest of
    /// the read to the models; unsaved edits of a photo's own fields show.
    func testAnEditMadeBetweenSlicesIsReadFromTheModels() async throws {
        let wasEnabled: Bool = PhotoReplica.isEnabled
        let wasSliceSize: Int = LibraryPhotoFactsCache.sliceSize
        PhotoReplica.isEnabled = true
        LibraryPhotoFactsCache.sliceSize = 10
        defer {
            PhotoReplica.isEnabled = wasEnabled
            LibraryPhotoFactsCache.sliceSize = wasSliceSize
        }
        let context: ModelContext = try makeContext()
        let fixture: Fixture = try makeFixture(context: context)
        let store: LibraryStore = startStore(context)
        let ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready, "the replica never became current")

        // Two photos the read reaches only after its first slice.
        let lastIDs: [String] = Array(store.regularIDs.suffix(2))
        XCTAssertGreaterThan(store.regularIDs.count, 12)
        let redated: MediaItem = try XCTUnwrap(fixture.all.first { (item: MediaItem) -> Bool in item.id == lastIDs[0] })
        let liked: MediaItem = try XCTUnwrap(fixture.all.first { (item: MediaItem) -> Bool in item.id == lastIDs[1] })
        let cache = LibraryPhotoFactsCache()
        let corrected: Date = base.addingTimeInterval(-300 * day)
        var edited = false
        cache.afterEachYield = { () -> Void in
            guard !edited else { return }
            edited = true
            // Not saved: a photo's own field and its favorite.
            redated.captureDate = corrected
            liked.setFavorite(!liked.isFavorite, context: context)
        }
        let read: [String: LibraryPhotoFacts] = try await facts(cache, store, context)
        XCTAssertTrue(edited, "the read never yielded")
        XCTAssertEqual(cache.readFromRecordsCount, 10, "only the first slice came from records")
        XCTAssertEqual(cache.readCount, fixture.all.count)
        XCTAssertEqual(read[redated.id]?.captureDate, redated.effectiveCaptureDate)
        XCTAssertEqual(read[liked.id]?.isFavorite, liked.isFavorite)
        try context.save()
    }

    /// The Library's regroup takes a snapshot of the facts and puts the two
    /// lists together off the main thread: they are the lists `facts` gives,
    /// after an edit and a new photo too; the next snapshot reads only those
    /// two photos, and an earlier snapshot keeps what it was taken with.
    func testASnapshotPutTogetherOffTheMainThreadGivesTheSameFacts() async throws {
        let context: ModelContext = try makeContext()
        let fixture: Fixture = try makeFixture(context: context)
        let store: LibraryStore = startStore(context)
        let cache: LibraryPhotoFactsCache = LibraryPhotoFactsCache()
        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
        let overrides: [Moments.PlaceOverride] = try context.fetch(FetchDescriptor<Moments.PlaceOverride>())

        let firstSnapshot: LibraryPhotoFactsSnapshot? = await cache.factsSnapshot(
            store: store, memories: memories, overrides: overrides, favoritesMatter: false
        )
        let first: LibraryPhotoFactsSnapshot = try XCTUnwrap(firstSnapshot)
        XCTAssertEqual(cache.readCount, fixture.all.count)
        let firstFacts: (regular: [LibraryPhotoFacts], screenshots: [LibraryPhotoFacts]) = await Task.detached(priority: .userInitiated) {
            () -> (regular: [LibraryPhotoFacts], screenshots: [LibraryPhotoFacts]) in first.facts()
        }.value
        let freshFirst = await LibraryPhotoFactsCache().facts(store: store, memories: memories, overrides: overrides, favoritesMatter: false)
        let expectedFirst = try XCTUnwrap(freshFirst)
        XCTAssertEqual(firstFacts.regular, expectedFirst.regular)
        XCTAssertEqual(firstFacts.screenshots, expectedFirst.screenshots)
        XCTAssertEqual(firstFacts.regular.map(\.id), store.regularIDs)
        XCTAssertEqual(firstFacts.screenshots.map(\.id), store.screenshotIDs)
        let reads: Int = cache.readCount

        fixture.all[14].captureDate = base.addingTimeInterval(90 * day)
        context.insert(MediaItem(id: "photo-added", captureDate: base.addingTimeInterval(3 * day)))
        try await saveAndWait(context, store)
        let secondSnapshot: LibraryPhotoFactsSnapshot? = await cache.factsSnapshot(
            store: store, memories: memories, overrides: overrides, favoritesMatter: false
        )
        let second: LibraryPhotoFactsSnapshot = try XCTUnwrap(secondSnapshot)
        XCTAssertEqual(cache.readCount - reads, 2, "only the edited and the new photo are read")
        let secondFacts: (regular: [LibraryPhotoFacts], screenshots: [LibraryPhotoFacts]) = await Task.detached(priority: .userInitiated) {
            () -> (regular: [LibraryPhotoFacts], screenshots: [LibraryPhotoFacts]) in second.facts()
        }.value
        let freshSecond = await LibraryPhotoFactsCache().facts(store: store, memories: memories, overrides: overrides, favoritesMatter: false)
        let expectedSecond = try XCTUnwrap(freshSecond)
        XCTAssertEqual(secondFacts.regular, expectedSecond.regular)
        XCTAssertEqual(secondFacts.screenshots, expectedSecond.screenshots)
        XCTAssertTrue(secondFacts.regular.contains { (facts: LibraryPhotoFacts) -> Bool in facts.id == "photo-added" })

        // The first snapshot still gives what it was taken with.
        XCTAssertEqual(first.facts().regular, firstFacts.regular)
        XCTAssertFalse(first.facts().regular.contains { (facts: LibraryPhotoFacts) -> Bool in facts.id == "photo-added" })
    }

    /// Facts another caller drops while a read waits between two slices
    /// (here all of them, as a new time zone would) are read again before
    /// the read hands its lists over: no live photo is left out.
    func testFactsDroppedWhileAReadWaitsAreReadAgain() async throws {
        let wasSliceSize: Int = LibraryPhotoFactsCache.sliceSize
        LibraryPhotoFactsCache.sliceSize = 10
        defer { LibraryPhotoFactsCache.sliceSize = wasSliceSize }
        let context: ModelContext = try makeContext()
        let fixture: Fixture = try makeFixture(context: context)
        let store: LibraryStore = startStore(context)
        let cache: LibraryPhotoFactsCache = LibraryPhotoFactsCache()
        var dropped = false
        cache.afterEachYield = { [weak cache] () -> Void in
            guard !dropped else { return }
            dropped = true
            cache?.reset()
        }
        let read: [String: LibraryPhotoFacts] = try await facts(cache, store, context)
        XCTAssertTrue(dropped, "the read never yielded")
        XCTAssertEqual(read.count, fixture.all.count, "every live photo has facts")
        XCTAssertEqual(cache.readCount, fixture.all.count + 10, "the first slice's facts, dropped, were read again")
    }

    func testCachedFactsGiveTheSameGridAsFreshOnes() async throws {
        let context = try makeContext()
        let fixture = try makeFixture(context: context)
        let store = startStore(context)
        let cache = LibraryPhotoFactsCache()
        _ = try await facts(cache, store, context)
        fixture.all[14].captureDate = base.addingTimeInterval(90 * day)
        context.insert(Memory(text: "Synthetic memory 30", mediaItem: fixture.all[30]))
        try await saveAndWait(context, store)

        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
        let overrides: [Moments.PlaceOverride] = try context.fetch(FetchDescriptor<Moments.PlaceOverride>())
        let cachedResult = await cache.facts(store: store, memories: memories, overrides: overrides, favoritesMatter: false)
        let freshResult = await LibraryPhotoFactsCache().facts(store: store, memories: memories, overrides: overrides, favoritesMatter: false)
        let cached = try XCTUnwrap(cachedResult)
        let fresh = try XCTUnwrap(freshResult)
        XCTAssertEqual(cached.regular, fresh.regular)
        XCTAssertEqual(cached.screenshots, fresh.screenshots)
        var places: [String: LibraryPlaceFacts] = [:]
        for place in store.places { places[place.id] = LibraryPlaceFacts(place: place) }
        XCTAssertEqual(cache.places, places)
    }

    /// New places (as an import adds them), a place renamed for every photo,
    /// a place deleted and a parent deleted: each time only the places that
    /// changed are read, and the table is the one a whole read gives.
    func testOnlyNewOrChangedPlacesAreReadAgain() async throws {
        let context = try makeContext()
        _ = try makeFixture(context: context)
        let store = startStore(context)
        let cache = LibraryPhotoFactsCache()
        _ = try await facts(cache, store, context)
        var placeReads: Int = cache.placeReadCount
        XCTAssertEqual(placeReads, store.places.count, "the first read reads every place")
        assertPlacesAsAWholeRead(cache, store, "as first read")

        let city: Place = try XCTUnwrap(store.places.first { (place: Place) -> Bool in place.id == "city-1" })
        context.insert(Place(id: "spot-new", name: "Synthetic Pier", kind: .spot, parent: city))
        context.insert(Place(id: "city-new", name: "Synthetic Harbor", kind: .city))
        try await saveAndWait(context, store)
        _ = try await facts(cache, store, context)
        XCTAssertEqual(cache.placeReadCount - placeReads, 2, "only the two new places are read")
        XCTAssertEqual(cache.places["spot-new"]?.parentID, "city-1")
        assertPlacesAsAWholeRead(cache, store, "after new places")
        placeReads = cache.placeReadCount

        context.insert(PlaceOverride(placeID: city.id, nameOverride: "Renamed Town", place: city))
        try await saveAndWait(context, store)
        _ = try await facts(cache, store, context)
        XCTAssertEqual(cache.placeReadCount - placeReads, 1, "only the renamed place is read")
        XCTAssertEqual(cache.places["city-1"]?.ownName, "Renamed Town")
        assertPlacesAsAWholeRead(cache, store, "after a rename")
        placeReads = cache.placeReadCount

        let pier: Place = try XCTUnwrap(store.places.first { (place: Place) -> Bool in place.id == "spot-new" })
        context.delete(pier)
        try await saveAndWait(context, store)
        _ = try await facts(cache, store, context)
        XCTAssertNil(cache.places["spot-new"])
        XCTAssertEqual(cache.placeReadCount, placeReads, "a deleted place is dropped, not read")
        assertPlacesAsAWholeRead(cache, store, "after a place was deleted")
        placeReads = cache.placeReadCount

        // A parent deleted: its child stays, without a parent.
        let area: Place = try XCTUnwrap(store.places.first { (place: Place) -> Bool in place.id == "area-1" })
        context.delete(area)
        try await saveAndWait(context, store)
        _ = try await facts(cache, store, context)
        XCTAssertNil(cache.places["area-1"])
        XCTAssertNotNil(cache.places["spot-1"])
        XCTAssertNil(cache.places["spot-1"]?.parentID, "the child lost its parent")
        XCTAssertEqual(cache.placeReadCount - placeReads, 1, "only the child is read")
        assertPlacesAsAWholeRead(cache, store, "after a parent was deleted")
    }

    /// A place-wide rename moved to another place, edited and removed, and a
    /// place moved under another parent, all saved from another context:
    /// the table stays the one a whole read gives.
    func testPlaceChangesFromAnotherContextKeepTheTableAsAWholeRead() async throws {
        let context = try makeContext()
        _ = try makeFixture(context: context)
        let store = startStore(context)
        let cache = LibraryPhotoFactsCache()
        _ = try await facts(cache, store, context)
        assertPlacesAsAWholeRead(cache, store, "as first read")
        let other = ModelContext(try XCTUnwrap(container))
        let otherOverrides: [Moments.PlaceOverride] = try other.fetch(FetchDescriptor<Moments.PlaceOverride>())
        let rename: Moments.PlaceOverride = try XCTUnwrap(otherOverrides.first { (row: Moments.PlaceOverride) -> Bool in row.mediaID == nil })
        let otherPlaces: [Place] = try other.fetch(FetchDescriptor<Place>())
        let city: Place = try XCTUnwrap(otherPlaces.first { (place: Place) -> Bool in place.id == "city-1" })
        let beach: Place = try XCTUnwrap(otherPlaces.first { (place: Place) -> Bool in place.id == "spot-2" })
        let spot: Place = try XCTUnwrap(otherPlaces.first { (place: Place) -> Bool in place.id == "spot-1" })

        // The beach's rename moved to the town.
        rename.place = city
        rename.placeID = city.id
        rename.updatedAt = Date()
        try await saveAndWait(other, store)
        _ = try await facts(cache, store, context)
        assertPlacesAsAWholeRead(cache, store, "after a rename moved to another place")

        rename.nameOverride = "Synthetic Renamed Town"
        rename.updatedAt = Date()
        try await saveAndWait(other, store)
        _ = try await facts(cache, store, context)
        assertPlacesAsAWholeRead(cache, store, "after a rename was edited")

        other.delete(rename)
        try await saveAndWait(other, store)
        _ = try await facts(cache, store, context)
        assertPlacesAsAWholeRead(cache, store, "after a rename was removed")

        spot.parent = beach
        try await saveAndWait(other, store)
        _ = try await facts(cache, store, context)
        assertPlacesAsAWholeRead(cache, store, "after a place moved under another parent")
    }

    private func assertPlacesAsAWholeRead(_ cache: LibraryPhotoFactsCache, _ store: LibraryStore, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        var whole: [String: LibraryPlaceFacts] = [:]
        for place in store.places { whole[place.id] = LibraryPlaceFacts(place: place) }
        XCTAssertEqual(cache.places, whole, message, file: file, line: line)
        #if DEBUG
        XCTAssertEqual(cache.placeUpdateMismatches, 0, "no table updated in part differed from a whole read: \(message)", file: file, line: line)
        #endif
    }
}
