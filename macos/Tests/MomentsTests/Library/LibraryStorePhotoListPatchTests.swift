import Foundation
import Observation
import SwiftData
import XCTest
@testable import Moments

/// A save that moves a few photos in the store's lists (trashed, restored,
/// a date changed, added, removed, turned into a screen image) patches the
/// lists in place instead of sorting every photo again, and the lists come
/// out exactly as a full sort of every photo would have them. Synthetic
/// photos, in-memory stores only.
@MainActor
final class LibraryStorePhotoListPatchTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    /// Kept for the length of a test, so its main context stays valid.
    private var container: ModelContainer?
    private var checked = true

    override func setUp() async throws {
        #if DEBUG
        checked = LibraryStore.checksPhotoListPatches
        // Every patch is also checked against a full sort, inside the store.
        LibraryStore.checksPhotoListPatches = true
        #endif
    }

    override func tearDown() async throws {
        #if DEBUG
        LibraryStore.checksPhotoListPatches = checked
        #endif
    }

    /// 30 photos: two share each capture date (ties sort by id), every
    /// seventh is a screen image, and photos 25 to 29 are in the trash.
    private func makeStore() throws -> (context: ModelContext, store: LibraryStore, photos: [MediaItem]) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        var photos: [MediaItem] = []
        for index in 0..<30 {
            let date: Date = base.addingTimeInterval(TimeInterval((index / 2) * 60))
            let photo: MediaItem = MediaItem(id: String(format: "photo-%02d", 29 - index), captureDate: date)
            photo.isScreenshot = index % 7 == 3
            if index >= 25 { photo.deletedAt = base.addingTimeInterval(TimeInterval(1_000 + index % 2)) }
            context.insert(photo)
            photos.append(photo)
        }
        try context.save()
        let store: LibraryStore = LibraryStore()
        store.start(context: context)
        return (context, store, photos)
    }

    private func saveAndWait(_ context: ModelContext, _ store: LibraryStore) async throws -> Bool {
        let refreshes: Int = store.refreshCount
        try context.save()
        return await waitUntil(timeout: 3) { () -> Bool in store.refreshCount > refreshes }
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// The store's lists as string ids, against a store that sorted every
    /// photo of the same context from scratch.
    private func assertListsAsAFullSort(_ store: LibraryStore, _ context: ModelContext, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let fresh: LibraryStore = LibraryStore()
        fresh.start(context: context)
        let ids: ([MediaItem]) -> [String] = { (items: [MediaItem]) -> [String] in items.map { (item: MediaItem) -> String in item.id } }
        XCTAssertEqual(ids(store.items), ids(fresh.items), "items: \(message)", file: file, line: line)
        XCTAssertEqual(ids(store.regularItems), ids(fresh.regularItems), "regular: \(message)", file: file, line: line)
        XCTAssertEqual(ids(store.screenshotItems), ids(fresh.screenshotItems), "screen images: \(message)", file: file, line: line)
        XCTAssertEqual(ids(store.deletedItems), ids(fresh.deletedItems), "trash: \(message)", file: file, line: line)
        XCTAssertEqual(store.itemIDs, fresh.itemIDs, "item ids: \(message)", file: file, line: line)
        XCTAssertEqual(store.regularIDs, fresh.regularIDs, "regular ids: \(message)", file: file, line: line)
        XCTAssertEqual(store.screenshotIDs, fresh.screenshotIDs, "screen image ids: \(message)", file: file, line: line)
        XCTAssertEqual(Set(store.itemsByID.keys), Set(fresh.itemsByID.keys), "id map: \(message)", file: file, line: line)
        for (id, item) in store.itemsByID {
            XCTAssertTrue(item === fresh.itemsByID[id], "id map holds the same model for \(id): \(message)", file: file, line: line)
        }
        #if DEBUG
        XCTAssertEqual(store.photoListPatchMismatches, 0, "no patch differed from the full sort: \(message)", file: file, line: line)
        #endif
    }

    func testEditsPatchTheListsAsAFullSortWould() async throws {
        let setup = try makeStore()
        let store: LibraryStore = setup.store
        let photos: [MediaItem] = setup.photos
        assertListsAsAFullSort(store, setup.context, "as built")
        #if DEBUG
        var patches: Int = store.photoListPatchCount
        #endif

        // Trashed: two live photos, one a screen image.
        photos[4].deletedAt = base.addingTimeInterval(2_000)
        photos[3].deletedAt = base.addingTimeInterval(2_000)
        var applied: Bool = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, setup.context, "after trashing")
        #if DEBUG
        XCTAssertGreaterThan(store.photoListPatchCount, patches, "patched, not sorted again")
        patches = store.photoListPatchCount
        #endif

        // Restored: one from the trash.
        photos[26].deletedAt = nil
        applied = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, setup.context, "after restoring")

        // Dates moved: to the start, the end, and onto another photo's date.
        photos[10].captureDate = base.addingTimeInterval(-500)
        photos[11].captureDate = base.addingTimeInterval(99_000)
        photos[12].captureDate = base.addingTimeInterval(TimeInterval(2 * 60))
        #if DEBUG
        let inPlace: Int = store.photoListInPlaceCount
        #endif
        applied = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, setup.context, "after moving dates")
        #if DEBUG
        XCTAssertEqual(store.photoListInPlaceCount, inPlace, "rows that leave and join one list are copied around, not edited in place")
        #endif

        // A screen image turned regular, and one turned into a screen image.
        photos[17].isScreenshot = false
        photos[18].isScreenshot = true
        applied = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, setup.context, "after the screen-image flags moved")

        // Added and removed.
        setup.context.insert(MediaItem(id: "photo-new-a", captureDate: base.addingTimeInterval(90)))
        setup.context.insert(MediaItem(id: "photo-new-b", captureDate: nil))
        setup.context.delete(photos[20])
        setup.context.delete(photos[27])
        applied = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, setup.context, "after adding and removing")
        #if DEBUG
        XCTAssertGreaterThan(store.photoListPatchCount, patches, "every edit patched")
        #endif
    }

    /// New photos, as an import adds them: several after every photo,
    /// two on one place between photos that share a date (ties by id), one
    /// with no date (first), one a screen image; then one moved while
    /// another is trashed. Each patch finds where the photos join and copies
    /// the rest around them, and the lists come out as a full sort has them.
    func testNewPhotosJoinWhereAFullSortPutsThem() async throws {
        let setup: (context: ModelContext, store: LibraryStore, photos: [MediaItem]) = try makeStore()
        let store: LibraryStore = setup.store
        let context: ModelContext = setup.context
        #if DEBUG
        var patches: Int = store.photoListPatchCount
        #endif
        let latest: Date = base.addingTimeInterval(50_000)
        for index in 0..<4 {
            context.insert(MediaItem(id: "photo-late-\(index)", captureDate: latest.addingTimeInterval(TimeInterval(index))))
        }
        // Live photos 28 and 29 share the first date: "photo-28a" sorts
        // between them, "photo-27z" before both.
        context.insert(MediaItem(id: "photo-28a", captureDate: base))
        context.insert(MediaItem(id: "photo-27z", captureDate: base))
        context.insert(MediaItem(id: "photo-undated", captureDate: nil))
        let screenImage: MediaItem = MediaItem(id: "photo-late-screen", captureDate: latest.addingTimeInterval(10))
        screenImage.isScreenshot = true
        context.insert(screenImage)
        var applied: Bool = try await saveAndWait(context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, context, "after adding")
        #if DEBUG
        XCTAssertGreaterThan(store.photoListPatchCount, patches, "patched, not sorted again")
        patches = store.photoListPatchCount
        #endif

        // A live photo moved to the start and another trashed, in one save:
        // rows leave and join the live lists, and join the trash first.
        let photos: [MediaItem] = setup.photos
        photos[6].captureDate = base.addingTimeInterval(-9_000)
        photos[8].deletedAt = base.addingTimeInterval(3_000)
        applied = try await saveAndWait(context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, context, "after moving and trashing")
        #if DEBUG
        XCTAssertGreaterThan(store.photoListPatchCount, patches, "patched too, not sorted again")
        #endif
    }

    /// A new row with an id another live photo has: which one the id map
    /// keeps depends on the order, so every photo is sorted again, and the
    /// lists still come out as a full sort has them.
    func testASecondRowWithOneIdSortsEverythingAgain() async throws {
        let setup = try makeStore()
        let store: LibraryStore = setup.store
        #if DEBUG
        let patches: Int = store.photoListPatchCount
        #endif
        setup.context.insert(MediaItem(id: setup.photos[5].id, captureDate: base.addingTimeInterval(-60)))
        let applied: Bool = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        #if DEBUG
        XCTAssertEqual(store.photoListPatchCount, patches, "not patched")
        #endif
        assertListsAsAFullSort(store, setup.context, "after a second row with one id")
    }

    /// A photo's id changed; then a second row with one id, and that row
    /// trashed: the lists still come out as a full sort has them.
    func testAnIDChangeAndARowSharingAnIDKeepTheListsAsAFullSort() async throws {
        let setup = try makeStore()
        let store: LibraryStore = setup.store
        let photos: [MediaItem] = setup.photos
        #if DEBUG
        let patches: Int = store.photoListPatchCount
        #endif

        photos[5].id = "photo-renamed"
        var applied: Bool = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        XCTAssertNil(store.itemsByID[String(format: "photo-%02d", 24)], "the old id is gone")
        XCTAssertTrue(store.itemsByID["photo-renamed"] === photos[5])
        assertListsAsAFullSort(store, setup.context, "after an id change")
        #if DEBUG
        XCTAssertGreaterThan(store.photoListPatchCount, patches, "an id change is patched")
        #endif

        let twin: MediaItem = MediaItem(id: photos[8].id, captureDate: base.addingTimeInterval(-60))
        setup.context.insert(twin)
        applied = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, setup.context, "after a second row with one id")

        twin.deletedAt = base.addingTimeInterval(3_000)
        applied = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        XCTAssertTrue(store.itemsByID[photos[8].id] === photos[8], "the row left live holds the id")
        assertListsAsAFullSort(store, setup.context, "after one of two rows with one id was trashed")
    }

    /// A save of more photos than one apply takes runs in slices; the lists
    /// are patched once, after the last slice, from where each photo was
    /// before the first.
    func testASaveAppliedInSlicesPatchesTheListsAsAFullSortWould() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        var photos: [MediaItem] = []
        for index in 0..<1_200 {
            let photo: MediaItem = MediaItem(id: String(format: "bulk-%04d", index), captureDate: base.addingTimeInterval(TimeInterval(index * 60)))
            photo.isScreenshot = index % 9 == 4
            context.insert(photo)
            photos.append(photo)
        }
        try context.save()
        let store: LibraryStore = LibraryStore()
        store.start(context: context)
        #if DEBUG
        let patches: Int = store.photoListPatchCount
        #endif

        // 700 trashed and 100 dates moved, in one save of 800 photos.
        for (index, photo) in photos.enumerated() {
            if index % 12 < 7 {
                photo.deletedAt = base.addingTimeInterval(TimeInterval(100_000 + index))
            } else if index % 12 == 7 {
                photo.captureDate = base.addingTimeInterval(TimeInterval(-index * 60))
            }
        }
        try context.save()
        let applied: Bool = await waitUntil(timeout: 15) { () -> Bool in store.items.count == 500 && store.deletedItems.count == 700 }
        XCTAssertTrue(applied, "the slices never finished")
        assertListsAsAFullSort(store, context, "after a save applied in slices")
        #if DEBUG
        XCTAssertGreaterThan(store.photoListPatchCount, patches, "patched, not sorted again")
        #endif
    }

    /// An edit that leaves a list as it was never sets it, so the views
    /// that read it are not told it changed: a date moved within its place
    /// in the order, and a screen image turned regular (which changes only
    /// the regular and screen-image lists).
    func testAnEditThatKeepsAListAsItWasDoesNotSetIt() async throws {
        let setup = try makeStore()
        let store: LibraryStore = setup.store
        let photos: [MediaItem] = setup.photos

        let anyList: Fired = Fired()
        withObservationTracking {
            _ = store.items
            _ = store.regularItems
            _ = store.screenshotItems
            _ = store.deletedItems
            _ = store.itemsByID
        } onChange: {
            anyList.value = true
        }
        // photo-29 is listed after photo-28 at the first minute; ten
        // seconds later it still is, before the next minute's photos.
        photos[0].captureDate = base.addingTimeInterval(10)
        var applied: Bool = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        XCTAssertFalse(anyList.value, "no list changed, so none was set")
        assertListsAsAFullSort(store, setup.context, "after a date moved within its place")

        let liveLists: Fired = Fired()
        withObservationTracking {
            _ = store.items
            _ = store.deletedItems
            _ = store.itemsByID
        } onChange: {
            liveLists.value = true
        }
        let regularBefore: Int = store.regularItems.count
        photos[3].isScreenshot = false
        applied = try await saveAndWait(setup.context, store)
        XCTAssertTrue(applied)
        XCTAssertEqual(store.regularItems.count, regularBefore + 1)
        XCTAssertFalse(liveLists.value, "every live photo is where it was, so the live list and the id map were not set")
        assertListsAsAFullSort(store, setup.context, "after a screen image turned regular")
    }

    /// A few new photos are put into the lists where they are (as an
    /// automatic import adds them), not into copies: a list a page still
    /// holds keeps what it had, only the lists that gained a row are set,
    /// and the lists come out as a full sort has them.
    func testAFewNewPhotosEditTheListsInPlace() async throws {
        let setup = try makeStore()
        let store: LibraryStore = setup.store
        let context: ModelContext = setup.context
        let heldItems: [MediaItem] = store.items
        let heldIDs: [String] = store.itemIDs
        let heldPhotos: LibraryLiveItems = store.liveItems()
        let otherLists: Fired = Fired()
        withObservationTracking {
            _ = store.screenshotItems
            _ = store.deletedItems
        } onChange: {
            otherLists.value = true
        }
        let liveList: Fired = Fired()
        withObservationTracking {
            _ = store.items
        } onChange: {
            liveList.value = true
        }

        #if DEBUG
        var patches: Int = store.photoListPatchCount
        var inPlace: Int = store.photoListInPlaceCount
        #endif
        let latest: Date = base.addingTimeInterval(50_000)
        for index in 0..<3 {
            context.insert(MediaItem(id: "photo-auto-\(index)", captureDate: latest.addingTimeInterval(TimeInterval(index))))
        }
        context.insert(MediaItem(id: "photo-auto-early", captureDate: base.addingTimeInterval(-60)))
        let applied: Bool = try await saveAndWait(context, store)
        XCTAssertTrue(applied)
        assertListsAsAFullSort(store, context, "after a few new photos")
        XCTAssertTrue(liveList.value, "the live list gained rows, so it was set")
        XCTAssertFalse(otherLists.value, "no screen image or trashed photo changed, so those lists were not set")
        XCTAssertEqual(heldItems.count, store.items.count - 4, "a list a page held keeps what it had")
        XCTAssertEqual(heldIDs.count, store.itemIDs.count - 4)
        XCTAssertNil(heldPhotos.item(id: "photo-auto-0"), "a snapshot of the id map keeps what it had")
        XCTAssertNotEqual(heldPhotos.generation, store.liveItemsGeneration, "the id map moved")
        XCTAssertNotNil(store.liveItem(id: "photo-auto-0"))
        #if DEBUG
        XCTAssertEqual(store.photoListPatchCount, patches + 1, "patched once, not sorted again")
        XCTAssertEqual(store.photoListInPlaceCount, inPlace + 1, "edited where they are")
        patches = store.photoListPatchCount
        inPlace = store.photoListInPlaceCount
        #endif

        // Then two of them removed: rows only leave.
        let added: [MediaItem] = store.items.filter { (item: MediaItem) -> Bool in item.id.hasPrefix("photo-auto-") }
        let removing: [MediaItem] = Array(added.prefix(2))
        XCTAssertEqual(removing.count, 2)
        for photo in removing { context.delete(photo) }
        let removed: Bool = try await saveAndWait(context, store)
        XCTAssertTrue(removed)
        assertListsAsAFullSort(store, context, "after removing two of them")
        #if DEBUG
        XCTAssertEqual(store.photoListPatchCount, patches + 1, "patched once, not sorted again")
        XCTAssertEqual(store.photoListInPlaceCount, inPlace + 1, "edited where they are")
        #endif
    }
}

/// Set from an observation's change handler.
private final class Fired: @unchecked Sendable {
    var value = false
}
