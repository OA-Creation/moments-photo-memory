import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// The app's own sync engine after an update that knows more fields, against
/// a stand-in zone. What is read again, and when, is in the package's
/// `UnreadFieldsTests`.
@MainActor
final class ReadAgainEngineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let clock = OSAllocatedUnfairLock<Date>(initialState: Date.now)
    private let mediaType: String = SyncRecordType.mediaItem.rawValue
    private var folder: URL!
    private var container: ModelContainer!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "ReadAgainEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        container = try MomentsPersistence.makeContainer(inMemory: true)
    }

    override func tearDown() {
        container = nil
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func open(_ fake: FakeCloudSyncBackend) async throws -> CloudSyncEngine {
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: folder.appending(path: "state"))],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
            deviceID: "synthetic-mac", scaleEnabled: { true }
        )
        let clock = self.clock
        await engine.testAttachFakeSyncBackend(fake)
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.start()
        return engine
    }

    private func pass(_ engine: CloudSyncEngine, times: Int = 1) async {
        for _ in 0..<times {
            clock.withLock { $0 = $0.addingTimeInterval(3600) }
            _ = await engine.reconcile(sharingScope: .wholeLibrary, localChanges: .unknown)
            _ = await engine.syncNow(readZone: true)
        }
    }

    private func hashes() throws -> [String: String?] {
        let items: [MediaItem] = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        return Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.perceptualHash) })
    }

    /// The record with a change tag, which only the server gives: without one
    /// every listing would ask for it again anyway.
    private func tagged(_ record: CKRecord) throws -> CKRecord {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        CKRecord(recordType: record.recordType, recordID: record.recordID).encodeSystemFields(with: archiver)
        archiver.encode("known", forKey: "ETag")
        archiver.finishEncoding()
        let coder = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        let copy = try XCTUnwrap(CKRecord(coder: coder))
        coder.finishDecoding()
        for name in record.allKeys() { copy[name] = record[name] }
        XCTAssertEqual(copy.recordChangeTag, "known")
        return copy
    }

    /// Two photos synced by a version that skipped one field of theirs, which
    /// the zone holds.
    private func syncWithAnOlderVersion() async throws -> FakeCloudSyncBackend {
        let context = container.mainContext
        let trip = Trip(id: "chosen", name: "Synthetic trip", updatedAt: t0)
        context.insert(trip)
        for id in ["p1", "p2"] {
            context.insert(MediaItem(id: id, captureDate: t0, width: 800, height: 600, trip: trip, updatedAt: t0))
        }
        try context.save()
        let fake = FakeCloudSyncBackend(initialZones: [zone])
        let engine = try await open(fake)
        await pass(engine, times: 3)
        await engine.stop()
        let photos: [CKRecord] = fake.records(in: zone).filter { $0.recordType == mediaType }
        XCTAssertEqual(photos.count, 2)
        let state = try SyncStateStore(folder: folder.appending(path: "state"))
        for photo in photos {
            let key = SyncRecordKey(.mediaItem, try XCTUnwrap(photo[SyncSchema.idField] as? String))
            let entry = try XCTUnwrap(state.baseEntry(for: key))
            let held = try tagged(photo)
            state.setBase(entry.record, recordName: entry.recordName,
                          systemFields: CloudKitRecordCoding.encodeSystemFields(held), recordChangeTag: held.recordChangeTag)
            held["perceptualHash"] = "synthetic"
            fake.seedRecord(held)
        }
        try state.flushBases()

        // What the older version would have left in its note.
        let file: URL = state.deviceListFile
        var note = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var understood = try XCTUnwrap(note["understood"] as? [String: String], "a complete first read is noted")
        understood[mediaType] = understood[mediaType]?.replacingOccurrences(of: "perceptualHash:string,", with: "")
        note["understood"] = understood
        try JSONSerialization.data(withJSONObject: note).write(to: file)
        return fake
    }

    func testAKnownRecordIsReadAgainAfterTheUpdateAndOnlyOnce() async throws {
        let fake = try await syncWithAnOlderVersion()
        let engine = try await open(fake)
        var maySend = await engine.testFormatsMaySend(for: .shared)
        XCTAssertFalse(maySend)
        await pass(engine)
        XCTAssertEqual(try hashes(), ["p1": "synthetic", "p2": "synthetic"])
        maySend = await engine.testFormatsMaySend(for: .shared)
        XCTAssertTrue(maySend)
        await engine.stop()

        let registry = SyncDeviceRegistry(
            file: try SyncStateStore(folder: folder.appending(path: "state")).deviceListFile, deviceID: "synthetic-mac", appVersion: "1",
            understands: SyncSchema.understanding(
                dailyCircles: DailyCirclesFlag.isEnabled, coupleRituals: CoupleRitualsFlag.isEnabled, voiceMemories: VoiceMemoriesFlag.isEnabled)
        )
        XCTAssertFalse(registry.needsRefetch)
    }

    func testAReadThatStopsTakesNothingOutAndGoesOnLater() async throws {
        let fake = try await syncWithAnOlderVersion()
        let engine = try await open(fake)
        fake.pointReadHook.withLock { $0 = { throw CKError(.networkFailure) } }
        await pass(engine)
        XCTAssertEqual(try hashes().count, 2)
        var maySend = await engine.testFormatsMaySend(for: .shared)
        XCTAssertFalse(maySend, "nothing leaves before the zone was read again")
        fake.pointReadHook.withLock { $0 = nil }
        await pass(engine, times: 2)
        XCTAssertEqual(try hashes(), ["p1": "synthetic", "p2": "synthetic"])
        maySend = await engine.testFormatsMaySend(for: .shared)
        XCTAssertTrue(maySend)
        await engine.stop()
    }

    /// The save as the engine builds it, without the read after the update.
    func testASaveSaysNothingOfAFieldThatWasNeverReadHere() async throws {
        let fake = try await syncWithAnOlderVersion()
        let engine = try await open(fake)
        await engine.testMarkZoneComplete(forZoneID: zone)
        let context = container.mainContext
        let photo = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>()).first { $0.id == "p1" })
        photo.timeZoneIdentifier = "Etc/GMT-1"
        photo.updatedAt = t0.addingTimeInterval(60)
        try context.save()
        _ = await engine.reconcile(sharingScope: .wholeLibrary, localChanges: .unknown)
        let saves: [CKRecord] = await engine.testBuildOutgoingRecords(forZoneID: zone).saves.filter { $0.recordType == mediaType }
        XCTAssertEqual(saves.count, 1)
        let named = Set(try XCTUnwrap(saves.first).changedKeys())
        XCTAssertTrue(named.contains("timeZoneIdentifier"))
        XCTAssertFalse(named.contains("perceptualHash"))
        await engine.stop()
    }
}
