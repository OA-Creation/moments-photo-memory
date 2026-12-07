import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The Chapters build key is the one number the page and the app-level
/// pre-builder both use to find a finished build. It is made of the store's
/// revisions, not of the rows, so it costs nothing on a large library; it
/// must still move after every edit the page shows, through the edit paths
/// the app really uses, as each of them saves.
@MainActor
final class ChaptersBuildKeyTests: XCTestCase {
    private let base: Date = Date(timeIntervalSince1970: 1_700_000_000)

    /// Kept for the length of a test, so its main context stays valid.
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName: String = ""
    private var logURL: URL!

    override func setUp() {
        super.setUp()
        suiteName = "ChaptersBuildKeyTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        // Renames and trip edits record corrections: to a temporary log,
        // never the app's own.
        logURL = FileManager.default.temporaryDirectory
            .appending(path: "chapters-key-corrections-\(UUID().uuidString).jsonl")
        TripCorrectionRecorder.log = TripCorrectionLog(fileURL: logURL)
        TripCorrectionRecorder.defaults = defaults
        // No real geocoding folder is read: synthetic countries only.
        TripCorrectionRecorder.countryLookup = { (_: GeoPoint) -> String? in "Portugal" }
    }

    override func tearDown() {
        TripCorrectionRecorder.log = .shared
        TripCorrectionRecorder.defaults = .standard
        TripCorrectionRecorder.countryLookup = { (coordinate: GeoPoint) -> String? in
            GeocodeFileCache.result(for: coordinate)?.countryName
        }
        try? FileManager.default.removeItem(at: logURL)
        defaults.removePersistentDomain(forName: suiteName)
        container = nil
        super.tearDown()
    }

