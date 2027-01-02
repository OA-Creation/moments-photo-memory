import Foundation
import XCTest
@testable import MomentsCore

/// Comparing the whole library with what the zone holds must not read the
/// stored server versions again. Run with `MOMENTS_SYNC_READS=20000` for a
/// whole library. Synthetic records only.
final class SyncStateReadsTests: XCTestCase {
    private var photos: Int { Int(ProcessInfo.processInfo.environment["MOMENTS_SYNC_READS"] ?? "") ?? 2_000 }

    /// A library of trips with photos, each with a memory, all in the zone and
    /// on disk, opened anew with the room for shards that an iPhone has.
    private func library(in folder: URL) throws -> (records: [SyncRecord], state: SyncStateStore) {
        var records: [SyncRecord] = []
        for index in 0..<photos {
            if index % 100 == 0 { records.append(SyncFixtures.trip("t\(index / 100)")) }
            records.append(SyncFixtures.media("m\(index)", trip: "t\(index / 100)"))
            records.append(SyncFixtures.memory("mem\(index)", media: "m\(index)", text: "synthetic words \(index)", at: Double(index) * 1.123_456_7))
        }
        let writing = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 16)
        for record in records {
            writing.setBase(record, recordName: name(record), systemFields: Data(repeating: 1, count: 300))
        }
        try writing.flushBases()
        return (records, try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 16))
    }

    private func name(_ record: SyncRecord) -> String { SyncRecordName.make(type: record.type, id: record.id) }

    private func writer(_ state: SyncStateStore, _ local: InMemorySyncLocalStore) -> PhoneSyncWriter {
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: local)
        return PhoneSyncWriter(coordinator: coordinator, zone: .shared, libraryWritePolicy: .stage3(isOwner: true))
    }

    func testCatchingUpReadsNoStoredVersionThatIsTheSame() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (records, state) = try library(in: folder)
        _ = state.hasAnyBase
        let local = InMemorySyncLocalStore(records)
        let writer: PhoneSyncWriter = writer(state, local)
        let loads: Int = state.baseShardDiskLoads
        let started = Date()
        writer.catchUp(localRecords: Array(local.records.values))
        let read: Int = state.baseShardDiskLoads - loads
        print("SYNCREADS catch-up over \(records.count) records: \(read) files read, \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
        XCTAssertTrue(writer.coordinator.pending.isEmpty)
        XCTAssertEqual(read, 0)
    }

    /// Most of a library isn't shared: the zone never held those records.
    func testCatchingUpReadsNothingForWhatTheZoneNeverHeld() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (records, state) = try library(in: folder)
        _ = state.hasAnyBase
        var all: [SyncRecord] = records + [SyncFixtures.trip("private")]
        for index in 0..<photos { all.append(SyncFixtures.media("p\(index)", trip: "private")) }
        let writer: PhoneSyncWriter = writer(state, InMemorySyncLocalStore(all))
        let loads: Int = state.baseShardDiskLoads
        writer.catchUp(localRecords: all)
        XCTAssertEqual(state.baseShardDiskLoads - loads, 0)
        XCTAssertTrue(writer.coordinator.pending.isEmpty)
    }

    func testCatchingUpStillFindsWhatChanged() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (records, state) = try library(in: folder)
        let local = InMemorySyncLocalStore(records)
        // Changed here later, changed here with an earlier clock, and new here.
        local.write(SyncFixtures.memory("mem1", media: "m1", text: "changed", at: 1_000_000))
        local.write(SyncFixtures.memory("mem2", media: "m2", text: "older words", at: -1_000))
        local.write(SyncFixtures.memory("new", media: "m3", text: "new", at: 5))
        let writer: PhoneSyncWriter = writer(state, local)
        writer.catchUp(localRecords: Array(local.records.values))
        let pending: SyncPendingQueue = writer.coordinator.pending
        XCTAssertTrue(pending.hasPendingSave(SyncRecordKey(.memory, "mem1")))
        XCTAssertTrue(pending.hasPendingSave(SyncRecordKey(.memory, "new")))
        XCTAssertFalse(pending.hasPendingSave(SyncRecordKey(.memory, "mem2")))
        XCTAssertEqual(local.record(for: SyncRecordKey(.memory, "mem2"))?.string("text"), "synthetic words 2")
        XCTAssertTrue(local.records.values.contains { $0.type == .memoryRevision && $0.string("text") == "older words" })
        XCTAssertTrue(pending.keys(for: .delete).isEmpty)
    }

    private func shardFile(_ key: SyncRecordKey, in folder: URL) -> URL {
        let hex = String(SyncStateStore.shardIndex(key), radix: 16)
        return folder.appendingPathComponent("bases/" + (hex.count < 2 ? "0" : "") + hex + ".json")
    }

    /// The names are known, but what the zone held can't be read: nothing is
    /// there to protect the other person's words by, so it isn't reported gone.
    func testAListingLeavesOutARecordWhoseStoredVersionCannotBeRead() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (records, state) = try library(in: folder)
        _ = state.hasAnyBase
        let damaged: SyncRecord = records[2]
        let readable: SyncRecord = try XCTUnwrap(records.first { SyncStateStore.shardIndex($0.key) != SyncStateStore.shardIndex(damaged.key) })
        let file: URL = shardFile(damaged.key, in: folder)
        let intact: Data = try Data(contentsOf: file)
        try Data("damaged".utf8).write(to: file)
        let present: Set<String> = Set(records.map(name)).subtracting([name(damaged), name(readable)])
        XCTAssertEqual(state.bases(missingFrom: present).map(\.key), [readable.key])
        // Once readable again it is reported.
        try intact.write(to: file)
        state.evictCleanShards()
        XCTAssertEqual(Set(state.bases(missingFrom: present).map(\.key)), [readable.key, damaged.key])
    }

    /// What a file held that couldn't be read while the index was built is
    /// reported too once it can be read.
    func testAListingFindsWhatTheIndexLacks() throws {
        for scaleEnabled in [true, false] {
            let folder: URL = SyncFixtures.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let (records, _) = try library(in: folder)
            let file: URL = shardFile(records[2].key, in: folder)
            let intact: Data = try Data(contentsOf: file)
            try Data("damaged".utf8).write(to: file)
            let state = try SyncStateStore(folder: folder, scaleEnabled: scaleEnabled, maxResidentShards: 16)
            XCTAssertNotNil(state.baseComparableDigest(for: records[0].key))
            XCTAssertNil(state.baseComparableDigest(for: records[2].key))
            try intact.write(to: file)
            let gone: Set<SyncRecordKey> = [records[2].key]
            let present: Set<String> = Set(records.map(name)).subtracting([name(records[2])])
            XCTAssertEqual(Set(state.bases(missingFrom: present).map(\.key)), gone, "scale \(scaleEnabled)")
            XCTAssertEqual(state.bases(missingFrom: []).count, records.count, "each once")
        }
    }

    /// A file that couldn't be read while the index was built, and can be now.
    func testCatchingUpSendsNothingUnchangedAfterAFileWasUnreadableOnce() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (records, state) = try library(in: folder)
        let file: URL = shardFile(records[2].key, in: folder)
        let intact: Data = try Data(contentsOf: file)
        try Data("damaged".utf8).write(to: file)
        _ = state.hasAnyBase
        try intact.write(to: file)
        let local = InMemorySyncLocalStore(records)
        let writer: PhoneSyncWriter = writer(state, local)
        writer.catchUp(localRecords: Array(local.records.values))
        XCTAssertTrue(writer.coordinator.pending.isEmpty)
    }

    func testAListingOfTheZoneReadsOnlyWhatIsMissing() throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (records, state) = try library(in: folder)
        _ = state.hasAnyBase
        let loads: Int = state.baseShardDiskLoads
        let gone: [SyncRecord] = [records[1], records[2]]
        let present: Set<String> = Set(records.map(name)).subtracting(gone.map(name))
        let missing = state.bases(missingFrom: present)
        XCTAssertEqual(Set(missing.map(\.key)), Set(gone.map(\.key)))
        XCTAssertEqual(Set(missing.map(\.recordName)), Set(gone.map(name)))
        XCTAssertLessThanOrEqual(state.baseShardDiskLoads - loads, gone.count)
        // Nothing stored, and a version removed or set since.
        state.removeBase(gone[0].key)
        XCTAssertEqual(state.bases(missingFrom: present).map(\.key), [gone[1].key])
        XCTAssertEqual(state.bases(missingFrom: []).count, records.count - 1)
        try state.reset()
        XCTAssertTrue(state.bases(missingFrom: []).isEmpty)
    }
}
