import Foundation
import XCTest
@testable import MomentsCore

/// The partner's Mac shares a photo for the first time, never hears back, and
/// takes it home again. The zone has the photo all the same.
final class PartnerFirstSaveTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photo = F.media("photo", trip: "shared")
    private var server = InMemorySyncServer()
    private var folder = F.temporaryFolder()
    private var snapshots = false

    override func setUp() { server = InMemorySyncServer(); folder = F.temporaryFolder() }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// Each case on both ways the scope is worked out, with and without a restart.
    private func everyWay(_ body: (_ restart: Bool) throws -> Void) throws {
        for way in [(false, false), (false, true), (true, false), (true, true)] {
            setUp()
            snapshots = way.0
            try body(way.1)
            tearDown()
        }
    }

    private func open(_ rows: [SyncRecord]) throws -> SimulatedDevice {
        let mac = try SimulatedDevice(account: F.partnerAccount, partner: F.ownerAccount, server: server,
                                      database: .sharedDatabase, records: rows, stateFolder: folder)
        mac.coordinator.readsBeforeRemoving = true
        return mac
    }

    private func pass(_ mac: SimulatedDevice) throws {
        let rows = Array(mac.local.records.values)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["shared"]), records: rows)
        if snapshots {
            mac.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
        } else {
            mac.coordinator.updateSharedKeys(keys)
            mac.coordinator.reconcile(localRecords: rows)
        }
        mac.coordinator.librarySaved()
        try mac.coordinator.flush(force: true)
    }

    private func move(_ mac: SimulatedDevice, to trip: String, at seconds: Double) throws {
        var row = try XCTUnwrap(mac.local.record(for: photo.key))
        row["tripID"] = .reference(trip)
        row["updatedAt"] = .date(F.at(seconds))
        mac.local.write(row)
        try pass(mac)
    }

    /// The first save landed, its answer did not.
    private func sharedWithoutAnswer(restart: Bool) throws -> SimulatedDevice {
        let owner = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                        database: .privateDatabase, records: [F.trip("shared")])
        owner.coordinator.updateSharedKeys([SyncRecordKey(.trip, "shared")])
        owner.driver.send()
        let mac = try open([F.trip("home")])
        mac.driver.fetch()
        mac.local.write(photo)
        try pass(mac)
        for case let .save(record, name, tag, _) in mac.coordinator.outgoingBatch() {
            _ = server.save(record, recordName: name, systemFields: tag)
        }
        XCTAssertEqual(server.records(of: .mediaItem).count, 1)
        try mac.coordinator.flush(force: true)
        return restart ? try open(Array(mac.local.records.values)) : mac
    }

    /// Another device changes something else on the photo, later.
    private func elsewhere(_ field: String, _ value: SyncValue) throws {
        for case let .saved(row, name, tag) in server.changes(since: 0)?.changes ?? [] where row.type == .mediaItem {
            var row = row
            row[field] = value
            row["updatedAt"] = .date(F.at(100))
            guard case .saved? = server.save(row, recordName: name, systemFields: tag) else { break }
            return
        }
        XCTFail("The server should store the change")
    }

    private func writePrivately(_ mac: SimulatedDevice) throws {
        mac.local.write(F.memory("fresh", media: photo.id, text: "private", author: SyncAccountMap.localAlias, at: 60))
        try pass(mac)
    }

    private func settle(_ mac: SimulatedDevice, sendFirst: Bool = false) throws {
        for _ in 0..<4 {
            if sendFirst { mac.driver.send() }
            mac.driver.fetch()
            try pass(mac)
            mac.driver.send()
            XCTAssertTrue(server.records(of: .memory).isEmpty, "private words never reach the zone")
        }
    }

    func testALaterChangeElsewhereDoesNotBringThePhotoBack() throws {
        for sendFirst in [false, true] {
            try everyWay { restart in
                let mac = try sharedWithoutAnswer(restart: restart)
                try move(mac, to: "home", at: 50)
                try writePrivately(mac)
                try elsewhere("timeZoneIdentifier", .string("Etc/GMT-1"))
                try settle(mac, sendFirst: sendFirst)
                let mine = try XCTUnwrap(mac.local.record(for: photo.key))
                XCTAssertEqual(mine.string("tripID"), "home")
                XCTAssertEqual(mine.string("timeZoneIdentifier"), "Etc/GMT-1")
                XCTAssertTrue(server.records(of: .mediaItem).isEmpty, "the photo leaves the share")
                XCTAssertTrue(mac.coordinator.pending.isEmpty)
            }
        }
    }

    /// Home, then closed: what was sent is still known after the restart.
    func testClosedAfterThePhotoWentHome() throws {
        try everyWay { _ in
            var mac = try sharedWithoutAnswer(restart: false)
            try move(mac, to: "home", at: 50)
            _ = mac.coordinator.outgoingBatch()
            try writePrivately(mac)
            mac = try open(Array(mac.local.records.values))
            try elsewhere("timeZoneIdentifier", .string("Etc/GMT-1"))
            try settle(mac)
            XCTAssertEqual(mac.local.record(for: photo.key)?.string("tripID"), "home")
            XCTAssertTrue(server.records(of: .mediaItem).isEmpty)
        }
    }

    /// Still shared here: the change arrives and the photo stays.
    func testStillSharedTakesTheChange() throws {
        try everyWay { restart in
            let mac = try sharedWithoutAnswer(restart: restart)
            try elsewhere("timeZoneIdentifier", .string("Etc/GMT-1"))
            try settle(mac)
            XCTAssertEqual(mac.local.record(for: photo.key)?.string("tripID"), "shared")
            XCTAssertEqual(mac.local.record(for: photo.key)?.string("timeZoneIdentifier"), "Etc/GMT-1")
            XCTAssertEqual(server.records(of: .mediaItem).count, 1)
            XCTAssertTrue(mac.coordinator.pending.isEmpty)
        }
    }

    /// Put back: the photo and what is on it are shared again.
    func testPutBack() throws {
        try everyWay { restart in
            let mac = try sharedWithoutAnswer(restart: restart)
            try move(mac, to: "home", at: 50)
            _ = mac.coordinator.outgoingBatch()
            try elsewhere("timeZoneIdentifier", .string("Etc/GMT-1"))
            try move(mac, to: "shared", at: 120)
            mac.local.write(F.memory("fresh", media: photo.id, text: "shared words", author: SyncAccountMap.localAlias, at: 130))
            for _ in 0..<3 { try pass(mac); mac.driver.sync() }
            XCTAssertEqual(server.records(of: .memory).compactMap { $0.string("text") }, ["shared words"])
            XCTAssertEqual(server.records(of: .mediaItem).first?.string("tripID"), "shared")
            XCTAssertTrue(mac.coordinator.pending.isEmpty)
        }
    }

    /// Its removal waits for a read, then it is deleted here, and the zone no
    /// longer has it: nothing is left to do.
    func testDeletedHereWhileTheRemovalWaits() throws {
        try everyWay { _ in
            let mac = try sharedWithoutAnswer(restart: false)
            try pass(mac)
            mac.driver.sync()
            try move(mac, to: "home", at: 50)
            XCTAssertEqual(mac.coordinator.unresolvedExitReads().map(\.key), [photo.key])
            mac.local.remove(photo.key)
            server.delete(.mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: photo.id))
            mac.driver.send()
            XCTAssertTrue(mac.coordinator.pending.isEmpty)
        }
    }
}
