import Foundation
import MomentsCore
import QuartzCore
import SwiftData
import XCTest
@testable import Moments

/// Targeted regression tests for the two 50k-photo performance regressions
/// caught during the Item 85 final unified verification:
/// 1. `PhotoReplica` skipping the 60 s edit-interval throttle when photo count
///    changes (so inserting/deleting photos does not leave an unusable snapshot
///    on disk that forces a 4.3 s full read on next launch).
/// 2. `LibrarySearchIndex` building `placeAncestorsByID` off the main thread
///    during initial warmup and background `warmUp` refreshes while preserving
///    immediate `exact == true` place-rename recall.
@MainActor
final class Item85PerfRegressionFixTests: XCTestCase {
    private var folder: URL = FileManager.default.temporaryDirectory
    private var savedReplica: (enabled: Bool, snapshot: Bool, quiet: Double, interval: Double, check: Double, settle: Double) = (false, false, 0, 0, 0, 0)

    override func setUp() async throws {
        savedReplica = (
            PhotoReplica.isEnabled,
            PhotoReplica.usesSnapshot,
            PhotoReplica.snapshotQuietSeconds,
            PhotoReplica.snapshotIntervalSeconds,
            PhotoReplica.snapshotCheckDelaySeconds,
            PhotoReplica.snapshotSettleSeconds
        )
        PhotoReplica.isEnabled = true
        PhotoReplica.usesSnapshot = true
        PhotoReplica.snapshotCheckDelaySeconds = 3_600
        PhotoReplica.snapshotSettleSeconds = 0
        LibrarySearchIndex.reset()
        folder = FileManager.default.temporaryDirectory.appending(
            path: "moments-item85-perf-fix-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        // Waits for the off-main reads a warm-up started, so none reads the
        // store after its folder is removed below.
        await LibrarySearchIndex.resetAndWaitForReadsForTests()
        PhotoReplica.isEnabled = savedReplica.enabled
        PhotoReplica.usesSnapshot = savedReplica.snapshot
        PhotoReplica.snapshotQuietSeconds = savedReplica.quiet
        PhotoReplica.snapshotIntervalSeconds = savedReplica.interval
        PhotoReplica.snapshotCheckDelaySeconds = savedReplica.check
        PhotoReplica.snapshotSettleSeconds = savedReplica.settle
        try? FileManager.default.removeItem(at: folder)
    }

    private func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func testPhotoReplicaBypassesLongIntervalWhenPhotoCountChanges() async throws {
        PhotoReplica.snapshotQuietSeconds = 0.25
        PhotoReplica.snapshotIntervalSeconds = 60

        let storeURL: URL = folder.appending(path: "Moments.store")
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let context: ModelContext = container.mainContext
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<10 {
            context.insert(MediaItem(
                id: "photo-\(index)",
                captureDate: base.addingTimeInterval(Double(index) * 60),
                title: "Initial \(index)"
            ))
        }
        try context.save()

        let replica = PhotoReplica()
        replica.start(container: container)
        let wroteInitial: Bool = await waitUntil { () -> Bool in replica.snapshotsWritten == 1 }
        XCTAssertTrue(wroteInitial, "initial snapshot should write once quiet: \(replica.lastSnapshotWriteFailure ?? "")")

        // 1. Metadata-only edit (same photo count): existing on-disk snapshot
        //    is still usable via history replay, so the 60 s interval holds.
        let edited: MediaItem = try XCTUnwrap(
            context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "photo-0" })).first
        )
        edited.title = "Edited metadata only"
        try context.save()
        let metadataRead: Bool = await waitUntil { () -> Bool in
            replica.isCurrent && replica.record(for: "photo-0")?.title == "Edited metadata only"
        }
        XCTAssertTrue(metadataRead)
        try? await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(replica.snapshotsWritten, 1, "metadata-only edit should keep respecting snapshotIntervalSeconds")

        // 2. Inserting a new photo changes the row count (invalidating the
        //    on-disk snapshot for next launch): the interval sleep must wake
        //    and write a fresh snapshot once saves stay quiet.
        context.insert(MediaItem(
            id: "photo-new-10",
            captureDate: base.addingTimeInterval(6_000),
            title: "Newly added photo"
        ))
        try context.save()
        let wroteAfterInsert: Bool = await waitUntil(timeout: 8) { () -> Bool in replica.snapshotsWritten == 2 }
        XCTAssertTrue(wroteAfterInsert, "photo count change must bypass 60 s interval: \(replica.lastSnapshotWriteFailure ?? "")")

        // 3. Reopening the store on a fresh PhotoReplica must load the snapshot
        //    without dropping it for a photo-count mismatch.
        let reopenContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let reopened = PhotoReplica()
        reopened.start(container: reopenContainer)
        let loadedSnapshot: Bool = await waitUntil { () -> Bool in reopened.snapshotsRead == 1 }
        XCTAssertTrue(loadedSnapshot, "relaunch dropped snapshot: \(reopened.lastSnapshotDropReason ?? "none")")
        XCTAssertEqual(reopened.snapshotsDropped, 0)
        XCTAssertEqual(reopened.record(for: "photo-new-10")?.title, "Newly added photo")
    }

    func testSearchWarmUpReadsPlaceAncestorsOffMainAndKeepsImmediateRenameRecall() async throws {
        PhotoReplica.snapshotQuietSeconds = 3_600
        PhotoReplica.snapshotIntervalSeconds = 0

        let storeURL: URL = folder.appending(path: "SearchPlaces.store")
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let context: ModelContext = container.mainContext
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        var lastSpot: Place?
        for index in 0..<500 {
            let city = Place(id: "city-\(index)", name: "SyntheticCity\(index)", kind: .city)
            let area = Place(id: "area-\(index)", name: "SyntheticArea\(index)", kind: .area)
            area.parent = city
            let spot = Place(id: "spot-\(index)", name: "SyntheticSpot\(index)", kind: .spot)
            spot.parent = area
            context.insert(city)
            context.insert(area)
            context.insert(spot)
            if index < 100 {
                let photo = MediaItem(
                    id: "photo-\(index)",
                    captureDate: base.addingTimeInterval(Double(index) * 60),
                    title: "Item \(index)"
                )
                photo.place = spot
                context.insert(photo)
            }
            if index == 0 { lastSpot = spot }
        }
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let storeReady: Bool = await waitUntil { () -> Bool in
            !store.isInitialLoadInProgress && store.items.count == 100 && store.places.count == 1_500
        }
        XCTAssertTrue(storeReady)

        // 1. Initial warmUp runs prepareInitialOffMainThread; verify ancestor
        //    chain works (searching city name finds photo linked to child spot).
        await LibrarySearchIndex.warmUpNowForTests(store: store, people: [], context: context)
        let caughtUp: Bool = await waitUntil { () -> Bool in LibrarySearchIndex.isReady }
        XCTAssertTrue(caughtUp)

        let initialMatches: Set<String>? = LibrarySearchIndex.matchingIDs(
            query: "SyntheticCity0",
            store: store,
            people: [],
            personIndex: [:],
            context: context
        )
        XCTAssertEqual(initialMatches, ["photo-0"])

        // 2. Rename the spot via PlaceOverride and wait for the store's save
        //    observer to notice it, then exercise background warmUp followed by
        //    immediate exact == true search (zero blind window).
        let oldPlaceRev: Int = store.placeRevision
        let overrideEntity: String = String(describing: Moments.PlaceOverride.self)
        let oldOverrideRev: Int = store.searchSourceRevision(of: overrideEntity)
        let spot0 = try XCTUnwrap(lastSpot)
        let override = PlaceOverride(
            id: "override-spot-0",
            nameOverride: "RenamedHarborSpot",
            place: spot0
        )
        context.insert(override)
        try context.save()
        let placeUpdated: Bool = await waitUntil { () -> Bool in
            (store.placeRevision != oldPlaceRev || store.searchSourceRevision(of: overrideEntity) != oldOverrideRev)
                && store.places.first(where: { $0.id == "spot-0" })?.correctedName == "RenamedHarborSpot"
        }
        XCTAssertTrue(placeUpdated)

        // First trigger a background warmUp (exact == false) to exercise the
        // off-main placeAncestorsTask path, then immediately query exact == true.
        LibrarySearchIndex.warmUp(store: store, people: [], personIndex: [:], context: context)
        let renamedMatches: Set<String>? = LibrarySearchIndex.matchingIDs(
            query: "RenamedHarborSpot",
            store: store,
            people: [],
            personIndex: [:],
            context: context
        )
        XCTAssertEqual(renamedMatches, ["photo-0"])
        // Let any in-flight replica read settle before tearDown removes the store folder.
        _ = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
    }
}
