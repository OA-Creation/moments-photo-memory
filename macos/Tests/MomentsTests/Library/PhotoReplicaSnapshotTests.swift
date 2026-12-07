import Foundation
import SwiftData
import XCTest
@testable import Moments

/// The photo replica's launch snapshot: a replica on a store opened again
/// answers from the file its last launch wrote, as a full read would, and
/// drops the file whenever it does not fit the store any more. Each test
/// has a store of its own in a temporary folder; nothing touches the
/// user's store.
@MainActor
final class PhotoReplicaSnapshotTests: XCTestCase {
    private let base: Date = Date(timeIntervalSince1970: 1_715_947_200)
    private var folder: URL = FileManager.default.temporaryDirectory
    private var saved: (enabled: Bool, snapshot: Bool, quiet: Double, interval: Double, check: Double) = (false, false, 0, 0, 0)
    private var savedSettle: Double = 0
    private var savedLogLimit: Int = 0

    override func setUp() async throws {
        saved = (
            PhotoReplica.isEnabled, PhotoReplica.usesSnapshot, PhotoReplica.snapshotQuietSeconds,
            PhotoReplica.snapshotIntervalSeconds, PhotoReplica.snapshotCheckDelaySeconds
        )
        savedSettle = PhotoReplica.snapshotSettleSeconds
        savedLogLimit = PhotoReplica.changeLogLimit
        PhotoReplica.isEnabled = true
        PhotoReplica.usesSnapshot = true
        // Written only when a test asks, and checked only when it waits for
        // the check, unless a test says otherwise.
        PhotoReplica.snapshotQuietSeconds = 3_600
        PhotoReplica.snapshotIntervalSeconds = 0
        PhotoReplica.snapshotCheckDelaySeconds = 3_600
        // A test writes right after its saves are read; only a save after
        // the tables were taken keeps a snapshot from being written.
        PhotoReplica.snapshotSettleSeconds = 0
        folder = FileManager.default.temporaryDirectory.appending(path: "moments-replica-snapshot-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = saved.enabled
        PhotoReplica.usesSnapshot = saved.snapshot
        PhotoReplica.snapshotQuietSeconds = saved.quiet
        PhotoReplica.snapshotIntervalSeconds = saved.interval
        PhotoReplica.snapshotCheckDelaySeconds = saved.check
        PhotoReplica.snapshotSettleSeconds = savedSettle
        PhotoReplica.changeLogLimit = savedLogLimit
        PhotoReplica.afterSnapshotRowsListed = nil
        PhotoReplica.beforeSnapshotMade = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func storeURL(in folder: URL) -> URL {
        folder.appending(path: "Moments.store")
    }

    /// A replica started on a container of its own, as at a launch.
    private func launch(_ storeURL: URL) throws -> (replica: PhotoReplica, container: ModelContainer) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let replica = PhotoReplica()
        replica.start(container: container)
        return (replica: replica, container: container)
    }

    private func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// Places (one under another), chapters, tags, favorites (this Mac's
    /// and the partner's), memories, place overrides and faces.
    private func makeLibrary(at storeURL: URL, count: Int = 60) throws -> ModelContainer {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let context: ModelContext = container.mainContext
        let city = Place(id: "place-city", name: "Synthetic City", kind: .city)
        let spot = Place(id: "place-spot", name: "Synthetic Spot", kind: .spot, parent: city)
        context.insert(city)
        context.insert(spot)
        let trip = Trip(id: "trip-a", name: "Synthetic Trip A")
        context.insert(trip)
        let sea = Tag(id: "tag-sea", displayName: "Synthetic Sea")
        context.insert(sea)
        let places: [Place?] = [city, spot, nil]
        for index in 0..<count {
            let photo = MediaItem(
                id: "photo-\(index)",
                captureDate: base.addingTimeInterval(Double(index) * 3_600 * 7),
                tripID: index % 5 == 0 ? trip.id : nil,
                localDayKey: index % 3 == 0 ? "2024-05-\(10 + index % 9)" : nil,
                userCorrectedCaptureDateUTC: index % 11 == 0 ? base.addingTimeInterval(-86_400 * 40) : nil
            )
            context.insert(photo)
            photo.place = places[index % places.count]
            if index % 5 == 0 { photo.trip = trip }
            if index % 6 == 1 {
                photo.timeZoneIdentifier = "Asia/Tokyo"
                photo.localTimeZoneOffsetMinutes = 540
            }
            if index % 9 == 4 { photo.addTag(sea, context: context) }
            if index % 7 == 0 {
                context.insert(PlaceOverride(mediaID: photo.id, nameOverride: "Synthetic Corner \(index)", mediaItem: photo))
            }
            if index % 4 == 1 {
                let accountID: String = index % 8 == 1 ? MomentsAccount.localID : "synthetic-partner"
                context.insert(Favorite(mediaID: photo.id, accountID: accountID, isFavorite: true, mediaItem: photo))
            }
            if index % 6 == 5 {
                context.insert(Memory(text: "Synthetic memory \(index)", author: .me, createdAt: base.addingTimeInterval(Double(index)), mediaItem: photo, mediaID: photo.id))
            }
            if index % 5 == 2 {
                context.insert(FaceObservation(
                    id: "face-\(index)", mediaID: photo.id, rect: (x: 0.1, y: 0.2, w: 0.3, h: 0.3),
                    embedding: Data([1, 2, 3]), cropData: Data([4, 5]), quality: 0.5, personID: nil
                ))
            }
        }
        try context.save()
        return container
    }

    /// A library, a replica that read it whole, and the snapshot it wrote.
    private func libraryWithSnapshot(at storeURL: URL) async throws -> (replica: PhotoReplica, container: ModelContainer) {
        let library: ModelContainer = try makeLibrary(at: storeURL)
        let first: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in first.replica.isCurrent }
        XCTAssertTrue(current, "the first launch reads everything")
        let written: Bool = await first.replica.writeSnapshotNow()
        XCTAssertTrue(written, "the snapshot is written: \(first.replica.lastSnapshotWriteFailure ?? "")")
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path + ".replica"))
        withExtendedLifetime(library) {}
        return first
    }

    /// The snapshot beside the store, its photos changed by `change`.
    private func rewriteSnapshot(at storeURL: URL, _ change: ([StoredPhoto]) throws -> [StoredPhoto]) throws {
        let url = URL(fileURLWithPath: storeURL.path + ".replica")
        let file: ReplicaSnapshotFile = try JSONDecoder().decode(ReplicaSnapshotFile.self, from: Data(contentsOf: url))
        let photos: [StoredPhoto] = try change(file.photos)
        let changed = ReplicaSnapshotFile(format: file.format, build: file.build, store: file.store, token: file.token, photos: photos)
        try JSONEncoder().encode(changed).write(to: url)
    }

    /// The same photo with another title, every other value exactly as it
    /// was (the title is replaced in the encoded text).
    private func retitled(_ photo: StoredPhoto, _ title: String) throws -> StoredPhoto {
        let encoded: String = try XCTUnwrap(String(data: JSONEncoder().encode(photo), encoding: .utf8))
        let old: String = try XCTUnwrap(String(data: JSONEncoder().encode(photo.title), encoding: .utf8))
        let new: String = try XCTUnwrap(String(data: JSONEncoder().encode(title), encoding: .utf8))
        XCTAssertTrue(encoded.contains("\"n\":" + old))
        let changed: String = encoded.replacingOccurrences(of: "\"n\":" + old, with: "\"n\":" + new)
        let result: StoredPhoto = try JSONDecoder().decode(StoredPhoto.self, from: Data(changed.utf8))
        XCTAssertEqual(result.title, title)
        return result
    }

    /// A snapshot that holds a wrong title for photo-3, which nothing in the
    /// store's history shows: as if a save had been missed when it was
    /// written.
    private func snapshotWithAStaleTitle(at storeURL: URL) throws {
        try rewriteSnapshot(at: storeURL) { (photos: [StoredPhoto]) -> [StoredPhoto] in
            try photos.map { (photo: StoredPhoto) -> StoredPhoto in
                photo.id == "photo-3" ? try retitled(photo, "Synthetic stale title") : photo
            }
        }
    }

    // MARK: Starting from a snapshot

    func testTheNextLaunchAnswersFromTheSnapshotAsAFullReadWould() async throws {
        let storeURL: URL = storeURL(in: folder)
        let first: (replica: PhotoReplica, container: ModelContainer) = try await libraryWithSnapshot(at: storeURL)
        let full: ReplicaTables = try XCTUnwrap(first.replica.snapshot()?.tables)

        PhotoReplica.snapshotCheckDelaySeconds = 0.3
        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let read: Bool = await waitUntil { () -> Bool in next.replica.snapshotsRead == 1 }
        XCTAssertTrue(read, "the snapshot is read")
        XCTAssertEqual(next.replica.snapshotsDropped, 0, (next.replica.lastSnapshotDropReason ?? "") + " " + (next.replica.lastSnapshotDropDetail ?? ""))
        XCTAssertEqual(next.replica.fullReads, 0, "it answers before any full read")
        XCTAssertTrue(next.replica.answersRecords)
        XCTAssertFalse(next.replica.isCurrent, "faces wait for the full read")
        let tables: ReplicaTables = try XCTUnwrap(next.replica.photosSnapshot()?.tables, "the photos are current from the snapshot")

        // Every photo's values, as the full read of the first launch has them.
        XCTAssertEqual(tables.recordByRow.count, full.recordByRow.count)
        for (_, record) in full.recordByRow {
            guard let answered = next.replica.record(for: record.id) else {
                XCTFail("\(record.id): not answered from the snapshot")
                continue
            }
            // Read in two containers: their place rows are never equal.
            XCTAssertTrue(answered.sameValuesApartFromRows(as: record), "\(record.id): \(answered) is not \(record)")
            XCTAssertEqual(tables.placeNames(of: answered), full.placeNames(of: record), record.id)
            XCTAssertEqual(Set(tables.memories(ofPhoto: record.id).map(\.id)), Set(full.memories(ofPhoto: record.id).map(\.id)), record.id)
        }
        XCTAssertEqual(next.replica.places(), first.replica.places())
        XCTAssertEqual(next.replica.trips(), first.replica.trips())
        XCTAssertEqual(next.replica.tags(), first.replica.tags())
        XCTAssertEqual(tables.memoryByRow.count, full.memoryByRow.count)

        // The full read that checks it finds nothing different, and brings the faces.
        let generation: Int = next.replica.generation
        let checked: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(checked, "the check reads everything, faces too")
        XCTAssertEqual(next.replica.fullReads, 1)
        XCTAssertEqual(next.replica.changes(since: generation)?.photoIDs, [], "the snapshot was what the store holds")
        XCTAssertEqual(next.replica.snapshot()?.tables.faceByRow.count, full.faceByRow.count)
        withExtendedLifetime(first.container) {}
    }

    func testAPhotoChangedSinceTheSnapshotIsReadAgain() async throws {
        let storeURL: URL = storeURL(in: folder)
        let first: (replica: PhotoReplica, container: ModelContainer) = try await libraryWithSnapshot(at: storeURL)
        let context = ModelContext(first.container)
        let photo: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "photo-3" })).first)
        let oldTitle: String = photo.title
        photo.title = "Synthetic title after the snapshot"
        try context.save()

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let read: Bool = await waitUntil { () -> Bool in next.replica.snapshotsRead == 1 }
        XCTAssertTrue(read, "the snapshot is read")
        XCTAssertNotEqual(next.replica.record(for: "photo-3")?.title, oldTitle, "never the value from before the save")
        XCTAssertNotNil(next.replica.record(for: "photo-4"), "the other photos are answered")
        let reread: Bool = await waitUntil { () -> Bool in next.replica.record(for: "photo-3")?.title == "Synthetic title after the snapshot" }
        XCTAssertTrue(reread, "the photo saved since is read again")
        XCTAssertEqual(next.replica.fullReads, 0, "without reading everything")
        XCTAssertEqual(next.replica.snapshotsDropped, 0)
    }

    func testAPhotoAddedSinceDropsTheSnapshot() async throws {
        let storeURL: URL = storeURL(in: folder)
        let first: (replica: PhotoReplica, container: ModelContainer) = try await libraryWithSnapshot(at: storeURL)
        let context = ModelContext(first.container)
        context.insert(MediaItem(id: "photo-added", captureDate: base))
        try context.save()

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(current)
        XCTAssertEqual(next.replica.snapshotsRead, 0)
        XCTAssertEqual(next.replica.snapshotsDropped, 1)
        XCTAssertEqual(next.replica.fullReads, 1, "everything is read instead")
        XCTAssertNotNil(next.replica.record(for: "photo-added"))
        let gone: Bool = await waitUntil { () -> Bool in !FileManager.default.fileExists(atPath: storeURL.path + ".replica") }
        XCTAssertTrue(gone, "a dropped snapshot is removed")
    }

    func testAFavoriteSavedSinceDropsTheSnapshot() async throws {
        let storeURL: URL = storeURL(in: folder)
        let first: (replica: PhotoReplica, container: ModelContainer) = try await libraryWithSnapshot(at: storeURL)
        let context = ModelContext(first.container)
        let favorite: Favorite = try XCTUnwrap(context.fetch(FetchDescriptor<Favorite>(predicate: #Predicate<Favorite> { $0.mediaID == "photo-1" })).first)
        context.delete(favorite)
        try context.save()

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(current)
        XCTAssertEqual(next.replica.snapshotsDropped, 1, "which photo the favorite was under is not in the snapshot")
        XCTAssertEqual(next.replica.record(for: "photo-1")?.isFavorite, false)
    }

    /// The save the snapshot was written at is gone from the history (as in
    /// a store put back from an older backup): the snapshot is dropped,
    /// whether reading the history after it throws (macOS 26) or not.
    func testDeletedHistoryDropsTheSnapshot() async throws {
        let storeURL: URL = storeURL(in: folder)
        let first: (replica: PhotoReplica, container: ModelContainer) = try await libraryWithSnapshot(at: storeURL)
        let context = ModelContext(first.container)
        let photo: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "photo-2" })).first)
        photo.title = "Synthetic title after the snapshot"
        try context.save()
        // The whole history goes. A predicate comparing tokens with `<` deletes
        // nothing on macOS 15 (PR #351), so none is used.
        try context.deleteHistory(HistoryDescriptor<DefaultHistoryTransaction>())
        let left: Int = try context.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>()).count
        XCTAssertEqual(left, 0, "the history is deleted")

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(current)
        XCTAssertEqual(next.replica.snapshotsDropped, 1, (next.replica.lastSnapshotDropReason ?? "") + " " + (next.replica.lastSnapshotDropDetail ?? ""))
        XCTAssertEqual(next.replica.record(for: "photo-2")?.title, "Synthetic title after the snapshot")
    }

    func testASnapshotOfAnotherStoreIsDropped() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        // The same photos in another store: only the file is moved over.
        let otherFolder: URL = folder.appending(path: "other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let otherURL: URL = self.storeURL(in: otherFolder)
        let other: ModelContainer = try makeLibrary(at: otherURL)
        try FileManager.default.copyItem(atPath: storeURL.path + ".replica", toPath: otherURL.path + ".replica")

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(otherURL)
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(current)
        XCTAssertEqual(next.replica.snapshotsRead, 0)
        XCTAssertEqual(next.replica.snapshotsDropped, 1, "a snapshot is only for the store it was written from")
        withExtendedLifetime(other) {}
    }

    func testAnUnreadableSnapshotIsDropped() async throws {
        let storeURL: URL = storeURL(in: folder)
        let library: ModelContainer = try makeLibrary(at: storeURL)
        try Data("not a snapshot".utf8).write(to: URL(fileURLWithPath: storeURL.path + ".replica"))

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(current)
        XCTAssertEqual(next.replica.snapshotsDropped, 1)
        XCTAssertEqual(next.replica.lastSnapshotDropReason, "unreadable")
        XCTAssertNotNil(next.replica.record(for: "photo-0"))
        withExtendedLifetime(library) {}
    }

    func testPhotosOutOfTheStoresOrderDropTheSnapshot() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        try rewriteSnapshot(at: storeURL) { (photos: [StoredPhoto]) -> [StoredPhoto] in
            var swapped: [StoredPhoto] = photos
            swapped.swapAt(0, swapped.count - 1)
            return swapped
        }

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(current)
        XCTAssertEqual(next.replica.snapshotsRead, 0)
        XCTAssertEqual(next.replica.lastSnapshotDropReason, "its photos are not in the store's order")
        XCTAssertEqual(next.replica.record(for: "photo-0")?.id, "photo-0")
    }

    func testAPhotoAddedAndOneRemovedAsTheSnapshotIsReadDropIt() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        // Saved in one go once the photo rows are listed: as many photos as
        // before, every row after the new one moved by one.
        let captured: Date = base
        PhotoReplica.afterSnapshotRowsListed = { (container: ModelContainer) -> Void in
            let context = ModelContext(container)
            context.insert(MediaItem(id: "photo-10a", captureDate: captured))
            let gone: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "photo-8" }))) ?? []
            for photo in gone { context.delete(photo) }
            try? context.save()
        }

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        PhotoReplica.afterSnapshotRowsListed = nil
        XCTAssertTrue(current)
        XCTAssertEqual(next.replica.snapshotsRead, 0)
        XCTAssertEqual(next.replica.lastSnapshotDropReason, "a photo was added or removed since")
        XCTAssertNotNil(next.replica.record(for: "photo-10a"))
        XCTAssertNil(next.replica.record(for: "photo-8"))
        XCTAssertEqual(next.replica.record(for: "photo-11")?.id, "photo-11")
    }

    // MARK: The check

    func testTheCheckCorrectsAPhotoTheSnapshotHadWrong() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        try snapshotWithAStaleTitle(at: storeURL)
        // Room in the change log for a few ids only: the faces the check
        // brings in must not push the correction out of it.
        PhotoReplica.changeLogLimit = 5
        PhotoReplica.snapshotCheckDelaySeconds = 0.3

        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        var corrected: Set<String> = []
        next.replica.onSnapshotCorrected = { (ids: Set<String>) -> Void in corrected.formUnion(ids) }
        let read: Bool = await waitUntil { () -> Bool in next.replica.snapshotsRead == 1 }
        XCTAssertTrue(read, (next.replica.lastSnapshotDropReason ?? "") + " " + (next.replica.lastSnapshotDropDetail ?? ""))
        XCTAssertEqual(next.replica.record(for: "photo-3")?.title, "Synthetic stale title", "nothing at the launch can tell")
        let generation: Int = next.replica.generation

        let checked: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(checked)
        XCTAssertNotEqual(next.replica.record(for: "photo-3")?.title, "Synthetic stale title", "the check reads the store's title")
        XCTAssertEqual(corrected, ["photo-3"], "whoever kept the answers is told")
        XCTAssertEqual(next.replica.changes(since: generation)?.photoIDs, ["photo-3"], "pages following the replica are told")
        XCTAssertEqual(next.replica.changes(since: generation)?.faceIDs, [], "the faces were never answered from the snapshot")
    }

    func testTheStoreForgetsWhatTheCheckCorrected() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        try snapshotWithAStaleTitle(at: storeURL)
        PhotoReplica.snapshotCheckDelaySeconds = 0.3

        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        // What the store hears from the replica, passed on to it.
        var told: Set<String> = []
        let tell: (@MainActor (Set<String>) -> Void)? = store.photoReplica.onSnapshotCorrected
        XCTAssertNotNil(tell, "the store listens")
        store.photoReplica.onSnapshotCorrected = { (ids: Set<String>) -> Void in
            told.formUnion(ids)
            tell?(ids)
        }
        let read: Bool = await waitUntil { () -> Bool in store.photoReplica.snapshotsRead == 1 }
        XCTAssertTrue(read, store.photoReplica.lastSnapshotDropReason ?? "")
        let mark: LibraryStore.PhotoEditMark = store.photoEditMark
        let revision: Int = store.photoFaceRevision

        let checked: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(checked)
        XCTAssertEqual(told, ["photo-3"])
        // No save changed photo-3: without being told, the photo facts kept
        // from the snapshot's answer would stay.
        XCTAssertEqual(store.photosEdited(since: mark)?.contains("photo-3"), true, "the photo facts read photo-3 again")
        XCTAssertGreaterThan(store.photoFaceRevision, revision, "pages and filter options built from photos rebuild")
    }

    func testAFullReadAlreadyInFlightIsTheCheck() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        PhotoReplica.snapshotCheckDelaySeconds = 2
        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let read: Bool = await waitUntil { () -> Bool in next.replica.snapshotsRead == 1 }
        XCTAssertTrue(read)

        // A save that could not say what it touched: a full read at once,
        // held until the check is due.
        next.replica.holdsReads = true
        next.replica.noteUnknownSave()
        let held: Bool = await waitUntil { () -> Bool in next.replica.heldReads == 1 }
        XCTAssertTrue(held)
        try? await Task.sleep(for: .seconds(2.5))
        next.replica.holdsReads = false
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(current)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(next.replica.fullReads, 1, "the check does not read everything a second time")
        XCTAssertTrue(next.replica.isCurrent)
    }

    // MARK: Saves after starting from a snapshot

    func testAFavoriteRemovedBeforeTheFirstFullReadMakesEveryPhotoWait() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let read: Bool = await waitUntil { () -> Bool in next.replica.snapshotsRead == 1 }
        XCTAssertTrue(read)
        XCTAssertEqual(next.replica.record(for: "photo-1")?.isFavorite, true)

        // Which photo a favorite was read into is not in a snapshot: removing
        // one could change any photo, so none is answered until everything
        // is read again.
        let context: ModelContext = next.container.mainContext
        let favorite: Favorite = try XCTUnwrap(context.fetch(FetchDescriptor<Favorite>(predicate: #Predicate<Favorite> { $0.mediaID == "photo-1" })).first)
        context.delete(favorite)
        try context.save()
        XCTAssertFalse(next.replica.answersRecords, "no photo is answered from the moment the save returns")
        XCTAssertNil(next.replica.record(for: "photo-1"))
        XCTAssertNil(next.replica.record(for: "photo-4"))
        let current: Bool = await waitUntil { () -> Bool in next.replica.isCurrent }
        XCTAssertTrue(current)
        XCTAssertEqual(next.replica.fullReads, 1)
        XCTAssertEqual(next.replica.record(for: "photo-1")?.isFavorite, false)
    }

    func testAPlaceRemovedAfterStartingFromASnapshotReachesItsPhotos() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let read: Bool = await waitUntil { () -> Bool in next.replica.snapshotsRead == 1 }
        XCTAssertTrue(read)
        XCTAssertEqual(next.replica.record(for: "photo-1")?.placeID, "place-spot")

        let context: ModelContext = next.container.mainContext
        let spot: Place = try XCTUnwrap(context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-spot" })).first)
        context.delete(spot)
        try context.save()
        let moved: Bool = await waitUntil { () -> Bool in
            next.replica.photosAreCurrent && next.replica.record(for: "photo-1")?.placeID == nil
        }
        XCTAssertTrue(moved, "the photos at a place removed are read again")
    }

    // MARK: Writing

    func testTheSnapshotIsWrittenOnceThePhotosAreQuiet() async throws {
        PhotoReplica.snapshotQuietSeconds = 0.3
        let storeURL: URL = storeURL(in: folder)
        let library: ModelContainer = try makeLibrary(at: storeURL)
        let first: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let written: Bool = await waitUntil { () -> Bool in first.replica.snapshotsWritten == 1 }
        XCTAssertTrue(written, "written after the first full read: \(first.replica.lastSnapshotWriteFailure ?? "")")
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path + ".replica"))

        // A photo saved: written again.
        let context: ModelContext = first.container.mainContext
        let photo: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "photo-5" })).first)
        photo.title = "Synthetic title, saved"
        try context.save()
        let again: Bool = await waitUntil { () -> Bool in first.replica.snapshotsWritten == 2 }
        XCTAssertTrue(again, "written again once the photo is read")

        // A face saved changes no photo record: nothing is written.
        context.insert(FaceObservation(
            id: "face-new", mediaID: "photo-5", rect: (x: 0.1, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data([1]), cropData: Data([2]), quality: 0.5, personID: nil
        ))
        try context.save()
        let faceRead: Bool = await waitUntil { () -> Bool in first.replica.isCurrent }
        XCTAssertTrue(faceRead)
        try? await Task.sleep(for: .seconds(1))
        XCTAssertEqual(first.replica.snapshotsWritten, 2)

        // The next launch starts from it, with the title saved.
        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let read: Bool = await waitUntil { () -> Bool in next.replica.snapshotsRead == 1 }
        XCTAssertTrue(read, (next.replica.lastSnapshotDropReason ?? "") + " " + (next.replica.lastSnapshotDropDetail ?? ""))
        XCTAssertEqual(next.replica.record(for: "photo-5")?.title, "Synthetic title, saved")
        withExtendedLifetime(library) {}
    }

    func testNoSnapshotIsWrittenBeforeTheCheckIsIn() async throws {
        let storeURL: URL = storeURL(in: folder)
        _ = try await libraryWithSnapshot(at: storeURL)
        let next: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let read: Bool = await waitUntil { () -> Bool in next.replica.snapshotsRead == 1 }
        XCTAssertTrue(read)
        XCTAssertTrue(next.replica.photosAreCurrent)
        let written: Bool = await next.replica.writeSnapshotNow()
        XCTAssertFalse(written, "what came from a snapshot is written again only once the check has read it")
    }

    func testNoSnapshotIsWrittenRightAfterAPhotoSave() async throws {
        let storeURL: URL = storeURL(in: folder)
        let library: ModelContainer = try makeLibrary(at: storeURL)
        let first: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in first.replica.isCurrent }
        XCTAssertTrue(current)
        // The library was saved a moment ago: its notice might still be on
        // its way, as far as the history can tell.
        PhotoReplica.snapshotSettleSeconds = 3_600
        let early: Bool = await first.replica.writeSnapshotNow()
        XCTAssertFalse(early)
        XCTAssertTrue(first.replica.lastSnapshotWriteFailure?.hasPrefix("a save that could change a photo was made") == true, first.replica.lastSnapshotWriteFailure ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path + ".replica"))
        PhotoReplica.snapshotSettleSeconds = 0
        let settled: Bool = await first.replica.writeSnapshotNow()
        XCTAssertTrue(settled, first.replica.lastSnapshotWriteFailure ?? "")
        withExtendedLifetime(library) {}
    }

    func testAPhotoSavedWhileTheSnapshotIsMadeKeepsItFromBeingWritten() async throws {
        let storeURL: URL = storeURL(in: folder)
        let library: ModelContainer = try makeLibrary(at: storeURL)
        let first: (replica: PhotoReplica, container: ModelContainer) = try launch(storeURL)
        let current: Bool = await waitUntil { () -> Bool in first.replica.isCurrent }
        XCTAssertTrue(current)
        // Saved after the tables were taken, before the history is read.
        PhotoReplica.beforeSnapshotMade = { (container: ModelContainer) -> Void in
            let context = ModelContext(container)
            let photos: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "photo-6" }))) ?? []
            for photo in photos { photo.title = "Synthetic title saved meanwhile" }
            try? context.save()
        }
        let written: Bool = await first.replica.writeSnapshotNow()
        PhotoReplica.beforeSnapshotMade = nil
        XCTAssertFalse(written, "the tables taken do not hold that save")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path + ".replica"))

        let reread: Bool = await waitUntil { () -> Bool in
            first.replica.isCurrent && first.replica.record(for: "photo-6")?.title == "Synthetic title saved meanwhile"
        }
        XCTAssertTrue(reread)
        let again: Bool = await first.replica.writeSnapshotNow()
        XCTAssertTrue(again, "written once the save is read: \(first.replica.lastSnapshotWriteFailure ?? "")")
        withExtendedLifetime(library) {}
    }

    func testAStoreInMemoryKeepsNoSnapshot() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        XCTAssertNil(PhotoReplica.snapshotURL(for: container))
        let disk: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL(in: folder))
        XCTAssertEqual(PhotoReplica.snapshotURL(for: disk)?.lastPathComponent, "Moments.store.replica")
    }

    func testAStoredPhotoReadsBackAsTheRecord() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        let place = Place(id: "place-city", name: "Synthetic City", kind: .city)
        context.insert(place)
        let sea = Tag(id: "tag-sea", displayName: "Synthetic Sea")
        context.insert(sea)
        let photo = MediaItem(id: "photo-x", captureDate: base, localDayKey: "2024-05-17", userCorrectedCaptureDateUTC: base.addingTimeInterval(-60))
        context.insert(photo)
        photo.place = place
        photo.addTag(sea, context: context)
        photo.timeZoneIdentifier = "Asia/Tokyo"
        context.insert(Favorite(mediaID: photo.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: photo))
        context.insert(Memory(text: "Synthetic memory", author: .me, createdAt: base, mediaItem: photo, mediaID: photo.id))
        try context.save()

        let record = PhotoRecord(photo)
        let data: Data = try JSONEncoder().encode(StoredPhoto(record))
        let stored: StoredPhoto = try JSONDecoder().decode(StoredPhoto.self, from: data)
        XCTAssertEqual(stored, StoredPhoto(record))
        var strings = ReplicaStrings()
        let back = PhotoRecord(stored, placeRow: record.placeRow, strings: &strings)
        XCTAssertTrue(back.sameValues(as: record), "\(back) is not \(record)")
        XCTAssertTrue(back.isFavorite && back.hasWrittenMemory && back.dateWasCorrected)
        XCTAssertEqual(back.tagIDs, ["tag-sea"])
        XCTAssertTrue(back.relatedRows.isEmpty, "a snapshot holds no rows")
        XCTAssertFalse(back == record, "the record read from the models has its rows")
    }
}
