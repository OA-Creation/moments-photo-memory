import Foundation
import SwiftData
import XCTest
@testable import Moments

/// The scan store must be made and dropped away from the main actor, and the
/// work it reports must still be found on a synthetic in-memory store.
@MainActor
final class PeopleScanStoreReleaseTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String = ""

    override func setUp() {
        super.setUp()
        suiteName = "PeopleScanStoreReleaseTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = ""
        super.tearDown()
    }

    private func makeContainer() throws -> ModelContainer {
        try MomentsPersistence.makeContainer(inMemory: true)
    }

    func testHasWorkFindsPendingFaceAndScannedPhotosMakeNone() async throws {
        let container: ModelContainer = try makeContainer()
        let context: ModelContext = container.mainContext
        context.insert(MediaItem(id: "synthetic-photo-a"))
        context.insert(MediaItem(id: "synthetic-photo-b"))
        try context.save()

        // Two photos nobody has scanned yet: there is work.
        let pending: Bool = try await PeopleScanController.hasWork(container: container, defaults: defaults)
        XCTAssertTrue(pending)

        // Both scanned and stored as plain faces: nothing left to do.
        let store: PeopleScanStore = PeopleScanStore(modelContainer: container)
        let results: [PeopleScanResult] = [
            PeopleScanResult(mediaID: "synthetic-photo-a", faces: []),
            PeopleScanResult(mediaID: "synthetic-photo-b", faces: [])
        ]
        try await store.save(results: results, scannedIDs: ["synthetic-photo-a", "synthetic-photo-b"], version: 1)
        defaults.set(PeopleScanStore.groupingVersion, forKey: PeopleScanStore.groupingVersionKey)

        let done: Bool = try await PeopleScanController.hasWork(container: container, defaults: defaults)
        XCTAssertFalse(done)
    }

    func testTrashedPhotoIsNotScheduledOrWrittenAfterAnInFlightScan() async throws {
        let container: ModelContainer = try makeContainer()
        let context: ModelContext = container.mainContext
        let live = MediaItem(id: "synthetic-live-photo")
        let trashed = MediaItem(id: "synthetic-trashed-photo")
        trashed.deletedAt = .now
        context.insert(live)
        context.insert(trashed)
        try context.save()

        let descriptors: [PeopleMediaDescriptor] = try await PeopleScanController.pendingDescriptors(container: container)
        XCTAssertEqual(descriptors.map(\.id), ["synthetic-live-photo"])

        let liveScan = PeopleScanResult(mediaID: "synthetic-live-photo", faces: [FaceObservationDraft(
            rect: (x: 0.1, y: 0.1, w: 0.2, h: 0.2), quality: 0.9, embedding: Data([0, 0, 128, 63]), cropData: Data([1])
        )])
        // Model detection finishing after a live photo is moved to Recently Deleted.
        XCTAssertEqual(RecentlyDeleted.moveToTrash([live], context: context), ["synthetic-live-photo"])
        try await PeopleScanController.save(container: container, results: [liveScan], scannedIDs: ["synthetic-live-photo"], failedIDs: ["synthetic-live-photo"])

        let trashedScan = PeopleScanResult(mediaID: "synthetic-trashed-photo", faces: liveScan.faces)
        // Model a second detector result released after permanent purge.
        XCTAssertEqual(RecentlyDeleted.deletePermanently([trashed], context: context, previewFiles: nil), 1)
        try await PeopleScanController.save(container: container, results: [trashedScan], scannedIDs: ["synthetic-trashed-photo"], failedIDs: ["synthetic-trashed-photo"])

        let check = ModelContext(container)
        let faces = try check.fetch(FetchDescriptor<FaceObservation>())
        let records = try check.fetch(FetchDescriptor<FaceScanRecord>())
        XCTAssertFalse(faces.contains { ["synthetic-live-photo", "synthetic-trashed-photo"].contains($0.mediaID) })
        XCTAssertFalse(records.contains { ["synthetic-live-photo", "synthetic-trashed-photo"].contains($0.id) })
        XCTAssertNil(try check.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "synthetic-trashed-photo" })).first)
    }

    func testHasWorkFindsPendingClusterAfterEveryPhotoWasScanned() async throws {
        let container: ModelContainer = try makeContainer()
        let context: ModelContext = container.mainContext
        context.insert(MediaItem(id: "synthetic-photo-c"))
        let face: FaceObservation = FaceObservation(
            id: "synthetic-face-c",
            mediaID: "synthetic-photo-c",
            rect: (0.1, 0.1, 0.2, 0.2),
            embedding: Data([0, 0, 128, 63]),
            cropData: Data([1]),
            quality: 0.9,
            clusterID: "pending-synthetic-face-c"
        )
        context.insert(face)
        context.insert(FaceScanRecord(id: "synthetic-photo-c"))
        try context.save()

        defaults.set(PeopleScanStore.groupingVersion, forKey: PeopleScanStore.groupingVersionKey)
        let pending: Bool = try await PeopleScanController.hasWork(container: container, defaults: defaults)
        XCTAssertTrue(pending, "A face still in its pending cluster is work for the next scan")
    }

    func testHasWorkFindsOlderGroupingVersion() async throws {
        let container: ModelContainer = try makeContainer()
        let olderVersion: Int = PeopleScanStore.groupingVersion - 1
        defaults.set(olderVersion, forKey: PeopleScanStore.groupingVersionKey)

        let pending: Bool = try await PeopleScanController.hasWork(container: container, defaults: defaults)
        XCTAssertTrue(pending, "An older grouping version requires another scan")
    }

    func testScanStepsStillReadAndWriteThroughTheirOwnStores() async throws {
        let container: ModelContainer = try makeContainer()
        let context: ModelContext = container.mainContext
        context.insert(MediaItem(id: "synthetic-photo-d"))
        try context.save()

        let descriptors: [PeopleMediaDescriptor] = try await PeopleScanController.pendingDescriptors(container: container)
        XCTAssertEqual(descriptors.map(\.id), ["synthetic-photo-d"])

        let results: [PeopleScanResult] = [PeopleScanResult(mediaID: "synthetic-photo-d", faces: [])]
        try await PeopleScanController.save(container: container, results: results, scannedIDs: ["synthetic-photo-d"])

        let snapshot: PeopleStoreAssignmentSnapshot = try await PeopleScanController.assignmentSnapshot(container: container)
        XCTAssertEqual(snapshot.faces.count, 0)
        XCTAssertEqual(snapshot.people.count, 0)

        try await PeopleScanController.apply(container: container, assignments: [], snapshots: [])
        let records: [FaceScanRecord] = try ModelContext(container).fetch(FetchDescriptor<FaceScanRecord>())
        XCTAssertEqual(records.map(\.id), ["synthetic-photo-d"])
    }
}
