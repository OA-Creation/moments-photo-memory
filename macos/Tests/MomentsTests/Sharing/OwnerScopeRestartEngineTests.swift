import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// The app's own sync engine against a stand-in zone: the server stored a
/// first save, the app quit before the answer, and the trip left the share.
/// The orders themselves are in the package's `OwnerScopeRestartTests`.
@MainActor
final class OwnerScopeRestartEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private var folder: URL!
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "OwnerScopeRestartEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func open(
        _ container: ModelContainer, state: String, fake: FakeCloudSyncBackend, scale: Bool,
        clock: OSAllocatedUnfairLock<Date>
    ) async throws -> CloudSyncEngine {
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: folder.appending(path: state))],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
            deviceID: "synthetic-mac", scaleEnabled: { scale }
        )
        await engine.testAttachFakeSyncBackend(fake)
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.start()
        return engine
    }

    /// One pass as the app runs it: work out the share, then sync.
    private func pass(_ engine: CloudSyncEngine, trips: Set<String>, clock: OSAllocatedUnfairLock<Date>) async {
        clock.withLock { $0 = $0.addingTimeInterval(3600) }
        _ = await engine.reconcile(sharingScope: .selectedTrips(trips), localChanges: .unknown)
        _ = await engine.syncNow(readZone: true)
    }

    private func words(in fake: FakeCloudSyncBackend) -> [String?] {
        fake.records(in: zone).compactMap {
            CloudKitRecordCoding.syncRecord(from: $0, expectedSpace: .shared, storeAsset: { _, _, _ in nil })
        }.filter { $0.type == .memory }.map { $0.string("text") }
    }

    /// A trip taken out of the share while nothing can be sent: the status
    /// says since when, also after a restart, until shared again or removed.
    func testTheStatusSaysSinceWhenARemovalWaits() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = container.mainContext
        let trip = Trip(id: "chosen", name: "Synthetic trip", updatedAt: t0)
        context.insert(trip)
        context.insert(MediaItem(id: "photo", captureDate: t0, width: 800, height: 600, trip: trip, updatedAt: t0))
        try context.save()
        let fake = FakeCloudSyncBackend(initialZones: [zone])
        let clock = OSAllocatedUnfairLock(initialState: Date.now)
        let first = try await open(container, state: "state", fake: fake, scale: true, clock: clock)
        for _ in 0..<3 { await pass(first, trips: ["chosen"], clock: clock) }
        var status = await first.status(for: .shared)
        XCTAssertNil(status.removalsSince, "Nothing was taken out")

        let before = Date.now
        _ = await first.reconcile(sharingScope: .selectedTrips([]), localChanges: .unknown)
        status = await first.status(for: .shared)
        let since = try XCTUnwrap(status.removalsSince)
        XCTAssertFalse(since < before)

        _ = await first.reconcile(sharingScope: .selectedTrips(["chosen"]), localChanges: .unknown)
        status = await first.status(for: .shared)
        XCTAssertNil(status.removalsSince, "Shared again, it is not waiting to be removed")

        _ = await first.reconcile(sharingScope: .selectedTrips([]), localChanges: .unknown)
        await first.stop()
        let second = try await open(container, state: "state", fake: fake, scale: true, clock: clock)
        _ = await second.reconcile(sharingScope: .selectedTrips([]), localChanges: .unknown)
        status = await second.status(for: .shared)
        XCTAssertEqual(status.removalsSince, .distantPast, "Queued before this start")

        for _ in 0..<3 { await pass(second, trips: [], clock: clock) }
        status = await second.status(for: .shared)
        XCTAssertNil(status.removalsSince, "Everything was removed")
        XCTAssertFalse(fake.records(in: zone).contains { $0.recordType == SyncRecordType.mediaItem.rawValue })
        await second.stop()
    }

    func testRestartAfterALandedFirstSaveRemovesTheCopyAndKeepsLaterWordsPrivate() async throws {
        for scale in [true, false] {
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            containers.append(container)
            let context = container.mainContext
            let trip = Trip(id: "chosen", name: "Synthetic trip", updatedAt: t0)
            let photo = MediaItem(id: "photo", captureDate: t0, width: 800, height: 600, trip: trip, updatedAt: t0)
            context.insert(trip)
            context.insert(photo)
            try context.save()
            let fake = FakeCloudSyncBackend(initialZones: [zone])
            let clock = OSAllocatedUnfairLock(initialState: Date.now)
            let state = "state-\(scale)"

            let first = try await open(container, state: state, fake: fake, scale: scale, clock: clock)
            // The first pass reads the zone's device list, the next ones send.
            for _ in 0..<3 { await pass(first, trips: ["chosen"], clock: clock) }
            let types = Set(fake.records(in: zone).map(\.recordType))
            XCTAssertTrue(types.isSuperset(of: [SyncRecordType.trip.rawValue, SyncRecordType.mediaItem.rawValue]), "\(types)")
            let memory = Memory(id: "draft", text: "first", authorAccountID: MomentsAccount.localID,
                                createdAt: t0, updatedAt: t0, mediaItem: photo)
            context.insert(memory)
            try context.save()
            _ = await first.reconcile(sharingScope: .selectedTrips(["chosen"]), localChanges: .unknown)
            let optional = await first.testCoordinator(for: .shared)
            let sync = try XCTUnwrap(optional)
            var landed = 0
            for case let .save(row, name, fields, change) in sync.outgoingBatch() where change.key.type == .memory {
                fake.seedRecord(try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                    from: row, space: .shared, recordName: name, zoneID: zone, systemFields: fields,
                    assetFile: { _ in nil }
                )))
                landed += 1
            }
            XCTAssertEqual(landed, 1)
            fake.removePendingRecordChanges(for: zone)
            await first.stop()

            // The trip left the share just before quitting. The words are
            // changed after the app has worked the share out again.
            let second = try await open(container, state: state, fake: fake, scale: scale, clock: clock)
            _ = await second.reconcile(sharingScope: .selectedTrips([]), localChanges: .unknown)
            memory.text = "private"
            memory.updatedAt = t0.addingTimeInterval(100)
            try context.save()
            for _ in 0..<3 { await pass(second, trips: [], clock: clock) }
            await second.stop()
            let third = try await open(container, state: state, fake: fake, scale: scale, clock: clock)
            for _ in 0..<2 { await pass(third, trips: [], clock: clock) }
            await third.stop()

            let left = Set(fake.records(in: zone).map(\.recordType))
            XCTAssertFalse(left.contains(SyncRecordType.trip.rawValue), "scale \(scale)")
            XCTAssertFalse(left.contains(SyncRecordType.mediaItem.rawValue), "scale \(scale)")
            XCTAssertFalse(words(in: fake).contains("private"), "scale \(scale)")
            let stored = try ModelContext(container).fetch(FetchDescriptor<Memory>()).map(\.text)
            XCTAssertEqual(stored, ["private"], "scale \(scale)")
            XCTAssertEqual(words(in: fake), [], "scale \(scale)")
        }
    }
}
