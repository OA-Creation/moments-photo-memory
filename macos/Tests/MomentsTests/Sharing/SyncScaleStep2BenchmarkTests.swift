import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import Moments
@testable import MomentsCore

/// Step 2 synthetic benchmarks comparing `SyncScaleFlag` OFF vs ON.
/// Runs at lightweight default scale (2,000 items) in normal test runs, and at
/// 50,000 items when `MOMENTS_SYNC_SCALE_BENCH=50000` is set in the environment.
@MainActor
final class SyncScaleStep2BenchmarkTests: XCTestCase {
    private let ownerAccount = "_synthetic-owner"
    private let partnerAccount = "_synthetic-partner"
    private let t0 = Date(timeIntervalSince1970: 1_786_100_000)
    private var folder: URL!
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "SyncScaleStep2Bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        SharingController.current = nil
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private var benchScale: Int {
        if let raw = ProcessInfo.processInfo.environment["MOMENTS_SYNC_SCALE_BENCH"],
           let parsed = Int(raw), parsed >= 500 {
            return parsed
        }
        return 2_000
    }

    private func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
    }

    private func makeTaggedCKRecord(
        recordType: String,
        recordName: String,
        zoneID: CKRecordZone.ID,
        changeTag: String
    ) throws -> CKRecord {
        let base = CKRecord(recordType: recordType, recordID: CKRecord.ID(recordName: recordName, zoneID: zoneID))
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        base.encodeSystemFields(with: archiver)
        archiver.encode(changeTag, forKey: "ETag")
        archiver.finishEncoding()
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        unarchiver.requiresSecureCoding = true
        return try XCTUnwrap(CKRecord(coder: unarchiver))
    }

    /// 1. 500 pending items `mirrorPendingIntoEngine` batch query count + timing.
    func testBenchmarkMirrorPendingBatchQueryCountAndTiming() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext
        let trip = Trip(id: "t-bm-mirror", name: "Mirror", updatedAt: t0)
        ctx.insert(trip)
        for i in 0..<500 {
            let item = MediaItem(id: "m-bm-\(i)", captureDate: t0.addingTimeInterval(Double(i)), width: 800, height: 600, title: "", trip: trip, updatedAt: t0)
            item.ownerAccountID = MomentsAccount.localID
            ctx.insert(item)
        }
        try ctx.save()

        let ownKey = Data(repeating: 0x55, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "bm-mirror-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)

        let engineOff = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .own, zoneID: zoneID, stateFolder: folder.appending(path: "bm-mirror-off", directoryHint: .isDirectory), recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { false }
        )
        let engineOn = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .own, zoneID: zoneID, stateFolder: folder.appending(path: "bm-mirror-on", directoryHint: .isDirectory), recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )
        _ = await engineOff.reconcile(sharingScope: nil)
        _ = await engineOn.reconcile(sharingScope: nil)

        let offBefore = await engineOff.testStoreRecordLookupCount()
        let offStart = ContinuousClock.now
        let offRegs = await engineOff.testMirrorPendingRegistrations(for: .own)
        let offMs = elapsedMs(since: offStart)
        let offLookups = await engineOff.testStoreRecordLookupCount() - offBefore

        let onBefore = await engineOn.testStoreRecordLookupCount()
        let onStart = ContinuousClock.now
        let onRegs = await engineOn.testMirrorPendingRegistrations(for: .own)
        let onMs = elapsedMs(since: onStart)
        let onLookups = await engineOn.testStoreRecordLookupCount() - onBefore

        XCTAssertEqual(offRegs.count, 500)
        XCTAssertEqual(onRegs, offRegs)
        XCTAssertEqual(offLookups, 500)
        XCTAssertEqual(onLookups, 0)

        let summary = String(
            format: "[Step2Bench mirrorPending 500] OFF: %d lookups (%.2f ms) | ON: %d lookups (%.2f ms)",
            offLookups, offMs, onLookups, onMs
        )
        print(summary)
    }

    /// 2. `isKnownAsIs` catch-up timing: OFF (`NSKeyedUnarchiver`) vs ON (`baseChangeTag`).
    func testBenchmarkIsKnownAsIsCatchUp() async throws {
        let count = benchScale
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "bm-tag-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)

        let engineOff = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: folder.appending(path: "bm-tag-off", directoryHint: .isDirectory))],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { false }
        )
        let engineOn = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: folder.appending(path: "bm-tag-on", directoryHint: .isDirectory))],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        let stateOffOpt = await engineOff.testStateStore(for: .shared)
        let stateOff = try XCTUnwrap(stateOffOpt)
        let stateOnOpt = await engineOn.testStateStore(for: .shared)
        let stateOn = try XCTUnwrap(stateOnOpt)

        var ckRecords: [CKRecord] = []
        ckRecords.reserveCapacity(count)
        let sampleTagged = try makeTaggedCKRecord(recordType: "MediaItem", recordName: "MediaItem:template", zoneID: zoneID, changeTag: "etag-0")
        let sampleFields = CloudKitRecordCoding.encodeSystemFields(sampleTagged)
        for i in 0..<count {
            let id = "m-tag-\(i)"
            let name = SyncRecordName.make(type: .mediaItem, id: id)
            let rec = SyncRecord(type: .mediaItem, id: id, fields: ["updatedAt": .date(t0)])
            stateOff.setBase(rec, recordName: name, systemFields: sampleFields, recordChangeTag: nil)
            stateOn.setBase(rec, recordName: name, systemFields: sampleFields, recordChangeTag: "etag-0")
            ckRecords.append(try makeTaggedCKRecord(recordType: "MediaItem", recordName: name, zoneID: zoneID, changeTag: "etag-0"))
        }
        try stateOff.flushBases()
        try stateOn.flushBases()
        _ = stateOff.allBaseKeys()
        _ = stateOn.allBaseKeys()
        stateOn.evictCleanShards()

        let offStart = ContinuousClock.now
        let offMatched = await engineOff.testCountKnownAsIs(ckRecords, in: .shared)
        let offMs = elapsedMs(since: offStart)

        let onStart = ContinuousClock.now
        let onMatched = await engineOn.testCountKnownAsIs(ckRecords, in: .shared)
        let onMs = elapsedMs(since: onStart)

        XCTAssertEqual(offMatched, count)
        XCTAssertEqual(onMatched, count)
        XCTAssertEqual(stateOn.residentBaseShardCount, 0)

        let summary = String(
            format: "[Step2Bench isKnownAsIs %d] OFF: %.2f ms | ON: %.2f ms (%.1fx faster)",
            count, offMs, onMs, offMs / max(onMs, 0.01)
        )
        print(summary)
    }

    /// 3. `refreshPartnerOthersTrips` partner routine edit timing: OFF (full table scan) vs ON (predicate + cache).
    func testBenchmarkRefreshPartnerOthersTrips() async throws {
        let ownCount = benchScale
        let partnerCount = max(50, ownCount / 50)
        let storeURL = folder.appending(path: "bm-partner.sqlite")
        let container = try MomentsPersistence.makeContainer(url: storeURL)
        containers.append(container)

        let ctx = ModelContext(container)
        let ownTrip = Trip(id: "t-bm-own", name: "Own", updatedAt: t0)
        let partnerTrip = Trip(id: "t-bm-partner", name: "Partner", updatedAt: t0)
        ctx.insert(ownTrip)
        ctx.insert(partnerTrip)

        var firstOwnPhoto: MediaItem?
        for i in 0..<ownCount {
            let item = MediaItem(id: "m-bm-own-\(i)", captureDate: t0, width: 100, height: 100, title: "", trip: ownTrip, updatedAt: t0)
            item.ownerAccountID = MomentsAccount.localID
            ctx.insert(item)
            if i == 0 { firstOwnPhoto = item }
            if i % 5_000 == 4_999 { try ctx.save() }
        }
        for i in 0..<partnerCount {
            let item = MediaItem(id: "m-bm-partner-\(i)", captureDate: t0, width: 100, height: 100, title: "", trip: partnerTrip, updatedAt: t0)
            item.ownerAccountID = partnerAccount
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            ctx.insert(item)
        }
        let mem = Memory(id: "mem-bm-1", text: "Bench", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: firstOwnPhoto)
        ctx.insert(mem)
        try ctx.save()

        let ownKey = Data(repeating: 0x66, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "bm-partner-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)

        let engineOff = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: folder.appending(path: "bm-partner-off", directoryHint: .isDirectory), phonePushOnly: true, isPartner: true, recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { false }
        )
        let engineOn = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: folder.appending(path: "bm-partner-on", directoryHint: .isDirectory), phonePushOnly: true, isPartner: true, recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        // Complete launch catch-up once.
        await engineOff.phoneSyncPrepare(saved: [], deleted: [])
        await engineOn.phoneSyncPrepare(saved: [], deleted: [])

        let iterations = 10
        let memKey = SyncRecordKey(.memory, "mem-bm-1")

        let offStart = ContinuousClock.now
        for _ in 0..<iterations {
            await engineOff.phoneSyncPrepare(saved: [memKey], deleted: [])
        }
        let offAvgMs = elapsedMs(since: offStart) / Double(iterations)

        // Cold first edit (predicate + column projection)
        let onColdStart = ContinuousClock.now
        await engineOn.phoneSyncPrepare(saved: [memKey], deleted: [])
        let onColdMs = elapsedMs(since: onColdStart)

        // Warm subsequent edits (cache hit)
        let onWarmStart = ContinuousClock.now
        for _ in 0..<iterations {
            await engineOn.phoneSyncPrepare(saved: [memKey], deleted: [])
        }
        let onWarmAvgMs = elapsedMs(since: onWarmStart) / Double(iterations)

        let offTrips = await engineOff.testPartnerOthersTrips(for: .own)
        let onTrips = await engineOn.testPartnerOthersTrips(for: .own)
        let offFetches = await engineOff.testPartnerOthersTripsFetchCount()
        let onFetches = await engineOn.testPartnerOthersTripsFetchCount()
        XCTAssertEqual(onTrips, offTrips)
        XCTAssertEqual(onTrips, ["t-bm-partner"])
        XCTAssertEqual(offFetches, iterations)
        XCTAssertEqual(onFetches, 1)

        let summary = String(
            format: "[Step2Bench partnerRefresh own=%d partner=%d] OFF avg: %.2f ms (%d scans) | ON cold: %.2f ms, warm avg: %.3f ms (%d scan)",
            ownCount, partnerCount, offAvgMs, offFetches, onColdMs, onWarmAvgMs, onFetches
        )
        print(summary)
    }

    /// 4. Off-main `removeReceivedRecords` main-thread max stall < 16 ms.
    func testBenchmarkRemoveReceivedRecordsMainThreadStall() async throws {
        let partnerCount = benchScale >= 50_000 ? 10_000 : 1_000
        let storeURL = folder.appending(path: "bm-remove.sqlite")
        let container = try MomentsPersistence.makeContainer(url: storeURL)
        containers.append(container)

        let ctx = ModelContext(container)
        let partnerTrip = Trip(id: "t-bm-rm", name: "Partner", updatedAt: t0)
        ctx.insert(partnerTrip)
        for i in 0..<partnerCount {
            let item = MediaItem(id: "m-bm-rm-\(i)", captureDate: t0, width: 100, height: 100, title: "", trip: partnerTrip, updatedAt: t0)
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            item.ownerAccountID = partnerAccount
            ctx.insert(item)
            if i % 2_000 == 1_999 { try ctx.save() }
        }
        try ctx.save()

        let settingsStore = try SyncStateStore(folder: folder.appending(path: "bm-rm-settings", directoryHint: .isDirectory))
        let controller = SharingController()
        controller.testSyncScaleEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: ownerAccount,
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(role: .participant)
        )

        var maxStallMs: Double = 0
        var lastTick = ContinuousClock.now
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2))
                let now = ContinuousClock.now
                let gap = elapsedMs(since: lastTick)
                // Subtract the 2ms nominal sleep to measure scheduler stall.
                maxStallMs = max(maxStallMs, max(0, gap - 2.0))
                lastTick = now
            }
        }

        let start = ContinuousClock.now
        try await controller.testRemoveReceivedRecords()
        let totalMs = elapsedMs(since: start)
        monitor.cancel()

        let verifyCtx = ModelContext(container)
        XCTAssertTrue(try verifyCtx.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertLessThan(maxStallMs, 16.0, "Off-main removeReceivedRecords must keep main-thread stall < 16 ms")

        let summary = String(
            format: "[Step2Bench removeReceived %d] total: %.2f ms | main-thread max stall: %.2f ms",
            partnerCount, totalMs, maxStallMs
        )
        print(summary)
    }
}