    /// An in-memory store, so nothing here touches the real library.
    private func makeContext() throws -> ModelContext {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    private func makeStore(context: ModelContext) -> LibraryStore {
        let store: LibraryStore = LibraryStore()
        store.start(context: context)
        return store
    }

    private var calendar: Calendar {
        var calendar: Calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func session(_ context: ModelContext) -> TripEdits.Session {
        TripEdits.Session(context: context, calendar: calendar, defaults: defaults)
    }

    /// Three synthetic photos in one synthetic trip, a second trip, three
    /// memories, two chapters with two members, and an album with one.
    private func makeLibrary(context: ModelContext) throws {
        let trip: Trip = Trip(id: "trip-b", name: "Synthetic Harbour", startDate: base, endDate: base.addingTimeInterval(3_600))
        context.insert(trip)
        for index in 0..<3 {
            let photo: MediaItem = MediaItem(
                id: "photo-\(index)",
                captureDate: base.addingTimeInterval(Double(index)),
                latitude: 0.001,
                longitude: 0.002,
                title: "Synthetic photo \(index)"
            )
            context.insert(photo)
            photo.trip = trip
            photo.tripID = trip.id
            let memory: Memory = Memory(
                id: "memory-\(index)",
                text: "Synthetic memory \(index)",
                createdAt: base.addingTimeInterval(Double(index)),
                updatedAt: base.addingTimeInterval(Double(index)),
                mediaItem: photo
            )
            context.insert(memory)
        }
        let loose: MediaItem = MediaItem(
            id: "photo-loose",
            captureDate: base.addingTimeInterval(86_400 * 10),
            title: "Synthetic photo in no trip"
        )
        context.insert(loose)
        let secondTrip: Trip = Trip(
            id: "trip-a",
            name: "Synthetic Hills",
            startDate: base.addingTimeInterval(86_400 * 20),
            endDate: base.addingTimeInterval(86_400 * 21)
        )
        context.insert(secondTrip)
        context.insert(UserGroup(id: "group-a", name: "Synthetic Birthday", kind: .chapter))
        context.insert(UserGroup(id: "group-b", name: "Synthetic Reunion", kind: .chapter))
        context.insert(UserGroup(id: "album-a", name: "Synthetic Album"))
        context.insert(UserGroupItem(id: "member-a", groupID: "group-a", mediaID: "photo-0"))
        context.insert(UserGroupItem(id: "member-b", groupID: "group-a", mediaID: "photo-1"))
        context.insert(UserGroupItem(id: "album-member", groupID: "album-a", mediaID: "photo-2"))
        try context.save()
    }

    private func key(_ store: LibraryStore) -> Int {
        TripsScreen.buildKey(store: store, calendar: calendar)
    }

    private func fetchOne<T: PersistentModel>(_ type: T.Type, _ predicate: Predicate<T>, context: ModelContext) throws -> T {
        try XCTUnwrap(try context.fetch(FetchDescriptor<T>(predicate: predicate)).first)
    }

    /// Polls every 50 ms until the store has seen the save, so the key read
    /// after it is the one the page would read.
    private func waitForKeyChange(_ store: LibraryStore, from before: Int, timeout: TimeInterval = 3) async -> Int {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if key(store) != before { return key(store) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return key(store)
    }

    /// Polls every 50 ms until the store has seen a save that moved faces;
    /// false when it never did.
    private func waitForFaceChange(_ store: LibraryStore, from before: Int, timeout: TimeInterval = 3) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if store.photoFaceRevision != before { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// With nothing saved in between, the key stays the same, so a finished
    /// build is found again, and the page reads no row to know it.
    func testAKeyIsStableWithoutSaves() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let first: Int = key(store)
        // Long enough for anything the store does after starting to land.
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(first, key(store))
    }

    /// Naming a face saves the face and a new person, and the page shows
    /// neither, so naming (and undoing it) must not rebuild the page: on a
    /// large library a rebuild is seconds of work. The store's face revision
    /// moving shows it saw each save, so a key that stays put is not a save
    /// it missed.
    func testNamingAFaceAndUndoingItKeepTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let face: FaceObservation = FaceObservation(
            id: "face-a",
            mediaID: "photo-0",
            rect: (x: 0.1, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data([1, 2, 3]),
            cropData: Data([4, 5]),
            quality: 0.9
        )
        context.insert(face)
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        // Long enough for anything the store does after starting to land.
        try await Task.sleep(for: .milliseconds(600))
        let before: Int = key(store)

        // What naming a face with a name nobody has yet does
        // (`FaceCorrection.reassign(_:toName:people:context:)`): a new
        // person, the face moved to them, one save.
        let facesBeforeNaming: Int = store.photoFaceRevision
        let person: Person = Person(name: "Synthetic Person")
        context.insert(person)
        let snapshot: FaceCorrection.Snapshot = try XCTUnwrap(FaceCorrection.reassign(face, to: person))
        try context.save()
        let sawNaming: Bool = await waitForFaceChange(store, from: facesBeforeNaming)
        XCTAssertTrue(sawNaming, "the store never saw the naming save")
        XCTAssertEqual(before, key(store), "naming a face moved the Chapters key")

        let facesBeforeUndo: Int = store.photoFaceRevision
        FaceCorrection.restore(snapshot, context: context)
        try context.save()
        let sawUndo: Bool = await waitForFaceChange(store, from: facesBeforeUndo)
        XCTAssertTrue(sawUndo, "the store never saw the undo")
        XCTAssertEqual(before, key(store), "undoing the naming moved the Chapters key")
    }

    /// Builds are kept process-wide by key; two stores over the same rows
    /// (each test builds its own) must never find each other's build.
    func testTwoStoresNeverShareAKey() throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let first: LibraryStore = makeStore(context: context)
        let second: LibraryStore = makeStore(context: context)
        XCTAssertEqual(first.photoPlaceRevision, second.photoPlaceRevision)
        XCTAssertNotEqual(key(first), key(second))
    }

    /// A trip renamed by another context (the background trip naming, or a
    /// partner's rename arriving by sync): the key moves, and the rows the
    /// build then reads carry the new name.
    func testARenameFromAnotherContextReachesTheRows() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        _ = TripsScreen.chaptersRows(context: context)
        let before: Int = key(store)

        let other: ModelContext = ModelContext(try XCTUnwrap(container))
        let trip: Trip = try fetchOne(Trip.self, #Predicate<Trip> { $0.id == "trip-b" }, context: other)
        trip.name = "Synthetic Harbour, named elsewhere"
        try other.save()

        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
        let rows: TripsScreen.ChaptersRows = TripsScreen.chaptersRows(context: context)
        let names: [String] = rows.trips.map { (row: Trip) -> String in row.effectiveName }
        XCTAssertTrue(names.contains("Synthetic Harbour, named elsewhere"), "\(names)")
    }

    /// Another calendar groups days differently, so it never shows the old
    /// result.
    func testAnotherCalendarChangesTheKey() throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        var tokyo: Calendar = calendar
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        XCTAssertNotEqual(key(store), TripsScreen.buildKey(store: store, calendar: tokyo))
    }

    /// A renamed trip shows another name on the page, so it must rebuild.
    func testRenamingATripChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let before: Int = key(store)
        let trip: Trip = try fetchOne(Trip.self, #Predicate<Trip> { $0.id == "trip-b" }, context: context)

        TripRenaming.rename(trip, to: "Synthetic Harbour, renamed", context: context)

        XCTAssertEqual(trip.effectiveName, "Synthetic Harbour, renamed")
        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
    }

    /// A memory's words appear on the page, so an edit must rebuild once it
    /// is saved, as the Library's memory editor saves each edit.
    func testEditingAMemoryChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let before: Int = key(store)
        let memory: Memory = try fetchOne(Memory.self, #Predicate<Memory> { $0.id == "memory-1" }, context: context)

        memory.text = "Synthetic memory, edited"
        memory.updatedAt = base.addingTimeInterval(3_600)
        try context.save()

        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
    }

    /// Photos added to a chapter by hand change what it shows.
    func testAddingPhotosToAChapterChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let before: Int = key(store)
        let group: UserGroup = try fetchOne(UserGroup.self, #Predicate<UserGroup> { $0.id == "group-b" }, context: context)

        TripEdits.add(["photo-2"], to: group, session: session(context))

        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
    }

    /// A membership taken out of a chapter changes which photos it shows, so
    /// flipping `excluded` must rebuild.
    func testFlippingOneMembershipsExcludedChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let before: Int = key(store)
        let membership: UserGroupItem = try fetchOne(
            UserGroupItem.self,
            #Predicate<UserGroupItem> { $0.id == "member-b" },
            context: context
        )

        membership.excluded = true
        try context.save()

        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
    }

