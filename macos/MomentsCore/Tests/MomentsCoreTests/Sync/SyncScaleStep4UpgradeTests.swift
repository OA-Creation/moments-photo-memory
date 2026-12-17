import Foundation
import XCTest
@testable import MomentsCore

/// Step 4 (2-A default-ON) upgrade & rollback verification starting from exact
/// 1.0.2-format on-disk sync state (single `names.json`, no `names/` shard
/// directory, no `recordChangeTag` field in `bases/<00..ff>.json`, populated
/// `pending.json` with saves and deletes, `engine-private.state`, `settings.json`).
final class SyncScaleStep4UpgradeTests: XCTestCase {
    private var folders: [URL] = []
    private let accounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount,
        partnerAccountID: SyncFixtures.partnerAccount
    )
    private let hmacKey = Data(repeating: 0x6B, count: 32)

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

    /// Exact 1.0.2 `BaseEntry` wire layout (no `recordChangeTag` property).
    private struct Legacy102BaseEntry: Codable {
        var record: SyncRecord
        var recordName: String
        var systemFields: Data?
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.dataEncodingStrategy = .base64
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.dataDecodingStrategy = .base64
        return decoder
    }()

    private struct LegacyFixture {
        var accountFolder: URL
        var engineFolder: URL
        var settings: SyncStateStore.Settings
        var engineStateData: Data
        var hashedPairs: [(record: SyncRecord, recordName: String)]
        var plainRecords: [SyncRecord]
        var pendingSaves: [SyncRecord]
        var pendingDeletes: [(record: SyncRecord, recordName: String)]
        var pendingQueue: SyncPendingQueue
    }

    /// Writes a synthetic 1.0.2-format sync state folder directly on disk
    /// covering all 256 name shards with `names.json` only, zero `recordChangeTag`
    /// keys in `bases/`, and a populated `pending.json` with saves and deletes.
    private func writeLegacy102State() throws -> LegacyFixture {
        let root = makeFolder()
        let accountFolder = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        let engineFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, space: .own)
        let basesDir = engineFolder.appendingPathComponent("bases", isDirectory: true)
        try FileManager.default.createDirectory(at: basesDir, withIntermediateDirectories: true)

        let settings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-legacy-shared"]),
            partnerAccountID: SyncFixtures.partnerAccount,
            role: .owner
        )
        try Self.encoder.encode(settings).write(
            to: accountFolder.appendingPathComponent("settings.json"),
            options: .atomic
        )
        let engineStateData = Data("v1.0.2-engine-state-opaque".utf8)
        try engineStateData.write(
            to: engineFolder.appendingPathComponent("engine-private.state"),
            options: .atomic
        )

        var baseShards: [Int: [String: Legacy102BaseEntry]] = [:]
        var legacyNames: [String: SyncRecordKey] = [:]
        var hashedPairs: [(SyncRecord, String)] = []
        var coveredNameShards = Set<Int>()

        // Populate keyed `ok-*` records covering all 256 name shards plus hashed `h-*` records.
        var idx = 0
        while coveredNameShards.count < SyncStateStore.shardCount || hashedPairs.count < 400 {
            let rec: SyncRecord
            let name: String
            if idx % 10 == 0 {
                rec = SyncFixtures.trip("Zürich 1.0.2 trip #\(idx)")
                name = SyncRecordName.make(type: .trip, id: rec.id)
            } else {
                rec = SyncFixtures.media("m-102-\(idx)", trip: "trip-legacy-shared")
                name = OwnZoneRecordName.make(type: .mediaItem, wireID: rec.id, key: hmacKey)
            }
            idx += 1
            let nameKey = rec.type.rawValue + "/" + name
            let nameShard = Int(SyncDigest.value(nameKey) % UInt64(SyncStateStore.shardCount))
            if coveredNameShards.count < SyncStateStore.shardCount && coveredNameShards.contains(nameShard) && hashedPairs.count >= 350 {
                continue
            }
            coveredNameShards.insert(nameShard)
            hashedPairs.append((rec, name))
            legacyNames[nameKey] = rec.key
            let baseShard = SyncStateStore.shardIndex(rec.key)
            let storageKey = rec.type.rawValue + "/" + rec.id
            baseShards[baseShard, default: [:]][storageKey] = Legacy102BaseEntry(
                record: rec,
                recordName: name,
                systemFields: Data("sf-102-\(idx)".utf8)
            )
        }

        // Also include plain-named records (not in names.json).
        var plainRecords: [SyncRecord] = []
        for i in 0..<40 {
            let rec = SyncFixtures.trip("plain-102-\(i)")
            plainRecords.append(rec)
            let baseShard = SyncStateStore.shardIndex(rec.key)
            let storageKey = rec.type.rawValue + "/" + rec.id
            baseShards[baseShard, default: [:]][storageKey] = Legacy102BaseEntry(
                record: rec,
                recordName: "Trip-\(rec.id)",
                systemFields: Data("sf-plain-\(i)".utf8)
            )
        }

        // Pending saves (new unsent memories) and pending deletes (existing bases).
        var queue = SyncPendingQueue()
        var pendingSaves: [SyncRecord] = []
        for i in 0..<15 {
            let mem = SyncFixtures.memory("mem-pending-102-\(i)", media: "m-102-1", text: "Unsent 1.0.2 memory \(i)")
            pendingSaves.append(mem)
            queue.enqueueSave(mem.key)
        }
        let pendingDeletes = Array(hashedPairs.prefix(5))
        for (rec, _) in pendingDeletes {
            queue.enqueueDelete(rec.key)
        }

        for (shardIdx, entries) in baseShards {
            let hex = (shardIdx < 16 ? "0" : "") + String(shardIdx, radix: 16) + ".json"
            try Self.encoder.encode(entries).write(
                to: basesDir.appendingPathComponent(hex),
                options: .atomic
            )
        }
        try Self.encoder.encode(legacyNames).write(
            to: engineFolder.appendingPathComponent("names.json"),
            options: .atomic
        )
        try Self.encoder.encode(queue).write(
            to: engineFolder.appendingPathComponent("pending.json"),
            options: .atomic
        )

        return LegacyFixture(
            accountFolder: accountFolder,
            engineFolder: engineFolder,
            settings: settings,
            engineStateData: engineStateData,
            hashedPairs: hashedPairs,
            plainRecords: plainRecords,
            pendingSaves: pendingSaves,
            pendingDeletes: pendingDeletes,
            pendingQueue: queue
        )
    }

    private func readAllDiskNameShards(in engineFolder: URL) throws -> (totalEntries: Int, uniqueMap: [String: SyncRecordKey], shardFileCount: Int) {
        let namesDir = engineFolder.appendingPathComponent("names", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: namesDir.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        var total = 0
        var unique: [String: SyncRecordKey] = [:]
        for file in files {
            let data = try Data(contentsOf: namesDir.appendingPathComponent(file))
            let shard = try Self.decoder.decode([String: SyncRecordKey].self, from: data)
            total += shard.count
            for (k, v) in shard {
                XCTAssertNil(unique[k], "duplicate record name across shards: \(k)")
                unique[k] = v
            }
        }
        return (total, unique, files.count)
    }

    // MARK: 1. Upgrade 1.0.2 -> default ON -> rollback OFF

    func testUpgradeFrom102FormatToDefaultOnThenRollbackToOffPreservesAllNamesAndPending() throws {
        XCTAssertTrue(SyncScaleFlag.defaultEnabled, "Step 4 must flip SyncScaleFlag.defaultEnabled to true")
        let fx = try writeLegacy102State()
        let fm = FileManager.default

        // Precondition: exact 1.0.2 layout (names.json present, no names/ dir, no recordChangeTag anywhere).
        XCTAssertTrue(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names.json").path))
        XCTAssertFalse(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names").path))
        let basesDir = fx.engineFolder.appendingPathComponent("bases", isDirectory: true)
        for file in try fm.contentsOfDirectory(atPath: basesDir.path) where file.hasSuffix(".json") {
            let text = try String(contentsOf: basesDir.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(text.contains("recordChangeTag"), "1.0.2 fixture must contain no recordChangeTag")
        }

        // Phase 1: Open with default-ON SyncStateStore (no explicit scaleEnabled override).
        let upgraded = try SyncStateStore(folder: fx.engineFolder)
        XCTAssertTrue(upgraded.scaleEnabled)
        XCTAssertEqual(upgraded.loadAccountSettings(), fx.settings)
        XCTAssertEqual(upgraded.engineState(for: .privateDatabase), fx.engineStateData)

        // All bases readable (recordChangeTag nil on 1.0.2 entries), all hashed names resolve, pending intact.
        let expectedBaseCount = fx.hashedPairs.count + fx.plainRecords.count
        XCTAssertEqual(upgraded.allBaseKeys().count, expectedBaseCount)
        for (rec, name) in fx.hashedPairs {
            XCTAssertEqual(upgraded.key(type: rec.type, hashedRecordName: name), rec.key)
            XCTAssertNil(upgraded.baseChangeTag(for: rec.key))
        }
        try upgraded.flushBases()

        // Verify disk migration: names.json removed, names/<00..ff>.json complete with 0 lost & 0 duplicates.
        XCTAssertFalse(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names.json").path))
        XCTAssertTrue(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names").path))
        let diskShards = try readAllDiskNameShards(in: fx.engineFolder)
        XCTAssertEqual(diskShards.shardFileCount, SyncStateStore.shardCount)
        XCTAssertEqual(diskShards.totalEntries, fx.hashedPairs.count, "no lost and no duplicated entries across shards")
        XCTAssertEqual(diskShards.uniqueMap.count, fx.hashedPairs.count)
        for (rec, name) in fx.hashedPairs {
            let expectedKey = rec.type.rawValue + "/" + name
            XCTAssertEqual(diskShards.uniqueMap[expectedKey], rec.key)
        }

        // Pending queue untouched: exact saves + deletes with 0 lost & 0 duplicated.
        let loadedPending = upgraded.loadPending()
        XCTAssertEqual(loadedPending, fx.pendingQueue)
        XCTAssertEqual(loadedPending.keys(for: .save).count, fx.pendingSaves.count)
        XCTAssertEqual(loadedPending.keys(for: .delete).count, fx.pendingDeletes.count)

        // Perform new writes while ON (storing recordChangeTag and a brand-new keyed record).
        let addedOn = SyncFixtures.media("m-added-while-on", trip: "trip-legacy-shared")
        let addedOnName = OwnZoneRecordName.make(type: .mediaItem, wireID: addedOn.id, key: hmacKey)
        upgraded.setBase(addedOn, recordName: addedOnName, systemFields: Data("sf-on".utf8), recordChangeTag: "etag-on-1")
        try upgraded.flushBases()
        XCTAssertEqual(upgraded.baseChangeTag(for: addedOn.key), "etag-on-1")

        // Phase 2: Turn switch OFF (-MomentsSyncScale NO kill switch) and verify full readability + lossless rollback.
        let rolledBack = try SyncStateStore(folder: fx.engineFolder, scaleEnabled: false)
        XCTAssertFalse(rolledBack.scaleEnabled)
        XCTAssertEqual(rolledBack.allBaseKeys().count, expectedBaseCount + 1)
        XCTAssertEqual(rolledBack.loadPending(), fx.pendingQueue)
        XCTAssertEqual(rolledBack.engineState(for: .privateDatabase), fx.engineStateData)
        for (rec, name) in fx.hashedPairs {
            XCTAssertEqual(rolledBack.key(type: rec.type, hashedRecordName: name), rec.key)
        }
        XCTAssertEqual(rolledBack.key(type: .mediaItem, hashedRecordName: addedOnName), addedOn.key)

        // Flush under OFF merges names/<00..ff>.json back to single names.json and removes names/.
        try rolledBack.flushBases()
        XCTAssertTrue(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names.json").path))
        XCTAssertFalse(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names").path))
        let mergedNamesData = try Data(contentsOf: fx.engineFolder.appendingPathComponent("names.json"))
        let mergedNames = try Self.decoder.decode([String: SyncRecordKey].self, from: mergedNamesData)
        XCTAssertEqual(mergedNames.count, fx.hashedPairs.count + 1)

        // Fresh OFF store reads the rolled-back state cleanly with 0 lost records, names, or pending changes.
        let freshOff = try SyncStateStore(folder: fx.engineFolder, scaleEnabled: false)
        XCTAssertEqual(freshOff.allBaseKeys().count, expectedBaseCount + 1)
        XCTAssertEqual(freshOff.loadPending(), fx.pendingQueue)
        for (rec, name) in fx.hashedPairs {
            XCTAssertEqual(freshOff.key(type: rec.type, hashedRecordName: name), rec.key)
        }
        XCTAssertEqual(freshOff.key(type: .mediaItem, hashedRecordName: addedOnName), addedOn.key)
    }

    // MARK: 2. Crash mid-migration and mid-rollback never lose pending or names

    func testUpgradeFrom102FormatCrashMidMigrationAndMidRollbackNeverLosesPending() throws {
        enum SimulatedCrash: Error { case powerLoss }
        let fx = try writeLegacy102State()
        let fm = FileManager.default
        let pendingURL = fx.engineFolder.appendingPathComponent("pending.json")
        let pendingBytesBefore = try Data(contentsOf: pendingURL)

        // Crash at shard 128 during 1.0.2 -> default-ON migration.
        let crashing = try SyncStateStore(folder: fx.engineFolder)
        var shardsWritten = 0
        crashing.beforeWriteMigratedNameShard = { shardIdx in
            if shardIdx == 128 { throw SimulatedCrash.powerLoss }
            shardsWritten += 1
        }
        XCTAssertThrowsError(try crashing.migrateLegacyNamesIfNeeded())
        XCTAssertEqual(shardsWritten, 128)
        XCTAssertTrue(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names.json").path), "names.json must stay intact until all shards succeed")
        XCTAssertEqual(try Data(contentsOf: pendingURL), pendingBytesBefore, "pending.json must remain byte-identical across migration crash")

        // Relaunch default-ON after crash: idempotent completion with 0 lost / 0 duplicated names and pending.
        let recovered = try SyncStateStore(folder: fx.engineFolder)
        try recovered.flushBases()
        XCTAssertFalse(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names.json").path))
        let diskShards = try readAllDiskNameShards(in: fx.engineFolder)
        XCTAssertEqual(diskShards.totalEntries, fx.hashedPairs.count)
        XCTAssertEqual(diskShards.uniqueMap.count, fx.hashedPairs.count)
        XCTAssertEqual(recovered.loadPending(), fx.pendingQueue)

        // Wire recovered store into SyncCoordinator + InMemorySyncServer and drain all pending saves & deletes.
        let localRecords = fx.hashedPairs.dropFirst(fx.pendingDeletes.count).map(\.record) + fx.plainRecords + fx.pendingSaves
        let local = InMemorySyncLocalStore(localRecords)
        let server = InMemorySyncServer()
        for (rec, name) in fx.pendingDeletes {
            _ = server.save(accounts.toWire(rec), recordName: name, systemFields: nil)
        }
        let coord = SyncCoordinator(
            accounts: accounts,
            state: recovered,
            database: .privateDatabase,
            space: .own,
            local: local,
            recordNameBuilder: { [hmacKey] type, wireID in OwnZoneRecordName.make(type: type, wireID: wireID, key: hmacKey) }
        )
        XCTAssertEqual(coord.pending.count, fx.pendingSaves.count + fx.pendingDeletes.count)
        let driver = InMemorySyncDriver(coordinator: coord, server: server)
        while !coord.pending.isEmpty {
            driver.send()
        }
        try coord.flush(force: true)
        XCTAssertEqual(server.recordCount, fx.pendingSaves.count, "all 15 pending saves uploaded and all 5 pending deletes applied")
        XCTAssertTrue(recovered.loadPending().isEmpty)

        // Also test crash mid-rollback (ON -> OFF fails right before removing names/) with pending changes queued.
        var rollbackPending = SyncPendingQueue()
        rollbackPending.enqueueSave(SyncRecordKey(.memory, "mem-during-rollback"))
        try recovered.savePending(rollbackPending)
        let rollbackPendingBytes = try Data(contentsOf: pendingURL)

        let crashingRollback = try SyncStateStore(folder: fx.engineFolder, scaleEnabled: false)
        crashingRollback.beforeRemoveFile = { url in
            if url.lastPathComponent == "names" { throw SimulatedCrash.powerLoss }
        }
        XCTAssertThrowsError(try crashingRollback.flushBases())
        XCTAssertTrue(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names.json").path))
        XCTAssertTrue(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names").path))
        XCTAssertEqual(try Data(contentsOf: pendingURL), rollbackPendingBytes)

        // Relaunch OFF after rollback crash: completes cleanup, preserves every live name and pending change.
        let afterRollbackCrash = try SyncStateStore(folder: fx.engineFolder, scaleEnabled: false)
        try afterRollbackCrash.flushBases()
        XCTAssertFalse(fm.fileExists(atPath: fx.engineFolder.appendingPathComponent("names").path))
        XCTAssertEqual(afterRollbackCrash.loadPending(), rollbackPending)
        for (rec, name) in fx.hashedPairs.dropFirst(fx.pendingDeletes.count) {
            XCTAssertEqual(afterRollbackCrash.key(type: rec.type, hashedRecordName: name), rec.key)
        }
    }

    // MARK: 3. Kill switch launch-argument parsing

    func testKillSwitchStringOverridesInIsolatedUserDefaults() {
        let suite = "moments.tests.sync-scale-killswitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(SyncScaleFlag.defaultEnabled)
        XCTAssertTrue(SyncScaleFlag.isEnabled(in: defaults))

        for offValue in ["NO", "false", "0"] {
            defaults.set(offValue, forKey: SyncScaleFlag.defaultsKey)
            XCTAssertFalse(SyncScaleFlag.isEnabled(in: defaults), "override \(offValue) must turn SyncScaleFlag off")
        }
        for onValue in ["YES", "true", "1"] {
            defaults.set(onValue, forKey: SyncScaleFlag.defaultsKey)
            XCTAssertTrue(SyncScaleFlag.isEnabled(in: defaults), "override \(onValue) must keep SyncScaleFlag on")
        }
        SyncScaleFlag.setEnabled(nil, in: defaults)
        XCTAssertTrue(SyncScaleFlag.isEnabled(in: defaults))
    }
}
