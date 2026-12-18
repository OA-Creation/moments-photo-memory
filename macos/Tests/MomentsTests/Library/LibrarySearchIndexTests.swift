import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The Library's search finds every kind of text written in the app, from an
/// index built once. Synthetic data, in-memory stores only.
@MainActor
final class LibrarySearchIndexTests: XCTestCase {
    /// Kept for the length of a test, so its main context stays valid.
    private var container: ModelContainer?

    override func setUp() async throws {
        LibrarySearchIndex.reset()
    }

    override func tearDown() async throws {
        LibrarySearchIndex.reset()
    }

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    private func makeStore(context: ModelContext) -> LibraryStore {
        let store = LibraryStore()
        store.start(context: context)
        return store
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// 17 and 18 May 2024 (noon UTC), at synthetic places.
    private struct Fixture {
        let store: LibraryStore
        let context: ModelContext
    }

    private func makeFixture() throws -> Fixture {
        let context = try makeContext()
        let may17 = Date(timeIntervalSince1970: 1_715_947_200)
        let may18 = may17.addingTimeInterval(86_400)
        let harbor = Place(id: "place-harbor", name: "Synthetic Harbor", kind: .city, latitude: 0.01, longitude: 0.01)
        let hill = Place(id: "place-hill", name: "合成山顶", kind: .city, latitude: 0.02, longitude: 0.02)
        context.insert(harbor)
        context.insert(hill)
        let trip = Trip(id: "trip-coast", name: "Coast Trip")
        context.insert(trip)
        let photos: [MediaItem] = [
            MediaItem(id: "day1-a", captureDate: may17, tripID: trip.id, localDayKey: "2024-05-17"),
            MediaItem(id: "day1-b", captureDate: may17.addingTimeInterval(600), tripID: trip.id, localDayKey: "2024-05-17"),
            MediaItem(id: "day2-a", captureDate: may18, localDayKey: "2024-05-18"),
            MediaItem(id: "other", captureDate: may18.addingTimeInterval(86_400 * 30), localDayKey: "2024-06-17"),
        ]
        for photo in photos { context.insert(photo) }
        photos[0].place = harbor
        photos[1].place = harbor
        photos[2].place = hill
        photos[0].trip = trip
        photos[1].trip = trip
        try context.save()
        return Fixture(store: makeStore(context: context), context: context)
    }

    private func found(_ query: String, in fixture: Fixture, people: [Person] = [], personIndex: [String: Set<String>] = [:]) -> [String] {
        let calendar = utcCalendar()
        let matches: Set<String>? = LibrarySearchIndex.matchingIDs(
            query: query,
            store: fixture.store,
            people: people,
            personIndex: personIndex,
            context: fixture.context,
            calendar: calendar
        )
        let criteria = LibraryFilterCriteria(searchText: query)
        return LibraryFilterEngine.filteredItems(fixture.store.items, by: criteria, calendar: calendar, searchMatches: matches)
            .map(\.id)
            .sorted()
    }

    // MARK: Acceptance: a day's memory finds that day's photos

    func testAWordFromADayMemoryFindsThatDaysPhotos() throws {
        let fixture = try makeFixture()
        fixture.context.insert(CollectionMemory(scope: .day, scopeKey: "2024-05-17", text: "Pancakes after the storm"))
        fixture.context.insert(CollectionMemory(scope: .day, scopeKey: "2024-05-18", text: "爬了三个小时的山"))
        try fixture.context.save()

        XCTAssertEqual(found("pancakes", in: fixture), ["day1-a", "day1-b"])
        XCTAssertEqual(found("STORM pancakes", in: fixture), ["day1-a", "day1-b"], "Several words, any case")
        XCTAssertEqual(found("三个小时", in: fixture), ["day2-a"])
        XCTAssertEqual(found("pancakes 三个小时", in: fixture), [])
    }

    // MARK: Every other kind of text

    func testEveryKindOfWrittenTextFindsItsPhotos() throws {
        let fixture = try makeFixture()
        let context = fixture.context
        // A trip's memory, on the trip's photos.
        context.insert(CollectionMemory(scope: .trip, scopeKey: "trip-coast", text: "First road trip"))
        // A chapter's memory, on the chapter's photos.
        let chapter = UserGroup(id: "party", name: "Synthetic Party", kind: .chapter)
        context.insert(chapter)
        context.insert(UserGroupItem(groupID: chapter.id, mediaID: "other"))
        context.insert(UserGroupItem(groupID: chapter.id, mediaID: "day2-a", excluded: true))
        context.insert(CollectionMemory(scope: .trip, scopeKey: TripsScreen.chapterID(chapter), text: "生日蛋糕"))
        // A place's note, on every photo at that place.
        context.insert(PlaceNote(placeName: "Synthetic Harbor", text: "The bakery by the lighthouse"))
        // A memory by each person, the partner's linked by id only, and a
        // comment under it.
        let mine = Memory(text: "Sunset walk", author: .me, mediaItem: fixture.store.itemsByID["day2-a"])
        context.insert(mine)
        let theirs = Memory(text: "海风是咸的", author: .partner, authorAccountID: "synthetic-partner", mediaID: "day1-a")
        context.insert(theirs)
        context.insert(Comment(memoryID: theirs.id, text: "Next time bring a kite", authorAccountID: "synthetic-partner"))
        context.insert(Comment(memoryID: mine.id, text: "下次带上望远镜"))
        // A note's original words, before the AI organized it.
        context.insert(PhotoNote(mediaID: "other", text: "new sofa, cat asleep on it", status: .done))
        try context.save()

        XCTAssertEqual(found("road trip", in: fixture), ["day1-a", "day1-b"], "Trip memory")
        XCTAssertEqual(found("生日", in: fixture), ["other"], "Chapter memory; a photo taken out of the chapter is not found")
        XCTAssertEqual(found("lighthouse bakery", in: fixture), ["day1-a", "day1-b"], "Place note")
        XCTAssertEqual(found("海风", in: fixture), ["day1-a"], "The partner's memory")
        XCTAssertEqual(found("kite", in: fixture), ["day1-a"], "A comment under the partner's memory")
        XCTAssertEqual(found("望远镜", in: fixture), ["day2-a"], "A comment under one's own memory")
        XCTAssertEqual(found("sunset", in: fixture), ["day2-a"], "One's own memory, as before")
        XCTAssertEqual(found("sofa cat", in: fixture), ["other"], "A note's original words")
        // What search already found keeps working.
        XCTAssertEqual(found("synthetic harbor", in: fixture), ["day1-a", "day1-b"], "Place name")
        XCTAssertEqual(found("coast", in: fixture), ["day1-a", "day1-b"], "Trip name")
        XCTAssertEqual(found("may 2024", in: fixture), ["day1-a", "day1-b", "day2-a"], "Month and year")
        XCTAssertEqual(found("2024年6月", in: fixture), ["other"])
        // Words from different kinds of text may be combined.
        XCTAssertEqual(found("kite lighthouse 2024", in: fixture), ["day1-a"])
    }

    func testAPersonsNameFindsTheirPhotos() throws {
        let fixture = try makeFixture()
        let alex = Person(id: "person-alex", name: "Alex Synthetic")
        let hidden = Person(id: "person-hidden", name: "Hidden Person", hidden: true)
        let personIndex: [String: Set<String>] = ["day2-a": ["person-alex", "person-hidden"]]
        XCTAssertEqual(found("alex", in: fixture, people: [alex, hidden], personIndex: personIndex), ["day2-a"])
        XCTAssertEqual(found("hidden", in: fixture, people: [alex, hidden], personIndex: personIndex), [], "Hidden people are not searched")
    }

    func testAPersonsRelationFindsTheirPhotos() throws {
        defer { LibraryDecisions.shared.removeObject(forKey: PeopleRelationStore.key) }
        let fixture = try makeFixture()
        let lee = Person(id: "person-lee", name: "Lee Synthetic")
        let kai = Person(id: "person-kai", name: "Kai Synthetic")
        let people: [Person] = [lee, kai]
        let personIndex: [String: Set<String>] = ["day1-a": ["person-lee"], "day2-a": ["person-kai"]]
        PeopleRelationStore.set(.kind(.bestFriend), for: "person-lee")
        PeopleRelationStore.set(PersonRelation(typed: "老婆"), for: "person-kai")

        XCTAssertEqual(found("闺蜜", in: fixture, people: people, personIndex: personIndex), ["day1-a"])
        XCTAssertEqual(found("朋友", in: fixture, people: people, personIndex: personIndex), ["day1-a"], "A best friend is a friend too")
        XCTAssertEqual(found("老婆", in: fixture, people: people, personIndex: personIndex), ["day2-a"])
        XCTAssertEqual(found("恋人", in: fixture, people: people, personIndex: personIndex), ["day2-a"], "Typed words for the sweetheart find her as the sweetheart")
        XCTAssertEqual(found("恋人 2024-05", in: fixture, people: people, personIndex: personIndex), ["day2-a"], "With other words too")

        // Taken off: no longer found by it, at once.
        PeopleRelationStore.set(nil, for: "person-lee")
        XCTAssertEqual(found("闺蜜", in: fixture, people: people, personIndex: personIndex), [])
        XCTAssertEqual(found("lee", in: fixture, people: people, personIndex: personIndex), ["day1-a"], "The name still finds them")
    }

    /// The index matches what the old per-photo search found for every
    /// query the old search could answer.
    func testTheIndexFindsWhatTheOldSearchFound() throws {
        let fixture = try makeFixture()
        let tag = Tag(displayName: "Favourite Beach")
        fixture.context.insert(tag)
        fixture.context.insert(MediaTag(mediaItem: fixture.store.itemsByID["day1-b"], tag: tag))
        fixture.context.insert(Memory(text: "Café on the corner", author: .me, mediaItem: fixture.store.itemsByID["other"]))
        try fixture.context.save()
        let calendar = utcCalendar()
        for query in ["beach", "cafe", "café", "synthetic", "coast trip", "2024-05", "May", "合成", "nothing here", "2024 favourite"] {
            let criteria = LibraryFilterCriteria(searchText: query)
            let old = LibraryFilterEngine.filteredItems(fixture.store.items, by: criteria, calendar: calendar).map(\.id).sorted()
            XCTAssertEqual(found(query, in: fixture), old, query)
        }
    }

    // MARK: Kept up to date, not built again

    func testTypingReadsNoPhotoAgain() throws {
        let fixture = try makeFixture()
        XCTAssertEqual(found("pancakes", in: fixture), [])
        #if DEBUG
        LibrarySearchIndex.finishReading()
        let read: Int = LibrarySearchIndex.photosRead
        _ = found("p", in: fixture)
        _ = found("pa", in: fixture)
        _ = found("pan", in: fixture)
        XCTAssertEqual(LibrarySearchIndex.photosRead, read, "Typing reads the index; no photo is read again")
        #endif
    }

    /// Writing something updates only the photos it reaches: a day's memory
    /// that day's photos, a comment its memory's photo. No photo's fields
    /// are read again, so the first keystroke after a save stays quick.
    func testWritingUpdatesOnlyThePhotosItReaches() async throws {
        let fixture = try makeFixture()
        XCTAssertEqual(found("pancakes", in: fixture), [])
        #if DEBUG
        LibrarySearchIndex.finishReading()
        var read: Int = LibrarySearchIndex.photosRead
        var changed: Int = LibrarySearchIndex.entriesChanged
        var rows: Int = LibrarySearchIndex.writtenRowsRead
        #endif

        let revision: Int = fixture.store.writtenTextRevision
        fixture.context.insert(CollectionMemory(scope: .day, scopeKey: "2024-05-18", text: "pancakes again"))
        try fixture.context.save()
        let moved: Bool = await waitUntil(timeout: 3) { fixture.store.writtenTextRevision != revision }
        XCTAssertTrue(moved, "Saving a day memory moves the written-text revision")
        XCTAssertEqual(found("pancakes", in: fixture), ["day2-a"], "The new memory is found")
        #if DEBUG
        XCTAssertEqual(LibrarySearchIndex.photosRead, read, "No photo is read again")
        XCTAssertEqual(LibrarySearchIndex.entriesChanged - changed, 1, "Only that day's photo changes")
        XCTAssertEqual(LibrarySearchIndex.writtenRowsRead - rows, 1, "Only the saved memory is read, not every memory")
        #endif

        let memoryRevision: Int = fixture.store.writtenTextRevision
        let memory = Memory(text: "x", author: .me, mediaItem: fixture.store.itemsByID["other"])
        fixture.context.insert(memory)
        try fixture.context.save()
        _ = await waitUntil(timeout: 3) { fixture.store.writtenTextRevision != memoryRevision }
        // The store applies the memory's photo a moment later; let it land.
        try? await Task.sleep(for: .seconds(1.5))
        _ = found("x", in: fixture)
        #if DEBUG
        read = LibrarySearchIndex.photosRead
        changed = LibrarySearchIndex.entriesChanged
        rows = LibrarySearchIndex.writtenRowsRead
        #endif
        let afterMemory: Int = fixture.store.writtenTextRevision
        fixture.context.insert(Comment(memoryID: memory.id, text: "a waffle comment"))
        try fixture.context.save()
        let commentMoved: Bool = await waitUntil(timeout: 3) { fixture.store.writtenTextRevision != afterMemory }
        XCTAssertTrue(commentMoved, "Saving a comment moves the written-text revision")
        XCTAssertEqual(found("waffle", in: fixture), ["other"])
        #if DEBUG
        XCTAssertEqual(LibrarySearchIndex.photosRead, read, "No photo is read again")
        XCTAssertEqual(LibrarySearchIndex.entriesChanged - changed, 1, "Only the comment's photo changes")
        XCTAssertEqual(LibrarySearchIndex.writtenRowsRead - rows, 1, "Only the saved comment is read")
        #endif

        // A place note reaches every photo at that place, and only those.
        #if DEBUG
        changed = LibrarySearchIndex.entriesChanged
        #endif
        let beforeNote: Int = fixture.store.writtenTextRevision
        fixture.context.insert(PlaceNote(placeName: "合成山顶", text: "windy summit"))
        try fixture.context.save()
        _ = await waitUntil(timeout: 3) { fixture.store.writtenTextRevision != beforeNote }
        XCTAssertEqual(found("summit", in: fixture), ["day2-a"])
        #if DEBUG
        XCTAssertEqual(LibrarySearchIndex.entriesChanged - changed, 1)
        #endif
    }

    func testAPhotoAddedLaterIsFound() async throws {
        let fixture = try makeFixture()
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a", "day1-b"])
        let late = MediaItem(id: "late", captureDate: Date(timeIntervalSince1970: 1_715_947_200), localDayKey: "2024-05-17")
        fixture.context.insert(late)
        late.place = fixture.store.itemsByID["day1-a"]?.place
        try fixture.context.save()
        let listed: Bool = await waitUntil(timeout: 5) { fixture.store.itemsByID["late"] != nil }
        XCTAssertTrue(listed)
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a", "day1-b", "late"])
    }

    /// Photos added at a new place move the store's places too: the new
    /// photos are found, and are known from the store's log of changed
    /// photos, not from a pass over every id.
    func testPhotosAddedAtANewPlaceAreFoundWithoutAPassOverEveryID() async throws {
        let fixture = try makeFixture()
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a", "day1-b"])
        #if DEBUG
        LibrarySearchIndex.finishReading()
        let passes: Int = LibrarySearchIndex.membershipPasses
        #endif
        let cove = Place(id: "place-cove", name: "Synthetic Cove", kind: .city, latitude: 0.03, longitude: 0.03)
        fixture.context.insert(cove)
        let late = MediaItem(id: "late-cove", captureDate: Date(timeIntervalSince1970: 1_715_947_200), localDayKey: "2024-05-17")
        fixture.context.insert(late)
        late.place = cove
        try fixture.context.save()
        let listed: Bool = await waitUntil(timeout: 5) { fixture.store.itemsByID["late-cove"] != nil }
        XCTAssertTrue(listed)
        XCTAssertEqual(found("cove", in: fixture), ["late-cove"])
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a", "day1-b"])
        #if DEBUG
        XCTAssertEqual(LibrarySearchIndex.membershipPasses, passes, "the store's log named the new photo")
        // Places moved: every photo is still read again later.
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(found("cove", in: fixture), ["late-cove"])
        #endif
    }

    /// A renamed place asks for every photo to be read again: the slices
    /// queue that read with its order worked out off the main thread, and
    /// the new name is found once they are done, the old one no longer.
    func testARenamedPlaceIsFoundAfterAFullReadQueuedInTheBackground() async throws {
        #if DEBUG
        let wasInterval: CFTimeInterval = LibrarySearchIndex.fullReadInterval
        LibrarySearchIndex.fullReadInterval = 0
        defer { LibrarySearchIndex.fullReadInterval = wasInterval }
        let fixture = try makeFixture()
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a", "day1-b"])
        LibrarySearchIndex.finishReading()
        let queued: Int = LibrarySearchIndex.fullReadsQueuedInBackground
        let read: Int = LibrarySearchIndex.photosRead

        let harbor: Place = try XCTUnwrap(fixture.store.places.first { (place: Place) -> Bool in place.id == "place-harbor" })
        let revision: Int = fixture.store.placeRevision
        harbor.name = "Synthetic Lagoon"
        try fixture.context.save()
        let moved: Bool = await waitUntil(timeout: 5) { () -> Bool in fixture.store.placeRevision != revision }
        XCTAssertTrue(moved, "the store saw the place change")
        LibrarySearchIndex.warmUp(store: fixture.store, people: [], personIndex: [:], context: fixture.context, calendar: utcCalendar())
        let done: Bool = await waitUntil(timeout: 10) { () -> Bool in
            LibrarySearchIndex.fullReadsQueuedInBackground > queued && LibrarySearchIndex.isReady
        }
        XCTAssertTrue(done, "the full read was queued in the background and finished")
        XCTAssertEqual(LibrarySearchIndex.fullReadsQueuedInBackground, queued + 1)
        XCTAssertGreaterThanOrEqual(LibrarySearchIndex.photosRead - read, 4, "every photo was read again")
        XCTAssertEqual(found("lagoon", in: fixture), ["day1-a", "day1-b"])
        XCTAssertEqual(found("harbor", in: fixture), [])
        #endif
    }

    /// The order a full read queued in the background takes is `enqueue`'s:
    /// chunk by chunk of the index (in the order given within a chunk),
    /// photos not in it last, each once.
    func testAFullReadInTheBackgroundKeepsTheQueueOrder() {
        #if DEBUG
        let index: SearchIndex = SearchIndex(textsByID: ["a": ["one"], "b": ["two"], "c": ["three"], "d": ["four"]], chunkSize: 2)
        let ids: [String] = ["d", "new-1", "a", "c", "b", "a", "new-2"]
        let full: (order: [String], set: Set<String>) = LibrarySearchIndex.fullReadOrderForTests(ids, index: index)
        XCTAssertEqual(full.order, ["a", "b", "d", "c", "new-1", "new-2"])
        XCTAssertEqual(full.set, Set(full.order))
        #endif
    }

    /// A full read queued while photos wait goes after them: each photo
    /// once, the set and the list agree, and a photo it reads is no longer
    /// only written again.
    func testAFullReadQueuedInTheBackgroundGoesAfterThePhotosWaiting() throws {
        #if DEBUG
        let fixture = try makeFixture()
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a", "day1-b"])
        LibrarySearchIndex.finishReading()
        XCTAssertTrue(LibrarySearchIndex.queueForTests.pending.isEmpty)
        LibrarySearchIndex.enqueueForTests(["day2-a"], rewriteOnly: false)
        LibrarySearchIndex.enqueueForTests(["other", "gone"], rewriteOnly: true)
        LibrarySearchIndex.installFullReadForTests(["day1-a", "day2-a", "day1-b", "other"])
        let queue: (pending: [String], pendingSet: Set<String>, rewriteOnly: Set<String>) = LibrarySearchIndex.queueForTests
        XCTAssertEqual(Array(queue.pending.prefix(3)), ["day2-a", "other", "gone"], "the photos waiting stay ahead")
        XCTAssertEqual(Set(queue.pending.dropFirst(3)), ["day1-a", "day1-b"])
        XCTAssertEqual(queue.pending.count, 5, "each photo once")
        XCTAssertEqual(Set(queue.pending), queue.pendingSet)
        XCTAssertEqual(queue.rewriteOnly, ["gone"], "a photo the full read reads is no longer only written again")
        #endif
    }

    /// Trashing a photo takes it out of the index and restoring it puts it
    /// back, each by reading that one photo: no read of every photo.
    func testTrashingAndRestoringReadOnlyThatPhoto() async throws {
        let fixture = try makeFixture()
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a", "day1-b"])
        #if DEBUG
        LibrarySearchIndex.finishReading()
        let read: Int = LibrarySearchIndex.photosRead
        #endif
        let photo: MediaItem = try XCTUnwrap(fixture.store.itemsByID["day1-b"])

        photo.deletedAt = Date(timeIntervalSince1970: 1_716_000_000)
        try fixture.context.save()
        let trashed: Bool = await waitUntil(timeout: 5) { fixture.store.itemsByID["day1-b"] == nil }
        XCTAssertTrue(trashed)
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a"])
        #if DEBUG
        XCTAssertTrue(LibrarySearchIndex.isReady, "no read of every photo is waiting")
        XCTAssertEqual(LibrarySearchIndex.photosRead, read, "a trashed photo is taken out, not read")
        #endif

        photo.deletedAt = nil
        try fixture.context.save()
        let restored: Bool = await waitUntil(timeout: 5) { fixture.store.itemsByID["day1-b"] != nil }
        XCTAssertTrue(restored)
        XCTAssertEqual(found("harbor", in: fixture), ["day1-a", "day1-b"])
        #if DEBUG
        XCTAssertTrue(LibrarySearchIndex.isReady, "no read of every photo is waiting")
        XCTAssertEqual(LibrarySearchIndex.photosRead, read + 1, "only the restored photo is read")
        #endif
    }

    /// A face moved to someone else rewrites the entry of its photo only:
    /// no photo is read again, and the other photos' people stay as they were.
    func testMovingAFaceRewritesOnlyItsPhoto() async throws {
        let fixture = try makeFixture()
        let alex = Person(id: "person-alex", name: "Alex Synthetic")
        let sam = Person(id: "person-sam", name: "Sam Synthetic")
        let people: [Person] = [alex, sam]
        let before: [String: Set<String>] = ["day1-a": ["person-alex"], "day1-b": ["person-sam"], "day2-a": ["person-sam"]]
        XCTAssertEqual(found("alex", in: fixture, people: people, personIndex: before), ["day1-a"])
        #if DEBUG
        LibrarySearchIndex.finishReading()
        let read: Int = LibrarySearchIndex.photosRead
        let changed: Int = LibrarySearchIndex.entriesChanged
        #endif

        // A face saved moves the store's photo-and-face revision, as a move does.
        let revision: Int = fixture.store.photoFaceRevision
        fixture.context.insert(FaceObservation(
            id: "face-moved",
            mediaID: "day2-a",
            rect: (x: 0.1, y: 0.1, w: 0.2, h: 0.2),
            embedding: Data(),
            cropData: Data([1]),
            quality: 0.8,
            clusterID: "pending-f"
        ))
        try fixture.context.save()
        let moved: Bool = await waitUntil(timeout: 5) { fixture.store.photoFaceRevision != revision }
        XCTAssertTrue(moved)
        let after: [String: Set<String>] = ["day1-a": ["person-alex"], "day1-b": ["person-sam"], "day2-a": ["person-alex"]]
        XCTAssertEqual(found("alex", in: fixture, people: people, personIndex: after), ["day1-a", "day2-a"])
        XCTAssertEqual(found("sam", in: fixture, people: people, personIndex: after), ["day1-b"])
        #if DEBUG
        XCTAssertTrue(LibrarySearchIndex.isReady, "no read of every photo is waiting")
        XCTAssertEqual(LibrarySearchIndex.photosRead, read, "no photo is read again")
        XCTAssertEqual(LibrarySearchIndex.entriesChanged - changed, 1, "only the moved face's photo changes")
        #endif
    }

    /// A photo taken out of a chapter is no longer found by the chapter's
    /// memory on the next word typed, even while a read of the chapters
    /// started before anything was typed still runs off the main thread;
    /// what that read finds, when it ends, changes nothing.
    func testAChapterChangeIsFoundAtOnceWhenTyped() async throws {
        let fixture = try makeFixture()
        let context: ModelContext = fixture.context
        let chapter = UserGroup(id: "party", name: "Synthetic Party", kind: .chapter)
        context.insert(chapter)
        let leaving = UserGroupItem(groupID: chapter.id, mediaID: "other")
        context.insert(leaving)
        context.insert(UserGroupItem(groupID: chapter.id, mediaID: "day2-a"))
        context.insert(CollectionMemory(scope: .trip, scopeKey: TripsScreen.chapterID(chapter), text: "生日蛋糕"))
        try context.save()
        XCTAssertEqual(found("生日", in: fixture), ["day2-a", "other"])
        #if DEBUG
        LibrarySearchIndex.finishReading()
        #endif

        let members: String = String(describing: UserGroupItem.self)
        let revision: Int = fixture.store.searchSourceRevision(of: members)
        leaving.excluded = true
        try context.save()
        let saved: Bool = await waitUntil(timeout: 5) { fixture.store.searchSourceRevision(of: members) != revision }
        XCTAssertTrue(saved)
        // Before anything is typed, the chapters are read off the main thread.
        LibrarySearchIndex.warmUp(store: fixture.store, people: [], personIndex: [:], context: context, calendar: utcCalendar())
        #if DEBUG
        XCTAssertFalse(LibrarySearchIndex.isReady, "the chapters are being read off the main thread")
        #endif
        // A word typed meanwhile reads them at once.
        XCTAssertEqual(found("生日", in: fixture), ["day2-a"], "a photo taken out of the chapter is not found")
        #if DEBUG
        XCTAssertTrue(LibrarySearchIndex.isReady, "the read off the main thread is no longer waited for")
        let changed: Int = LibrarySearchIndex.entriesChanged
        #endif
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(found("生日", in: fixture), ["day2-a"])
        #if DEBUG
        XCTAssertEqual(LibrarySearchIndex.entriesChanged, changed, "the read it replaced put nothing in")
        #endif
    }

    /// Before anything is typed, a chapter change is read off the main
    /// thread and its photos' entries are written when that read ends.
    func testAChapterChangeIsReadOffTheMainThreadBeforeAnythingIsTyped() async throws {
        let fixture = try makeFixture()
        let context: ModelContext = fixture.context
        let chapter = UserGroup(id: "party", name: "Synthetic Party", kind: .chapter)
        context.insert(chapter)
        context.insert(UserGroupItem(groupID: chapter.id, mediaID: "day2-a"))
        context.insert(CollectionMemory(scope: .trip, scopeKey: TripsScreen.chapterID(chapter), text: "生日蛋糕"))
        try context.save()
        XCTAssertEqual(found("生日", in: fixture), ["day2-a"])
        #if DEBUG
        LibrarySearchIndex.finishReading()
        let read: Int = LibrarySearchIndex.photosRead
        #endif

        let members: String = String(describing: UserGroupItem.self)
        let revision: Int = fixture.store.searchSourceRevision(of: members)
        context.insert(UserGroupItem(groupID: chapter.id, mediaID: "other"))
        try context.save()
        let saved: Bool = await waitUntil(timeout: 5) { fixture.store.searchSourceRevision(of: members) != revision }
        XCTAssertTrue(saved)
        LibrarySearchIndex.warmUp(store: fixture.store, people: [], personIndex: [:], context: context, calendar: utcCalendar())
        #if DEBUG
        XCTAssertFalse(LibrarySearchIndex.isReady, "the chapters are being read off the main thread")
        let ready: Bool = await waitUntil(timeout: 5) { LibrarySearchIndex.isReady }
        XCTAssertTrue(ready, "the read off the main thread ends")
        let changed: Int = LibrarySearchIndex.entriesChanged
        #endif
        XCTAssertEqual(found("生日", in: fixture), ["day2-a", "other"], "the photo put in the chapter is found")
        #if DEBUG
        XCTAssertEqual(LibrarySearchIndex.entriesChanged, changed, "its entry was written when the read ended, before the word was typed")
        XCTAssertEqual(LibrarySearchIndex.photosRead, read, "no photo was read again")
        #endif
    }

    /// A renamed person whose photos are more than a refresh's budget can
    /// write before anything is typed: their entries wait to be written,
    /// in slices, without any photo read again; a word typed meanwhile
    /// writes them at once.
    func testARenamedPersonOverTheBudgetIsWrittenWithoutReadingPhotos() async throws {
        #if DEBUG
        let fixture = try makeFixture()
        let alex = Person(id: "person-alex", name: "Alex Synthetic")
        let personIndex: [String: Set<String>] = ["day1-a": ["person-alex"], "day2-a": ["person-alex"]]
        XCTAssertEqual(found("alex", in: fixture, people: [alex], personIndex: personIndex), ["day1-a", "day2-a"])
        LibrarySearchIndex.finishReading()
        let read: Int = LibrarySearchIndex.photosRead
        let budget: CFTimeInterval = LibrarySearchIndex.refreshBudget
        // Nothing fits: every entry the rename reaches waits.
        LibrarySearchIndex.refreshBudget = 0
        defer { LibrarySearchIndex.refreshBudget = budget }

        alex.name = "Robin Synthetic"
        LibrarySearchIndex.warmUp(store: fixture.store, people: [alex], personIndex: personIndex, context: fixture.context, calendar: utcCalendar())
        XCTAssertFalse(LibrarySearchIndex.isReady, "the renamed person's entries wait for a slice")
        XCTAssertEqual(found("robin", in: fixture, people: [alex], personIndex: personIndex), ["day1-a", "day2-a"], "a word typed writes them at once")
        XCTAssertEqual(found("alex", in: fixture, people: [alex], personIndex: personIndex), [])
        XCTAssertEqual(LibrarySearchIndex.photosRead, read, "only entries were written; no photo was read")

        alex.name = "Kim Synthetic"
        LibrarySearchIndex.warmUp(store: fixture.store, people: [alex], personIndex: personIndex, context: fixture.context, calendar: utcCalendar())
        XCTAssertFalse(LibrarySearchIndex.isReady)
        let ready: Bool = await waitUntil(timeout: 5) { LibrarySearchIndex.isReady }
        XCTAssertTrue(ready, "the slices write them")
        XCTAssertEqual(LibrarySearchIndex.photosRead, read, "the slices read no photo either")
        let changed: Int = LibrarySearchIndex.entriesChanged
        XCTAssertEqual(found("kim", in: fixture, people: [alex], personIndex: personIndex), ["day1-a", "day2-a"])
        XCTAssertEqual(LibrarySearchIndex.entriesChanged, changed, "already written by the slices")
        #endif
    }

    // MARK: 50,000 photos

    /// Typing a word in a 50,000-photo synthetic library: the old search
    /// (every photo's fields read for every keystroke) against the index,
    /// read in slices before the first word as the Library does, then the
    /// first keystroke after each kind of thing is written. Prints one
    /// SEARCH-BENCH line for the pull request; asserts what is found and
    /// that a save reads no photo again.
    func testFiftyThousandPhotoSearchTiming() async throws {
        let count = 50_000
        let context = try makeContext()
        let calendar = utcCalendar()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var places: [Place] = []
        for index in 0..<500 {
            let place = Place(id: "bench-place-\(index)", name: "Bench Place \(index)", kind: .city, latitude: Double(index % 50) * 0.001, longitude: Double(index / 50) * 0.001)
            context.insert(place)
            places.append(place)
        }
        var trips: [Trip] = []
        for index in 0..<100 {
            let trip = Trip(id: "bench-trip-\(index)", name: "Bench Trip \(index)")
            context.insert(trip)
            trips.append(trip)
        }
        var people: [Person] = []
        for index in 0..<20 {
            let person = Person(id: "bench-person-\(index)", name: "Person \(index)")
            context.insert(person)
            people.append(person)
        }
        var personIndex: [String: Set<String>] = [:]
        var firstMemory: Memory?
        for index in 0..<count {
            let date = start.addingTimeInterval(Double(index) * 600)
            let id = "bench-\(index)"
            let item = MediaItem(id: id, captureDate: date, tripID: trips[index / 500].id)
            context.insert(item)
            item.place = places[index / 100]
            item.trip = trips[index / 500]
            if index % 5 == 0 {
                let memory = Memory(text: "Synthetic memory \(index) by the water 海边", author: index % 10 == 0 ? .me : .partner, mediaItem: item)
                context.insert(memory)
                if firstMemory == nil { firstMemory = memory }
            }
            if index % 7 == 0 { personIndex[id] = [people[index % 20].id] }
            if index % 144 == 0 {
                context.insert(CollectionMemory(scope: .day, scopeKey: PhotoNoteDay.key(for: date, calendar: calendar), text: "Day story \(index) 下雨天"))
            }
            if index % 1_000 == 0 { try context.save() }
        }
        for (index, place) in places.enumerated() where index % 10 == 0 {
            context.insert(PlaceNote(placeName: place.name, text: "Place note for \(place.name)"))
        }
        try context.save()
        let store = makeStore(context: context)
        XCTAssertEqual(store.items.count, count)
        let items: [MediaItem] = store.items
        let clock = ContinuousClock()

        // Before: what each keystroke did until now.
        func oldSearch(_ query: String) -> [String] {
            var names: [String: String] = [:]
            for person in people { if let name = person.name { names[person.id] = name } }
            var extras: [String: [String]] = [:]
            for (mediaID, ids) in personIndex { extras[mediaID] = ids.compactMap { names[$0] } }
            return LibraryFilterEngine.filteredItems(items, by: LibraryFilterCriteria(searchText: query), calendar: calendar, personIDsByMediaID: personIndex, searchExtras: extras).map(\.id)
        }
        // After: the index, then the same filter pass with its matches.
        func matches(_ query: String) -> Set<String>? {
            LibrarySearchIndex.matchingIDs(query: query, store: store, people: people, personIndex: personIndex, context: context, calendar: calendar)
        }
        func newSearch(_ query: String) -> [String] {
            let found = matches(query)
            return LibraryFilterEngine.filteredItems(items, by: LibraryFilterCriteria(searchText: query), calendar: calendar, personIDsByMediaID: personIndex, searchMatches: found).map(\.id)
        }
        /// Saves, waits for the store to see it, then times the next
        /// keystroke: the index (which takes in the save) and the filter
        /// pass over every photo after it, apart.
        func afterSaving(_ query: String) async throws -> (whole: Duration, index: Duration, rowsRead: Int, found: [String]) {
            try context.save()
            let revision: Int = store.writtenTextRevision
            _ = await waitUntil(timeout: 5) { store.writtenTextRevision != revision }
            #if DEBUG
            let rowsBefore: Int = LibrarySearchIndex.writtenRowsRead
            #endif
            var matched: Set<String>?
            let index = clock.measure { matched = matches(query) }
            var found: [String] = []
            let filter = clock.measure {
                found = LibraryFilterEngine.filteredItems(items, by: LibraryFilterCriteria(searchText: query), calendar: calendar, personIDsByMediaID: personIndex, searchMatches: matched).map(\.id)
            }
            #if DEBUG
            let rowsRead: Int = LibrarySearchIndex.writtenRowsRead - rowsBefore
            #else
            let rowsRead: Int = -1
            #endif
            return (index + filter, index, rowsRead, found)
        }

        let missQuery = "zzqx"
        let hitQuery = "water 海边"
        var oldMiss: [String] = []
        var oldHit: [String] = []
        let oldMissTime = clock.measure { oldMiss = oldSearch(missQuery) }
        let oldHitTime = clock.measure { oldHit = oldSearch(hitQuery) }

        // The Library reads the index in slices before anything is typed.
        LibrarySearchIndex.reset()
        let warmStart = ContinuousClock.now
        LibrarySearchIndex.warmUp(store: store, people: people, personIndex: personIndex, context: context, calendar: calendar)
        #if DEBUG
        let ready: Bool = await waitUntil(timeout: 300) { LibrarySearchIndex.isReady }
        XCTAssertTrue(ready, "The index is read in the background")
        let longestSlice: Double = LibrarySearchIndex.longestSlice
        #else
        let longestSlice: Double = -1
        #endif
        // Includes the one-second wait before the first slice.
        let warmTime = ContinuousClock.now - warmStart

        var newMiss: [String] = []
        var newHit: [String] = []
        var newDay: [String] = []
        let firstMiss = clock.measure { newMiss = newSearch(missQuery) }
        let nextMiss = clock.measure { newMiss = newSearch(missQuery) }
        let nextHit = clock.measure { newHit = newSearch(hitQuery) }
        let dayHit = clock.measure { newDay = newSearch("下雨天") }

        #if DEBUG
        let readBeforeWriting: Int = LibrarySearchIndex.photosRead
        let changedBeforeDay: Int = LibrarySearchIndex.entriesChanged
        #endif
        // The first keystroke after each kind of thing is written.
        let dayKey: String = PhotoNoteDay.key(for: start.addingTimeInterval(600 * 300), calendar: calendar)
        context.insert(CollectionMemory(scope: .day, scopeKey: dayKey, text: "Pancake breakfast"))
        let afterDay = try await afterSaving("pancake")
        #if DEBUG
        let dayPhotos: Int = LibrarySearchIndex.entriesChanged - changedBeforeDay
        #endif
        let memory: Memory = try XCTUnwrap(firstMemory)
        context.insert(Comment(memoryID: memory.id, text: "Bring the kite next time"))
        let afterComment = try await afterSaving("kite")
        context.insert(Memory(text: "Kayak at dawn", author: .me, mediaItem: store.itemsByID["bench-77"]))
        let afterMemory = try await afterSaving("kayak")
        context.insert(PlaceNote(placeName: places[3].name, text: "Harbor festival night"))
        let afterPlaceNote = try await afterSaving("festival")
        #if DEBUG
        let readAfterWriting: Int = LibrarySearchIndex.photosRead - readBeforeWriting
        #else
        let readAfterWriting: Int = -1
        #endif

        print("SEARCH-BENCH app photos=\(count) old-miss=\(oldMissTime) old-hit=\(oldHitTime) warm-up(background, incl. 1 s wait)=\(warmTime) longest-slice=\(longestSlice)s new-first-miss=\(firstMiss) new-miss=\(nextMiss) new-hit=\(nextHit) new-day-memory=\(dayHit) after-day-memory=\(afterDay.whole) after-comment=\(afterComment.whole) after-memory=\(afterMemory.whole) after-place-note=\(afterPlaceNote.whole) index-after-day-memory=\(afterDay.index) index-after-comment=\(afterComment.index) index-after-memory=\(afterMemory.index) index-after-place-note=\(afterPlaceNote.index) filter-pass=\(afterMemory.whole - afterMemory.index) written-rows-read=\([afterDay.rowsRead, afterComment.rowsRead, afterMemory.rowsRead, afterPlaceNote.rowsRead]) photos-read-after-writes=\(readAfterWriting)")
        XCTAssertEqual(oldMiss, [])
        XCTAssertEqual(newMiss, [])
        XCTAssertEqual(Set(newHit), Set(oldHit), "The index finds what the old search found")
        XCTAssertEqual(oldHit.count, count / 5)
        XCTAssertFalse(newDay.isEmpty, "A day memory's words find that day's photos")
        XCTAssertEqual(afterDay.found.count, 144, "Every photo of that day")
        XCTAssertEqual(afterComment.found, [memory.mediaID ?? memory.mediaItem?.id ?? ""])
        XCTAssertEqual(afterMemory.found, ["bench-77"])
        XCTAssertEqual(afterPlaceNote.found.count, 100, "Every photo at that place")
        #if DEBUG
        XCTAssertEqual(dayPhotos, 144, "A day's memory updates that day's photos only")
        XCTAssertLessThanOrEqual(readAfterWriting, 1, "Writing reads no photo again (a new memory may re-read its own photo)")
        for (what, step) in [("day memory", afterDay), ("comment", afterComment), ("memory", afterMemory), ("place note", afterPlaceNote)] {
            XCTAssertEqual(step.rowsRead, 1, "Writing a \(what) reads that one row, not every row of its kind")
            // Generous for a shared CI Mac; on the runner this is tens of milliseconds.
            XCTAssertLessThan(step.index, .milliseconds(300), "Taking in a \(what) on the first keystroke after it")
        }
        #endif
    }

    // MARK: Blind-box anti-spoiler in search feeding

    func testSealedPartnerMemoryDoesNotLeakIntoMacSearchUntilViewerWritesOrPartnerUnseals() throws {
        let fixture = try makeFixture()
        let photo = try XCTUnwrap(fixture.store.liveItem(id: "day1-a"))
        let ownSealedPhoto = try XCTUnwrap(fixture.store.liveItem(id: "day1-b"))

        let partnerSealed = Memory(
            id: "mem-partner-sealed",
            text: "SuperSecretBlindBoxProposal",
            author: .partner,
            authorAccountID: "_partner",
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        let partnerComment = Comment(
            id: "cmt-partner-sealed",
            memoryID: partnerSealed.id,
            text: "HiddenBlindBoxCommentClue",
            authorAccountID: "_partner"
        )
        let ownSealed = Memory(
            id: "mem-own-sealed",
            text: "MyOwnWaitingSecret",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: ownSealedPhoto,
            sealedUntilBothWritten: true
        )
        fixture.context.insert(partnerSealed)
        fixture.context.insert(partnerComment)
        fixture.context.insert(ownSealed)
        try fixture.context.save()

        // 1. Direct LibraryFilterEngine path must not leak sealed partner text.
        XCTAssertFalse(LibraryFilterEngine.matchesSearch(photo, "SuperSecretBlindBoxProposal"))
        XCTAssertTrue(LibraryFilterEngine.matchesSearch(ownSealedPhoto, "MyOwnWaitingSecret"))

        // 2. Unread fallback path (before finishReading) AND indexed path (after finishReading) must not leak.
        XCTAssertEqual(found("SuperSecretBlindBoxProposal", in: fixture), [])
        XCTAssertEqual(found("HiddenBlindBoxCommentClue", in: fixture), [])
        XCTAssertEqual(found("MyOwnWaitingSecret", in: fixture), ["day1-b"])

        LibrarySearchIndex.finishReading()
        XCTAssertEqual(found("SuperSecretBlindBoxProposal", in: fixture), [])
        XCTAssertEqual(found("HiddenBlindBoxCommentClue", in: fixture), [])
        XCTAssertEqual(found("MyOwnWaitingSecret", in: fixture), ["day1-b"])

        // 3. Once the viewer saves their own non-empty memory, partner's blind-box memory and comment become searchable.
        let ownMemory = Memory(
            id: "mem-own-unlock",
            text: "MyOwnUnlockingWords",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: photo
        )
        fixture.context.insert(ownMemory)
        try fixture.context.save()
        LibrarySearchIndex.finishReading()

        XCTAssertTrue(LibraryFilterEngine.matchesSearch(photo, "SuperSecretBlindBoxProposal"))
        XCTAssertEqual(found("SuperSecretBlindBoxProposal", in: fixture), ["day1-a"])
        XCTAssertEqual(found("HiddenBlindBoxCommentClue", in: fixture), ["day1-a"])
        XCTAssertEqual(found("MyOwnUnlockingWords", in: fixture), ["day1-a"])

        // 4. Deleting the viewer's own memory immediately re-masks the partner's sealed memory.
        fixture.context.delete(ownMemory)
        try fixture.context.save()
        LibrarySearchIndex.finishReading()

        XCTAssertFalse(LibraryFilterEngine.matchesSearch(photo, "SuperSecretBlindBoxProposal"))
        XCTAssertEqual(found("SuperSecretBlindBoxProposal", in: fixture), [])
        XCTAssertEqual(found("HiddenBlindBoxCommentClue", in: fixture), [])

        // 5. Partner unsealing their memory makes it searchable even without an own memory.
        partnerSealed.sealedUntilBothWritten = false
        try fixture.context.save()
        LibrarySearchIndex.finishReading()

        XCTAssertTrue(LibraryFilterEngine.matchesSearch(photo, "SuperSecretBlindBoxProposal"))
        XCTAssertEqual(found("SuperSecretBlindBoxProposal", in: fixture), ["day1-a"])
        XCTAssertEqual(found("HiddenBlindBoxCommentClue", in: fixture), ["day1-a"])
    }

    func testPartnerPhotoNoteForSealedMemoryDoesNotLeakIntoSearchWhenFlagOn() throws {
        let previousOverride = UserDefaults.standard.object(forKey: CoupleRitualsFlag.defaultsKey) as? Bool
        defer { CoupleRitualsFlag.setEnabled(previousOverride) }

        let fixture = try makeFixture()
        let photo = try XCTUnwrap(fixture.store.liveItem(id: "day1-a"))
        let ownSealedPhoto = try XCTUnwrap(fixture.store.liveItem(id: "day1-b"))

        let partnerSealed = Memory(
            id: "mem-partner-sealed-note",
            text: "SealedMemoryBodyHidden",
            author: .partner,
            authorAccountID: "_partner",
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        let partnerPhotoNote = PhotoNote(
            id: "note-partner-sealed",
            mediaID: photo.id,
            authorAccountID: "_partner",
            text: "UniqueSyncedPartnerPhotoNoteSpoiler",
            status: .done
        )
        let ownSealed = Memory(
            id: "mem-own-sealed-note",
            text: "OwnSealedMemoryBody",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: ownSealedPhoto,
            sealedUntilBothWritten: true
        )
        let ownPhotoNote = PhotoNote(
            id: "note-own-sealed",
            mediaID: ownSealedPhoto.id,
            authorAccountID: MomentsAccount.localID,
            text: "UniqueOwnPhotoNoteVisible",
            status: .done
        )
        fixture.context.insert(partnerSealed)
        fixture.context.insert(partnerPhotoNote)
        fixture.context.insert(ownSealed)
        fixture.context.insert(ownPhotoNote)
        try fixture.context.save()

        // 1. Flag off: byte-identical to main (PhotoNote indexed as before).
        CoupleRitualsFlag.setEnabled(false)
        LibrarySearchIndex.reset()
        _ = found("UniqueSyncedPartnerPhotoNoteSpoiler", in: fixture)
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(found("UniqueSyncedPartnerPhotoNoteSpoiler", in: fixture), ["day1-a"])

        // 2. Flag on: partner PhotoNote for a sealed partner memory is withheld; own PhotoNote stays searchable.
        CoupleRitualsFlag.setEnabled(true)
        LibrarySearchIndex.reset()
        _ = found("UniqueSyncedPartnerPhotoNoteSpoiler", in: fixture)
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(found("UniqueSyncedPartnerPhotoNoteSpoiler", in: fixture), [])
        XCTAssertEqual(found("UniqueOwnPhotoNoteVisible", in: fixture), ["day1-b"])

        // 3. Saving viewer's own non-empty memory immediately unseals and indexes the partner PhotoNote.
        let ownMemory = Memory(
            id: "mem-own-unlock-note",
            text: "MyOwnMemoryUnsealingNote",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: photo
        )
        fixture.context.insert(ownMemory)
        try fixture.context.save()
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(found("UniqueSyncedPartnerPhotoNoteSpoiler", in: fixture), ["day1-a"])

        // 4. Deleting viewer's own memory immediately re-masks the partner PhotoNote.
        fixture.context.delete(ownMemory)
        try fixture.context.save()
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(found("UniqueSyncedPartnerPhotoNoteSpoiler", in: fixture), [])

        // 5. Partner unsealing their memory indexes the partner PhotoNote without an own memory.
        partnerSealed.sealedUntilBothWritten = false
        try fixture.context.save()
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(found("UniqueSyncedPartnerPhotoNoteSpoiler", in: fixture), ["day1-a"])
    }

    func testMemoryEditorSkipsAIOrganizeWhileOwnMemoryIsSealedWaitingForPartner() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let photo = MediaItem(id: "editor-sealed-1", title: "Harbor")
        let ownSealed = Memory(
            id: "editor-m-own-sealed",
            text: "My sealed surprise note",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        let ownOpen = Memory(
            id: "editor-m-own-open",
            text: "My normal note",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: photo,
            sealedUntilBothWritten: false
        )
        context.insert(photo)
        context.insert(ownSealed)
        context.insert(ownOpen)
        try context.save()

        // Flag off: byte-identical to main (AI organize still allowed).
        XCTAssertTrue(MemoryEditor.shouldOrganizeAddedWords(
            storedMemory: ownSealed, hasPartnerWrittenMemory: false, ritualsEnabled: false
        ))

        // Flag on + sealed own memory waiting for partner: MUST skip AI organize so no
        // unsealed synced PhotoNote / CollectionMemory / PlaceNote leaks the secret.
        XCTAssertFalse(MemoryEditor.shouldOrganizeAddedWords(
            storedMemory: ownSealed, hasPartnerWrittenMemory: false, ritualsEnabled: true
        ))

        // Flag on + sealed own memory once partner has written (opened together): allowed.
        XCTAssertTrue(MemoryEditor.shouldOrganizeAddedWords(
            storedMemory: ownSealed, hasPartnerWrittenMemory: true, ritualsEnabled: true
        ))

        // Flag on + unsealed own memory: allowed.
        XCTAssertTrue(MemoryEditor.shouldOrganizeAddedWords(
            storedMemory: ownOpen, hasPartnerWrittenMemory: false, ritualsEnabled: true
        ))
    }
}
