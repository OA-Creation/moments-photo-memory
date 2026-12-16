import Foundation
import XCTest
@testable import MomentsCore

/// Step 1 unit and fault-injection tests for 2-A `MomentsCore/Sync` storage
/// scaling (`SyncScaleFlag`, cold-shard LRU + dirty pinning, `baseIndex`,
/// `names/` 256-shard migration & rollback, `pending.json` dirty/throttle,
/// `pendingRecordNames`, shard-bucketed scans, and `BaseEntry.recordChangeTag`).
final class SyncScaleStep1Tests: XCTestCase {
    private var folders: [URL] = []
    private let accounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount,
        partnerAccountID: SyncFixtures.partnerAccount
    )
    private let hmacKey = Data(repeating: 0x5A, count: 32)

    override func tearDown() {
        for folder in folders {
            try? FileManager.default.removeItem(at: folder)
        }
        folders.removeAll()
    }

    private func makeFolder() -> URL {
        let url = SyncFixtures.temporaryFolder()
        folders.append(url)
        return url
    }

    private func makeKeyedName(_ type: SyncRecordType, _ wireID: String) -> String {
        OwnZoneRecordName.make(type: type, wireID: wireID, key: hmacKey)
    }

    // MARK: 1. SyncScaleFlag (isolated UserDefaults suite, never .standard)

    func testSyncScaleFlagDefaultsOffAndReadsIsolatedSuite() {
        XCTAssertFalse(SyncScaleFlag.defaultEnabled)
        let suiteName = "moments.tests.sync-scale.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(SyncScaleFlag.isEnabled(in: defaults))
        SyncScaleFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(SyncScaleFlag.isEnabled(in: defaults))
        SyncScaleFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(SyncScaleFlag.isEnabled(in: defaults))
        SyncScaleFlag.setEnabled(nil, in: defaults)
        XCTAssertFalse(SyncScaleFlag.isEnabled(in: defaults))
    }

    // MARK: 2. Flag OFF strict equivalence

    func testFlagOffIsByteAndCallIdenticalToMain() throws {
        let folder = makeFolder()
        let state = try SyncStateStore(folder: folder, scaleEnabled: false, maxResidentShards: 4)
        let local = LookupCountingLocalStore()
        var now = SyncFixtures.t0
        let coordinator = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            local: local,
            recordNameBuilder: { [hmacKey] type, wireID in OwnZoneRecordName.make(type: type, wireID: wireID, key: hmacKey) },
            scaleEnabled: false,
            now: { now }
        )

        // Store 40 hashed/keyed records across many shards with a changeTag passed.
        var records: [SyncRecord] = []
        for i in 0..<40 {
            let rec = SyncFixtures.trip("trip-off-\(i)")
            records.append(rec)
            local.write(rec)
            let name = makeKeyedName(.trip, rec.id)
            state.setBase(rec, recordName: name, systemFields: Data("sf-\(i)".utf8), recordChangeTag: "etag-\(i)")
        }
        try state.flushBases()

        // No names/ directory; names.json exists; no LRU eviction when OFF.
        let top = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(top, ["bases", "names.json"])
        XCTAssertGreaterThan(state.residentBaseShardCount, 4, "OFF never evicts shards")

        // No recordChangeTag key written into bases/<xx>.json when OFF.
        let basesDir = folder.appendingPathComponent("bases", isDirectory: true)
        for file in try FileManager.default.contentsOfDirectory(atPath: basesDir.path) where file.hasSuffix(".json") {
            let json = try String(contentsOf: basesDir.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(json.contains("recordChangeTag"), "OFF must not write recordChangeTag")
        }

        // pending.json is always written on flush() even when idle.
        try coordinator.flush()
        try coordinator.flush()
        XCTAssertEqual(coordinator.pendingFlushWriteCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("pending.json").path))

        // Reconcile preserves original input order when OFF (observed via edited records calling consider -> local.apply/enqueue).
        // Create 12 new local records in a specific non-shard order and observe enqueue sequences.
        let orderStore = try SyncStateStore(folder: makeFolder(), scaleEnabled: false)
        let orderLocal = InMemorySyncLocalStore()
        let orderCoord = SyncCoordinator(accounts: accounts, state: orderStore, database: .privateDatabase, local: orderLocal, scaleEnabled: false)
        let input = (0..<30).map { SyncFixtures.trip("seq-\($0)") }
        for rec in input { orderLocal.write(rec) }
        orderCoord.reconcile(localRecords: input)
        let sequences = input.compactMap { orderCoord.pending.pending($0.key)?.sequence }
        XCTAssertEqual(sequences, sequences.sorted(), "OFF reconcile iterates input in original order")

        // didSave / fetched with recordChangeTag when OFF still omit recordChangeTag.
        let rec = SyncFixtures.trip("tag-off-trip")
        local.write(rec)
        coordinator.localRecordChanged(rec.key)
        let batch = coordinator.outgoingBatch(limit: 10)
        guard case .save(let wire, let name, _, let change) = batch.first else {
            return XCTFail("expected save")
        }
        coordinator.didSave(change, serverRecord: wire, recordName: name, systemFields: Data("sf".utf8), recordChangeTag: "etag-should-not-store")
        XCTAssertNil(state.baseEntry(for: rec.key)?.recordChangeTag)
        XCTAssertNil(state.baseChangeTag(for: rec.key))
        now = now.addingTimeInterval(1)
    }

    // MARK: 3. Cold-shard LRU, dirty pinning, evictCleanShards(), and baseIndex

    func testShardLRUEvictionDirtyPinningEvictCleanShardsAndBaseIndex() throws {
        let folder = makeFolder()
        let store = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 8)

        // Write records spanning at least 40 distinct base shards.
        var inserted: [SyncRecord] = []
        var touchedShards = Set<Int>()
        var idx = 0
        while touchedShards.count < 40 {
            let rec = SyncFixtures.trip("lru-\(idx)")
            idx += 1
            let shard = SyncStateStore.shardIndex(rec.key)
            if touchedShards.insert(shard).inserted {
                inserted.append(rec)
                let name = makeKeyedName(.trip, rec.id)
                store.setBase(rec, recordName: name, systemFields: Data("sf-\(idx)".utf8), recordChangeTag: "tag-\(idx)")
            }
        }

        // Before flush: all 40 dirty shards MUST remain pinned (never evicted!).
        XCTAssertEqual(store.residentBaseShardCount, 40)
        XCTAssertGreaterThanOrEqual(store.residentNameShardCount, 1)

        // After flush: dirty set clears and LRU trims to maxResidentShards (8).
        try store.flushBases()
        XCTAssertLessThanOrEqual(store.residentBaseShardCount, 8)
        XCTAssertLessThanOrEqual(store.residentNameShardCount, 8)

        // Dirty 3 shards while 8 are resident, then evictCleanShards(): only the 3 dirty stay pinned.
        let dirty3 = Array(inserted.prefix(3))
        for rec in dirty3 {
            var edited = rec
            edited["name"] = .string("Edited \(rec.id)")
            store.setBase(edited, recordName: makeKeyedName(.trip, rec.id), systemFields: Data("sf2".utf8), recordChangeTag: "tag2")
        }
        store.evictCleanShards()
        XCTAssertEqual(store.residentBaseShardCount, 3, "only dirty base shards remain pinned")
        // Verify dirty data survived eviction and flushes cleanly.
        try store.flushBases()
        store.evictCleanShards()
        XCTAssertEqual(store.residentBaseShardCount, 0)
        XCTAssertEqual(store.residentNameShardCount, 0)

        // Reopen cold: allBaseKeys() / hasAnyBase / hasBase / baseRecordName / baseChangeTag
        // build baseIndex streamingly WITHOUT populating resident shards!
        let cold = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 8)
        XCTAssertTrue(cold.hasAnyBase)
        let keys = Set(cold.allBaseKeys())
        XCTAssertEqual(keys, Set(inserted.map(\.key)))
        XCTAssertEqual(cold.residentBaseShardCount, 0, "baseIndex streaming scan must not retain shards in LRU")
        for rec in inserted {
            XCTAssertTrue(cold.hasBase(for: rec.key))
            XCTAssertEqual(cold.baseRecordName(for: rec.key), makeKeyedName(.trip, rec.id))
            XCTAssertNotNil(cold.baseChangeTag(for: rec.key))
        }
        XCTAssertEqual(cold.residentBaseShardCount, 0, "O(1) baseIndex queries must not load shards")

        // Incremental index sync on removeBase and reset.
        let firstKey = inserted[0].key
        cold.removeBase(firstKey)
        XCTAssertFalse(cold.hasBase(for: firstKey))
        XCTAssertNil(cold.baseRecordName(for: firstKey))
        XCTAssertNil(cold.baseChangeTag(for: firstKey))
        try cold.reset()
        XCTAssertFalse(cold.hasAnyBase)
        XCTAssertEqual(cold.allBaseKeys(), [])
    }

    // MARK: 4. Shard-bucketed anti-thrashing across reconcile / updateSharedKeys / initialScope / PhoneWriteRule

    func testShardBucketedScansPreventLRUThrashing() throws {
        let folder = makeFolder()
        let seedStore = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 16)
        let trip = SyncFixtures.trip("t-bucket")
        var records: [SyncRecord] = [trip]
        for i in 0..<1_200 {
            records.append(SyncFixtures.media("m-\(i)", trip: trip.id, day: "2024-01-\(String(format: "%02d", (i % 28) + 1))"))
        }
        for i in 0..<200 {
            records.append(SyncFixtures.place("p-\(i)", name: "Place \(i)"))
        }
        for rec in records {
            seedStore.setBase(rec, recordName: SyncRecordName.make(type: rec.type, id: rec.id), systemFields: Data("sf".utf8), recordChangeTag: "t1")
        }
        try seedStore.flushBases()

        // Cold store with small 16-shard LRU; shuffled input would thrash ~1,300+ reads without bucketing.
        let cold = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 16)
        let local = InMemorySyncLocalStore(records)
        let coord = SyncCoordinator(accounts: accounts, state: cold, database: .privateDatabase, local: local, scaleEnabled: true)
        let allKeys = Set(records.map(\.key))

        // First call builds baseIndex (<= 256 disk reads) + initialScope + updateSharedKeys.
        coord.updateSharedKeys(allKeys)
        XCTAssertLessThanOrEqual(cold.residentBaseShardCount, 16)
        let loadsBeforeReconcile = cold.baseShardDiskLoads
        // Shuffled deterministic order across all 256 shards.
        let shuffled = records.sorted { SyncDigest.hex($0.id + "s") < SyncDigest.hex($1.id + "s") }
        coord.reconcile(localRecords: shuffled)
        let loadsForReconcile = cold.baseShardDiskLoads - loadsBeforeReconcile
        XCTAssertLessThanOrEqual(loadsForReconcile, SyncStateStore.shardCount, "bucketed reconcile must load each shard at most once")
        XCTAssertLessThanOrEqual(cold.residentBaseShardCount, 16)
        XCTAssertTrue(coord.pending.isEmpty)

        // PhoneWriteRule.zoneRecords (via zoneDayKeys & zonePlaceNoteKeys) must also avoid thrashing and match OFF.
        cold.evictCleanShards()
        let loadsBeforeZone = cold.baseShardDiskLoads
        let daysON = coord.zoneDayKeys()
        let placesON = coord.zonePlaceNoteKeys()
        let loadsForZone = cold.baseShardDiskLoads - loadsBeforeZone
        XCTAssertLessThanOrEqual(loadsForZone, SyncStateStore.shardCount * 2)
        XCTAssertLessThanOrEqual(cold.residentBaseShardCount, 16)
        XCTAssertEqual(daysON.count, 28)
        XCTAssertEqual(placesON.count, 200)
    }

    // MARK: 5. names/ 256 shards: lazy create, migration, shard-128 crash, ON->OFF merge, new->old->new, restore cleanup

    func testNamesLazyCreationAndMigrationFromLegacyFile() throws {
        let folder = makeFolder()
        // Fresh ON store must NOT create names/ directory in init.
        let fresh = try SyncStateStore(folder: folder, scaleEnabled: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))
        fresh.setBase(SyncFixtures.trip("plain-id"), recordName: "Trip-plain-id", systemFields: nil)
        try fresh.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path), "plain names never create names/")

        // Build legacy store (flag OFF) with 400 keyed records producing names.json.
        let legacyFolder = makeFolder()
        let offStore = try SyncStateStore(folder: legacyFolder, scaleEnabled: false)
        var pairs: [(SyncRecord, String)] = []
        for i in 0..<400 {
            let rec = SyncFixtures.trip("legacy-\(i)")
            let name = makeKeyedName(.trip, rec.id)
            pairs.append((rec, name))
            offStore.setBase(rec, recordName: name, systemFields: nil)
        }
        try offStore.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyFolder.appendingPathComponent("names.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFolder.appendingPathComponent("names").path))

        // Reopen with flag ON: migrates to names/<00..ff>.json and deletes names.json.
        let onStore = try SyncStateStore(folder: legacyFolder, scaleEnabled: true, maxResidentShards: 12)
        for (rec, name) in pairs {
            XCTAssertEqual(onStore.key(type: .trip, hashedRecordName: name), rec.key)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFolder.appendingPathComponent("names.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyFolder.appendingPathComponent("names").path))
        XCTAssertLessThanOrEqual(onStore.residentNameShardCount, 12)
    }

    func testNamesMigrationCrashAtShard128RecoversIdempotentlyWithoutTouchingPending() throws {
        let folder = makeFolder()
        let offStore = try SyncStateStore(folder: folder, scaleEnabled: false)
        // Populate keys covering ALL 256 name shards.
        var covered = Set<Int>()
        var pairs: [(SyncRecord, String)] = []
        var i = 0
        while covered.count < 256 {
            let rec = SyncFixtures.trip("mig-\(i)")
            let name = makeKeyedName(.trip, rec.id)
            i += 1
            let shardIdx = Int(SyncDigest.value(SyncRecordType.trip.rawValue + "/" + name) % UInt64(SyncStateStore.shardCount))
            if covered.insert(shardIdx).inserted {
                pairs.append((rec, name))
                offStore.setBase(rec, recordName: name, systemFields: Data("sf".utf8))
            }
        }
        try offStore.flushBases()
        var pendingQueue = SyncPendingQueue()
        pendingQueue.enqueueSave(SyncRecordKey(.memory, "unsent-1"))
        try offStore.savePending(pendingQueue)
        let pendingBytesBefore = try Data(contentsOf: folder.appendingPathComponent("pending.json"))

        // Fault injection: throw at shard 128 during migration.
        enum SimulatedCrash: Error { case powerLoss }
        let crashing = try SyncStateStore(folder: folder, scaleEnabled: true)
        var writtenCount = 0
        crashing.beforeWriteMigratedNameShard = { shardIdx in
            if shardIdx == 128 { throw SimulatedCrash.powerLoss }
            writtenCount += 1
        }
        XCTAssertThrowsError(try crashing.migrateLegacyNamesIfNeeded())
        XCTAssertEqual(writtenCount, 128, "shards 0..127 were written before crash")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path), "names.json must survive crash before all shards finish")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("pending.json")), pendingBytesBefore, "pending.json must be untouched")

        // Relaunch without fault: migration replays idempotently, deletes names.json, and resolves all 256 shards.
        let recovered = try SyncStateStore(folder: folder, scaleEnabled: true)
        try recovered.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
        for (rec, name) in pairs {
            XCTAssertEqual(recovered.key(type: .trip, hashedRecordName: name), rec.key)
        }
        XCTAssertEqual(recovered.loadPending(), pendingQueue)
    }

    func testNamesOnToOffAutomaticRollbackMergesBackToSingleFile() throws {
        let folder = makeFolder()
        let onStore = try SyncStateStore(folder: folder, scaleEnabled: true)
        var pairs: [(SyncRecord, String)] = []
        for i in 0..<80 {
            let rec = SyncFixtures.trip("rollback-\(i)")
            let name = makeKeyedName(.trip, rec.id)
            pairs.append((rec, name))
            onStore.setBase(rec, recordName: name, systemFields: nil, recordChangeTag: "etag-\(i)")
        }
        try onStore.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))

        // Reopen with flag OFF: merges names/ in memory and writes names.json + deletes names/ on flush.
        let offStore = try SyncStateStore(folder: folder, scaleEnabled: false)
        for (rec, name) in pairs {
            XCTAssertEqual(offStore.key(type: .trip, hashedRecordName: name), rec.key)
        }
        try offStore.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))

        // Reopen OFF again to verify persisted single-file names.json is complete.
        let reopenedOff = try SyncStateStore(folder: folder, scaleEnabled: false)
        for (rec, name) in pairs {
            XCTAssertEqual(reopenedOff.key(type: .trip, hashedRecordName: name), rec.key)
        }
    }

    func testNewToOldToNewRoundTripMergesAndFiltersStaleKeys() throws {
        let folder = makeFolder()
        let r1 = SyncFixtures.trip("rt-deleted-on-old")
        let r2 = SyncFixtures.trip("rt-kept")
        let r3 = SyncFixtures.trip("rt-added-on-old")
        let n1 = makeKeyedName(.trip, r1.id)
        let n2 = makeKeyedName(.trip, r2.id)
        let n3 = makeKeyedName(.trip, r3.id)

        // Session 1: New binary (ON) writes r1, r2 to bases/ and names/.
        let s1 = try SyncStateStore(folder: folder, scaleEnabled: true)
        s1.setBase(r1, recordName: n1, systemFields: nil, recordChangeTag: "t1")
        s1.setBase(r2, recordName: n2, systemFields: nil, recordChangeTag: "t2")
        try s1.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))

        // Simulate Session 2 (old binary that ignores names/):
        // Remove r1 from its base shard, add r3 to bases/, and write a new legacy names.json containing only r3.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.dataEncodingStrategy = .base64
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.dataDecodingStrategy = .base64

        func shardURL(_ key: SyncRecordKey) -> URL {
            let idx = SyncStateStore.shardIndex(key)
            let name = (idx < 16 ? "0" : "") + String(idx, radix: 16) + ".json"
            return folder.appendingPathComponent("bases", isDirectory: true).appendingPathComponent(name)
        }
        // Delete r1 from bases/ without touching names/
        var shard1 = try decoder.decode([String: SyncStateStore.BaseEntry].self, from: Data(contentsOf: shardURL(r1.key)))
        shard1.removeValue(forKey: SyncStateStore.storageKey(r1.key))
        try encoder.encode(shard1).write(to: shardURL(r1.key), options: .atomic)
        // Add r3 to bases/ and legacy names.json
        var shard3 = (try? decoder.decode([String: SyncStateStore.BaseEntry].self, from: Data(contentsOf: shardURL(r3.key)))) ?? [:]
        shard3[SyncStateStore.storageKey(r3.key)] = SyncStateStore.BaseEntry(record: r3, recordName: n3, systemFields: nil)
        try encoder.encode(shard3).write(to: shardURL(r3.key), options: .atomic)
        let legacyNames: [String: SyncRecordKey] = ["Trip/" + n3: r3.key]
        try encoder.encode(legacyNames).write(to: folder.appendingPathComponent("names.json"), options: .atomic)

        // Session 3: Upgrade back to New binary (ON).
        let s3 = try SyncStateStore(folder: folder, scaleEnabled: true)
        XCTAssertEqual(s3.key(type: .trip, hashedRecordName: n3), r3.key)
        XCTAssertEqual(s3.key(type: .trip, hashedRecordName: n2), r2.key)
        XCTAssertNil(s3.key(type: .trip, hashedRecordName: n1), "stale key deleted on old binary must not match")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
    }

    func testForgetProgressAfterRestoreCleansShardedNamesDirectory() throws {
        let root = makeFolder()
        let accountFolder = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        try SyncStateStore(folder: accountFolder, scaleEnabled: true).saveSettings(
            SyncStateStore.Settings(scope: .selectedTrips(["t1"]), partnerAccountID: SyncFixtures.partnerAccount, role: .owner)
        )
        let engineFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .owner)
        let engine = try SyncStateStore(folder: engineFolder, scaleEnabled: true)
        let rec = SyncFixtures.trip("restore-hashed")
        let name = makeKeyedName(.trip, rec.id)
        engine.setBase(rec, recordName: name, systemFields: nil, recordChangeTag: "t1")
        try engine.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: engineFolder.appendingPathComponent("names").path))

        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(100))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: engineFolder.path).sorted()
        XCTAssertEqual(remaining, ["restored-from-backup.json"])
    }

    // MARK: 6. pending.json dirty flag, 0 throttle on saves/deletes, bulk .save throttle, and crash recovery

    func testPendingDirtyZeroIdleWritesAndZeroThrottleForMutations() throws {
        let folder = makeFolder()
        let state = try SyncStateStore(folder: folder, scaleEnabled: true)
        let local = InMemorySyncLocalStore()
        var clock = SyncFixtures.t0
        let coord = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            local: local,
            scaleEnabled: true,
            now: { clock }
        )

        // 0 idle writes when nothing mutated pending.
        for _ in 0..<5 { try coord.flush() }
        XCTAssertEqual(coord.pendingFlushWriteCount, 0)

        // Enqueue 1,200 saves: enqueueSave MUST flush immediately.
        for i in 0..<1_200 {
            let rec = SyncFixtures.trip("p-\(i)")
            local.write(rec)
            coord.localRecordChanged(rec.key)
        }
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 1)

        // Drain 200 via didSave inside throttle window (1,000 remaining > 500, elapsed < 2s): throttled!
        let batch1 = coord.outgoingBatch(limit: 200)
        for item in batch1 {
            if case .save(let wire, let name, _, let change) = item {
                coord.didSave(change, serverRecord: wire, recordName: name, systemFields: Data("sf".utf8), recordChangeTag: "t1")
            }
        }
        clock = clock.addingTimeInterval(0.1)
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 1, "bulk .save drain >500 inside throttle window skips rewrite")

        // New save inside throttle window MUST flush immediately (0 throttle).
        let extra = SyncFixtures.trip("p-extra")
        local.write(extra)
        coord.localRecordChanged(extra.key)
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 2, "enqueueSave must flush immediately")

        // Drain another 100 (throttled), then enqueueDelete MUST flush immediately.
        let batch2 = coord.outgoingBatch(limit: 100)
        for item in batch2 {
            if case .save(let wire, let name, _, let change) = item {
                coord.didSave(change, serverRecord: wire, recordName: name, systemFields: Data("sf".utf8), recordChangeTag: "t1")
            }
        }
        clock = clock.addingTimeInterval(0.1)
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 2)

        let deleteKey = SyncRecordKey(.trip, "p-0")
        local.remove(deleteKey)
        coord.localRecordDeleted(deleteKey)
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 3, "enqueueDelete must flush immediately")

        // didDelete MUST flush immediately even with >500 saves still pending.
        let deleteBatch = coord.outgoingBatch(limit: 10, deletesOnly: true)
        XCTAssertEqual(deleteBatch.count, 1)
        coord.didDelete(deleteBatch[0].change)
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 4, "didDelete must flush immediately")

        // discard (via discardIgnoredPending) MUST flush immediately.
        let ignoredKey = SyncRecordKey(.trip, "p-extra")
        coord.ignoresKey = { $0 == ignoredKey }
        XCTAssertTrue(coord.discardIgnoredPending())
        coord.ignoresKey = nil
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 5, "discard must flush immediately")

        // Drain 50 more (throttled), then flush(force: true) MUST flush immediately.
        let batch3 = coord.outgoingBatch(limit: 50)
        for item in batch3 {
            if case .save(let wire, let name, _, let change) = item {
                coord.didSave(change, serverRecord: wire, recordName: name, systemFields: Data("sf".utf8), recordChangeTag: "t1")
            }
        }
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 5)
        try coord.flush(force: true)
        XCTAssertEqual(coord.pendingFlushWriteCount, 6, "flush(force: true) must flush immediately")

        // removeAllPending MUST flush immediately.
        coord.removeAllPending()
        try coord.flush()
        XCTAssertEqual(coord.pendingFlushWriteCount, 7, "removeAll must flush immediately")
    }

    func testTenThousandSaveDrainThrottleReducesWritesByAtLeast85Percent() throws {
        func drainWrites(scaleEnabled: Bool) throws -> Int {
            let folder = makeFolder()
            let state = try SyncStateStore(folder: folder, scaleEnabled: scaleEnabled)
            let local = InMemorySyncLocalStore()
            var clock = SyncFixtures.t0
            let coord = SyncCoordinator(
                accounts: accounts,
                state: state,
                database: .privateDatabase,
                local: local,
                scaleEnabled: scaleEnabled,
                now: { clock }
            )
            for i in 0..<10_000 {
                let rec = SyncFixtures.trip("bulk-\(i)")
                local.write(rec)
                coord.localRecordChanged(rec.key)
            }
            try coord.flush()
            let initialWrites = coord.pendingFlushWriteCount
            while !coord.pending.isEmpty {
                let batch = coord.outgoingBatch(limit: 200)
                for item in batch {
                    if case .save(let wire, let name, _, let change) = item {
                        coord.didSave(change, serverRecord: wire, recordName: name, systemFields: Data("sf".utf8))
                    }
                }
                clock = clock.addingTimeInterval(0.01)
                try coord.flush()
            }
            return coord.pendingFlushWriteCount - initialWrites
        }

        let offWrites = try drainWrites(scaleEnabled: false)
        let onWrites = try drainWrites(scaleEnabled: true)
        XCTAssertEqual(offWrites, 50)
        let reduction = Double(offWrites - onWrites) / Double(offWrites)
        XCTAssertGreaterThanOrEqual(reduction, 0.85, "expected >=85% reduction, got \(reduction) (\(onWrites) vs \(offWrites))")
    }

    func testCrashInsideThrottleWindowNeverLosesPendingOrReplaysDelete() throws {
        let folder = makeFolder()
        let local = InMemorySyncLocalStore()
        let server = InMemorySyncServer()
        var clock = SyncFixtures.t0
        let total = 1_200
        for i in 0..<total {
            local.write(SyncFixtures.trip("crash-\(i)"))
        }

        do {
            let state = try SyncStateStore(folder: folder, scaleEnabled: true)
            let coord = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: local, scaleEnabled: true, now: { clock })
            coord.reconcile(localRecords: Array(local.records.values))
            try coord.flush()
            XCTAssertEqual(coord.pendingFlushWriteCount, 1)

            // Upload batch 1 (200 saves) via server and flush inside throttle window.
            let batch1 = coord.outgoingBatch(limit: 200)
            for item in batch1 {
                if case .save(let wire, let name, let sf, let change) = item {
                    let result = server.save(wire, recordName: name, systemFields: sf)
                    if case .saved(let stored, let newSF) = result {
                        coord.didSave(change, serverRecord: stored, recordName: name, systemFields: newSF, recordChangeTag: "etag")
                    }
                }
            }
            clock = clock.addingTimeInterval(0.1)
            try coord.flush()
            // pending.json rewrite was skipped; bases/ was written.
            XCTAssertEqual(coord.pendingFlushWriteCount, 1)
            XCTAssertEqual(coord.pending.count, total - 200)
            // Simulated crash: drop state & coord without calling flush(force: true).
        }

        // Reopen after crash: disk pending.json is a strict superset (all 1,200 present, 0 lost!).
        let recoveredState = try SyncStateStore(folder: folder, scaleEnabled: true)
        let recoveredCoord = SyncCoordinator(accounts: accounts, state: recoveredState, database: .privateDatabase, local: local, scaleEnabled: true, now: { clock })
        XCTAssertEqual(recoveredCoord.pending.count, total, "disk pending.json must hold strict superset after crash in throttle window")
        XCTAssertEqual(recoveredState.allBaseKeys().count, 200, "bases/ was flushed ahead of pending.json")

        // Also test delete completed while >500 saves remain: must NOT replay after crash.
        let delKey = SyncRecordKey(.trip, "crash-0")
        local.remove(delKey)
        recoveredCoord.localRecordDeleted(delKey)
        try recoveredCoord.flush()
        let delBatch = recoveredCoord.outgoingBatch(limit: 10, deletesOnly: true)
        XCTAssertEqual(delBatch.count, 1)
        if case .delete(let type, let name, let change) = delBatch[0] {
            _ = server.delete(type, recordName: name)
            recoveredCoord.didDelete(change)
        }
        try recoveredCoord.flush()

        // Crash again right after didDelete + flush(): delete must be gone from disk!
        let afterDeleteState = try SyncStateStore(folder: folder, scaleEnabled: true)
        let afterDeleteCoord = SyncCoordinator(accounts: accounts, state: afterDeleteState, database: .privateDatabase, local: local, scaleEnabled: true, now: { clock })
        XCTAssertNil(afterDeleteCoord.pending.pending(delKey), "completed delete must never be replayed after crash")

        // Finish draining remaining saves idempotently to server.
        let driver = InMemorySyncDriver(coordinator: afterDeleteCoord, server: server)
        while !afterDeleteCoord.pending.isEmpty {
            driver.send()
        }
        try afterDeleteCoord.flush()
        XCTAssertEqual(server.recordCount, total - 1)
        XCTAssertTrue(afterDeleteCoord.pending.isEmpty)
    }

    // MARK: 7. pendingRecordNames equivalence & 0 local.record(for:) calls

    func testPendingRecordNamesMatchesOutgoingBatchWithZeroLocalLookups() throws {
        let folder = makeFolder()
        let state = try SyncStateStore(folder: folder, scaleEnabled: true)
        let countingLocal = LookupCountingLocalStore()
        let coord = SyncCoordinator(
            accounts: accounts,
            state: state,
            database: .privateDatabase,
            local: countingLocal,
            recordNameBuilder: { [hmacKey] type, wireID in OwnZoneRecordName.make(type: type, wireID: wireID, key: hmacKey) },
            scaleEnabled: true
        )

        // Mix of plain/keyed, per-account favorite (:local-me -> wire account), saves, deletes, ignored, phone mode.
        let trip = SyncFixtures.trip("t-prn")
        let photo = SyncFixtures.media("m-prn", trip: trip.id)
        let mem = SyncFixtures.memory("mem-prn", media: photo.id, text: "hello")
        let comment = SyncFixtures.comment("c-prn", memory: mem.id, text: "reply")
        let fav = SyncFixtures.favorite(media: photo.id, on: true)
        let deletedTrip = SyncFixtures.trip("t-del")
        let ignoredTrip = SyncFixtures.trip("t-ignored")

        for rec in [trip, photo, mem, comment, fav, ignoredTrip] {
            countingLocal.write(rec)
            coord.localRecordChanged(rec.key)
        }
        state.setBase(deletedTrip, recordName: makeKeyedName(.trip, deletedTrip.id), systemFields: nil)
        coord.localRecordDeleted(deletedTrip.key)

        // Test formats gate before fetchFromStartCompleted -> returns [].
        let registry = SyncDeviceRegistry(
            file: state.deviceListFile,
            deviceID: "00000000-0000-4000-8000-000000000001",
            appVersion: "test"
        )
        coord.formats = registry
        countingLocal.recordLookupCount = 0
        XCTAssertEqual(coord.pendingRecordNames(limit: 500), [])
        XCTAssertEqual(countingLocal.recordLookupCount, 0)
        registry.fetchFromStartCompleted()

        // Test ignoresKey discarding + full list equivalence.
        coord.ignoresKey = { $0 == ignoredTrip.key }
        countingLocal.recordLookupCount = 0
        let names = coord.pendingRecordNames(limit: 500)
        XCTAssertEqual(countingLocal.recordLookupCount, 0, "pendingRecordNames must make 0 local.record(for:) calls")

        let expected: [PendingRecordRegistration] = coord.outgoingBatch(limit: 500, markInFlight: false).map { item in
            switch item {
            case .save(_, let name, _, _): return .save(recordName: name)
            case .delete(_, let name, _): return .delete(recordName: name)
            }
        }
        XCTAssertEqual(names, expected)

        // Test deletesOnly == true.
        countingLocal.recordLookupCount = 0
        let delOnly = coord.pendingRecordNames(limit: 500, deletesOnly: true)
        XCTAssertEqual(countingLocal.recordLookupCount, 0)
        XCTAssertEqual(delOnly, [.delete(recordName: makeKeyedName(.trip, deletedTrip.id))])

        // Test isPhoneMode wordsFirst ordering.
        coord.isPhoneMode = true
        countingLocal.recordLookupCount = 0
        let phoneNames = coord.pendingRecordNames(limit: 500)
        XCTAssertEqual(countingLocal.recordLookupCount, 0)
        let phoneExpected: [PendingRecordRegistration] = coord.outgoingBatch(limit: 500, markInFlight: false).map { item in
            switch item {
            case .save(_, let name, _, _): return .save(recordName: name)
            case .delete(_, let name, _): return .delete(recordName: name)
            }
        }
        XCTAssertEqual(phoneNames, phoneExpected)
    }

    // MARK: 8. recordChangeTag bidirectional JSON compatibility & applyCheckingPresence

    func testBaseEntryRecordChangeTagBidirectionalJSONAndCoordinatorPassthrough() throws {
        struct LegacyBaseEntry: Equatable, Codable {
            var record: SyncRecord
            var recordName: String
            var systemFields: Data?
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.dataEncodingStrategy = .base64
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.dataDecodingStrategy = .base64

        let rec = SyncFixtures.trip("t-json")
        // Old JSON -> new BaseEntry decodes nil tag.
        let legacyData = try encoder.encode(LegacyBaseEntry(record: rec, recordName: "Trip-t-json", systemFields: Data("sf".utf8)))
        let decodedNew = try decoder.decode(SyncStateStore.BaseEntry.self, from: legacyData)
        XCTAssertNil(decodedNew.recordChangeTag)

        // New BaseEntry with nil tag encodes byte-identically to LegacyBaseEntry.
        let newNilData = try encoder.encode(SyncStateStore.BaseEntry(record: rec, recordName: "Trip-t-json", systemFields: Data("sf".utf8), recordChangeTag: nil))
        XCTAssertEqual(newNilData, legacyData)

        // New JSON with tag -> old LegacyBaseEntry ignores unknown key cleanly.
        let newTagData = try encoder.encode(SyncStateStore.BaseEntry(record: rec, recordName: "Trip-t-json", systemFields: Data("sf".utf8), recordChangeTag: "etag-99"))
        let decodedLegacy = try decoder.decode(LegacyBaseEntry.self, from: newTagData)
        XCTAssertEqual(decodedLegacy.recordName, "Trip-t-json")
        let decodedWithTag = try decoder.decode(SyncStateStore.BaseEntry.self, from: newTagData)
        XCTAssertEqual(decodedWithTag.recordChangeTag, "etag-99")

        // Coordinator passthrough: fetched, didSave, saveConflicted persist recordChangeTag when ON.
        let folder = makeFolder()
        let state = try SyncStateStore(folder: folder, scaleEnabled: true)
        let local = RejectingLocalStore()
        let coord = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: local, scaleEnabled: true)

        let t1 = SyncFixtures.trip("t-fetch")
        coord.fetched(accounts.toWire(t1), recordName: "Trip-t-fetch", systemFields: Data("sf1".utf8), recordChangeTag: "tag-fetch")
        XCTAssertEqual(state.baseChangeTag(for: t1.key), "tag-fetch")

        var t1Edited = t1
        t1Edited["name"] = .string("Renamed")
        t1Edited["updatedAt"] = .date(SyncFixtures.at(10))
        local.write(t1Edited)
        coord.localRecordChanged(t1.key)
        let saveItem = try XCTUnwrap(coord.outgoingBatch(limit: 10).first)
        if case .save(let wire, let name, _, let change) = saveItem {
            coord.didSave(change, serverRecord: wire, recordName: name, systemFields: Data("sf2".utf8), recordChangeTag: "tag-save")
        }
        XCTAssertEqual(state.baseChangeTag(for: t1.key), "tag-save")

        var t1Local = t1Edited
        t1Local["name"] = .string("Local Conflict")
        t1Local["updatedAt"] = .date(SyncFixtures.at(20))
        local.write(t1Local)
        coord.localRecordChanged(t1.key)
        let conflictItem = try XCTUnwrap(coord.outgoingBatch(limit: 10).first)
        var t1Server = t1Edited
        t1Server["name"] = .string("Server Conflict")
        t1Server["updatedAt"] = .date(SyncFixtures.at(30))
        coord.saveConflicted(conflictItem.change, serverRecord: accounts.toWire(t1Server), recordName: "Trip-t-fetch", systemFields: Data("sf3".utf8), recordChangeTag: "tag-conflict")
        XCTAssertEqual(state.baseChangeTag(for: t1.key), "tag-conflict")
        try coord.flush()

        // Persists across reopen.
        let reopened = try SyncStateStore(folder: folder, scaleEnabled: true)
        XCTAssertEqual(reopened.baseChangeTag(for: t1.key), "tag-conflict")

        // applyCheckingPresence default: if local store rejects record, base is removed.
        let rejected = SyncFixtures.trip("t-reject")
        local.rejectKeys.insert(rejected.key)
        coord.fetched(accounts.toWire(rejected), recordName: "Trip-t-reject", systemFields: Data("sf".utf8), recordChangeTag: "tag-r")
        XCTAssertFalse(state.hasBase(for: rejected.key), "failed applyCheckingPresence must remove base")
    }
}

private final class LookupCountingLocalStore: SyncLocalStore {
    private let backing = InMemorySyncLocalStore()
    var recordLookupCount = 0

    func write(_ record: SyncRecord) { backing.write(record) }
    func remove(_ key: SyncRecordKey) { backing.remove(key) }

    func record(for key: SyncRecordKey) -> SyncRecord? {
        recordLookupCount += 1
        return backing.record(for: key)
    }

    func apply(_ record: SyncRecord) { backing.apply(record) }

    @discardableResult
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { backing.applyDeletion(key) }
}

private final class RejectingLocalStore: SyncLocalStore {
    private let backing = InMemorySyncLocalStore()
    var rejectKeys = Set<SyncRecordKey>()

    func write(_ record: SyncRecord) { backing.write(record) }

    func record(for key: SyncRecordKey) -> SyncRecord? { backing.record(for: key) }

    func apply(_ record: SyncRecord) {
        if rejectKeys.contains(record.key) { return }
        backing.apply(record)
    }

    @discardableResult
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { backing.applyDeletion(key) }
}
