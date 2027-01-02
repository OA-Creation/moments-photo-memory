import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// The app's own sync engine when the list of waiting changes is there and
/// cannot be read. The rules are in the package's `UnreadQueueTests`.
@MainActor
final class UnreadQueueEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let zone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "UnreadQueueEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// On the iPhone a deletion by hand is lost with the list: the next pass
    /// reads the zone from its start by itself, and the words are back.
    func testThePhoneReadsTheZoneFromItsStartBeforeItSends() async throws {
        for (circles, broken) in [(false, false), (true, false), (true, true)] {
            let state = folder.appending(path: "own-\(circles)-\(broken)", directoryHint: .isDirectory)
            try SyncStateStore(folder: state).saveEngineState(Data("opaque-saved-state".utf8), for: .privateDatabase)
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let context = container.mainContext
            let trip = Trip(id: "trip", name: "Synthetic trip", updatedAt: t0, updatedBy: MomentsAccount.localID)
            let photo = MediaItem(id: "photo", captureDate: t0, width: 800, height: 600, trip: trip, updatedAt: t0)
            photo.ownerAccountID = MomentsAccount.localID
            context.insert(trip)
            context.insert(photo)
            context.insert(memory("deleted", "gone", on: photo))
            context.insert(memory("edited", "before", on: photo))
            try context.save()
            let fake = FakeCloudSyncBackend(initialZones: [zone])
            let clock = OSAllocatedUnfairLock(initialState: Date.now)

            var engine = try await open(container, state: state, fake: fake, circles: circles, clock: clock)
            let all: Set<SyncRecordKey> = [
                SyncRecordKey(.trip, "trip"), SyncRecordKey(.mediaItem, "photo"),
                SyncRecordKey(.memory, "deleted"), SyncRecordKey(.memory, "edited")
            ]
            await engine.phoneSyncPrepare(saved: all, deleted: [])
            for _ in 0..<3 { await pass(engine, clock: clock) }
            XCTAssertEqual(words(in: fake), ["before", "gone"], "circles \(circles)")

            for row in try context.fetch(FetchDescriptor<Memory>()) {
                if row.id == "deleted" { context.delete(row) } else {
                    row.text = "after"
                    row.updatedAt = t0.addingTimeInterval(60)
                }
            }
            try context.save()
            await engine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "edited")], deleted: [SyncRecordKey(.memory, "deleted")])
            await engine.stop()
            try Data("{".utf8).write(to: state.appending(path: "pending.json"))

            engine = try await open(container, state: state, fake: fake, circles: circles, clock: clock)
            await engine.phoneSyncPrepare(saved: [], deleted: [])
            let early = await engine.testBuildOutgoingRecords(for: .own, now: clock.withLock { $0 })
            XCTAssertTrue(early.saves.isEmpty && early.deletes.isEmpty, "nothing goes out first, circles \(circles)")
            if broken {
                // One record iCloud does not hand over: the others still go.
                let record = try XCTUnwrap(fake.records(in: zone).first { text(of: $0) == "gone" })
                fake.unreadable.withLock { $0 = [record.recordID] }
                for _ in 0..<3 { await pass(engine, clock: clock) }
                XCTAssertEqual(words(in: fake), ["after", "gone"])
                fake.unreadable.withLock { $0 = [] }
                clock.withLock { $0 = $0.addingTimeInterval(3600) }
                _ = await engine.syncNow(readZone: true)
            }
            for _ in 0..<3 { await pass(engine, clock: clock) }

            let here = try ModelContext(container).fetch(FetchDescriptor<Memory>()).map(\.text).sorted()
            XCTAssertEqual(here, ["after", "gone"], "circles \(circles)")
            XCTAssertEqual(words(in: fake), ["after", "gone"], "circles \(circles)")
            XCTAssertFalse(try SyncStateStore(folder: state).isQueueUnread, "circles \(circles)")
            await engine.stop()
        }
    }

    private func memory(_ id: String, _ text: String, on photo: MediaItem) -> Memory {
        Memory(
            id: id, text: text, author: .me, authorAccountID: MomentsAccount.localID,
            createdAt: t0, updatedAt: t0, updatedBy: MomentsAccount.localID, mediaItem: photo
        )
    }

    private func open(
        _ container: ModelContainer, state: URL, fake: FakeCloudSyncBackend, circles: Bool,
        clock: OSAllocatedUnfairLock<Date>
    ) async throws -> CloudSyncEngine {
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(
                space: .own, zoneID: zone, stateFolder: state, phonePushOnly: true, isPartner: false, isOwner: true,
                recordNameKey: Data(repeating: 0x71, count: 32)
            )],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
            deviceID: "synthetic-phone", dailyCirclesEnabled: { circles }
        )
        await engine.testAttachFakeSyncBackend(fake)
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.start()
        return engine
    }

    /// Without asking for a read: an unread list asks by itself.
    private func pass(_ engine: CloudSyncEngine, clock: OSAllocatedUnfairLock<Date>) async {
        clock.withLock { $0 = $0.addingTimeInterval(3600) }
        _ = await engine.syncNow()
    }

    private func words(in fake: FakeCloudSyncBackend) -> [String] {
        fake.records(in: zone).compactMap(text(of:)).sorted()
    }

    private func text(of record: CKRecord) -> String? {
        let row = CloudKitRecordCoding.syncRecord(from: record, expectedSpace: .own, storeAsset: { _, _, _ in nil })
        return row?.type == .memory ? row?.string("text") : nil
    }
}
