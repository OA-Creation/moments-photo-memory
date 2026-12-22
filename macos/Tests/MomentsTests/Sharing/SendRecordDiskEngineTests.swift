import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// The app's own sync engine while the disk refuses the note of what is
/// about to be sent: the page says so, the app tries again by itself, and
/// both end once it is written. The orders are in the package's
/// `SendRecordDiskTests`.
@MainActor
final class SendRecordDiskEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)

    func testTheTroubleShowsUntilTheNoteCanBeWrittenAndNothingIsLost() async throws {
        for scale in [true, false] {
            let folder = FileManager.default.temporaryDirectory
                .appending(path: "SendRecordDiskEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            let state = folder.appending(path: "state", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let context = container.mainContext
            let trip = Trip(id: "chosen", name: "Synthetic trip", updatedAt: t0)
            context.insert(trip)
            context.insert(MediaItem(id: "photo", captureDate: t0, width: 800, height: 600, trip: trip, updatedAt: t0))
            try context.save()
            // A folder with something in it, in the note's place: every
            // write of it fails, while all other files can be written.
            let note = state.appending(path: "first-saves.json", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: note, withIntermediateDirectories: true)
            try Data().write(to: note.appending(path: "in-the-way"))

            let fake = FakeCloudSyncBackend(initialZones: [zone])
            let clock = OSAllocatedUnfairLock(initialState: Date.now)
            let engine = try CloudSyncEngine.makeForTesting(
                container: container, scope: .privateDatabase,
                zones: [.init(space: .shared, zoneID: zone, stateFolder: state)],
                accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
                previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
                deviceID: "synthetic-mac", scaleEnabled: { scale }
            )
            await engine.testAttachFakeSyncBackend(fake)
            await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
            await engine.start()

            // The first pass reads the zone's device list, the next ones send.
            for _ in 0..<4 { await pass(engine, clock: clock) }
            let types = Set(fake.records(in: zone).map(\.recordType))
            XCTAssertFalse(types.contains(SyncRecordType.trip.rawValue), "scale \(scale)")
            XCTAssertFalse(types.contains(SyncRecordType.mediaItem.rawValue), "scale \(scale)")
            let blocked = await engine.testStatus(for: .shared)
            XCTAssertEqual(blocked?.trouble, .notSavedHere, "scale \(scale)")
            XCTAssertNotNil(blocked?.lastErrorCode, "scale \(scale)")
            XCTAssertGreaterThan(blocked?.pendingCount ?? 0, 0, "scale \(scale)")

            try FileManager.default.removeItem(at: note)
            for _ in 0..<2 { await pass(engine, clock: clock) }
            let sent = Set(fake.records(in: zone).map(\.recordType))
            XCTAssertTrue(sent.isSuperset(of: [SyncRecordType.trip.rawValue, SyncRecordType.mediaItem.rawValue]), "\(sent)")
            let after = await engine.testStatus(for: .shared)
            XCTAssertNil(after?.trouble, "scale \(scale)")
            XCTAssertEqual(after?.pendingCount, 0, "scale \(scale)")
            await engine.stop()
        }
    }

    /// One pass as the app runs it: work out the share, then sync.
    private func pass(_ engine: CloudSyncEngine, clock: OSAllocatedUnfairLock<Date>) async {
        clock.withLock { $0 = $0.addingTimeInterval(3600) }
        _ = await engine.reconcile(sharingScope: .selectedTrips(["chosen"]), localChanges: .unknown)
        _ = await engine.syncNow(readZone: true)
    }
}
