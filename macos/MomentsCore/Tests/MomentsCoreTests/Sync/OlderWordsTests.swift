import Foundation
import XCTest
@testable import MomentsCore

/// Words that left a zone and were put back there by a device with an old
/// copy do not replace the later words here.
final class OlderWordsTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photo = F.media("photo", trip: "trip")
    private let later = F.memory("words", media: "photo", text: "later", at: 200)

    /// This Mac and the zone have the later words; then the zone has `row`.
    private func device(getting row: SyncRecord, removedFirst: Bool = true, editedHere: SyncRecord? = nil,
                        also others: [SyncRecord] = [], snapshot: Bool) throws -> (SimulatedDevice, InMemorySyncServer) {
        let server = InMemorySyncServer(), trips: Set<String> = ["trip"]
        let device = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                         database: .privateDatabase, records: [F.trip("trip"), photo, later] + others)
        func pass() {
            let rows = Array(device.local.records.values)
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows)
            if snapshot {
                device.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
            } else {
                device.coordinator.updateSharedKeys(keys)
                device.coordinator.reconcile(localRecords: rows)
            }
            device.driver.sync()
        }
        pass()
        let name = SyncRecordName.make(type: .memory, id: later.id)
        var tag: Data?
        for case let .saved(record, recordName, systemFields) in server.changes(since: 0)?.changes ?? []
        where record.type == .memory && recordName == name { tag = systemFields }
        if removedFirst { server.delete(.memory, recordName: name); tag = nil }
        guard case .saved? = server.save(row, recordName: name, systemFields: tag) else { throw CancellationError() }
        if let editedHere { device.local.write(editedHere) }
        device.driver.fetch()
        for _ in 0..<2 { pass() }
        XCTAssertTrue(device.coordinator.pending.isEmpty)
        return (device, server)
    }

    func testAnOlderCopyPutBackDoesNotReplaceLaterWords() throws {
        let old = F.memory(later.id, media: photo.id, text: "old", at: 100)
        for snapshot in [false, true] {
            for edit in [nil, F.memory(later.id, media: photo.id, text: "latest", at: 300)] {
                let (device, server) = try device(getting: old, editedHere: edit, snapshot: snapshot)
                let words = edit == nil ? "later" : "latest"
                XCTAssertEqual(device.text(of: later.id), words)
                XCTAssertEqual(server.records(of: .memory).compactMap { $0.string("text") }, [words])
                XCTAssertTrue(device.local.records.values.contains { $0.type == .memoryRevision && $0.string("text") == "old" })
            }
        }
    }

    /// A real edit elsewhere still replaces the words here, also one with the
    /// same time.
    func testAnEditElsewhereStillComesIn() throws {
        for snapshot in [false, true] {
            for seconds in [200.0, 300] {
                let edit = F.memory(later.id, media: photo.id, text: "edited there", at: seconds)
                let (device, _) = try device(getting: edit, removedFirst: false, snapshot: snapshot)
                XCTAssertEqual(device.text(of: later.id), "edited there")
                XCTAssertFalse(device.local.records.values.contains { $0.type == .memoryRevision })
            }
        }
    }

    /// Words moved here to a private photo do not follow an older copy back
    /// to the shared one.
    func testAnOlderCopyDoesNotBringMovedWordsBack() throws {
        let old = F.memory(later.id, media: photo.id, text: "old", at: 100)
        let moved = F.memory(later.id, media: "private", text: "for me", at: 300)
        for snapshot in [false, true] {
            let (device, server) = try device(getting: old, editedHere: moved, also: [F.trip("other"), F.media("private", trip: "other")], snapshot: snapshot)
            XCTAssertEqual(device.local.record(for: later.key)?.string("mediaID"), "private")
            XCTAssertFalse(server.records(of: .memory).contains { $0.string("text") == "for me" })
        }
    }
}
