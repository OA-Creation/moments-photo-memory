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

    func testSyncScaleFlagDefaultsOnAndSupportsKillSwitchInIsolatedSuite() {
        XCTAssertTrue(SyncScaleFlag.defaultEnabled)
        let suiteName = "moments.tests.sync-scale.\(UUID().uuidString)"
        let defaults = temporaryDefaults(suiteName)!

        XCTAssertTrue(SyncScaleFlag.isEnabled(in: defaults))
        SyncScaleFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(SyncScaleFlag.isEnabled(in: defaults))
        SyncScaleFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(SyncScaleFlag.isEnabled(in: defaults))
        // Simulate `-MomentsSyncScale NO` / `-MomentsSyncScale YES` launch argument strings.
        defaults.set("NO", forKey: SyncScaleFlag.defaultsKey)
        XCTAssertFalse(SyncScaleFlag.isEnabled(in: defaults))
        defaults.set("YES", forKey: SyncScaleFlag.defaultsKey)
        XCTAssertTrue(SyncScaleFlag.isEnabled(in: defaults))
        SyncScaleFlag.setEnabled(nil, in: defaults)
        XCTAssertTrue(SyncScaleFlag.isEnabled(in: defaults))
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
        coordinator.updateSharedKeys([rec.key])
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
        // Shuffled deterministic order across all 256 shards: cached comparableDigest makes reconcile 0 disk loads!
        let shuffled = records.sorted { SyncDigest.hex($0.id + "s") < SyncDigest.hex($1.id + "s") }
        coord.reconcile(localRecords: shuffled)
        let loadsForReconcile = cold.baseShardDiskLoads - loadsBeforeReconcile
        XCTAssertEqual(loadsForReconcile, 0, "warm reconcile on unchanged records must load 0 base shards")
        XCTAssertLessThanOrEqual(cold.residentBaseShardCount, 16)
        XCTAssertTrue(coord.pending.isEmpty)

        // PhoneWriteRule.zoneRecords (via zoneDayKeys & zonePlaceNoteKeys) must also avoid thrashing and match OFF exactly.
        cold.evictCleanShards()
        let loadsBeforeZone = cold.baseShardDiskLoads
        let daysON = coord.zoneDayKeys()
        let placesON = coord.zonePlaceNoteKeys()
        let loadsForZone = cold.baseShardDiskLoads - loadsBeforeZone
        XCTAssertLessThanOrEqual(loadsForZone, SyncStateStore.shardCount * 2)
        XCTAssertLessThanOrEqual(cold.residentBaseShardCount, 16)

        let offState = try SyncStateStore(folder: folder, scaleEnabled: false)
        let offCoord = SyncCoordinator(accounts: accounts, state: offState, database: .privateDatabase, local: local, scaleEnabled: false)
        XCTAssertEqual(daysON, offCoord.zoneDayKeys())
        XCTAssertEqual(placesON, offCoord.zonePlaceNoteKeys())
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
        let onStore = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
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
        let s1 = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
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
        let s3 = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
        XCTAssertEqual(s3.key(type: .trip, hashedRecordName: n3), r3.key)
        XCTAssertEqual(s3.key(type: .trip, hashedRecordName: n2), r2.key)
        XCTAssertNil(s3.key(type: .trip, hashedRecordName: n1), "stale key deleted on old binary must not match")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
    }

    func testForgetProgressAfterRestoreCleansShardedNamesDirectory() throws {
        let root = makeFolder()
        let accountFolder = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        try SyncStateStore(folder: accountFolder, scaleEnabled: true, journalLimit: 0).saveSettings(
            SyncStateStore.Settings(scope: .selectedTrips(["t1"]), partnerAccountID: SyncFixtures.partnerAccount, role: .owner)
        )
        let engineFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .owner)
        let engine = try SyncStateStore(folder: engineFolder, scaleEnabled: true, journalLimit: 0)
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
        coord.updateSharedKeys(Set(local.records.keys))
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
        coord.updateSharedKeys(Set(local.records.keys))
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
            coord.updateSharedKeys(Set(local.records.keys))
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
            coord.updateSharedKeys(Set(local.records.keys))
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
        afterDeleteCoord.updateSharedKeys(Set(local.records.keys))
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
        coord.updateSharedKeys([trip.key, photo.key, mem.key, comment.key, fav.key, ignoredTrip.key], wholeLibrary: true)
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
        coord.updateSharedKeys([t1.key])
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

    // MARK: 9. Review blockers: strict I/O fault injection, stale-key pruning, warm reconcile, and edge cases

    func testMigrationReadErrorsNeverDeleteSourceOrTruncateTargetShard() throws {
        enum IOError: Error { case transientRead }
        let folder = makeFolder()
        let off = try SyncStateStore(folder: folder, scaleEnabled: false)
        let r1 = SyncFixtures.trip("io-r1")
        let r2 = SyncFixtures.trip("io-r2")
        let n1 = makeKeyedName(.trip, r1.id)
        let n2 = makeKeyedName(.trip, r2.id)
        off.setBase(r1, recordName: n1, systemFields: nil)
        off.setBase(r2, recordName: n2, systemFields: nil)
        try off.flushBases()

        // 1) Transient read failure on legacy names.json must throw and MUST NOT delete names.json.
        let store1 = try SyncStateStore(folder: folder, scaleEnabled: true)
        store1.beforeReadFile = { url in
            if url.lastPathComponent == "names.json" { throw IOError.transientRead }
        }
        XCTAssertThrowsError(try store1.migrateLegacyNamesIfNeeded())
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))

        // Recovery succeeds without fault.
        store1.beforeReadFile = nil
        try store1.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
        XCTAssertEqual(store1.key(type: .trip, hashedRecordName: n1), r1.key)
        XCTAssertEqual(store1.key(type: .trip, hashedRecordName: n2), r2.key)

        // 2) Transient read failure on an existing target names/<xx>.json shard must throw and leave names.json & target intact.
        let r3 = SyncFixtures.trip("io-r3")
        let n3 = makeKeyedName(.trip, r3.id)
        let s2 = try SyncStateStore(folder: folder, scaleEnabled: true)
        s2.setBase(r3, recordName: n3, systemFields: nil)
        try s2.flushBases()
        // Recreate legacy names.json referencing r1 (to trigger migration read of r1's existing shard).
        let legacyEncoder = JSONEncoder()
        let legacyData = try legacyEncoder.encode(["Trip/" + n1: r1.key])
        try legacyData.write(to: folder.appendingPathComponent("names.json"), options: .atomic)

        let store2 = try SyncStateStore(folder: folder, scaleEnabled: true)
        store2.beforeReadFile = { url in
            if url.deletingLastPathComponent().lastPathComponent == "names" && url.pathExtension == "json" {
                throw IOError.transientRead
            }
        }
        XCTAssertThrowsError(try store2.migrateLegacyNamesIfNeeded())
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))

        store2.beforeReadFile = nil
        try store2.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
        XCTAssertEqual(store2.key(type: .trip, hashedRecordName: n1), r1.key)
        XCTAssertEqual(store2.key(type: .trip, hashedRecordName: n2), r2.key)
        XCTAssertEqual(store2.key(type: .trip, hashedRecordName: n3), r3.key)
    }

    func testOnToOffRollbackFaultInjectionNeverTruncatesOrResurrectsDeletedKeys() throws {
        enum IOError: Error { case transientRead, removeFailed }
        let folder = makeFolder()
        let on = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
        let rA = SyncFixtures.trip("rb-A")
        let rB = SyncFixtures.trip("rb-B")
        let rC = SyncFixtures.trip("rb-C")
        let nA = makeKeyedName(.trip, rA.id)
        let nB = makeKeyedName(.trip, rB.id)
        let nC = makeKeyedName(.trip, rC.id)
        on.setBase(rA, recordName: nA, systemFields: nil)
        on.setBase(rB, recordName: nB, systemFields: nil)
        try on.flushBases()

        // 1) Transient read error on names/ during OFF rollback (even after setBase(rC)!) must throw and keep names/ intact.
        let offReadFail = try SyncStateStore(folder: folder, scaleEnabled: false)
        offReadFail.beforeReadFile = { url in
            if url.lastPathComponent == "names" || url.deletingLastPathComponent().lastPathComponent == "names" {
                throw IOError.transientRead
            }
        }
        offReadFail.setBase(rC, recordName: nC, systemFields: nil)
        XCTAssertThrowsError(try offReadFail.flushBases())
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path), "names/ must survive failed rollback read")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path), "must not write truncated names.json")

        // Clear read fault: retry merges all three (rA, rB, rC).
        offReadFail.beforeReadFile = nil
        try offReadFail.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))
        XCTAssertEqual(offReadFail.key(type: .trip, hashedRecordName: nA), rA.key)
        XCTAssertEqual(offReadFail.key(type: .trip, hashedRecordName: nB), rB.key)
        XCTAssertEqual(offReadFail.key(type: .trip, hashedRecordName: nC), rC.key)

        // 2) Failure / crash between writeAtomically(names.json) and removeIfPresent(names/) after removeBase(rA):
        // First migrate back ON so names/ exists with rA, rB, rC.
        let backOn = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
        try backOn.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))

        // Open OFF, delete rA, inject error on removeIfPresent(names/).
        let offRemoveFail = try SyncStateStore(folder: folder, scaleEnabled: false)
        offRemoveFail.removeBase(rA.key)
        offRemoveFail.beforeRemoveFile = { url in
            if url.lastPathComponent == "names" { throw IOError.removeFailed }
        }
        XCTAssertThrowsError(try offRemoveFail.flushBases())
        // Both names.json AND names/ are still on disk!
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))

        // 2a) Simulate process crash right here -> relaunch OFF: rA must NOT resurrect!
        let afterCrashOff = try SyncStateStore(folder: folder, scaleEnabled: false)
        XCTAssertNil(afterCrashOff.key(type: .trip, hashedRecordName: nA), "deleted key rA must not resurrect after crash before names/ delete")
        XCTAssertEqual(afterCrashOff.key(type: .trip, hashedRecordName: nB), rB.key)
        XCTAssertEqual(afterCrashOff.key(type: .trip, hashedRecordName: nC), rC.key)
        try afterCrashOff.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))

        // 2b) Also test in-process retry after removeIfPresent(names/) throws (namesDirty stays true until removal succeeds).
        let onAgain = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
        try onAgain.flushBases()
        let offRetry = try SyncStateStore(folder: folder, scaleEnabled: false)
        offRetry.removeBase(rB.key)
        var failOnce = true
        offRetry.beforeRemoveFile = { url in
            if url.lastPathComponent == "names", failOnce {
                failOnce = false
                throw IOError.removeFailed
            }
        }
        XCTAssertThrowsError(try offRetry.flushBases())
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path))
        try offRetry.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names").path), "in-process retry must remove names/")
        XCTAssertNil(try SyncStateStore(folder: folder, scaleEnabled: false).key(type: .trip, hashedRecordName: nB))
    }

    func testStaleKeysNeverResurrectAcrossFailedMigrationOrRoundTripsOrRenamedRecord() throws {
        enum SimulatedCrash: Error { case powerLoss }

        // (a) Failed migration at shard 128 + removeBase(rLow) + removeBase(rHigh) -> recovery flushBases must NOT resurrect either key.
        let folderA = makeFolder()
        let offA = try SyncStateStore(folder: folderA, scaleEnabled: false)
        var rLow: (SyncRecord, String)?
        var rHigh: (SyncRecord, String)?
        var rKept: (SyncRecord, String)?
        var covered = Set<Int>()
        var counter = 0
        while covered.count < 256 || rLow == nil || rHigh == nil || rKept == nil {
            let rec = SyncFixtures.trip("stale-mig-\(counter)")
            let name = makeKeyedName(.trip, rec.id)
            counter += 1
            let idx = Int(SyncDigest.value(SyncRecordType.trip.rawValue + "/" + name) % UInt64(SyncStateStore.shardCount))
            if covered.insert(idx).inserted {
                offA.setBase(rec, recordName: name, systemFields: nil)
                if idx < 128 && rLow == nil { rLow = (rec, name) }
                else if idx > 128 && rHigh == nil { rHigh = (rec, name) }
                else if idx < 128 && rKept == nil { rKept = (rec, name) }
            }
        }
        try offA.flushBases()
        let low = try XCTUnwrap(rLow)
        let high = try XCTUnwrap(rHigh)
        let kept = try XCTUnwrap(rKept)

        let onA = try SyncStateStore(folder: folderA, scaleEnabled: true, journalLimit: 0)
        onA.beforeWriteMigratedNameShard = { idx in if idx == 128 { throw SimulatedCrash.powerLoss } }
        XCTAssertThrowsError(try onA.migrateLegacyNamesIfNeeded())
        // While !legacyNamesChecked, remove both low (<128) and high (>128) bases.
        onA.removeBase(low.0.key)
        onA.removeBase(high.0.key)
        // Disk recovers -> flushBases completes migration and must prune both removed keys.
        onA.beforeWriteMigratedNameShard = nil
        try onA.flushBases()
        XCTAssertNil(onA.key(type: .trip, hashedRecordName: low.1))
        XCTAssertNil(onA.key(type: .trip, hashedRecordName: high.1))
        XCTAssertEqual(onA.key(type: .trip, hashedRecordName: kept.1), kept.0.key)
        // Also verify OFF rollback sees neither deleted key.
        let offAfterA = try SyncStateStore(folder: folderA, scaleEnabled: false)
        XCTAssertNil(offAfterA.key(type: .trip, hashedRecordName: low.1))
        XCTAssertNil(offAfterA.key(type: .trip, hashedRecordName: high.1))
        XCTAssertEqual(offAfterA.key(type: .trip, hashedRecordName: kept.1), kept.0.key)

        // (b) new -> old -> new -> OFF rollback, AND (c) new -> old -> new + recreate r1 under new recordName n1_new.
        let folderB = makeFolder()
        let r1 = SyncFixtures.trip("rt2-r1")
        let r2 = SyncFixtures.trip("rt2-r2")
        let r3 = SyncFixtures.trip("rt2-r3")
        let n1Old = makeKeyedName(.trip, r1.id)
        let n2 = makeKeyedName(.trip, r2.id)
        let n3 = makeKeyedName(.trip, r3.id)
        let altKey = Data(repeating: 0xAA, count: 32)
        let n1New = OwnZoneRecordName.make(type: .trip, wireID: r1.id, key: altKey)
        XCTAssertNotEqual(n1Old, n1New)

        let s1 = try SyncStateStore(folder: folderB, scaleEnabled: true, journalLimit: 0)
        s1.setBase(r1, recordName: n1Old, systemFields: nil)
        s1.setBase(r2, recordName: n2, systemFields: nil)
        try s1.flushBases()

        // Simulate old binary deleting r1 from bases/ and writing r3 into bases/ + names.json (leaving names/ stale).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.dataEncodingStrategy = .base64
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.dataDecodingStrategy = .base64
        func baseShardURL(_ key: SyncRecordKey) -> URL {
            let idx = SyncStateStore.shardIndex(key)
            let name = (idx < 16 ? "0" : "") + String(idx, radix: 16) + ".json"
            return folderB.appendingPathComponent("bases", isDirectory: true).appendingPathComponent(name)
        }
        var sh1 = try decoder.decode([String: SyncStateStore.BaseEntry].self, from: Data(contentsOf: baseShardURL(r1.key)))
        sh1.removeValue(forKey: SyncStateStore.storageKey(r1.key))
        try encoder.encode(sh1).write(to: baseShardURL(r1.key), options: .atomic)
        var sh3 = (try? decoder.decode([String: SyncStateStore.BaseEntry].self, from: Data(contentsOf: baseShardURL(r3.key)))) ?? [:]
        sh3[SyncStateStore.storageKey(r3.key)] = SyncStateStore.BaseEntry(record: r3, recordName: n3, systemFields: nil)
        try encoder.encode(sh3).write(to: baseShardURL(r3.key), options: .atomic)
        try encoder.encode(["Trip/" + n3: r3.key]).write(to: folderB.appendingPathComponent("names.json"), options: .atomic)

        // Session 3 (ON): migration prunes stale n1Old from names/.
        let s3 = try SyncStateStore(folder: folderB, scaleEnabled: true, journalLimit: 0)
        try s3.flushBases()
        XCTAssertNil(s3.key(type: .trip, hashedRecordName: n1Old))
        XCTAssertEqual(s3.key(type: .trip, hashedRecordName: n2), r2.key)
        XCTAssertEqual(s3.key(type: .trip, hashedRecordName: n3), r3.key)

        // (c) Recreate r1 under new record name n1New (also test even if n1Old were still on disk in names/):
        // Write stale n1Old directly into names/ to prove key() itself enforces baseRecordName(for:) == hashedRecordName.
        let n1OldShardIdx = Int(SyncDigest.value("Trip/" + n1Old) % UInt64(SyncStateStore.shardCount))
        let n1OldURL = folderB.appendingPathComponent("names", isDirectory: true)
            .appendingPathComponent((n1OldShardIdx < 16 ? "0" : "") + String(n1OldShardIdx, radix: 16) + ".json")
        var staleShard = (try? decoder.decode([String: SyncRecordKey].self, from: Data(contentsOf: n1OldURL))) ?? [:]
        staleShard["Trip/" + n1Old] = r1.key
        try encoder.encode(staleShard).write(to: n1OldURL, options: .atomic)

        let s3b = try SyncStateStore(folder: folderB, scaleEnabled: true, journalLimit: 0)
        let localB = InMemorySyncLocalStore([r1, r2, r3])
        let coordB = SyncCoordinator(accounts: accounts, state: s3b, database: .privateDatabase, local: localB, scaleEnabled: true)
        s3b.setBase(r1, recordName: n1New, systemFields: Data("sf-new".utf8))
        try s3b.flushBases()

        XCTAssertNil(s3b.key(type: .trip, hashedRecordName: n1Old), "old record name must never match when base has a new recordName")
        XCTAssertEqual(s3b.key(type: .trip, hashedRecordName: n1New), r1.key)
        // fetchedDeletion for n1Old must NOT delete the live r1!
        coordB.fetchedDeletion(type: .trip, recordName: n1Old)
        XCTAssertNotNil(localB.record(for: r1.key), "stale n1Old deletion must not delete live r1")
        XCTAssertTrue(s3b.hasBase(for: r1.key))

        // (b) Session 4 (OFF rollback): stale n1Old must be pruned and not resurrected in names.json!
        let s4Off = try SyncStateStore(folder: folderB, scaleEnabled: false)
        XCTAssertNil(s4Off.key(type: .trip, hashedRecordName: n1Old))
        XCTAssertEqual(s4Off.key(type: .trip, hashedRecordName: n1New), r1.key)
        XCTAssertEqual(s4Off.key(type: .trip, hashedRecordName: n2), r2.key)
        XCTAssertEqual(s4Off.key(type: .trip, hashedRecordName: n3), r3.key)
        try s4Off.flushBases()
        XCTAssertNil(try SyncStateStore(folder: folderB, scaleEnabled: false).key(type: .trip, hashedRecordName: n1Old))
    }

    func testWarmReconcileAndOwnZoneScopePerformZeroDiskLoadsAndPartnerPutBackStillWorks() throws {
        let folder = makeFolder()
        let seed = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 16)
        let trip = SyncFixtures.trip("warm-t")
        var records: [SyncRecord] = [trip]
        for i in 0..<500 {
            records.append(SyncFixtures.media("warm-m-\(i)", trip: trip.id))
        }
        for rec in records {
            seed.setBase(rec, recordName: SyncRecordName.make(type: rec.type, id: rec.id), systemFields: Data("sf".utf8), recordChangeTag: "t1")
        }
        try seed.flushBases()

        let cold = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 16)
        let local = InMemorySyncLocalStore(records)
        let coord = SyncCoordinator(accounts: accounts, state: cold, database: .privateDatabase, space: .own, local: local, scaleEnabled: true)
        let keys = Set(records.map(\.key))
        // Prime baseIndex once via allBaseKeys().
        XCTAssertEqual(cold.allBaseKeys().count, records.count)
        XCTAssertEqual(cold.residentBaseShardCount, 0)

        // 1st warm pass: putBackMoves + updateSharedKeys (after initialScope) + reconcile -> 0 disk loads on unchanged records!
        coord.updateSharedKeys(keys) // builds initialScope once
        cold.evictCleanShards()
        let loadsBeforeWarm = cold.baseShardDiskLoads
        XCTAssertFalse(coord.putBackMoves(in: records))
        coord.updateSharedKeys(keys)
        coord.reconcile(localRecords: records)
        XCTAssertEqual(cold.baseShardDiskLoads - loadsBeforeWarm, 0, "warm pass with no changes must do 0 base shard disk loads")
        XCTAssertEqual(cold.residentBaseShardCount, 0)
        XCTAssertTrue(coord.pending.isEmpty)

        // Single local edit loads ONLY that 1 record's shard and queues save.
        var edited = records[1]
        edited["localDayKey"] = .string("2025-01-01")
        edited["updatedAt"] = .date(SyncFixtures.at(500))
        local.write(edited)
        var updatedRecords = records
        updatedRecords[1] = edited
        let loadsBeforeEdit = cold.baseShardDiskLoads
        coord.reconcile(localRecords: updatedRecords)
        XCTAssertLessThanOrEqual(cold.baseShardDiskLoads - loadsBeforeEdit, 1)
        XCTAssertTrue(coord.pending.hasPendingSave(edited.key))

        // Partner photo move in a shared zone must still be caught and reverted by putBackMoves.
        let sharedFolder = makeFolder()
        let sharedState = try SyncStateStore(folder: sharedFolder, scaleEnabled: true, maxResidentShards: 16)
        var partnerPhoto = SyncFixtures.media("partner-m1", trip: "shared-t1")
        partnerPhoto["ownerAccountID"] = .string(SyncFixtures.partnerAccount)
        let ownTrip = SyncFixtures.trip("shared-t1")
        let otherTrip = SyncFixtures.trip("other-t2")
        sharedState.setBase(ownTrip, recordName: "Trip-shared-t1", systemFields: nil)
        sharedState.setBase(partnerPhoto, recordName: "MediaItem-partner-m1", systemFields: nil)
        try sharedState.flushBases()

        let reopenedShared = try SyncStateStore(folder: sharedFolder, scaleEnabled: true, maxResidentShards: 16)
        var movedPartner = partnerPhoto
        movedPartner["tripID"] = .reference(otherTrip.id)
        movedPartner["updatedAt"] = .date(SyncFixtures.at(100))
        let sharedLocal = InMemorySyncLocalStore([ownTrip, otherTrip, movedPartner])
        let sharedCoord = SyncCoordinator(accounts: accounts, state: reopenedShared, database: .privateDatabase, local: sharedLocal, scaleEnabled: true)
        sharedCoord.updateSharedKeys([ownTrip.key, partnerPhoto.key])
        XCTAssertTrue(sharedCoord.putBackMoves(in: [ownTrip, otherTrip, movedPartner]))
        XCTAssertEqual(sharedLocal.record(for: partnerPhoto.key)?["tripID"], .reference("shared-t1"))
    }

    func testPendingRecordNamesEdgeCasesZeroLocalLookups() throws {
        // 1) Restore catch-up holds saves without base while letting edits with base and deletes through.
        let root = makeFolder()
        let accountFolder = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        try SyncStateStore(folder: accountFolder, scaleEnabled: true).saveSettings(
            SyncStateStore.Settings(scope: .selectedTrips(["t1"]), partnerAccountID: SyncFixtures.partnerAccount, role: .owner)
        )
        let engineFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .owner)
        let initEngine = try SyncStateStore(folder: engineFolder, scaleEnabled: true)
        initEngine.setBase(SyncFixtures.trip("old"), recordName: "Trip-old", systemFields: nil)
        try initEngine.flushBases()
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(100))

        let state = try SyncStateStore(folder: engineFolder, scaleEnabled: true)
        XCTAssertTrue(state.isCatchingUpAfterRestore)
        let local = LookupCountingLocalStore()
        let coord = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .shared, local: local, scaleEnabled: true)

        // Record with a custom existing baseRecordName (must take precedence over makeRecordName).
        let withBase = SyncFixtures.trip("t-with-base")
        local.write(withBase)
        state.setBase(withBase, recordName: "custom-server-record-name", systemFields: nil)
        coord.localRecordChanged(withBase.key)

        // Deleted record with base -> goes out even while catching up.
        let delRec = SyncFixtures.trip("t-del-catchup")
        state.setBase(delRec, recordName: "custom-del-name", systemFields: nil)
        coord.localRecordDeleted(delRec.key)

        // Held-back & wrong-space keys (tested after catch-up finishes so waitsForCatchUp doesn't hold them).
        let heldRec = SyncFixtures.trip("t-held")
        let heldDelRec = SyncFixtures.trip("t-held-del")
        local.write(heldRec)
        let wrongSpaceKey = SyncRecordKey(.person, "p-own-only") // .person is .own-only, not .shared
        var manualQueue = coord.pending
        manualQueue.enqueueSave(SyncRecordKey(.trip, "t-no-base-waits"))
        try state.savePending(manualQueue)
        try state.flushBases()

        // Part A: while catching up after restore, saves without base stay held while edits with base & deletes go out.
        let coord2 = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: engineFolder, scaleEnabled: true), database: .privateDatabase, space: .shared, local: local, scaleEnabled: true)
        coord2.updateSharedKeys([withBase.key], wholeLibrary: true)
        local.recordLookupCount = 0
        let regs = coord2.pendingRecordNames(limit: 500)
        XCTAssertEqual(local.recordLookupCount, 0)
        XCTAssertEqual(regs, [.save(recordName: "custom-server-record-name"), .delete(recordName: "custom-del-name")])
        XCTAssertNotNil(coord2.pending.pending(SyncRecordKey(.trip, "t-no-base-waits")), "save without base stays held during catch-up")

        // Part B: outside catch-up, heldBackKeys discards .save while keeping .delete, and wrong-space key is discarded.
        let folderB = makeFolder()
        let stateB = try SyncStateStore(folder: folderB, scaleEnabled: true)
        stateB.setBase(heldDelRec, recordName: "custom-held-del", systemFields: nil)
        var queueB = SyncPendingQueue()
        queueB.enqueueSave(heldRec.key)
        queueB.enqueueDelete(heldDelRec.key)
        queueB.enqueueSave(wrongSpaceKey)
        try stateB.savePending(queueB)
        try stateB.saveHeldBackKeys([heldRec.key, heldDelRec.key])
        try stateB.flushBases()

        let coordB = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folderB, scaleEnabled: true), database: .privateDatabase, space: .shared, local: local, scaleEnabled: true)
        local.recordLookupCount = 0
        let regsB = coordB.pendingRecordNames(limit: 500)
        XCTAssertEqual(local.recordLookupCount, 0)
        XCTAssertEqual(regsB, [.delete(recordName: "custom-held-del")], "held-back .delete stays while held-back .save and wrong-space key are discarded")
        XCTAssertNil(coordB.pending.pending(heldRec.key), "held-back save is discarded")
        XCTAssertNil(coordB.pending.pending(wrongSpaceKey), "wrong-space key is discarded")
    }

    func testEvictCleanShardsDuringMigrationAndAfterFailingFlushPreservesDirtyShards() throws {
        enum IOError: Error { case diskFull }
        let folder = makeFolder()
        let off = try SyncStateStore(folder: folder, scaleEnabled: false)
        let r1 = SyncFixtures.trip("evict-mig-1")
        let n1 = makeKeyedName(.trip, r1.id)
        off.setBase(r1, recordName: n1, systemFields: nil)
        try off.flushBases()

        // 1) evictCleanShards() invoked mid-migration inside beforeWriteMigratedNameShard keeps dirty shards pinned.
        let store = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 4)
        var evictHookCalls = 0
        store.beforeWriteMigratedNameShard = { [weak store] _ in
            evictHookCalls += 1
            store?.evictCleanShards()
        }
        let dirtyBase = SyncFixtures.trip("evict-dirty-base")
        let dirtyName = makeKeyedName(.trip, dirtyBase.id)
        store.setBase(dirtyBase, recordName: dirtyName, systemFields: Data("sf".utf8), recordChangeTag: "etag-d")
        // Also verify mid-migration eviction while BOTH dirty base and dirty name shards are unflushed.
        try store.migrateLegacyNamesIfNeeded()
        XCTAssertGreaterThan(evictHookCalls, 0, "beforeWriteMigratedNameShard must actually fire")
        XCTAssertGreaterThanOrEqual(store.residentBaseShardCount, 1, "dirty base shard must stay pinned during mid-migration evict")
        try store.flushBases()
        let check1 = try SyncStateStore(folder: folder, scaleEnabled: true)
        XCTAssertEqual(check1.baseChangeTag(for: dirtyBase.key), "etag-d")
        XCTAssertEqual(check1.key(type: .trip, hashedRecordName: dirtyName), dirtyBase.key)
        XCTAssertEqual(check1.key(type: .trip, hashedRecordName: n1), r1.key)

        // 2) Failing flushBases() + evictCleanShards(): dirty shards stay pinned and flush intact on retry.
        let r2 = SyncFixtures.trip("evict-retry-base")
        let n2 = makeKeyedName(.trip, r2.id)
        var shouldFail = true
        check1.beforeWriteFile = { url in
            if shouldFail, url.deletingLastPathComponent().lastPathComponent == "bases" {
                shouldFail = false
                throw IOError.diskFull
            }
        }
        check1.setBase(r2, recordName: n2, systemFields: Data("sf2".utf8), recordChangeTag: "etag-r2")
        XCTAssertThrowsError(try check1.flushBases())
        check1.evictCleanShards()
        XCTAssertGreaterThanOrEqual(check1.residentBaseShardCount, 1, "dirty base shard must stay pinned after failed flush")
        XCTAssertGreaterThanOrEqual(check1.residentNameShardCount, 1, "dirty name shard must stay pinned after failed flush")

        try check1.flushBases()
        let check2 = try SyncStateStore(folder: folder, scaleEnabled: true)
        XCTAssertEqual(check2.baseChangeTag(for: r2.key), "etag-r2")
        XCTAssertEqual(check2.key(type: .trip, hashedRecordName: n2), r2.key)
    }

    // MARK: 10. Round-2 fixes: corrupt names recovery, flushBases ordering, L829 nameLRU guard, comparableDigest & partner scope

    func testCorruptNamesJsonAndCorruptNameShardsRebuildFromBasesWithoutBricking() throws {
        // (1) Corrupt names.json on ON upgrade rebuilds all live mappings from bases/, emits privacy-safe DiagnosticEvent, removes corrupt names.json.
        let folder1 = makeFolder()
        let off1 = try SyncStateStore(folder: folder1, scaleEnabled: false)
        let r1 = SyncFixtures.trip("corrupt-1")
        let r2 = SyncFixtures.trip("corrupt-2")
        let plain = SyncFixtures.trip("plain-3")
        let n1 = makeKeyedName(.trip, r1.id)
        let n2 = makeKeyedName(.trip, r2.id)
        off1.setBase(r1, recordName: n1, systemFields: nil)
        off1.setBase(r2, recordName: n2, systemFields: nil)
        off1.setBase(plain, recordName: "Trip-plain-3", systemFields: nil)
        try off1.flushBases()
        try Data("{corrupt".utf8).write(to: folder1.appendingPathComponent("names.json"), options: .atomic)

        let on1 = try SyncStateStore(folder: folder1, scaleEnabled: true)
        var events1: [DiagnosticEvent] = []
        on1.onDiagnosticEvent = { events1.append($0) }
        try on1.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names").path))
        XCTAssertEqual(on1.key(type: .trip, hashedRecordName: n1), r1.key)
        XCTAssertEqual(on1.key(type: .trip, hashedRecordName: n2), r2.key)
        XCTAssertEqual(events1.map(\.name), ["sync-names-corrupt-rebuilt"])
        XCTAssertEqual(events1.first?.count, 2)
        // Verify log line carries no record IDs or record names.
        let line1 = try XCTUnwrap(events1.first?.line)
        XCTAssertFalse(line1.contains(r1.id))
        XCTAssertFalse(line1.contains(n1))

        // (2) Corrupt names/<xx>.json shard on ON rollback to OFF (-MomentsSyncScale NO) rebuilds and succeeds.
        let n1Idx = Int(SyncDigest.value("Trip/" + n1) % UInt64(SyncStateStore.shardCount))
        let n1File = (n1Idx < 16 ? "0" : "") + String(n1Idx, radix: 16) + ".json"
        let n1ShardURL = folder1.appendingPathComponent("names", isDirectory: true).appendingPathComponent(n1File)
        try Data("not-valid-json".utf8).write(to: n1ShardURL, options: .atomic)

        let offRollback = try SyncStateStore(folder: folder1, scaleEnabled: false)
        var events2: [DiagnosticEvent] = []
        offRollback.onDiagnosticEvent = { events2.append($0) }
        try offRollback.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names").path))
        XCTAssertEqual(offRollback.key(type: .trip, hashedRecordName: n1), r1.key)
        XCTAssertEqual(offRollback.key(type: .trip, hashedRecordName: n2), r2.key)
        XCTAssertEqual(events2.first?.name, "sync-names-corrupt-rebuilt")
        XCTAssertEqual(events2.first?.count, 2)

        // (3) Corrupt names/<xx>.json alongside legacy names.json (new -> old -> new) AND already-migrated corrupt shard on ON key().
        let on3 = try SyncStateStore(folder: folder1, scaleEnabled: true)
        try on3.flushBases()
        // Corrupt shard + recreate legacy names.json with r2 only (and corrupt an empty shard too).
        let emptyIdx = (n1Idx + 1) % SyncStateStore.shardCount
        let emptyFile = (emptyIdx < 16 ? "0" : "") + String(emptyIdx, radix: 16) + ".json"
        let emptyShardURL = folder1.appendingPathComponent("names", isDirectory: true).appendingPathComponent(emptyFile)
        try Data("{broken".utf8).write(to: n1ShardURL, options: .atomic)
        try Data("{broken-empty".utf8).write(to: emptyShardURL, options: .atomic)
        let enc = JSONEncoder()
        try enc.encode(["Trip/" + n2: r2.key]).write(to: folder1.appendingPathComponent("names.json"), options: .atomic)

        let on3Recover = try SyncStateStore(folder: folder1, scaleEnabled: true)
        var events3: [DiagnosticEvent] = []
        on3Recover.onDiagnosticEvent = { events3.append($0) }
        try on3Recover.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names.json").path))
        XCTAssertEqual(on3Recover.key(type: .trip, hashedRecordName: n1), r1.key)
        XCTAssertEqual(on3Recover.key(type: .trip, hashedRecordName: n2), r2.key)
        // Even the corrupt empty shard was overwritten with valid JSON.
        let repairedEmpty = try JSONDecoder().decode([String: SyncRecordKey].self, from: Data(contentsOf: emptyShardURL))
        XCTAssertEqual(repairedEmpty, [:])
        XCTAssertEqual(events3.first?.name, "sync-names-corrupt-rebuilt")

        // (4) Already-migrated ON store (no names.json): corrupt shard self-heals on key() + flushBases().
        try Data("{truncated".utf8).write(to: n1ShardURL, options: .atomic)
        let on4 = try SyncStateStore(folder: folder1, scaleEnabled: true)
        var events4: [DiagnosticEvent] = []
        on4.onDiagnosticEvent = { events4.append($0) }
        XCTAssertEqual(on4.key(type: .trip, hashedRecordName: n1), r1.key)
        try on4.flushBases()
        let repairedN1 = try JSONDecoder().decode([String: SyncRecordKey].self, from: Data(contentsOf: n1ShardURL))
        XCTAssertEqual(repairedN1["Trip/" + n1], r1.key)
        XCTAssertEqual(events4.first?.name, "sync-names-corrupt-rebuilt")
    }

    func testFlushBasesWritesBasesBeforeNameMigrationAndSyncsStaleNameLRU() throws {
        enum IOError: Error { case diskFull, transientRead }

        // (1) Bases write failure after removeBase while names.json exists MUST preserve names.json so restart replays fetchedDeletion.
        let folder1 = makeFolder()
        let off1 = try SyncStateStore(folder: folder1, scaleEnabled: false)
        let r1 = SyncFixtures.trip("ord-r1")
        let n1 = makeKeyedName(.trip, r1.id)
        off1.setBase(r1, recordName: n1, systemFields: nil)
        try off1.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names.json").path))

        let on1 = try SyncStateStore(folder: folder1, scaleEnabled: true)
        on1.removeBase(r1.key)
        on1.beforeWriteFile = { url in
            if url.deletingLastPathComponent().lastPathComponent == "bases" {
                throw IOError.diskFull
            }
        }
        XCTAssertThrowsError(try on1.flushBases())
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names.json").path), "names.json must stay on disk when bases/ write fails")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names").path))

        // Restart: r1 is still in bases/ on disk and fetchedDeletion(n1) resolves & deletes it cleanly!
        let local1 = InMemorySyncLocalStore([r1])
        let restarted = try SyncStateStore(folder: folder1, scaleEnabled: true)
        let coord1 = SyncCoordinator(accounts: accounts, state: restarted, database: .privateDatabase, local: local1, scaleEnabled: true)
        XCTAssertEqual(restarted.key(type: .trip, hashedRecordName: n1), r1.key)
        coord1.fetchedDeletion(type: .trip, recordName: n1)
        try coord1.flush()
        XCTAssertNil(local1.record(for: r1.key))
        XCTAssertFalse(restarted.hasBase(for: r1.key))

        // (2) L829 guard: stale nameLRU entry in dirtyNameShards whose disk shard already equals merged must NOT overwrite disk.
        let folder2 = makeFolder()
        let on2Seed = try SyncStateStore(folder: folder2, scaleEnabled: true)
        let kept = SyncFixtures.trip("l829-kept")
        let keptName = makeKeyedName(.trip, kept.id)
        let targetNameShard = Int(SyncDigest.value("Trip/" + keptName) % UInt64(SyncStateStore.shardCount))
        on2Seed.setBase(kept, recordName: keptName, systemFields: nil)
        try on2Seed.flushBases()

        // Find a second key that hashes to the exact same name shard.
        var tempRec: SyncRecord?
        var tempName: String?
        for i in 0..<10_000 {
            let candidate = SyncFixtures.trip("l829-tmp-\(i)")
            let cName = makeKeyedName(.trip, candidate.id)
            if Int(SyncDigest.value("Trip/" + cName) % UInt64(SyncStateStore.shardCount)) == targetNameShard {
                tempRec = candidate
                tempName = cName
                break
            }
        }
        let tmp = try XCTUnwrap(tempRec)
        let tmpName = try XCTUnwrap(tempName)
        // Put a legacy names.json beside names/ (simulating new -> old -> new) containing kept.
        try JSONEncoder().encode(["Trip/" + keptName: kept.key]).write(to: folder2.appendingPathComponent("names.json"), options: .atomic)

        let on2 = try SyncStateStore(folder: folder2, scaleEnabled: true)
        // Inject transient read error on names/<target>.json during setBase(tmp) + removeBase(tmp), leaving nameLRU[target] = [:] & dirty!
        on2.beforeReadFile = { url in
            if url.deletingLastPathComponent().lastPathComponent == "names" { throw IOError.transientRead }
        }
        on2.setBase(tmp, recordName: tmpName, systemFields: nil)
        on2.removeBase(tmp.key)
        // Disk recovers -> flushBases() runs migration (merged == existing on disk), must sync nameLRU & clear dirtyNameShards!
        on2.beforeReadFile = nil
        try on2.flushBases()

        let verify2 = try SyncStateStore(folder: folder2, scaleEnabled: true)
        XCTAssertEqual(verify2.key(type: .trip, hashedRecordName: keptName), kept.key, "live key must not be wiped by stale nameLRU")
        XCTAssertNil(verify2.key(type: .trip, hashedRecordName: tmpName))
    }

    func testComparableDigestMatchesComparableAndHandlesOldBaseFilesAndInvalidation() throws {
        // Verify comparableDigest hex matches comparable(record).digest across sub-ms dates & omitted ownerAccountID.
        var m1 = SyncFixtures.media("cd-m1", trip: "cd-t1")
        m1["updatedAt"] = .date(Date(timeIntervalSince1970: 1_700_000_000.1234))
        var m1NoOwner = m1
        m1NoOwner["ownerAccountID"] = nil
        var m1LocalAlias = m1
        m1LocalAlias["ownerAccountID"] = .string(SyncAccountMap.localAlias)
        m1LocalAlias["updatedAt"] = .date(Date(timeIntervalSince1970: 1_700_000_000.1231))

        func hex64(_ v: UInt64) -> String {
            let raw = String(v, radix: 16)
            return String(repeating: "0", count: max(0, 16 - raw.count)) + raw
        }
        XCTAssertEqual(hex64(SyncCoordinator.comparableDigest(m1NoOwner)), SyncCoordinator.comparable(m1NoOwner).digest)
        XCTAssertEqual(hex64(SyncCoordinator.comparableDigest(m1LocalAlias)), SyncCoordinator.comparable(m1LocalAlias).digest)
        XCTAssertEqual(SyncCoordinator.comparableDigest(m1NoOwner), SyncCoordinator.comparableDigest(m1LocalAlias))

        // Write old-format base JSON (no recordChangeTag key) via flag OFF, reopen ON, warm reconcile = 0 disk loads.
        let folder = makeFolder()
        let off = try SyncStateStore(folder: folder, scaleEnabled: false)
        off.setBase(m1NoOwner, recordName: "MediaItem-cd-m1", systemFields: Data("sf".utf8))
        try off.flushBases()
        // Confirm baseIndex also stays updated on setBase even if store.scaleEnabled == false after baseIndex is built.
        XCTAssertEqual(off.baseComparableDigest(for: m1NoOwner.key), SyncCoordinator.comparableDigest(m1NoOwner))
        var m1Updated = m1NoOwner
        m1Updated["localDayKey"] = .string("2026-01-01")
        off.setBase(m1Updated, recordName: "MediaItem-cd-m1", systemFields: Data("sf2".utf8))
        XCTAssertEqual(off.baseComparableDigest(for: m1NoOwner.key), SyncCoordinator.comparableDigest(m1Updated))

        // Reopen ON from original disk state (before off.flushBases, so disk still has m1NoOwner without recordChangeTag).
        let on = try SyncStateStore(folder: folder, scaleEnabled: true)
        let local = InMemorySyncLocalStore([m1LocalAlias])
        let coord = SyncCoordinator(accounts: accounts, state: on, database: .privateDatabase, local: local, scaleEnabled: true)
        _ = on.allBaseKeys() // prime baseIndex from old-format base file
        let loadsBefore = on.baseShardDiskLoads
        coord.reconcile(localRecords: [m1LocalAlias])
        XCTAssertEqual(on.baseShardDiskLoads - loadsBefore, 0, "old-format base with sub-ms noise & nil owner matches with 0 loads")
        XCTAssertTrue(coord.pending.isEmpty)

        // Verify didSave / fetched / removeBase / reset keep baseComparableDigest in sync.
        var edited = m1LocalAlias
        edited["localDayKey"] = .string("2026-02-02")
        edited["updatedAt"] = .date(SyncFixtures.at(200))
        local.write(edited)
        coord.updateSharedKeys([edited.key], wholeLibrary: true)
        coord.localRecordChanged(edited.key)
        let out = try XCTUnwrap(coord.outgoingBatch(limit: 10).first)
        if case .save(let wire, let name, _, let change) = out {
            coord.didSave(change, serverRecord: wire, recordName: name, systemFields: Data("sf3".utf8), recordChangeTag: "etag-3")
        }
        XCTAssertEqual(on.baseComparableDigest(for: edited.key), SyncCoordinator.comparableDigest(edited))

        var serverEdited = edited
        serverEdited["localDayKey"] = .string("2026-03-03")
        serverEdited["updatedAt"] = .date(SyncFixtures.at(300))
        coord.fetched(accounts.toWire(serverEdited), recordName: "MediaItem-cd-m1", systemFields: Data("sf4".utf8), recordChangeTag: "etag-4")
        XCTAssertEqual(on.baseComparableDigest(for: edited.key), SyncCoordinator.comparableDigest(serverEdited))

        on.removeBase(edited.key)
        XCTAssertNil(on.baseComparableDigest(for: edited.key))
        on.setBase(edited, recordName: "MediaItem-cd-m1", systemFields: nil)
        XCTAssertNotNil(on.baseComparableDigest(for: edited.key))
        try on.reset()
        XCTAssertNil(on.baseComparableDigest(for: edited.key))
    }

    func testPartnerUpdateSharedKeysNonLocalMediaCountAndUnaliasedOwnerWithScaleOn() throws {
        // Verify updateSharedKeys stillUsed & outsideCandidates match OFF when partner photos + child Memory/Place/Tag exist.
        func runPartnerScopeScenario(scaleEnabled: Bool) throws -> (pendingDeletes: Set<SyncRecordKey>, localKeysAfterUnshare: Set<SyncRecordKey>) {
            let folder = makeFolder()
            let state = try SyncStateStore(folder: folder, scaleEnabled: scaleEnabled, maxResidentShards: 8)
            let trip1 = SyncFixtures.trip("pt-t1")
            let trip2 = SyncFixtures.trip("pt-t2")
            let place = SyncFixtures.place("pt-pl1", name: "Partner Spot")
            let tag = SyncFixtures.tag("pt-tg1", name: "Partner Tag")
            var partnerPhoto = SyncFixtures.media("pt-m-partner", trip: trip1.id, place: place.id)
            partnerPhoto["ownerAccountID"] = .string(SyncFixtures.partnerAccount)
            let partnerTag = SyncFixtures.mediaTag(media: partnerPhoto.id, tag: tag.id)
            let partnerMem = SyncFixtures.memory("pt-mem-partner", media: partnerPhoto.id, text: "her words", author: SyncFixtures.partnerAccount)
            var ownPhoto = SyncFixtures.media("pt-m-own", trip: trip2.id, place: place.id)
            ownPhoto["ownerAccountID"] = .string(SyncFixtures.ownerAccount) // un-aliased currentAccountID

            let allRecords = [trip1, trip2, place, tag, partnerPhoto, partnerTag, partnerMem, ownPhoto]
            for rec in allRecords {
                state.setBase(rec, recordName: SyncRecordName.make(type: rec.type, id: rec.id), systemFields: nil)
            }
            try state.flushBases()

            let reopened = try SyncStateStore(folder: folder, scaleEnabled: scaleEnabled, maxResidentShards: 8)
            let local = InMemorySyncLocalStore(allRecords)
            let coord = SyncCoordinator(accounts: accounts, state: reopened, database: .privateDatabase, local: local, scaleEnabled: scaleEnabled)
            let initialKeys = SharingScopeResolver.includedKeys(scope: .selectedTrips([trip1.id, trip2.id]), records: allRecords)
            coord.updateSharedKeys(initialKeys)

            // Unshare trip2 (ownPhoto leaves), while trip1 (partnerPhoto using place & tag) stays shared:
            // stillUsed MUST keep `place` in zone even though ownPhoto left!
            let keepTrip1Only = SharingScopeResolver.includedKeys(scope: .selectedTrips([trip1.id]), records: allRecords)
            coord.updateSharedKeys(keepTrip1Only)
            XCTAssertNil(coord.pending.pending(place.key), "stillUsed must keep partner photo's place in zone")
            XCTAssertEqual(coord.pending.pending(ownPhoto.key)?.operation, .delete)

            // Now unshare trip1 too: outsideCandidates must set aside partnerPhoto + partnerMem + partnerTag!
            coord.updateSharedKeys([])
            return (Set(coord.pending.keys(for: .delete)), Set(local.records.keys))
        }

        let offResult = try runPartnerScopeScenario(scaleEnabled: false)
        let onResult = try runPartnerScopeScenario(scaleEnabled: true)
        XCTAssertEqual(onResult.pendingDeletes, offResult.pendingDeletes)
        XCTAssertEqual(onResult.localKeysAfterUnshare, offResult.localKeysAfterUnshare)

        // Verify nonLocalMediaCount transitions cleanly across setBase owner flip, un-aliased currentAccountID vs nil, and removeBase.
        let folder = makeFolder()
        let state = try SyncStateStore(folder: folder, scaleEnabled: true)
        _ = state.allBaseKeys() // ensure baseIndex is active
        XCTAssertFalse(state.hasNonLocalMedia)

        // nil owner -> local (.me), hasNonLocalMedia stays false.
        var nilOwnerPhoto = SyncFixtures.media("own-nil", trip: "t1")
        nilOwnerPhoto["ownerAccountID"] = nil
        state.setBase(nilOwnerPhoto, recordName: "MediaItem-own-nil", systemFields: nil)
        XCTAssertFalse(state.hasNonLocalMedia)
        XCTAssertFalse(state.isNonLocalMedia(for: nilOwnerPhoto.key))

        // Un-aliased currentAccountID -> conservatively marked non-local in index, then filtered to .me by accounts.role(of:).
        var unaliasedOwn = SyncFixtures.media("own-unaliased", trip: "t1")
        unaliasedOwn["ownerAccountID"] = .string(SyncFixtures.ownerAccount)
        state.setBase(unaliasedOwn, recordName: "MediaItem-own-unaliased", systemFields: nil)
        XCTAssertTrue(state.hasNonLocalMedia)
        let local = InMemorySyncLocalStore([unaliasedOwn])
        let coord = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: local, scaleEnabled: true)
        var movedOwn = unaliasedOwn
        movedOwn["tripID"] = .reference("t2")
        XCTAssertFalse(coord.putBackMoves(in: [movedOwn]), "owner's own photo with un-aliased currentAccountID must never be reverted by putBackMoves")

        // Flipping owner back to localAlias decrements nonLocalMediaCount back to 0.
        var aliasedOwn = unaliasedOwn
        aliasedOwn["ownerAccountID"] = .string(SyncAccountMap.localAlias)
        state.setBase(aliasedOwn, recordName: "MediaItem-own-unaliased", systemFields: nil)
        XCTAssertFalse(state.hasNonLocalMedia)

        // Adding partner photo increments count, removeBase decrements back to 0.
        var pPhoto = SyncFixtures.media("partner-count", trip: "t1")
        pPhoto["ownerAccountID"] = .string(SyncFixtures.partnerAccount)
        state.setBase(pPhoto, recordName: "MediaItem-partner-count", systemFields: nil)
        XCTAssertTrue(state.hasNonLocalMedia)
        state.removeBase(pPhoto.key)
        XCTAssertFalse(state.hasNonLocalMedia)
    }

    // MARK: 11. Round-3 fixes: steady-state unreadable name shard & cached legacy names fallback

    func testSteadyStateTransientReadErrorOnNameShardNeverPoisonsCacheOrWipesKeys() throws {
        enum IOError: Error { case transientRead }
        let folder = makeFolder()
        let seed = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
        let kept = SyncFixtures.trip("r3-kept")
        let keptName = makeKeyedName(.trip, kept.id)
        let targetShard = Int(SyncDigest.value("Trip/" + keptName) % UInt64(SyncStateStore.shardCount))
        seed.setBase(kept, recordName: keptName, systemFields: nil)
        try seed.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("names.json").path))

        // Find a second record whose keyed name lands in the exact same name shard S.
        var tmpRec: SyncRecord?
        var tmpName: String?
        for i in 0..<10_000 {
            let candidate = SyncFixtures.trip("r3-tmp-\(i)")
            let cName = makeKeyedName(.trip, candidate.id)
            if Int(SyncDigest.value("Trip/" + cName) % UInt64(SyncStateStore.shardCount)) == targetShard {
                tmpRec = candidate
                tmpName = cName
                break
            }
        }
        let tmp = try XCTUnwrap(tmpRec)
        let tmpKeyedName = try XCTUnwrap(tmpName)
        let shardFile = (targetShard < 16 ? "0" : "") + String(targetShard, radix: 16) + ".json"

        // (1) Read-only cache poisoning check: transient read error on evicted shard S must NOT cache [:] in nameLRU.
        let store = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
        store.evictCleanShards()
        store.beforeReadFile = { url in
            if url.lastPathComponent == shardFile && url.deletingLastPathComponent().lastPathComponent == "names" {
                throw IOError.transientRead
            }
        }
        XCTAssertNil(store.key(type: .trip, hashedRecordName: keptName))
        store.beforeReadFile = nil
        XCTAssertEqual(store.key(type: .trip, hashedRecordName: keptName), kept.key, "unreadable shard must not poison nameLRU with [:]")

        // (2) Steady-state setBase(tmp) during transient read error: flushBases() throws while error persists,
        // preserving keptName on disk, and merges BOTH keptName + tmpKeyedName once I/O recovers.
        store.evictCleanShards()
        store.beforeReadFile = { url in
            if url.lastPathComponent == shardFile && url.deletingLastPathComponent().lastPathComponent == "names" {
                throw IOError.transientRead
            }
        }
        store.setBase(tmp, recordName: tmpKeyedName, systemFields: nil)
        XCTAssertEqual(store.key(type: .trip, hashedRecordName: tmpKeyedName), tmp.key)
        XCTAssertThrowsError(try store.flushBases())

        // Verify disk shard S still has kept intact after failed flush.
        let diskCheck = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
        XCTAssertEqual(diskCheck.key(type: .trip, hashedRecordName: keptName), kept.key)

        // Clear transient error -> flushBases() merges both keys cleanly.
        store.beforeReadFile = nil
        try store.flushBases()
        let reopened = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 0)
        XCTAssertEqual(reopened.key(type: .trip, hashedRecordName: keptName), kept.key, "existing key must survive transient read error during setBase")
        XCTAssertEqual(reopened.key(type: .trip, hashedRecordName: tmpKeyedName), tmp.key, "deferred key must be persisted after recovery")
    }

    func testPreMigrationDirtyShardsBatchDecodesLegacyNamesOnceAndHandlesCorruptFallback() throws {
        // (1) Valid legacy names.json with 50 keyed records + dirtyShards non-empty:
        // 50 key() lookups read names.json at most once, and flushBases() clears legacyNamesFallback.
        let folder1 = makeFolder()
        let off1 = try SyncStateStore(folder: folder1, scaleEnabled: false)
        var pairs: [(SyncRecord, String)] = []
        for i in 0..<50 {
            let rec = SyncFixtures.trip("r3-legacy-\(i)")
            let name = makeKeyedName(.trip, rec.id)
            pairs.append((rec, name))
            off1.setBase(rec, recordName: name, systemFields: nil)
        }
        try off1.flushBases()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names.json").path))

        let on1 = try SyncStateStore(folder: folder1, scaleEnabled: true)
        var legacyReadCount = 0
        on1.beforeReadFile = { url in
            if url.lastPathComponent == "names.json" { legacyReadCount += 1 }
        }
        // Dirty dirtyShards first (like CloudSyncEngine.applyFetched applying modifications before deletions).
        let freshMod = SyncFixtures.trip("r3-fresh-mod")
        on1.setBase(freshMod, recordName: makeKeyedName(.trip, freshMod.id), systemFields: nil)

        for (rec, name) in pairs {
            XCTAssertEqual(on1.key(type: .trip, hashedRecordName: name), rec.key)
        }
        XCTAssertEqual(legacyReadCount, 1, "legacy names.json must be decoded at most once across the entire pre-migration batch")
        XCTAssertTrue(on1.hasLegacyNamesFallback)

        try on1.flushBases()
        XCTAssertFalse(on1.hasLegacyNamesFallback, "legacyNamesFallback must clear once migration finishes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder1.appendingPathComponent("names.json").path))

        // (2) Corrupt legacy names.json while dirtyShards is non-empty: key() still resolves via bases/ rebuild.
        let folder2 = makeFolder()
        let off2 = try SyncStateStore(folder: folder2, scaleEnabled: false)
        let rA = SyncFixtures.trip("r3-corrupt-A")
        let rB = SyncFixtures.trip("r3-corrupt-B")
        let nA = makeKeyedName(.trip, rA.id)
        let nB = makeKeyedName(.trip, rB.id)
        off2.setBase(rA, recordName: nA, systemFields: nil)
        off2.setBase(rB, recordName: nB, systemFields: nil)
        try off2.flushBases()
        try Data("{corrupt-legacy".utf8).write(to: folder2.appendingPathComponent("names.json"), options: .atomic)

        let on2 = try SyncStateStore(folder: folder2, scaleEnabled: true)
        var corruptReads = 0
        var events: [DiagnosticEvent] = []
        on2.beforeReadFile = { url in
            if url.lastPathComponent == "names.json" { corruptReads += 1 }
        }
        on2.onDiagnosticEvent = { events.append($0) }
        // Dirty dirtyShards before key() lookups.
        let mod2 = SyncFixtures.trip("r3-corrupt-mod")
        on2.setBase(mod2, recordName: makeKeyedName(.trip, mod2.id), systemFields: nil)

        XCTAssertEqual(on2.key(type: .trip, hashedRecordName: nA), rA.key, "corrupt legacy names.json must still resolve from bases/")
        XCTAssertEqual(on2.key(type: .trip, hashedRecordName: nB), rB.key)
        XCTAssertEqual(corruptReads, 1)
        XCTAssertEqual(events.map(\.name), ["sync-names-corrupt-rebuilt"])
        try on2.flushBases()
        XCTAssertFalse(on2.hasLegacyNamesFallback)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder2.appendingPathComponent("names.json").path))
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
