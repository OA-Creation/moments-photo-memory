import Foundation
import XCTest
@testable import MomentsCore

/// The journal of server versions: how much a first upload writes, and that
/// no stop, however placed, loses, skips or doubles one.
final class SyncBaseJournalTests: XCTestCase {
    private var folders: [URL] = []
    private let accounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount
    )
    private let hmacKey = Data(repeating: 0x5A, count: 32)

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    private func makeFolder() -> URL {
        let url: URL = SyncFixtures.temporaryFolder()
        folders.append(url)
        return url
    }

    private func keyedName(_ key: SyncRecordKey) -> String {
        OwnZoneRecordName.make(type: key.type, wireID: key.id, key: hmacKey)
    }

    // MARK: How much is written

    /// A first upload in batches of 200. `MOMENTS_SYNC_WRITE_TRIAL=20000`
    /// runs it with that many photos; the line printed starts `SYNCWRITES`.
    func testAFirstUploadWritesAFewTimesItsState() throws {
        let photos: Int = Int(ProcessInfo.processInfo.environment["MOMENTS_SYNC_WRITE_TRIAL"] ?? "") ?? 5_000
        var records: [SyncRecord] = (0..<(photos / 100)).map { SyncFixtures.trip("t\($0)") }
        records += (0..<photos).map { SyncFixtures.media("m\($0)", trip: "t\($0 / 100)") }
        for keyed in [false, true] {
            let folder: URL = makeFolder()
            let state = try SyncStateStore(folder: folder, scaleEnabled: true)
            var clock: Date = SyncFixtures.t0
            let builder: ((SyncRecordType, String) -> String)? = keyed ? { [hmacKey] type, id in
                OwnZoneRecordName.make(type: type, wireID: id, key: hmacKey)
            } : nil
            let sync = SyncCoordinator(
                accounts: accounts, state: state, database: .privateDatabase, space: keyed ? .own : .shared,
                local: InMemorySyncLocalStore(records), recordNameBuilder: builder, scaleEnabled: true, now: { clock }
            )
            let start = Date()
            if !keyed { sync.updateSharedKeys(Set(records.map(\.key))) }
            sync.reconcile(localRecords: records)
            try sync.flush()
            while !sync.pending.isEmpty {
                let batch: [SyncOutgoing] = sync.outgoingBatch(limit: 200)
                XCTAssertFalse(batch.isEmpty)
                if batch.isEmpty { return }
                for item in batch {
                    guard case .save(let wire, let name, _, let change) = item else { continue }
                    let fields = Data(repeating: 0x42, count: 300)
                    sync.didSave(change, serverRecord: wire, recordName: name, systemFields: fields, recordChangeTag: "tag")
                }
                clock = clock.addingTimeInterval(0.5)
                try sync.flush()
            }
            let seconds: Double = Date().timeIntervalSince(start)
            let held: Int = try sizeOfFiles(in: folder)
            let written: Int = state.bytesWrittenToBases + state.bytesWrittenToNames + state.bytesWrittenToPending
            print("SYNCWRITES keyed=\(keyed) photos=\(photos) held=\(held / 1024)KB written=\(written / 1024)KB bases=\(state.bytesWrittenToBases / 1024)KB names=\(state.bytesWrittenToNames / 1024)KB pending=\(state.bytesWrittenToPending / 1024)KB seconds=\(seconds)")
            XCTAssertLessThan(written, held * 6)
        }
    }

    // MARK: A stop, a full disk

    /// What the versions should be: each record's name field.
    private typealias Model = [SyncRecordKey: String]

    /// Twelve flushes that add, change, remove and bring back records.
    private func change(_ round: Int, _ state: SyncStateStore, _ model: inout Model) {
        for i in 0..<8 {
            let key = SyncRecordKey(.trip, "r\((round * 5 + i) % 30)")
            if (round + i) % 4 == 3 {
                state.removeBase(key)
                model[key] = nil
            } else {
                set(key, "v\(round)-\(i)", state)
                model[key] = "v\(round)-\(i)"
            }
        }
    }

    private func set(_ key: SyncRecordKey, _ text: String, _ state: SyncStateStore) {
        state.setBase(SyncFixtures.trip(key.id, name: text), recordName: keyedName(key), systemFields: Data(text.utf8), recordChangeTag: text)
    }

    /// Each record is as in `done`, or as in `tried` where a flush was stopped.
    private func check(_ folder: URL, _ done: Model, tried: Model? = nil, scale: Bool = true, _ note: String = "", line: UInt = #line) throws {
        let state = try SyncStateStore(folder: folder, scaleEnabled: scale)
        XCTAssertEqual(state.allBaseKeys().count, Set(state.allBaseKeys()).count, note, line: line)
        for key in Set(state.allBaseKeys()).union(done.keys).union((tried ?? [:]).keys) {
            let found: String? = state.base(for: key)?.string("name")
            XCTAssertTrue(found == done[key] || (tried != nil && found == tried?[key]), "\(note) \(key)", line: line)
            XCTAssertEqual(state.baseEntry(for: key)?.systemFields, found.map { Data($0.utf8) }, note, line: line)
            XCTAssertEqual(state.key(type: .trip, hashedRecordName: keyedName(key)), found == nil ? nil : key, "\(note) \(key)", line: line)
        }
    }

    /// Stops at every single write and removal in turn, folding included.
    func testAStopOrAFullDiskAtAnyPointLosesSkipsAndDoublesNothing() throws {
        struct Stopped: Error {}
        var stop = 0
        var folds = 0
        while true {
            let folder: URL = makeFolder()
            let state = try SyncStateStore(folder: folder, scaleEnabled: true, maxResidentShards: 4, journalLimit: 6_000)
            var steps = 0
            var isBroken = false
            let step: (URL) throws -> Void = { (_: URL) in
                if steps == stop { isBroken = true }
                steps += 1
                if isBroken { throw Stopped() }
            }
            state.beforeWriteFile = step
            state.beforeRemoveFile = { (url: URL) in folds += 1; try step(url) }
            var done: Model = [:]
            for round in 0..<12 {
                var tried: Model = done
                change(round, state, &tried)
                do {
                    try state.flushBases()
                    done = tried
                } catch is Stopped {}
                if isBroken {
                    // The app ends here.
                    try check(folder, done, tried: tried, "stop \(stop) round \(round)")
                    // Or it goes on, and there is room again.
                    isBroken = false
                    try state.flushBases()
                    done = tried
                }
                try check(folder, done, "stop \(stop) round \(round)")
            }
            if steps <= stop { break }
            stop += 1
        }
        XCTAssertGreaterThan(folds, 0)
        XCTAssertGreaterThan(stop, 50)
    }

    private func journal(_ folder: URL) -> URL { folder.appendingPathComponent("bases/changes.journal") }

    func testABrokenEndIsSkippedAndCutOff() throws {
        let folder: URL = makeFolder()
        var done: Model = [:]
        let first = try SyncStateStore(folder: folder, scaleEnabled: true)
        change(0, first, &done)
        try first.flushBases()
        let before: Data = try Data(contentsOf: journal(folder))
        var tried: Model = done
        change(1, first, &tried)
        try first.flushBases()
        let after: Data = try Data(contentsOf: journal(folder))
        for cut in stride(from: before.count, through: after.count, by: 7) {
            // Cut short, or its length grew and its bytes never came.
            for end in [Data(), Data(count: 300)] {
                let folder: URL = makeFolder()
                try FileManager.default.createDirectory(at: folder.appendingPathComponent("bases"), withIntermediateDirectories: true)
                try (after.prefix(cut) + end).write(to: journal(folder))
                try check(folder, done, tried: tried, "cut \(cut)")
                let next = try SyncStateStore(folder: folder, scaleEnabled: true)
                let key = SyncRecordKey(.trip, "next")
                set(key, "next", next)
                // The journal stays, so that what was added to it is read again.
                next.beforeWriteFile = { [name = journal(folder).lastPathComponent] (url: URL) throws -> Void in if url.lastPathComponent != name { throw CocoaError(.fileWriteOutOfSpace) } }
                try next.flushBases()
                XCTAssertTrue(try Data(contentsOf: journal(folder)).last == 0x0A)
                let again = try SyncStateStore(folder: folder, scaleEnabled: true)
                XCTAssertEqual(again.base(for: key)?.string("name"), "next")
                again.removeBase(key)
                try again.flushBases()
                XCTAssertFalse(FileManager.default.fileExists(atPath: journal(folder).path))
                for file in try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("bases"), includingPropertiesForKeys: nil) {
                    XCTAssertNil(try Data(contentsOf: file).range(of: Data("\"next\"".utf8)), "removed is gone from disk")
                }
            }
        }
    }

    func testDamageCostsOnlyItsOwnLineAndAnUnreadableJournalIsNeverEmpty() throws {
        let folder: URL = makeFolder()
        var done: Model = [:]
        let first = try SyncStateStore(folder: folder, scaleEnabled: true)
        change(0, first, &done)
        try first.flushBases()
        var data: Data = try Data(contentsOf: journal(folder))
        data[40] ^= 1
        try data.write(to: journal(folder))
        let second = try SyncStateStore(folder: folder, scaleEnabled: true)
        XCTAssertEqual(second.allBaseKeys().count, done.count - 1)
        try second.flushBases()
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal(folder).path))
        XCTAssertEqual(try SyncStateStore(folder: folder, scaleEnabled: true).allBaseKeys().count, done.count - 1)

        try FileManager.default.createDirectory(at: journal(folder), withIntermediateDirectories: false)
        XCTAssertThrowsError(try SyncStateStore(folder: folder, scaleEnabled: true))
    }

    // MARK: Other ways in and out

    func testScalingOffTakesTheJournalInAndOnGoesOnFromThere() throws {
        for limit in [0, 3_000, 1 << 20] {
            let folder: URL = makeFolder()
            var done: Model = [:]
            let on = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: limit)
            for round in 0..<5 { change(round, on, &done); try on.flushBases() }
            try check(folder, done, scale: false)
            let off = try SyncStateStore(folder: folder, scaleEnabled: false)
            change(5, off, &done)
            try off.flushBases()
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal(folder).path))
            try check(folder, done, scale: false)
            try check(folder, done)
            let again = try SyncStateStore(folder: folder, scaleEnabled: true)
            for round in 6..<9 { change(round, again, &done); try again.flushBases() }
            try check(folder, done)
        }
    }

    /// Another person, another account, a restore: nothing of before stays.
    func testForgettingForgetsTheJournal() throws {
        let ways: [(SyncStateStore) throws -> Void] = [
            { try $0.reset() },
            { try $0.startReadingWholeZone() },
            { try SyncStateStore.forgetProgress(accountFolder: $0.folder.deletingLastPathComponent()) },
            { try SyncStateStore.readWholeZoneFirst(in: $0.folder) }
        ]
        for (i, way) in ways.enumerated() {
            let folder: URL = makeFolder().appendingPathComponent("owner", isDirectory: true)
            let state = try SyncStateStore(folder: folder, scaleEnabled: true)
            var gone: Model = [:]
            change(0, state, &gone)
            try state.flushBases()
            change(1, state, &gone)
            try way(state)
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal(folder).path))
            // The first two are for a store that stays in use.
            let next: SyncStateStore = i < 2 ? state : try SyncStateStore(folder: folder, scaleEnabled: true)
            XCTAssertFalse(next.hasAnyBase)
            var done: Model = [:]
            change(2, next, &done)
            try next.flushBases()
            try check(folder, done)
        }
    }

    /// An engine that is let go of can still flush after its successor opened.
    func testTwoStoresOnOneFolderKeepEachOthersLines() throws {
        let folder: URL = makeFolder()
        let old = try SyncStateStore(folder: folder, scaleEnabled: true)
        let new = try SyncStateStore(folder: folder, scaleEnabled: true)
        let keys: [SyncRecordKey] = (0..<4).map { SyncRecordKey(.trip, "two-\($0)") }
        for (i, key) in keys.enumerated() {
            let state: SyncStateStore = i % 2 == 0 ? old : new
            set(key, "v", state)
            try state.flushBases()
        }
        try check(folder, Dictionary(uniqueKeysWithValues: keys.map { ($0, "v") }))
    }

    /// Two keys of one shard.
    private func neighbours() -> (SyncRecordKey, SyncRecordKey) {
        let a = SyncRecordKey(.trip, "a")
        let b: SyncRecordKey? = (0..<10_000).lazy.map { SyncRecordKey(.trip, "b\($0)") }
            .first { SyncStateStore.shardIndex($0) == SyncStateStore.shardIndex(a) }
        return (a, b!)
    }

    func testAnUnflushedChangeDoesNotHideWhatTheOtherStoreWroteBesideIt() throws {
        let (a, b) = neighbours()
        let c = SyncRecordKey(.trip, "c")
        for scale in [true, false] {
            let folder: URL = makeFolder()
            let old = try SyncStateStore(folder: folder, scaleEnabled: true)
            set(c, "v", old)
            try old.flushBases()
            let new = try SyncStateStore(folder: folder, scaleEnabled: scale)
            set(a, "v", new)
            set(b, "v", old)
            try old.flushBases()
            try new.flushBases()
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal(folder).path))
            XCTAssertNotNil(new.base(for: b))
            try check(folder, [a: "v", b: "v", c: "v"], scale: scale)
        }
    }

    /// A look-up that failed to read a shard must not get it written over.
    func testAShardThatCannotBeReadIsNeverWrittenOver() throws {
        let (a, b) = neighbours()
        let shard: String = String(format: "%02x.json", SyncStateStore.shardIndex(a))
        for scale in [true, false] {
            let folder: URL = makeFolder()
            let first = try SyncStateStore(folder: folder, scaleEnabled: scale, journalLimit: 0)
            set(a, "v", first)
            try first.flushBases()
            // At the first look only, then for longer.
            for failures in [1, 1_000] {
                let state = try SyncStateStore(folder: folder, scaleEnabled: scale, journalLimit: 1)
                var left: Int = failures
                state.beforeReadFile = { (url: URL) throws -> Void in
                    guard url.lastPathComponent == shard, left > 0 else { return }
                    left -= 1
                    throw CocoaError(.fileReadUnknown)
                }
                _ = state.hasBase(for: a)
                set(b, "\(failures)", state)
                if failures == 1 || scale { try state.flushBases() } else { XCTAssertThrowsError(try state.flushBases()) }
                try check(folder, failures == 1 || scale ? [a: "v", b: "\(failures)"] : [a: "v", b: "1"], scale: scale)
                left = 0
                try state.flushBases()
                try check(folder, [a: "v", b: "\(failures)"], scale: scale)
            }
        }
    }

    /// Nor may names go because their records could not be read just then.
    func testNamesStayWhenAShardCannotBeReadAtFirst() throws {
        let (a, b) = neighbours()
        let c = SyncRecordKey(.trip, "c")
        let shard: String = String(format: "%02x.json", SyncStateStore.shardIndex(a))
        // Names in `names/` and the journal, then scaling off; the old
        // `names.json`, then scaling on; a damaged name shard.
        for (way, missing) in (0..<4).map({ ($0, shard) }) + [(2, "bases"), (3, "bases")] {
            let folder: URL = makeFolder()
            let first = try SyncStateStore(folder: folder, scaleEnabled: way != 2, journalLimit: 0)
            set(a, "v", first)
            try first.flushBases()
            let second = try SyncStateStore(folder: folder, scaleEnabled: way != 2, journalLimit: way == 1 ? 1 << 20 : 0)
            set(b, "v", second)
            try second.flushBases()
            if way == 3 {
                for url in try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("names"), includingPropertiesForKeys: nil) {
                    try Data("x".utf8).write(to: url)
                }
            }
            let state = try SyncStateStore(folder: folder, scaleEnabled: way > 1)
            var failures = 1
            state.beforeReadFile = { (url: URL) throws -> Void in
                guard url.lastPathComponent == missing, failures > 0 else { return }
                failures -= 1
                throw CocoaError(.fileReadUnknown)
            }
            _ = state.key(type: .trip, hashedRecordName: keyedName(a))
            _ = state.key(type: .trip, hashedRecordName: keyedName(b))
            XCTAssertEqual(failures, 0, "way \(way)")
            set(c, "v", state)
            try state.flushBases()
            try check(folder, [a: "v", b: "v", c: "v"], scale: way > 1, "way \(way)")
        }
    }

    /// The other store's lines came and went into the shards in between.
    func testWhatAnotherStoreFoldedInBetweenKeepsItsName() throws {
        let r = SyncRecordKey(.trip, "r")
        func nameShard(_ key: SyncRecordKey) -> UInt64 { SyncDigest.value("Trip/" + keyedName(key)) % UInt64(SyncStateStore.shardCount) }
        let s: SyncRecordKey = try XCTUnwrap((0..<10_000).lazy.map { SyncRecordKey(.trip, "s\($0)") }.first { nameShard($0) == nameShard(r) })
        for limit in [0, 1] {
            let folder: URL = makeFolder()
            let one = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 1)
            XCTAssertFalse(one.hasBase(for: r))
            let two = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: limit)
            set(r, "v", two)
            try two.flushBases()
            set(s, "v", one)
            try one.flushBases()
            try check(folder, [r: "v", s: "v"])
        }
    }

    func testADamagedShardLeavesACopyAndAResetNeedsNothingReadable() throws {
        let (a, b) = neighbours()
        let folder: URL = makeFolder()
        let shard: URL = folder.appendingPathComponent(String(format: "bases/%02x.json", SyncStateStore.shardIndex(a)))
        _ = try SyncStateStore(folder: folder, scaleEnabled: true)
        try Data("damaged".utf8).write(to: shard)
        let state = try SyncStateStore(folder: folder, scaleEnabled: true, journalLimit: 1)
        set(b, "v", state)
        try state.flushBases()
        try check(folder, [b: "v"])
        XCTAssertEqual(try Data(contentsOf: shard.appendingPathExtension("damaged")), Data("damaged".utf8))

        try FileManager.default.createDirectory(at: journal(folder), withIntermediateDirectories: false)
        try SyncStateStore.reset(folder: folder)
        XCTAssertFalse(try SyncStateStore(folder: folder, scaleEnabled: true).hasAnyBase)
    }

    private func sizeOfFiles(in folder: URL) throws -> Int {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]))
        var total = 0
        for case let url as URL in files { total += try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        return total
    }
}