    /// New dates for a trip move photos in or out of it.
    func testChangingATripsDatesChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let before: Int = key(store)
        let trip: Trip = try fetchOne(Trip.self, #Predicate<Trip> { $0.id == "trip-a" }, context: context)

        _ = TripEdits.changeDates(
            of: trip,
            start: base.addingTimeInterval(86_400 * 9),
            end: base.addingTimeInterval(86_400 * 21),
            session: session(context),
            locked: []
        )

        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
    }

    /// Merging two trips leaves one shelf entry where there were two.
    func testMergingTwoTripsChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let before: Int = key(store)
        let trip: Trip = try fetchOne(Trip.self, #Predicate<Trip> { $0.id == "trip-b" }, context: context)
        let other: Trip = try fetchOne(Trip.self, #Predicate<Trip> { $0.id == "trip-a" }, context: context)

        TripEdits.merge(other, into: trip, session: session(context))

        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
    }

    /// A deleted chapter leaves the shelf.
    func testDeletingAChapterChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let before: Int = key(store)
        let group: UserGroup = try fetchOne(UserGroup.self, #Predicate<UserGroup> { $0.id == "group-b" }, context: context)

        TripEdits.delete(group, session: session(context))

        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
    }

    /// Undo puts a chapter's photos back where they were, so the page must
    /// rebuild again.
    func testUndoingAnEditChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let group: UserGroup = try fetchOne(UserGroup.self, #Predicate<UserGroup> { $0.id == "group-b" }, context: context)
        let edit: TripEdits.Session = session(context)
        let start: Int = key(store)
        TripEdits.add(["photo-2"], to: group, session: edit)
        let added: Int = await waitForKeyChange(store, from: start)
        XCTAssertNotEqual(start, added)

        TripEdits.undo(edit.undo, context: context, defaults: defaults)

        let undone: Int = await waitForKeyChange(store, from: added)
        XCTAssertNotEqual(added, undone)
    }

    /// A photo moved into another trip from the photo's info panel changes
    /// what both trips hold.
    func testMovingAPhotoToAnotherTripChangesTheKey() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)
        let before: Int = key(store)
        let chapters: Int = store.chapterSourcesRevision
        let photo: MediaItem = try fetchOne(MediaItem.self, #Predicate<MediaItem> { $0.id == "photo-2" }, context: context)
        let target: Trip = try fetchOne(Trip.self, #Predicate<Trip> { $0.id == "trip-a" }, context: context)

        PhotoInfoEditing.setTrip(target, on: photo, defaults: defaults, logsCorrection: false)
        try context.save()

        let after: Int = await waitForKeyChange(store, from: before)
        XCTAssertNotEqual(before, after)
        // Through the trips themselves, not only the photo's own revision.
        XCTAssertNotEqual(store.chapterSourcesRevision, chapters, "the trips' save must move the chapters revision")
    }

    /// The build reads only the chapters' own members that are not excluded:
    /// an album's memberships are no part of it.
    func testRowsHoldOnlyTheChaptersOwnMembers() throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let membership: UserGroupItem = try fetchOne(
            UserGroupItem.self,
            #Predicate<UserGroupItem> { $0.id == "member-b" },
            context: context
        )
        membership.excluded = true
        try context.save()

        let rows: TripsScreen.ChaptersRows = TripsScreen.chaptersRows(context: context)

        XCTAssertEqual(rows.chapterMembers.map(\.id), ["member-a"])
        XCTAssertEqual(Set(rows.chapterGroups.map(\.id)), ["group-a", "group-b"])
        XCTAssertEqual(Set(rows.trips.map(\.id)), ["trip-a", "trip-b"])
        let updated: [Date] = rows.memories.map { (memory: Memory) -> Date in memory.updatedAt }
        XCTAssertEqual(updated, updated.sorted(), "memories oldest first, as the page held them")
    }
}
