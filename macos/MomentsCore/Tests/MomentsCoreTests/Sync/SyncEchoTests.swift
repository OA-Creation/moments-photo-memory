import Foundation
import XCTest
@testable import MomentsCore

/// A fetch that brings back what this device already holds as the server's
/// copy (its own save, echoed) touches nothing in the local store, and an
/// edit made here meanwhile still goes out.
final class SyncEchoTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
        super.tearDown()
    }

    private func device(_ records: [SyncRecord], server: InMemorySyncServer) throws -> (CountingLocalStore, SyncCoordinator, InMemorySyncDriver) {
        let folder: URL = SyncFixtures.temporaryFolder()
        folders.append(folder)
        let local = CountingLocalStore(records)
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
        let coordinator = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local)
        coordinator.updateSharedKeys(Set(records.map(\.key)))
        return (local, coordinator, InMemorySyncDriver(coordinator: coordinator, server: server))
    }

    private func library() -> [SyncRecord] {
        [
            SyncFixtures.trip("t1"),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.media("m2", trip: "t1"),
            SyncFixtures.memory("mem1", media: "m1", text: "Synthetic words")
        ]
    }

    func testAnEchoOfThisDevicesOwnSaveReadsAndWritesNothing() throws {
        let server = InMemorySyncServer()
        let (local, coordinator, driver) = try device(library(), server: server)
        coordinator.reconcile(localRecords: local.all)
        driver.send()
        XCTAssertTrue(coordinator.pending.isEmpty)
        XCTAssertEqual(server.recordCount, 4)

        local.reads = 0
        local.writes = 0
        driver.fetch()
        XCTAssertEqual(local.reads, 0, "An echo needs nothing from the store")
        XCTAssertEqual(local.writes, 0, "An echo writes nothing")
        XCTAssertTrue(coordinator.pending.isEmpty)

        // The base still matches the library: nothing to send.
        coordinator.reconcile(localRecords: local.all)
        XCTAssertTrue(coordinator.pending.isEmpty)
    }

    func testAnEditMadeBeforeTheEchoArrivesStillGoesOut() throws {
        let server = InMemorySyncServer()
        let (local, coordinator, driver) = try device(library(), server: server)
        coordinator.reconcile(localRecords: local.all)
        driver.send()

        // Edited here, not reported yet (reconcile runs a moment after saves).
        local.write(SyncFixtures.memory("mem1", media: "m1", text: "Edited words", at: 60))
        driver.fetch()
        XCTAssertEqual(local.record(for: SyncRecordKey(.memory, "mem1"))?["text"]?.stringValue, "Edited words")

        coordinator.reconcile(localRecords: local.all)
        XCTAssertNotNil(coordinator.pending.pending(SyncRecordKey(.memory, "mem1")))
        driver.send()
        XCTAssertTrue(coordinator.pending.isEmpty, "The edit is saved with the echo's change tag, without a conflict")
        let stored: SyncRecord? = server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "mem1"))
        XCTAssertEqual(stored?["text"]?.stringValue, "Edited words")
    }

    func testAChangeFromTheOtherDeviceIsStillApplied() throws {
        let server = InMemorySyncServer()
        let (local, coordinator, driver) = try device(library(), server: server)
        coordinator.reconcile(localRecords: local.all)
        driver.send()
        driver.fetch()

        // The same record changed on the server by someone else.
        let name: String = SyncRecordName.make(type: .trip, id: "t1")
        var changed: SyncRecord = try XCTUnwrap(server.record(type: .trip, recordName: name))
        changed["name"] = .string("Renamed elsewhere")
        // Tag 0 is never current: the refusal hands back the current one.
        guard case .conflict(_, let current)? = server.save(changed, recordName: name, systemFields: Data("0".utf8)) else {
            return XCTFail("expected the server to refuse a stale tag")
        }
        guard case .saved? = server.save(changed, recordName: name, systemFields: current) else {
            return XCTFail("expected the save with the current tag to go through")
        }
        driver.fetch()
        XCTAssertEqual(local.record(for: SyncRecordKey(.trip, "t1"))?["name"]?.stringValue, "Renamed elsewhere")
    }
}

/// An in-memory store that counts how often sync reads and writes it.
final class CountingLocalStore: SyncLocalStore {
    private var records: [SyncRecordKey: SyncRecord] = [:]
    var reads = 0
    var writes = 0

    init(_ records: [SyncRecord]) {
        for record in records { self.records[record.key] = record }
    }

    var all: [SyncRecord] { records.values.sorted { $0.key < $1.key } }

    func record(for key: SyncRecordKey) -> SyncRecord? {
        reads += 1
        return records[key]
    }

    func apply(_ record: SyncRecord) {
        writes += 1
        records[record.key] = record
    }

    @discardableResult
    func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> {
        writes += 1
        return records.removeValue(forKey: key) == nil ? [] : [key]
    }

    /// A local edit, as the app would make it (not counted).
    func write(_ record: SyncRecord) { records[record.key] = record }
}
