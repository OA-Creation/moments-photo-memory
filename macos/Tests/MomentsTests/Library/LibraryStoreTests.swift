import Foundation
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class LibraryStoreTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    /// The store is `@MainActor` and nothing else here needs a run loop.
    private func makeStore(context: ModelContext) -> LibraryStore {
        let store = LibraryStore()
        store.start(context: context)
        return store
    }

    /// Kept for the length of a test, so its main context stays valid.
    private var container: ModelContainer?

    /// `makeContainer` in memory, like the other store tests: never on disk.
    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    // MARK: 1

    func testStartFetchesLiveDeletedAndScreenshots() throws {
        let context = try makeContext()
        let live = [
            MediaItem(id: "a", captureDate: base.addingTimeInterval(1), title: "A"),
            MediaItem(id: "b", captureDate: base.addingTimeInterval(2), title: "B"),
            MediaItem(id: "c", captureDate: base.addingTimeInterval(3), title: "C")
        ]
        let screenshot = MediaItem(id: "shot", captureDate: base.addingTimeInterval(4), isScreenshot: true)
        for item in live + [screenshot] { context.insert(item) }
        let deleted = MediaItem(id: "gone", captureDate: base)
        context.insert(deleted)
        deleted.deletedAt = base.addingTimeInterval(10)
        try context.save()

        let store = makeStore(context: context)

        XCTAssertEqual(store.items.count, 4)
        XCTAssertEqual(store.regularItems.count, 3)
        XCTAssertEqual(store.screenshotItems.count, 1)
        XCTAssertEqual(store.deletedItems.count, 1)
        XCTAssertEqual(store.itemsByID.count, 4)
        XCTAssertEqual(store.revision, 1)
        XCTAssertEqual(Set(store.screenshotItems.map(\.id)), ["shot"])
        XCTAssertEqual(Set(store.itemsByID.keys), ["a", "b", "c", "shot"])
        XCTAssertEqual(store.deletedItems.first?.id, "gone")
        XCTAssertEqual(store.refreshCount, 1)
        XCTAssertEqual(store.fullFetchCount, 1)
    }

    // MARK: 2

    func testRevisionChangesOnlyWhenSomethingPagesUseChanges() throws {
        let context = try makeContext()
        let item = MediaItem(id: "a", captureDate: base, latitude: 35.0, longitude: 139.0, title: "Old title")
        context.insert(item)
        try context.save()

        let store = makeStore(context: context)
        let start = store.revision
        XCTAssertEqual(start, 1)

        // A refresh with nothing changed keeps the revision.
        store.refreshNow()
        XCTAssertEqual(store.revision, start)
        XCTAssertEqual(store.refreshCount, 2)

        // A place on the map is something the pages group by.
        item.latitude = 35.5
        try context.save()
        store.refreshNow()
        XCTAssertEqual(store.revision, start + 1)

        // A title is not: the key for a rebuild only covers position in time
        // and place, so a rename must not make every page regroup. `updatedAt`
        // is in the signature, though, so it is left alone here.
        item.title = "New title"
        try context.save()
        store.refreshNow()
        XCTAssertEqual(store.revision, start + 1)
        XCTAssertEqual(store.items.first?.title, "New title")
    }

    // MARK: 3

    func testSavesFromAnotherContextReachTheStore() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        // Held by the test case, so the container outlives every await below.
        self.container = container
        let store = makeStore(context: container.mainContext)
        let before = store.items.count

        let other = ModelContext(container)
        other.insert(MediaItem(id: "imported-1", captureDate: base.addingTimeInterval(100)))
        other.insert(MediaItem(id: "imported-2", captureDate: base.addingTimeInterval(200)))
        try other.save()

        let arrived = await waitUntil(timeout: 3) { store.items.count == 2 + before }
        XCTAssertTrue(arrived, "the store never saw the import; items count is \(store.items.count)")
        XCTAssertEqual(Set(store.items.map(\.id)), ["imported-1", "imported-2"])
        XCTAssertEqual(store.revision, 2)
    }

    // MARK: 4

    func testManySavesBecomeFewRefreshes() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let store = makeStore(context: context)
        let before = store.refreshCount

        // An import writes twenty times in a row, with no pause to settle.
        for index in 0..<20 {
            context.insert(MediaItem(id: "burst-\(index)", captureDate: base.addingTimeInterval(Double(index))))
            try context.save()
        }

        // One settle delay is 250 ms; a whole second is far more than enough.
        try await Task.sleep(for: .seconds(1))

        XCTAssertLessThanOrEqual(store.refreshCount - before, 3)
        XCTAssertEqual(store.items.count, 20)
        XCTAssertEqual(Set(store.items.map(\.id)).count, 20)
    }

    // MARK: - Saved changes and incremental application

    // 1
    func testChangesAreReadFromTheSaveNotification() throws {
        let unknown = LibraryStore.changes(in: nil)
        XCTAssertFalse(unknown.isKnown)
        XCTAssertTrue(unknown.isEmpty)

        let context = try makeContext()
        let photo = MediaItem(id: "notified", captureDate: base)
        context.insert(photo)
        try context.save()

        let changes = LibraryStore.changes(in: ["inserted": [photo.persistentModelID]])
        XCTAssertTrue(changes.isKnown)
        XCTAssertEqual(changes.inserted.count, 1)
        XCTAssertEqual(changes.updated.count, 0)
        XCTAssertEqual(changes.deleted.count, 0)
        XCTAssertEqual(changes.inserted.first?.entityName, String(describing: MediaItem.self))
    }

    // 2
    func testBackgroundInsertArrivesWithoutAFullFetch() async throws {
        let context = try makeContext()
        for index in 0..<3 {
            context.insert(MediaItem(id: "old-\(index)", captureDate: base.addingTimeInterval(Double(index))))
        }
        try context.save()
        let store = makeStore(context: context)
        let before = store.items
        XCTAssertEqual(before.count, 3)
        let refreshes = store.refreshCount
        let fullFetches = store.fullFetchCount

        let other = ModelContext(try XCTUnwrap(container))
        other.insert(MediaItem(id: "new-1", captureDate: base.addingTimeInterval(10)))
        other.insert(MediaItem(id: "new-2", captureDate: base.addingTimeInterval(20)))
        try other.save()

        let arrived = await waitUntil(timeout: 3) { store.items.count == 5 }
        XCTAssertTrue(arrived, "the store never saw the import; items count is \(store.items.count)")
        XCTAssertEqual(store.refreshCount - refreshes, 1, "one applied batch, not a full fetch")
        // A full fetch would also reach five items, so count the fetches apart.
        XCTAssertEqual(store.fullFetchCount, fullFetches, "the batch must not fetch the whole library")
        // The three photos already known are the same objects, so their cells
        // keep their state.
        let after = Dictionary(uniqueKeysWithValues: store.items.map { ($0.id, $0) })
        for photo in before {
            XCTAssertTrue(after[photo.id] === photo, "photo \(photo.id) was replaced")
        }
    }

    // 3
    func testUnrelatedSaveChangesNothing() async throws {
        let context = try makeContext()
        context.insert(MediaItem(id: "a", captureDate: base))
        try context.save()
        let store = makeStore(context: context)
        let refreshes = store.refreshCount
        let revision = store.revision
        let items = store.items

        context.insert(Tag(displayName: "Synthetic unrelated tag"))
        try context.save()

        await Task.yield()
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertEqual(store.refreshCount, refreshes)
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(store.items.count, items.count)
        XCTAssertTrue(store.items.elementsEqual(items, by: { $0 === $1 }))
    }

    // 4
    func testMainContextEditAppliesAtOnce() async throws {
        let context = try makeContext()
        let first = MediaItem(id: "a", captureDate: base.addingTimeInterval(1))
        let second = MediaItem(id: "b", captureDate: base.addingTimeInterval(2))
        context.insert(first)
        context.insert(second)
        try context.save()
        let store = makeStore(context: context)
        let revision = store.revision

        first.deletedAt = base.addingTimeInterval(100)
        try context.save()

        var applied = false
        for _ in 0..<20 {
            await Task.yield()
            if store.items.count == 1 && store.deletedItems.count == 1 {
                applied = true
                break
            }
        }
        XCTAssertTrue(applied, "a person's edit should not wait for the settle delay")
        XCTAssertEqual(store.items.map(\.id), ["b"])
        XCTAssertEqual(store.deletedItems.map(\.id), ["a"])
        XCTAssertGreaterThan(store.revision, revision)
    }

    // 5
    func testFaceAssignmentFromAnotherContext() async throws {
        let context = try makeContext()
        context.insert(MediaItem(id: "photo", captureDate: base))
        context.insert(FaceObservation(
            id: "face-1",
            mediaID: "photo",
            rect: Self.faceRect,
            embedding: Data(),
            cropData: Data([1]),
            quality: 0.8,
            clusterID: "pending-f"
        ))
        try context.save()
        let store = makeStore(context: context)
        let revision = store.revision
        XCTAssertEqual(store.faces.first?.personID, nil)

        let other = ModelContext(try XCTUnwrap(container))
        let faces = try other.fetch(FetchDescriptor<FaceObservation>())
        let face = try XCTUnwrap(faces.first { $0.id == "face-1" })
        face.personID = "person-1"
        try other.save()

        let arrived = await waitUntil(timeout: 3) { store.revision > revision }
        XCTAssertTrue(arrived, "the store never saw the face assignment")
        XCTAssertEqual(store.faces.first?.personID, "person-1")
    }

    func testFacesInAPhotoFollowInsertsDeletesAndOrderLeftToRight() async throws {
        let context = try makeContext()
        context.insert(MediaItem(id: "photo", captureDate: base))
        context.insert(MediaItem(id: "other", captureDate: base.addingTimeInterval(60)))
        let right: (x: Double, y: Double, w: Double, h: Double) = (x: 0.6, y: 0.1, w: 0.2, h: 0.2)
        let left: (x: Double, y: Double, w: Double, h: Double) = (x: 0.1, y: 0.1, w: 0.2, h: 0.2)
        context.insert(FaceObservation(id: "face-right", mediaID: "photo", rect: right, embedding: Data(), cropData: Data([1]), quality: 0.8, clusterID: "pending-r"))
        context.insert(FaceObservation(id: "face-left", mediaID: "photo", rect: left, embedding: Data(), cropData: Data([1]), quality: 0.8, clusterID: "pending-l"))
        context.insert(FaceObservation(id: "face-other", mediaID: "other", rect: left, embedding: Data(), cropData: Data([1]), quality: 0.8, clusterID: "pending-o"))
        try context.save()
        let store = makeStore(context: context)
        let ids: (String) -> [String] = { (photoID: String) -> [String] in
            store.faces(inPhoto: photoID).map { (face: FaceObservation) -> String in face.id }
        }
        XCTAssertEqual(ids("photo"), ["face-left", "face-right"])
        XCTAssertEqual(ids("other"), ["face-other"])
        XCTAssertEqual(ids("none"), [])

        // Another context adds a face in the middle and removes one.
        let other = ModelContext(try XCTUnwrap(container))
        let middle: (x: Double, y: Double, w: Double, h: Double) = (x: 0.35, y: 0.1, w: 0.2, h: 0.2)
        other.insert(FaceObservation(id: "face-middle", mediaID: "photo", rect: middle, embedding: Data(), cropData: Data([1]), quality: 0.8, clusterID: "pending-m"))
        let all: [FaceObservation] = try other.fetch(FetchDescriptor<FaceObservation>())
        let gone: FaceObservation = try XCTUnwrap(all.first { (face: FaceObservation) -> Bool in face.id == "face-right" })
        other.delete(gone)
        try other.save()

        let arrived: Bool = await waitUntil(timeout: 3) { ids("photo") == ["face-left", "face-middle"] }
        XCTAssertTrue(arrived, "the store never listed the photo's new faces")
        XCTAssertEqual(ids("other"), ["face-other"])
    }

    // 6
    func testIncrementalMatchesAFullFetch() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        // A synthetic place and a child place, so place-wide and per-photo
        // overrides have something to name during the walk.
        let place = Place(id: "place-1", name: "Synthetic Place One")
        let child = Place(id: "place-2", name: "Synthetic Place Two", parent: place)
        context.insert(place)
        context.insert(child)

        for index in 0..<50 {
            let step = Double(index)
            let seconds: TimeInterval = step * 3600
            let latitude: Double = 35 + step / 100
            let longitude: Double = 139 + step / 100
            let item = MediaItem(
                id: "photo-\(index)",
                captureDate: base.addingTimeInterval(seconds),
                latitude: latitude,
                longitude: longitude
            )
            item.isScreenshot = index % 7 == 0
            item.place = index % 3 == 0 ? place : child
            context.insert(item)
        }
        for index in 0..<30 {
            context.insert(FaceObservation(
                id: "face-\(index)",
                mediaID: "photo-\(index)",
                rect: Self.faceRect,
                embedding: Data(),
                cropData: Data([UInt8(index % 250)]),
                quality: 0.8,
                clusterID: "pending-\(index)"
            ))
        }
        try context.save()

        let store = makeStore(context: context)
        let second = ModelContext(container)

        // A fixed seed keeps a failure reproducible.
        var generator = SeededGenerator(seed: 0x5EED_1234)
        // Only ids cross contexts: a model belongs to the context that read it.
        var trashed: [String] = []
        var nextPhoto = 0
        var nextFace = 0

        /// Every live photo in a context.
        func livePhotos(in context: ModelContext) -> [MediaItem] {
            let descriptor = FetchDescriptor<MediaItem>()
            let all: [MediaItem] = (try? context.fetch(descriptor)) ?? []
            return all.filter { $0.deletedAt == nil }
        }

        for step in 0..<200 {
            let useMain = generator.nextInt(bound: 2) == 0
            let target = useMain ? context : second
            switch generator.nextInt(bound: 11) {
            case 0:
                let item = MediaItem(
                    id: "added-\(nextPhoto)",
                    captureDate: base.addingTimeInterval(Double(step) * 60),
                    latitude: 34,
                    longitude: 138
                )
                target.insert(item)
                nextPhoto += 1
            case 1:
                if let item = livePhotos(in: target).first {
                    item.deletedAt = base.addingTimeInterval(500 + Double(step))
                    trashed.append(item.id)
                }
            case 2:
                if let id = trashed.popLast() {
                    let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id })
                    let found: [MediaItem] = (try? target.fetch(descriptor)) ?? []
                    found.first?.deletedAt = nil
                }
            case 3:
                if let item = livePhotos(in: target).first {
                    item.isScreenshot.toggle()
                }
            case 4:
                if let item = livePhotos(in: target).first {
                    item.captureDate = base.addingTimeInterval(Double(step) * 120)
                }
            case 5:
                let face = FaceObservation(
                    id: "face-new-\(nextFace)",
                    mediaID: "photo-0",
                    rect: Self.otherFaceRect,
                    embedding: Data(),
                    cropData: Data([7]),
                    quality: 0.5,
                    clusterID: "pending-new-\(nextFace)"
                )
                target.insert(face)
                nextFace += 1
            case 6:
                let descriptor = FetchDescriptor<FaceObservation>()
                let faces: [FaceObservation] = (try? target.fetch(descriptor)) ?? []
                if let face = faces.first(where: { $0.personID == nil }) {
                    face.personID = "person-\(step % 3)"
                } else if let face = faces.first {
                    target.delete(face)
                }
            case 7:
                // Star or unstar through the photo's own API, so the same
                // save also lists a Favorite row.
                if let item = livePhotos(in: target).first {
                    item.setFavorite(!item.isFavorite, context: target)
                }
            case 8:
                // A place-wide rename: `Place.correctedName` changes.
                let descriptor = FetchDescriptor<Place>()
                let places: [Place] = (try? target.fetch(descriptor)) ?? []
                if let named = places.first(where: { $0.id == "place-1" }) {
                    let rename = "Synthetic Place Rename \(step)"
                    if let existing = named.localNameOverride {
                        existing.nameOverride = rename
                        existing.updatedAt = base.addingTimeInterval(Double(step) * 30)
                    } else {
                        let override = PlaceOverride(placeID: named.id, nameOverride: rename, place: named)
                        target.insert(override)
                    }
                }
            case 9:
                // A photo's own place name, on that photo only.
                if let item = livePhotos(in: target).first {
                    let rename = "Synthetic Photo Rename \(step)"
                    if let existing = item.localPlaceOverride {
                        existing.nameOverride = rename
                    } else {
                        let override = PlaceOverride(mediaID: item.id, nameOverride: rename, mediaItem: item)
                        target.insert(override)
                    }
                }
            default:
                // A hard delete: the row is gone, not trashed.
                let photos = livePhotos(in: target)
                if photos.count > 20, let doomed = photos.last {
                    target.delete(doomed)
                }
            }
            // A save that throws must fail the test: a silent failure would
            // leave changes the store never saw.
            XCTAssertNoThrow(try target.save(), "save at step \(step) failed")
            if step % 5 == 0 { await Task.yield() }
        }

        // Let applying settle: at most 10 s, but done once 600 ms pass with
        // no applied batch.
        var lastCount = -1
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if store.refreshCount != lastCount {
                lastCount = store.refreshCount
                stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) >= 0.6 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let fresh = LibraryStore()
        fresh.start(context: context)

        // The main context hands back the very objects the store holds, so
        // values are compared against a new context that reads them fresh.
        let reference = ModelContext(container)

        let referenceDescriptor = FetchDescriptor<MediaItem>()
        let referencePhotos: [MediaItem] = (try? reference.fetch(referenceDescriptor)) ?? []
        var expectedByID: [String: MediaItem] = [:]
        for photo in referencePhotos { expectedByID[photo.id] = photo }
        var storedByID: [String: MediaItem] = [:]
        for photo in store.items + store.deletedItems { storedByID[photo.id] = photo }
        XCTAssertEqual(Set(storedByID.keys), Set(expectedByID.keys), "photo ids differ")
        for (id, expected) in expectedByID {
            guard let actual = storedByID[id] else { continue }
            XCTAssertEqual(actual.captureDate, expected.captureDate, "captureDate of \(id)")
            XCTAssertEqual(actual.deletedAt, expected.deletedAt, "deletedAt of \(id)")
            XCTAssertEqual(actual.isScreenshot, expected.isScreenshot, "isScreenshot of \(id)")
            XCTAssertEqual(actual.updatedAt, expected.updatedAt, "updatedAt of \(id)")
        }

        let facesDescriptor = FetchDescriptor<FaceObservation>()
        let referenceFaces: [FaceObservation] = (try? reference.fetch(facesDescriptor)) ?? []
        var personByFaceID: [String: String?] = [:]
        for face in referenceFaces { personByFaceID[face.id] = face.personID }
        XCTAssertEqual(Set(store.faces.map(\.id)), Set(personByFaceID.keys), "face ids differ")
        for face in store.faces {
            XCTAssertEqual(face.personID, personByFaceID[face.id], "personID of \(face.id)")
        }

        let placesDescriptor = FetchDescriptor<Place>()
        let referencePlaces: [Place] = (try? reference.fetch(placesDescriptor)) ?? []
        var nameByPlaceID: [String: String?] = [:]
        for place in referencePlaces { nameByPlaceID[place.id] = PlaceDisplayName.resolvedName(of: place) }
        XCTAssertEqual(Set(store.places.map(\.id)), Set(nameByPlaceID.keys), "place ids differ")
        for place in store.places {
            let expectedName = nameByPlaceID[place.id] ?? nil
            XCTAssertEqual(PlaceDisplayName.resolvedName(of: place), expectedName, "display name of \(place.id)")
        }

        // The signature must match as well. `revision` itself cannot be
        // compared across two stores: each counts its own bumps.
        XCTAssertEqual(store.measures, fresh.measures, "the walked store and a fresh fetch disagree")
        XCTAssertEqual(store.items.count, store.regularItems.count + store.screenshotItems.count)
        XCTAssertEqual(Set(store.items.map(\.id)), Set(store.itemsByID.keys))
    }

    // 7
    // A favorite used to bump `revision`, which regrouped the whole library.
    // It now moves `favoriteRevision` only; see the favorite tests at the end.
    func testFavoriteBumpsOnlyTheFavoriteRevision() async throws {
        let context = try makeContext()
        let item = MediaItem(id: "a", captureDate: base)
        context.insert(item)
        try context.save()
        let store = makeStore(context: context)
        let revision: Int = store.revision
        let favoriteRevision: Int = store.favoriteRevision

        store.itemsByID["a"]?.setFavorite(true, context: context)
        try context.save()

        var bumped = false
        for _ in 0..<20 {
            await Task.yield()
            if store.favoriteRevision > favoriteRevision { bumped = true; break }
        }
        XCTAssertTrue(bumped, "a favorite change must bump the favorite revision")
        XCTAssertEqual(store.revision, revision, "a favorite must not regroup the library")
    }

    // 8
    func testTwoPhotosWithTheSameStringIDBothStay() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let first = MediaItem(id: "same", captureDate: base.addingTimeInterval(1), title: "First")
        let second = MediaItem(id: "same", captureDate: base.addingTimeInterval(2), title: "Second")
        context.insert(first)
        context.insert(second)
        try context.save()

        let store = makeStore(context: context)
        XCTAssertEqual(store.items.count, 2, "two rows, even with one string id")

        // Another context edits both rows in one save.
        let other = ModelContext(container)
        let descriptor = FetchDescriptor<MediaItem>()
        let photos: [MediaItem] = try other.fetch(descriptor)
        XCTAssertEqual(photos.count, 2)
        for photo in photos {
            photo.title = "Edited " + photo.title
        }
        try other.save()

        let appliedBoth = await waitUntil(timeout: 3) {
            store.items.count == 2 && store.items.allSatisfy { $0.title.hasPrefix("Edited") }
        }
        XCTAssertTrue(appliedBoth, "the store did not apply both edits")
        XCTAssertEqual(store.items.count, 2, "both rows must stay")
        let titles = Set(store.items.map(\.title))
        XCTAssertEqual(titles, ["Edited First", "Edited Second"])
    }

    // 9
    func testFavoriteSavedForAPhotoHardDeletedInTheSameBatch() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        context.insert(MediaItem(id: "doomed", captureDate: base))
        try context.save()

        let store = makeStore(context: context)
        let refreshes = store.refreshCount
        XCTAssertEqual(store.items.count, 1)

        // One save: a favorite for the photo, then the photo itself deleted.
        let other = ModelContext(container)
        let descriptor = FetchDescriptor<MediaItem>()
        let remote = try XCTUnwrap(try other.fetch(descriptor).first)
        remote.setFavorite(true, context: other)
        other.delete(remote)
        try other.save()

        let applied = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the batch")
        XCTAssertTrue(store.items.isEmpty, "the deleted photo came back")
        XCTAssertTrue(store.deletedItems.isEmpty, "the deleted photo came back")
        XCTAssertNil(store.itemsByID["doomed"])
    }

    // 10
    func testRowsAnotherContextInsertedArriveInChunkedFetches() async throws {
        let context: ModelContext = try makeContext()
        context.insert(MediaItem(id: "photo-old", captureDate: base))
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        let fetchedBefore: Int = LibraryStore.newModelsFetched

        // An import's context: 300 photos and a face in each, more than one
        // fetch chunk of each.
        let other = ModelContext(try XCTUnwrap(container))
        for index in 0..<300 {
            let photoID: String = "photo-\(index)"
            other.insert(MediaItem(id: photoID, captureDate: base.addingTimeInterval(Double(index + 1) * 60)))
            other.insert(FaceObservation(
                id: "face-\(index)",
                mediaID: photoID,
                rect: Self.faceRect,
                embedding: Data(),
                cropData: Data([1]),
                quality: 0.5,
                clusterID: "pending-\(index % 7)"
            ))
        }
        try other.save()

        let arrived: Bool = await waitUntil(timeout: 5) { store.items.count == 301 && store.faces.count == 300 }
        XCTAssertTrue(arrived, "the store never listed the new rows")
        // No new row is read one by one: the photos come from a chunked
        // fetch, and the faces (a batch of 64 or more, #503) from the records
        // the sliced apply read off the main thread first.
        XCTAssertEqual(LibraryStore.newModelsFetched - fetchedBefore, 300, "every new photo should come from a chunked fetch")
        XCTAssertEqual(store.facesFromPreloadedRecords, 300, "every new face should come from the records read off the main thread")
        let last: MediaItem? = store.items.last
        XCTAssertEqual(last?.id, "photo-299")
        let clusters: Set<String> = Set(store.faces.compactMap { (face: FaceObservation) -> String? in face.clusterID })
        XCTAssertEqual(clusters.count, 7)
    }

    func testFiftyFaceInsertAppliesWithoutAFullFetch() async throws {
        let context = try makeContext()
        for index in 0..<2_000 {
            let crop = Data([UInt8(index % 250)])
            let cluster = "pending-\(index % 40)"
            context.insert(FaceObservation(
                id: "face-\(index)",
                mediaID: "photo-\(index)",
                rect: Self.faceRect,
                embedding: Data(),
                cropData: crop,
                quality: 0.8,
                clusterID: cluster
            ))
        }
        try context.save()
        let store = makeStore(context: context)
        XCTAssertEqual(store.faces.count, 2_000)
        let fullFetches: Int = store.fullFetchCount

        // A person's context saves 50 new faces; the store applies that batch
        // on the next main-actor turn, without fetching all 2,000 again.
        for index in 2_000..<2_050 {
            context.insert(FaceObservation(
                id: "face-\(index)",
                mediaID: "photo-\(index)",
                rect: Self.otherFaceRect,
                embedding: Data(),
                cropData: Data([3]),
                quality: 0.7,
                clusterID: "pending-new"
            ))
        }
        // Timed from the save: the save and the applied batch, not the inserts.
        let start = Date()
        try context.save()

        var arrived = false
        for _ in 0..<4_000 {
            await Task.yield()
            if store.faces.count == 2_050 {
                arrived = true
                break
            }
        }
        let elapsed: TimeInterval = Date().timeIntervalSince(start)
        XCTAssertTrue(arrived, "the store never saw the 50 faces")
        XCTAssertEqual(store.fullFetchCount, fullFetches, "50 new faces must not fetch the whole library")
        // The GitHub Mac measured 51 ms for the save plus the applied batch
        // (Debug, 2026-11-01); the bound is twice that.
        XCTAssertLessThan(elapsed, 0.1, "one applied batch of 50 faces took \(elapsed * 1_000) ms")
    }

    // MARK: - Favorites do not regroup the library

    /// Twenty photos, one store started on them, and the revision it began at.
    private func makeTwentyPhotoStore() throws -> (context: ModelContext, store: LibraryStore, first: MediaItem) {
        let context = try makeContext()
        var photos: [MediaItem] = []
        photos.reserveCapacity(20)
        for index in 0..<20 {
            let step: Double = Double(index)
            let seconds: TimeInterval = step * 60
            let photo = MediaItem(id: "photo-\(index)", captureDate: base.addingTimeInterval(seconds))
            context.insert(photo)
            photos.append(photo)
        }
        try context.save()
        let store = makeStore(context: context)
        let first: MediaItem = try XCTUnwrap(photos.first)
        return (context, store, first)
    }

    // Favorite alone: only the favorite revision moves.
    func testFavoriteAloneBumpsOnlyTheFavoriteRevision() async throws {
        let setup = try makeTwentyPhotoStore()
        let context: ModelContext = setup.context
        let store: LibraryStore = setup.store
        let photo: MediaItem = setup.first
        let revision: Int = store.revision
        let favoriteRevision: Int = store.favoriteRevision
        let refreshes: Int = store.refreshCount

        photo.setFavorite(true, context: context)
        try context.save()

        let applied = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the favorite save")
        XCTAssertEqual(store.favoriteRevision, favoriteRevision + 1)
        XCTAssertEqual(store.revision, revision, "a favorite alone must not regroup the library")
        XCTAssertEqual(store.refreshCount, refreshes + 1)
    }

    // Favorite from another context: the same, after the settle delay.
    func testFavoriteFromAnotherContextBumpsOnlyTheFavoriteRevision() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        for index in 0..<20 {
            let step: Double = Double(index)
            let seconds: TimeInterval = step * 60
            context.insert(MediaItem(id: "photo-\(index)", captureDate: base.addingTimeInterval(seconds)))
        }
        try context.save()
        let store = makeStore(context: context)
        let revision: Int = store.revision
        let favoriteRevision: Int = store.favoriteRevision
        let refreshes: Int = store.refreshCount

        let other = ModelContext(container)
        let descriptor = FetchDescriptor<MediaItem>()
        let photos: [MediaItem] = try other.fetch(descriptor)
        let photo: MediaItem = try XCTUnwrap(photos.first(where: { $0.id == "photo-0" }))
        photo.setFavorite(true, context: other)
        try other.save()

        let applied = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the other context's favorite")
        XCTAssertEqual(store.favoriteRevision, favoriteRevision + 1)
        XCTAssertEqual(store.revision, revision, "a favorite alone must not regroup the library")
        XCTAssertEqual(store.refreshCount, refreshes + 1)
    }

    // Favorite plus a date change in one save: both revisions move.
    func testFavoriteWithADateChangeMovesBothRevisions() async throws {
        let setup = try makeTwentyPhotoStore()
        let context: ModelContext = setup.context
        let store: LibraryStore = setup.store
        let photo: MediaItem = setup.first
        let revision: Int = store.revision
        let favoriteRevision: Int = store.favoriteRevision
        let refreshes: Int = store.refreshCount

        photo.setFavorite(true, context: context)
        photo.captureDate = base.addingTimeInterval(-3600)
        try context.save()

        let applied = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the save")
        XCTAssertGreaterThan(store.favoriteRevision, favoriteRevision)
        XCTAssertGreaterThan(store.revision, revision, "a moved photo still regroups the library")
    }

    // A date change alone: only the revision moves.
    func testDateChangeAloneBumpsOnlyTheRevision() async throws {
        let setup = try makeTwentyPhotoStore()
        let context: ModelContext = setup.context
        let store: LibraryStore = setup.store
        let photo: MediaItem = setup.first
        let revision: Int = store.revision
        let favoriteRevision: Int = store.favoriteRevision
        let refreshes: Int = store.refreshCount

        photo.captureDate = base.addingTimeInterval(-3600)
        try context.save()

        let applied = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the date change")
        XCTAssertGreaterThan(store.revision, revision)
        XCTAssertEqual(store.favoriteRevision, favoriteRevision, "no favorite row, no favorite bump")
    }

    // After a favorite batch, a full fetch leaves `revision` alone.
    func testFullFetchAfterAFavoriteLeavesRevisionAlone() async throws {
        let setup = try makeTwentyPhotoStore()
        let context: ModelContext = setup.context
        let store: LibraryStore = setup.store
        let photo: MediaItem = setup.first
        let revision: Int = store.revision
        let favoriteRevision: Int = store.favoriteRevision
        let refreshes: Int = store.refreshCount

        photo.setFavorite(true, context: context)
        try context.save()

        let applied = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the favorite save")
        XCTAssertEqual(store.favoriteRevision, favoriteRevision + 1)
        XCTAssertEqual(store.revision, revision)

        store.refreshNow()
        XCTAssertEqual(store.revision, revision, "a full fetch after a favorite changes nothing pages group by")
        XCTAssertEqual(store.favoriteRevision, favoriteRevision + 2, "a full fetch tells favorite readers to look again")

        let fresh = LibraryStore()
        fresh.start(context: context)
        XCTAssertEqual(store.measures, fresh.measures, "the applied batch left the store in a state a fresh fetch disagrees with")
    }

    // MARK: - Sliced application of a big known batch

    // 11
    func testBigKnownBatchAppliesInSlicesWithOneRebuild() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let store = makeStore(context: context)
        let fullFetches: Int = store.fullFetchCount
        let refreshes: Int = store.refreshCount
        let revision: Int = store.revision

        // One save of 6,000 photos: more than `maximumBatchSize`, but every
        // identifier is known, so it is applied in slices instead of fetched.
        let other = ModelContext(container)
        for index in 0..<6_000 {
            let date: Date = base.addingTimeInterval(Double(index))
            let item = MediaItem(id: "bulk-\(index)", captureDate: date)
            other.insert(item)
        }
        try other.save()

        let arrived = await waitUntil(timeout: 30) { store.items.count == 6_000 }
        XCTAssertTrue(arrived, "the store never applied the sliced batch; items count is \(store.items.count)")
        XCTAssertEqual(store.fullFetchCount, fullFetches, "a known big batch must not fetch the whole library")
        XCTAssertEqual(store.refreshCount, refreshes + 1, "the slices are applied as one batch")
        XCTAssertEqual(store.revision, revision + 1, "the lists and revision are rebuilt once, after the last slice")

        // The sliced apply must end in the same order a full fetch gives.
        let fresh = LibraryStore()
        fresh.start(context: context)
        let expected: [String] = fresh.items.map(\.id)
        let actual: [String] = store.items.map(\.id)
        XCTAssertEqual(actual.count, 6_000)
        XCTAssertEqual(actual, expected, "the sliced apply and a full fetch disagree on the order")
    }

    // 12
    func testPhotoDeletedWhileSlicingNeverComesBack() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let store = makeStore(context: context)

        let other = ModelContext(container)
        for index in 0..<6_000 {
            let date: Date = base.addingTimeInterval(Double(index))
            let item = MediaItem(id: "sliced-\(index)", captureDate: date)
            other.insert(item)
        }
        try other.save()

        // Wait until slicing is under way: the store already knows some of the
        // new rows, but its public list is still the one from before.
        var slicing = false
        let started = Date()
        while Date().timeIntervalSince(started) < 15 {
            let known: Int = store.measures.itemCount
            if known > 0 && known < 6_000 {
                slicing = true
                break
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(slicing, "slicing never started; items count is \(store.items.count)")

        // Another save hard-deletes one of the photos while the slices run.
        let doomedID = "sliced-5999"
        let deleting = ModelContext(container)
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == doomedID })
        let found: [MediaItem] = try deleting.fetch(descriptor)
        let doomed = try XCTUnwrap(found.first, "the photo to delete was not found")
        deleting.delete(doomed)
        try deleting.save()

        // The deletion is a second batch, applied after the last slice; its
        // settle delay is 250 ms, so wait for the result rather than guess it.
        let settled = await waitUntil(timeout: 30) {
            store.items.count == 5_999 && store.itemsByID[doomedID] == nil
        }
        XCTAssertTrue(settled, "the deleted photo is still listed; items count is \(store.items.count)")
        XCTAssertEqual(store.items.count, 5_999)
        XCTAssertFalse(store.items.contains { $0.id == doomedID }, "the deleted photo came back")
        XCTAssertNil(store.itemsByID[doomedID], "the deleted photo came back")
        XCTAssertTrue(store.deletedItems.isEmpty, "a hard-deleted photo is not in Recently Deleted")
    }

    // 13
    // Bigger than `maximumBatchSize`, so it is applied in slices; still one
    // refresh and one revision for the whole batch.
    func testKnownBatchOfFourThousandAppliesAsOneBatch() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let store = makeStore(context: context)
        let fullFetches: Int = store.fullFetchCount
        let refreshes: Int = store.refreshCount
        let revision: Int = store.revision

        let other = ModelContext(container)
        for index in 0..<4_000 {
            let date: Date = base.addingTimeInterval(Double(index))
            let item = MediaItem(id: "small-\(index)", captureDate: date)
            other.insert(item)
        }
        try other.save()

        let arrived = await waitUntil(timeout: 30) { store.items.count == 4_000 }
        XCTAssertTrue(arrived, "the store never applied the batch; items count is \(store.items.count)")
        XCTAssertEqual(store.refreshCount, refreshes + 1, "the slices of one batch count as one refresh")
        XCTAssertEqual(store.fullFetchCount, fullFetches)
        XCTAssertEqual(store.revision, revision + 1)
    }

    // 14
    // A big batch is applied slice by slice, and only the last slice reaches
    // `appliedRevisionRule`. The favorite flags must therefore travel with the
    // slices: a `Favorite` row in an earlier slice still bumps
    // `favoriteRevision`, and its presence must never hide the new photos.
    func testBigBatchWithAFavoriteBumpsFavoriteRevisionOnce() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let store = makeStore(context: context)
        let fullFetches: Int = store.fullFetchCount
        let revision: Int = store.revision
        let favoriteRevision: Int = store.favoriteRevision
        XCTAssertEqual(revision, 1)

        // One background save: 6,000 photos and one Favorite for `bulk-0`.
        // More than `maximumBatchSize`, so it is applied in slices, and only
        // the last slice reaches the revision rule. The Favorite's row may
        // land in any slice, so its flag must travel with the slices.
        let other = ModelContext(container)
        let first: MediaItem = MediaItem(id: "bulk-0", captureDate: base)
        other.insert(first)
        first.setFavorite(true, context: other)
        for index in 1..<6_000 {
            let date: Date = base.addingTimeInterval(Double(index))
            let item: MediaItem = MediaItem(id: "bulk-\(index)", captureDate: date)
            other.insert(item)
        }
        try other.save()

        let arrived: Bool = await waitUntil(timeout: 30) { () -> Bool in
            store.items.count == 6_000 && store.favoriteRevision > favoriteRevision
        }
        XCTAssertTrue(arrived, "the store never applied the sliced batch; items count is \(store.items.count)")
        // The whole batch carries exactly one Favorite row, so one bump.
        XCTAssertEqual(store.favoriteRevision, favoriteRevision + 1, "a favorite in an earlier slice must still bump the favorite revision")
        // Every photo is new, so the batch regroups every page exactly once.
        XCTAssertEqual(store.revision, revision + 1, "new photos must move the revision")
        XCTAssertEqual(store.fullFetchCount, fullFetches, "a known big batch must not fetch the whole library")
    }

    // MARK: - Rows the store knows are read again by row, not by string id

    // `MediaItem.id`, `FaceObservation.id` and `Place.id` have no index, so a
    // query by string id reads the whole table: at 50,000 photos that was the
    // longest part of the freeze after an import. Rows the store already
    // lists are fetched by persistent id instead, with the values just saved.
    func testKnownRowsAnotherContextChangedAreReadByRowWithTheirNewValues() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let place = Place(id: "place-1", name: "Synthetic Place")
        context.insert(place)
        for index in 0..<300 {
            let photoID: String = "photo-\(index)"
            let item = MediaItem(id: photoID, captureDate: base.addingTimeInterval(Double(index) * 60), latitude: 0.1, longitude: 0.1)
            context.insert(item)
            context.insert(FaceObservation(
                id: "face-\(index)",
                mediaID: photoID,
                rect: Self.faceRect,
                embedding: Data(),
                cropData: Data([1]),
                quality: 0.5,
                clusterID: "pending-a"
            ))
        }
        try context.save()
        let store = makeStore(context: context)
        let stringFetchesBefore: Int = store.stringIDFetches
        let placeRevision: Int = store.placeRevision

        // Another context moves every photo, renames every face's cluster
        // and renames the place: all rows the store already holds.
        let other = ModelContext(container)
        let photos: [MediaItem] = try other.fetch(FetchDescriptor<MediaItem>())
        for photo in photos { photo.latitude = 0.2 }
        let faces: [FaceObservation] = try other.fetch(FetchDescriptor<FaceObservation>())
        for face in faces { face.clusterID = "pending-b" }
        let places: [Place] = try other.fetch(FetchDescriptor<Place>())
        for found in places { found.name = "Synthetic Place Renamed" }
        try other.save()

        let applied: Bool = await waitUntil(timeout: 10) { () -> Bool in
            store.items.allSatisfy { (item: MediaItem) -> Bool in item.latitude == 0.2 }
                && store.faces.allSatisfy { (face: FaceObservation) -> Bool in face.clusterID == "pending-b" }
                && store.placeRevision != placeRevision
        }
        XCTAssertTrue(applied, "the store did not show the values the other context saved")
        XCTAssertEqual(store.items.count, 300)
        XCTAssertEqual(store.faces.count, 300)
        XCTAssertEqual(store.places.first?.name, "Synthetic Place Renamed")
        XCTAssertEqual(store.stringIDFetches - stringFetchesBefore, 0, "known rows must not be looked up by string id")
        // And the result is the one a fresh fetch gives.
        let fresh = LibraryStore()
        fresh.start(context: context)
        XCTAssertEqual(store.measures, fresh.measures)
    }

    // A favorite saved in a later slice than its photo (a big import with
    // many favorites) finds the photo by the persistent id the store
    // recorded: no query by string id per favorite.
    func testFavoritesInABigBatchFindTheirPhotosWithoutAStringQuery() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let store = makeStore(context: context)
        let stringFetchesBefore: Int = store.stringIDFetches
        let favoriteRevision: Int = store.favoriteRevision

        // One save: 1,200 photos, 600 of them favorites. More than
        // `maximumBatchSize`, so it is applied in slices.
        let other = ModelContext(container)
        for index in 0..<1_200 {
            let item = MediaItem(id: "fav-\(index)", captureDate: base.addingTimeInterval(Double(index)))
            other.insert(item)
            if index % 2 == 0 { item.setFavorite(true, context: other) }
        }
        try other.save()

        let arrived: Bool = await waitUntil(timeout: 30) { () -> Bool in
            store.items.count == 1_200 && store.favoriteRevision > favoriteRevision
        }
        XCTAssertTrue(arrived, "the store never applied the batch; items count is \(store.items.count)")
        XCTAssertEqual(store.stringIDFetches - stringFetchesBefore, 0, "a favorite must find its photo without a query by string id")
        let fresh = LibraryStore()
        fresh.start(context: context)
        XCTAssertEqual(store.measures, fresh.measures)
    }

    // A save that only deletes more than `maximumBatchSize` photos is applied
    // in slices like any other big batch, and leaves the store as a fresh
    // fetch would.
    func testABigBatchOfDeletionsAloneLeavesTheStoreAsAFreshFetch() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let count: Int = LibraryStore.maximumBatchSize + 300
        for index in 0..<count {
            context.insert(MediaItem(id: "gone-\(index)", captureDate: base.addingTimeInterval(Double(index))))
        }
        context.insert(MediaItem(id: "kept", captureDate: base.addingTimeInterval(-10)))
        try context.save()
        let store = makeStore(context: context)
        XCTAssertEqual(store.items.count, count + 1)

        let other = ModelContext(container)
        let doomed: [MediaItem] = try other.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id != "kept" }))
        for item in doomed { other.delete(item) }
        try other.save()

        let applied: Bool = await waitUntil(timeout: 30) { () -> Bool in store.items.count == 1 }
        XCTAssertTrue(applied, "the deletions never arrived; items count is \(store.items.count)")
        XCTAssertEqual(store.items.first?.id, "kept")
        let fresh = LibraryStore()
        fresh.start(context: context)
        XCTAssertEqual(store.measures, fresh.measures)
    }

    // A favorite saved for a photo removed by an earlier save must not bring
    // the photo back: its string id no longer names a row the store knows.
    func testAFavoriteNamingARemovedPhotoDoesNotBringItBack() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        context.insert(MediaItem(id: "removed", captureDate: base))
        context.insert(MediaItem(id: "stays", captureDate: base.addingTimeInterval(60)))
        try context.save()
        let store = makeStore(context: context)
        XCTAssertEqual(store.items.count, 2)

        let other = ModelContext(container)
        let removed: [MediaItem] = try other.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "removed" }))
        for item in removed { other.delete(item) }
        try other.save()
        let gone: Bool = await waitUntil(timeout: 15) { () -> Bool in store.items.count == 1 }
        XCTAssertTrue(gone, "the removal never arrived")

        let favoriteRevision: Int = store.favoriteRevision
        other.insert(Favorite(mediaID: "removed", isFavorite: true))
        try other.save()
        let arrived: Bool = await waitUntil(timeout: 15) { () -> Bool in store.favoriteRevision != favoriteRevision }
        XCTAssertTrue(arrived, "the favorite never arrived")
        XCTAssertEqual(store.items.map { (item: MediaItem) -> String in item.id }, ["stays"])
        let fresh = LibraryStore()
        fresh.start(context: context)
        XCTAssertEqual(store.measures, fresh.measures)
    }

    // A face scan's save of a few thousand rows is applied in slices too, so
    // it never holds the main thread for one long stretch; still one refresh.
    func testAFewThousandFaceUpdatesApplyInSlicesAsOneBatch() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        for index in 0..<2_000 {
            context.insert(FaceObservation(
                id: "face-\(index)",
                mediaID: "photo-\(index % 500)",
                rect: Self.faceRect,
                embedding: Data(),
                cropData: Data([1]),
                quality: 0.5,
                clusterID: "pending-a"
            ))
        }
        try context.save()
        let store = makeStore(context: context)
        let refreshes: Int = store.refreshCount

        let other = ModelContext(container)
        let faces: [FaceObservation] = try other.fetch(FetchDescriptor<FaceObservation>())
        for face in faces { face.clusterID = "person-1" }
        try other.save()

        let applied: Bool = await waitUntil(timeout: 15) { () -> Bool in
            store.faces.allSatisfy { (face: FaceObservation) -> Bool in face.clusterID == "person-1" }
        }
        XCTAssertTrue(applied, "the face updates never arrived")
        XCTAssertEqual(store.refreshCount, refreshes + 1, "the slices of one batch count as one refresh")
        let fresh = LibraryStore()
        fresh.start(context: context)
        XCTAssertEqual(store.measures, fresh.measures)
    }

    // MARK: - A place-only save moves only the place revision

    // A rename of a place nobody's photos changed moves `placeRevision` alone.
    func testPlaceRenameMovesOnlyThePlaceRevision() async throws {
        let context: ModelContext = try makeContext()
        let place: Place = Place(id: "place-1", name: "Synthetic Place One")
        context.insert(place)
        let first: MediaItem = MediaItem(
            id: "photo-a",
            captureDate: base.addingTimeInterval(60),
            latitude: 0.5,
            longitude: 0.5
        )
        let second: MediaItem = MediaItem(
            id: "photo-b",
            captureDate: base.addingTimeInterval(120),
            latitude: 0.5,
            longitude: 0.5
        )
        first.place = place
        second.place = place
        context.insert(first)
        context.insert(second)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        let revision: Int = store.revision
        let placeRevision: Int = store.placeRevision
        let photoFaceRevision: Int = store.photoFaceRevision

        place.name = "Synthetic Place Renamed"
        try context.save()

        let moved: Bool = await waitUntil(timeout: 3) { store.revision > revision }
        XCTAssertTrue(moved, "the store never applied the place rename")
        XCTAssertGreaterThan(store.placeRevision, placeRevision, "a renamed place moves the place revision")
        XCTAssertEqual(
            store.photoFaceRevision,
            photoFaceRevision,
            "a place-only save leaves the photo and face revision alone"
        )
    }

    // A date change alone moves `photoFaceRevision` and not `placeRevision`.
    func testPhotoDateChangeMovesOnlyThePhotoFaceRevision() async throws {
        let setup = try makeTwentyPhotoStore()
        let context: ModelContext = setup.context
        let store: LibraryStore = setup.store
        let photo: MediaItem = setup.first
        let photoFaceRevision: Int = store.photoFaceRevision
        let placeRevision: Int = store.placeRevision
        let refreshes: Int = store.refreshCount

        photo.captureDate = base.addingTimeInterval(-3600)
        try context.save()

        let applied: Bool = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the date change")
        XCTAssertGreaterThan(
            store.photoFaceRevision,
            photoFaceRevision,
            "a moved photo still regroups the library"
        )
        XCTAssertEqual(store.placeRevision, placeRevision, "a photo save leaves the place revision alone")
    }

    // An import that claims a synced photo gives it a source and a title, and
    // may leave `updatedAt` alone: open pages still have to hear of it.
    func testPhotoSourceChangeWithoutAChangeTimeMovesThePhotoFaceRevision() async throws {
        let setup = try makeTwentyPhotoStore()
        let context: ModelContext = setup.context
        let store: LibraryStore = setup.store
        let photo: MediaItem = setup.first
        let photoFaceRevision: Int = store.photoFaceRevision
        let refreshes: Int = store.refreshCount

        photo.sourceRaw = SyncModelCoding.sharedSourceRaw
        try context.save()

        let applied: Bool = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the source change")
        XCTAssertGreaterThan(store.photoFaceRevision, photoFaceRevision, "a claimed photo is shown again")
    }

    // MARK: - Timeline and Chapters follow the photo-and-place revision

    // A face assignment moves `revision` and `photoFaceRevision`, but not the
    // revision Timeline and Chapters keys on: neither page reads faces.
    func testFaceOnlySaveLeavesThePhotoPlaceRevision() async throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(id: "photo", captureDate: base)
        context.insert(photo)
        let face: FaceObservation = FaceObservation(
            id: "face-1",
            mediaID: "photo",
            rect: Self.faceRect,
            embedding: Data(),
            cropData: Data([1]),
            quality: 0.8,
            clusterID: "pending-f"
        )
        context.insert(face)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        let revision: Int = store.revision
        let photoFaceRevision: Int = store.photoFaceRevision
        let photoPlaceRevision: Int = store.photoPlaceRevision

        let other: ModelContext = ModelContext(try XCTUnwrap(container))
        let faces: [FaceObservation] = try other.fetch(FetchDescriptor<FaceObservation>())
        let stored: FaceObservation = try XCTUnwrap(faces.first { $0.id == "face-1" })
        stored.personID = "person-1"
        try other.save()

        let arrived: Bool = await waitUntil(timeout: 3) { store.revision > revision }
        XCTAssertTrue(arrived, "the store never saw the face assignment")
        XCTAssertGreaterThan(store.revision, revision, "a face change still moves the revision")
        XCTAssertGreaterThan(
            store.photoFaceRevision,
            photoFaceRevision,
            "a face change moves the photo and face revision"
        )
        XCTAssertEqual(
            store.photoPlaceRevision,
            photoPlaceRevision,
            "a face-only save leaves the photo and place revision alone"
        )
    }

    // A renamed place moves the revision Timeline and Chapters key on.
    func testPlaceRenameMovesThePhotoPlaceRevision() async throws {
        let context: ModelContext = try makeContext()
        let place: Place = Place(id: "place-1", name: "Synthetic Place One")
        context.insert(place)
        let photo: MediaItem = MediaItem(
            id: "photo-a",
            captureDate: base.addingTimeInterval(60),
            latitude: 0.5,
            longitude: 0.5
        )
        photo.place = place
        context.insert(photo)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        let revision: Int = store.revision
        let photoPlaceRevision: Int = store.photoPlaceRevision

        place.name = "Synthetic Place Renamed"
        try context.save()

        let moved: Bool = await waitUntil(timeout: 3) { store.revision > revision }
        XCTAssertTrue(moved, "the store never applied the place rename")
        XCTAssertGreaterThan(
            store.photoPlaceRevision,
            photoPlaceRevision,
            "a renamed place moves the photo and place revision"
        )
    }

    // A moved photo moves the revision Timeline and Chapters key on.
    func testPhotoDateChangeMovesThePhotoPlaceRevision() async throws {
        let setup = try makeTwentyPhotoStore()
        let context: ModelContext = setup.context
        let store: LibraryStore = setup.store
        let photo: MediaItem = setup.first
        let photoPlaceRevision: Int = store.photoPlaceRevision
        let refreshes: Int = store.refreshCount

        photo.captureDate = base.addingTimeInterval(-3600)
        try context.save()

        let applied: Bool = await waitUntil(timeout: 3) { store.refreshCount > refreshes }
        XCTAssertTrue(applied, "the store never applied the date change")
        XCTAssertGreaterThan(
            store.photoPlaceRevision,
            photoPlaceRevision,
            "a moved photo moves the photo and place revision"
        )
    }

    // The first fetch has no previous measures, so both new revisions move.
    func testFirstFetchMovesBothNewRevisions() throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(id: "photo-first", captureDate: base)
        context.insert(photo)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        XCTAssertGreaterThan(store.photoFaceRevision, 0, "the first fetch moves the photo and face revision")
        XCTAssertGreaterThan(store.placeRevision, 0, "the first fetch moves the place revision")
    }

    // MARK: - A place-only save refreshes just the changed places

    // A rename of a place the store already lists fetches that place by id,
    // not the whole list of a few thousand places.
    func testPlaceRenameRefreshesOnlyThatPlace() async throws {
        let context: ModelContext = try makeContext()
        let place: Place = Place(id: "place-1", name: "Synthetic Place One")
        let other: Place = Place(id: "place-2", name: "Synthetic Place Two")
        context.insert(place)
        context.insert(other)
        let first: MediaItem = MediaItem(
            id: "photo-a",
            captureDate: base.addingTimeInterval(60),
            latitude: 0.5,
            longitude: 0.5
        )
        let second: MediaItem = MediaItem(
            id: "photo-b",
            captureDate: base.addingTimeInterval(120),
            latitude: 0.5,
            longitude: 0.5
        )
        first.place = place
        second.place = other
        context.insert(first)
        context.insert(second)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        XCTAssertEqual(store.places.count, 2)
        let fetches: Int = store.placeListFetchCount
        let quick: Int = store.placeQuickRefreshCount
        let placeRevision: Int = store.placeRevision

        place.name = "Synthetic Place Renamed"
        try context.save()

        let moved: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.placeRevision > placeRevision
        }
        XCTAssertTrue(moved, "the store never applied the place rename")
        XCTAssertEqual(
            store.placeListFetchCount,
            fetches,
            "a rename must not fetch the whole place list"
        )
        XCTAssertGreaterThan(store.placeQuickRefreshCount, quick, "a rename takes the quick path")
        XCTAssertEqual(store.places.count, 2, "a rename changes no row of the list")
        let renamed: Place? = store.places.first { (candidate: Place) -> Bool in
            candidate.id == "place-1"
        }
        XCTAssertEqual(renamed?.name, "Synthetic Place Renamed", "the store keeps the new name")
    }

    // A new place changes the list, so the whole list is fetched again.
    func testNewPlaceFetchesThePlaceList() async throws {
        let context: ModelContext = try makeContext()
        let place: Place = Place(id: "place-1", name: "Synthetic Place One")
        let other: Place = Place(id: "place-2", name: "Synthetic Place Two")
        context.insert(place)
        context.insert(other)
        let first: MediaItem = MediaItem(
            id: "photo-a",
            captureDate: base.addingTimeInterval(60),
            latitude: 0.5,
            longitude: 0.5
        )
        let second: MediaItem = MediaItem(
            id: "photo-b",
            captureDate: base.addingTimeInterval(120),
            latitude: 0.5,
            longitude: 0.5
        )
        first.place = place
        second.place = other
        context.insert(first)
        context.insert(second)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        XCTAssertEqual(store.places.count, 2)
        let fetches: Int = store.placeListFetchCount

        let added: Place = Place(id: "place-3", name: "Synthetic Place Three")
        context.insert(added)
        try context.save()

        let arrived: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.places.count == 3
        }
        XCTAssertTrue(arrived, "the store never listed the new place")
        XCTAssertGreaterThan(
            store.placeListFetchCount,
            fetches,
            "a new place fetches the whole list"
        )
    }

    // A removed place leaves the list, so the whole list is fetched again.
    func testDeletedPlaceLeavesThePlaceList() async throws {
        let context: ModelContext = try makeContext()
        let place: Place = Place(id: "place-1", name: "Synthetic Place One")
        let other: Place = Place(id: "place-2", name: "Synthetic Place Two")
        context.insert(place)
        context.insert(other)
        let first: MediaItem = MediaItem(
            id: "photo-a",
            captureDate: base.addingTimeInterval(60),
            latitude: 0.5,
            longitude: 0.5
        )
        let second: MediaItem = MediaItem(
            id: "photo-b",
            captureDate: base.addingTimeInterval(120),
            latitude: 0.5,
            longitude: 0.5
        )
        first.place = place
        second.place = other
        context.insert(first)
        context.insert(second)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        XCTAssertEqual(store.places.count, 2)
        let fetches: Int = store.placeListFetchCount

        // The relationship first: a photo must not point at a deleted place.
        first.place = nil
        context.delete(place)
        try context.save()

        let gone: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.places.count == 1
        }
        XCTAssertTrue(gone, "the store never dropped the removed place")
        XCTAssertGreaterThan(
            store.placeListFetchCount,
            fetches,
            "a removed place fetches the whole list"
        )
    }

    // The quick path must leave the same place hashes a fresh store hashes.
    func testQuickRefreshMatchesAFullRefresh() async throws {
        let context: ModelContext = try makeContext()
        let place: Place = Place(id: "place-1", name: "Synthetic Place One")
        let other: Place = Place(id: "place-2", name: "Synthetic Place Two")
        context.insert(place)
        context.insert(other)
        let first: MediaItem = MediaItem(
            id: "photo-a",
            captureDate: base.addingTimeInterval(60),
            latitude: 0.5,
            longitude: 0.5
        )
        let second: MediaItem = MediaItem(
            id: "photo-b",
            captureDate: base.addingTimeInterval(120),
            latitude: 0.5,
            longitude: 0.5
        )
        first.place = place
        second.place = other
        context.insert(first)
        context.insert(second)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        let quick: Int = store.placeQuickRefreshCount
        let placeRevision: Int = store.placeRevision

        place.name = "Synthetic Place Renamed"
        try context.save()

        let moved: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.placeRevision > placeRevision
        }
        XCTAssertTrue(moved, "the store never applied the place rename")
        XCTAssertGreaterThan(store.placeQuickRefreshCount, quick, "the rename takes the quick path")

        // A second store over the same context hashes every place from
        // scratch: the quick path's hashes must equal its own.
        let freshStore: LibraryStore = makeStore(context: context)
        XCTAssertEqual(
            store.measures,
            freshStore.measures,
            "the quick path hashes the places exactly like a full fetch"
        )
    }

    // MARK: - Helpers

    // Typed once: the CI compilers are slow on tuple literals inside long calls.
    private static let faceRect: (x: Double, y: Double, w: Double, h: Double) = (x: 0.1, y: 0.1, w: 0.2, h: 0.2)
    private static let otherFaceRect: (x: Double, y: Double, w: Double, h: Double) = (x: 0.2, y: 0.2, w: 0.1, h: 0.1)

    /// Polls every 50 ms, like the app's settle timer would.
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    // MARK: - The sidebar's group counts follow a group-source revision

    // Adding a group and its membership moves `groupSourcesRevision`, which is
    // what the sidebar keys on instead of querying those entities itself.
    func testMembershipSaveMovesTheGroupSourcesRevision() async throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(id: "photo-member", captureDate: base.addingTimeInterval(30))
        context.insert(photo)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        let groupSourcesRevision: Int = store.groupSourcesRevision

        let group: UserGroup = UserGroup(id: "group-1", name: "Synthetic Group One", kind: .manual)
        context.insert(group)
        let membership: UserGroupItem = UserGroupItem(id: "membership-1", groupID: group.id, mediaID: photo.id)
        context.insert(membership)
        try context.save()

        let moved: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.groupSourcesRevision > groupSourcesRevision
        }
        XCTAssertTrue(moved, "a membership save must move the group sources revision")
    }

    // MARK: - Page keys follow revisions of the rows they read

    // A memory and a place override each move the Library's row revision,
    // which its regroup key follows instead of every row; a trip save does not.
    func testMemoryAndOverrideSavesMoveTheLibraryRowsRevision() async throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(id: "photo-rows", captureDate: base.addingTimeInterval(30))
        let trip: Trip = Trip(id: "trip-rows", name: "Synthetic Trip")
        context.insert(photo)
        context.insert(trip)
        try context.save()
        let store: LibraryStore = makeStore(context: context)

        // A trip save leaves it: the Library keys on trip names itself, so
        // moving a photo to a trip can still be patched in.
        var revision: Int = store.libraryRowsRevision
        let chapters: Int = store.chapterSourcesRevision
        trip.overrideName = "Synthetic Trip, renamed"
        photo.trip = trip
        try context.save()
        let seen: Bool = await waitUntil(timeout: 3) { () -> Bool in store.chapterSourcesRevision != chapters }
        XCTAssertTrue(seen, "the store never saw the trip save")
        XCTAssertEqual(store.libraryRowsRevision, revision, "a trip save must not move the Library's row revision")

        let overrides: Int = store.placeOverrideRowsRevision
        context.insert(Memory(id: "memory-rows", text: "Synthetic memory", mediaItem: photo))
        try context.save()
        var moved: Bool = await waitUntil(timeout: 3) { () -> Bool in store.libraryRowsRevision != revision }
        XCTAssertTrue(moved, "a new memory must move the Library's row revision")
        // The regroup key reads overrides always and memories only under the
        // memory filter: a memory alone leaves the override revision.
        XCTAssertEqual(store.placeOverrideRowsRevision, overrides, "a memory must not move the place override revision")

        revision = store.libraryRowsRevision
        context.insert(PlaceOverride(mediaID: photo.id, nameOverride: "Synthetic Corner"))
        try context.save()
        moved = await waitUntil(timeout: 3) { () -> Bool in store.libraryRowsRevision != revision }
        XCTAssertTrue(moved, "a place override must move the Library's row revision")
        XCTAssertNotEqual(store.placeOverrideRowsRevision, overrides, "a place override must move its own revision")
    }

    // Only the memory filter makes a memory change the Library's grouping.
    func testOnlyTheMemoryFilterRegroupsOnMemories() {
        XCTAssertFalse(LibraryView.regroupsOnMemories(memoryFilterRaw: LibraryMemoryFilter.all.rawValue))
        XCTAssertTrue(LibraryView.regroupsOnMemories(memoryFilterRaw: LibraryMemoryFilter.hasMemory.rawValue))
        XCTAssertTrue(LibraryView.regroupsOnMemories(memoryFilterRaw: LibraryMemoryFilter.noMemory.rawValue))
        XCTAssertFalse(LibraryView.regroupsOnMemories(memoryFilterRaw: "unknown"))
    }

    // A chapter and its membership move the Chapters revision, and leave the
    // Library's regroup alone, which reads no group or membership.
    func testGroupSavesMoveOnlyTheRevisionsThatReadThem() async throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(id: "photo-groups", captureDate: base.addingTimeInterval(30))
        context.insert(photo)
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        let rowsRevision: Int = store.libraryRowsRevision
        let chaptersRevision: Int = store.chapterSourcesRevision
        let groupSourcesRevision: Int = store.groupSourcesRevision

        context.insert(UserGroup(id: "chapter-groups", name: "Synthetic Chapter", kind: .chapter))
        context.insert(UserGroupItem(id: "chapter-member", groupID: "chapter-groups", mediaID: photo.id))
        try context.save()

        let seen: Bool = await waitUntil(timeout: 3) { () -> Bool in store.groupSourcesRevision != groupSourcesRevision }
        XCTAssertTrue(seen, "the store never saw the save")
        XCTAssertNotEqual(store.chapterSourcesRevision, chaptersRevision, "a chapter's membership moves the Chapters revision")
        XCTAssertEqual(store.libraryRowsRevision, rowsRevision, "the Library's regroup does not read memberships")
    }

    // A save of faces alone moves neither page's row revision.
    func testFaceOnlySaveLeavesThePageRowRevisions() async throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(id: "photo-face-rows", captureDate: base.addingTimeInterval(30))
        context.insert(photo)
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        let revision: Int = store.revision
        let rowsRevision: Int = store.libraryRowsRevision
        let chaptersRevision: Int = store.chapterSourcesRevision

        context.insert(FaceObservation(
            id: "face-rows",
            mediaID: photo.id,
            rect: (x: 0.1, y: 0.1, w: 0.2, h: 0.2),
            embedding: Data(),
            cropData: Data(),
            quality: 0.9
        ))
        try context.save()

        let applied: Bool = await waitUntil(timeout: 3) { () -> Bool in store.revision != revision }
        XCTAssertTrue(applied, "the store never applied the face")
        XCTAssertEqual(store.libraryRowsRevision, rowsRevision)
        XCTAssertEqual(store.chapterSourcesRevision, chaptersRevision)
    }

    // A save that changed only places leaves the group sources revision alone.
    func testPlaceOnlySaveLeavesTheGroupSourcesRevision() async throws {
        let context: ModelContext = try makeContext()
        let place: Place = Place(id: "place-group-1", name: "Synthetic Place One")
        context.insert(place)
        let first: MediaItem = MediaItem(
            id: "photo-place-a",
            captureDate: base.addingTimeInterval(60),
            latitude: 0.5,
            longitude: 0.5
        )
        let second: MediaItem = MediaItem(
            id: "photo-place-b",
            captureDate: base.addingTimeInterval(120),
            latitude: 0.5,
            longitude: 0.5
        )
        first.place = place
        second.place = place
        context.insert(first)
        context.insert(second)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        let revision: Int = store.revision
        let groupSourcesRevision: Int = store.groupSourcesRevision

        place.name = "Synthetic Place Renamed"
        try context.save()

        let applied: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.revision > revision
        }
        XCTAssertTrue(applied, "the store never applied the place rename")
        XCTAssertEqual(
            store.groupSourcesRevision,
            groupSourcesRevision,
            "a place-only save must leave the group sources revision alone"
        )
    }

    // A membership alone is not one of the store's tracked entities, yet the
    // key still has to move: the change is noted before the tracked filter.
    func testChangesListGroupSourcesBeforeTheTrackedFilter() throws {
        let context: ModelContext = try makeContext()
        let group: UserGroup = UserGroup(id: "group-2", name: "Synthetic Group Two", kind: .manual)
        context.insert(group)
        let membership: UserGroupItem = UserGroupItem(id: "membership-2", groupID: group.id, mediaID: "photo-nowhere")
        context.insert(membership)
        try context.save()

        let id: PersistentIdentifier = membership.persistentModelID
        let userInfo: [AnyHashable: Any] = ["updated": [id]]
        let changes: SavedChanges = LibraryStore.changes(in: userInfo)
        XCTAssertTrue(changes.touchesGroupSources, "a membership save touches the sidebar's group sources")
        XCTAssertTrue(changes.updated.isEmpty, "a membership is not one of the store's tracked entities")
    }

    // A smart group's tag rule matches a photo's tags by id, normalized name or
    // display name, so renaming a tag can change a count even though no photo
    // or membership was saved: the sidebar's key has to move.
    func testTagRenameMovesTheGroupSourcesRevision() async throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(id: "photo-tag", captureDate: base.addingTimeInterval(45))
        context.insert(photo)
        let tag: Tag = Tag(id: "tag-1", displayName: "Synthetic Tag One")
        context.insert(tag)
        try context.save()

        let store: LibraryStore = makeStore(context: context)
        let groupSourcesRevision: Int = store.groupSourcesRevision

        let renamed: String = "Synthetic Tag Renamed"
        tag.displayName = renamed
        tag.normalizedName = Tag.normalize(renamed)
        try context.save()

        let moved: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.groupSourcesRevision > groupSourcesRevision
        }
        XCTAssertTrue(moved, "a tag rename must move the group sources revision")
    }

    // MARK: - The stacks' source key

    // The stack model folds on `perceptualHash`, which no other sum covers:
    // a perceptual hash arriving after import has to move the key, or the
    // burst around it would never fold.
    func testStackFieldsKeyMovesForAPerceptualHashChange() async throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(
            id: "photo-stack-hash",
            captureDate: base.addingTimeInterval(20),
            perceptualHash: "0000000000000000"
        )
        context.insert(photo)
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        let key: Int = store.stackFieldsKey
        let refreshes: Int = store.refreshCount

        photo.perceptualHash = "FFFFFFFFFFFFFFFF"
        try context.save()

        let applied: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.refreshCount > refreshes
        }
        XCTAssertTrue(applied, "the store never applied the perceptual hash save")
        XCTAssertNotEqual(store.stackFieldsKey, key, "a perceptual hash must move the stack fields key")
    }

    // A favorite changes `updatedAt` and adds a Favorite row; neither is a
    // field the stacks fold by, so their key must stay put.
    func testStackFieldsKeyStaysForAFavorite() async throws {
        let context: ModelContext = try makeContext()
        let photo: MediaItem = MediaItem(
            id: "photo-stack-favorite",
            captureDate: base.addingTimeInterval(21),
            perceptualHash: "0F0F0F0F0F0F0F0F"
        )
        context.insert(photo)
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        let key: Int = store.stackFieldsKey
        let refreshes: Int = store.refreshCount

        photo.setFavorite(true, context: context)
        try context.save()

        let applied: Bool = await waitUntil(timeout: 3) { () -> Bool in
            store.refreshCount > refreshes
        }
        XCTAssertTrue(applied, "the store never applied the favorite save")
        XCTAssertEqual(store.stackFieldsKey, key, "a favorite must not move the stack fields key")
    }
}

/// A small deterministic generator for the random-walk test; `SystemRandom`
/// would make a failure impossible to reproduce.
private struct SeededGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

    mutating func nextInt(bound: Int) -> Int {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Int(state % UInt64(bound))
    }
}
