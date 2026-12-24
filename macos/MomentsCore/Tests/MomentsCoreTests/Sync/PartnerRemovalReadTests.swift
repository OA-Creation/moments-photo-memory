import Foundation
import XCTest
@testable import MomentsCore

/// The partner's Mac takes their own photo back out of the shared trip: what
/// changed in the zone meanwhile is read by name and merged here before the
/// removal goes out, as on the owner's Mac (``RemovalReadTests``).
final class PartnerRemovalReadTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photo = F.media("photo", trip: "shared")
    private let words = F.memory("words", media: "photo", text: "first")
    private var server = InMemorySyncServer()
    private var folder = F.temporaryFolder()

    override func setUp() { server = InMemorySyncServer(); folder = F.temporaryFolder() }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func open(_ rows: [SyncRecord]) throws -> SimulatedDevice {
        let mac = try SimulatedDevice(account: F.partnerAccount, partner: F.ownerAccount, server: server,
                                      database: .sharedDatabase, records: rows, stateFolder: folder)
        mac.coordinator.readsBeforeRemoving = true
        return mac
    }

    private func pass(_ mac: SimulatedDevice) throws {
        let rows = Array(mac.local.records.values)
        mac.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["shared"]), records: rows))
        mac.coordinator.reconcile(localRecords: rows)
        try mac.coordinator.flush(force: true)
    }

    private func move(_ mac: SimulatedDevice, to trip: String, at seconds: Double) throws {
        var row = try XCTUnwrap(mac.local.record(for: photo.key))
        row["tripID"] = .reference(trip)
        row["updatedAt"] = .date(F.at(seconds))
        mac.local.write(row)
        try pass(mac)
    }

    /// The photo and the words were in the zone; the photo went home. Both
    /// removals are queued, not sent.
    private func takenOut() throws -> SimulatedDevice {
        let owner = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                        database: .privateDatabase, records: [F.trip("shared")])
        owner.coordinator.updateSharedKeys([SyncRecordKey(.trip, "shared")])
        owner.driver.send()
        let mac = try open([F.trip("home")])
        mac.driver.fetch()
        mac.local.write(photo)
        mac.local.write(words)
        try pass(mac)
        mac.driver.sync()
        XCTAssertEqual(server.records(of: .memory).count, 1)
        try move(mac, to: "home", at: 50)
        XCTAssertEqual(Set(mac.coordinator.pending.keys(for: .delete)), [photo.key, words.key])
        return mac
    }

    private func elsewhere(_ key: SyncRecordKey, at seconds: Double = 100, _ fields: [String: SyncValue]) throws {
        for case let .saved(row, name, tag) in server.changes(since: 0)?.changes ?? []
        where row.type == key.type && (row.string(SyncSchema.idField) ?? row.id) == key.id {
            var row = row
            for (field, value) in fields { row[field] = value }
            row["updatedAt"] = .date(F.at(seconds))
            guard case .saved? = server.save(row, recordName: name, systemFields: tag) else { break }
            return
        }
        XCTFail("The server should store the change")
    }

    private func zoneTexts() -> [String] {
        [SyncRecordType.memory, .memoryRevision].flatMap { server.records(of: $0) }.compactMap { $0.string("text") }
    }

    private func expectLeft(_ mac: SimulatedDevice, line: UInt = #line) {
        XCTAssertTrue(server.records(of: .mediaItem).isEmpty, line: line)
        XCTAssertEqual(zoneTexts(), [], line: line)
        XCTAssertEqual(server.records(of: .trip).count, 1, "the owner's trip stays", line: line)
        XCTAssertTrue(mac.coordinator.pending.isEmpty, line: line)
        XCTAssertEqual(mac.local.record(for: photo.key)?.string("tripID"), "home", line: line)
    }

    /// The words from the partner's own phone, the time zone from the owner.
    func testAChangeElsewhereIsMergedBeforeTheRemoval() throws {
        for (fetched, restart) in [(false, false), (false, true), (true, false), (true, true)] {
            setUp()
            var mac = try takenOut()
            try elsewhere(words.key, ["text": .string("other device")])
            try elsewhere(photo.key, ["timeZoneIdentifier": .string("Etc/GMT-1")])
            if fetched { mac.driver.fetch() }
            if restart {
                try mac.coordinator.flush(force: true)
                mac = try open(Array(mac.local.records.values))
            }
            XCTAssertTrue(mac.coordinator.outgoingBatch().isEmpty, "nothing leaves unread")
            mac.driver.send()
            XCTAssertEqual(mac.text(of: words.id), "other device", "fetched \(fetched), restart \(restart)")
            XCTAssertEqual(mac.local.record(for: photo.key)?.string("timeZoneIdentifier"), "Etc/GMT-1")
            expectLeft(mac)
            tearDown()
        }
    }

    func testPrivateWordsWrittenWhileTheRemovalWaitsStayHere() throws {
        let mac = try takenOut()
        mac.local.write(F.memory("fresh", media: photo.id, text: "private new", author: SyncAccountMap.localAlias, at: 200))
        mac.local.write(F.memory(words.id, media: photo.id, text: "private edit", author: SyncAccountMap.localAlias, at: 200))
        try elsewhere(words.key, ["text": .string("other device")])
        for _ in 0..<3 {
            try pass(mac)
            mac.driver.fetch()
            XCTAssertTrue(mac.coordinator.outgoingBatch().isEmpty)
        }
        mac.driver.send()
        expectLeft(mac)
        XCTAssertEqual(mac.text(of: words.id), "private edit")
        XCTAssertEqual(mac.local.records.values.filter { $0.type == .memoryRevision }.map { $0.string("text") }, ["other device"])
        try pass(mac)
        mac.driver.sync()
        expectLeft(mac)
    }

    /// The first save of the words was never answered. The photo went home and
    /// the words changed: they are private, stay here and are not replaced.
    func testPrivateWordsAfterAnUnansweredFirstSaveStayHere() throws {
        let mac = try takenOut()
        mac.driver.send()
        try move(mac, to: "shared", at: 60)
        for case let .save(record, name, tag, _) in mac.coordinator.outgoingBatch() {
            _ = server.save(record, recordName: name, systemFields: tag)
        }
        XCTAssertEqual(zoneTexts(), ["first"])
        mac.local.write(F.memory(words.id, media: photo.id, text: "private edit", at: 80))
        try move(mac, to: "home", at: 80)
        for _ in 0..<3 {
            mac.driver.sync()
            try pass(mac)
            XCTAssertFalse(zoneTexts().contains("private edit"))
        }
        mac.driver.sync()
        expectLeft(mac)
        XCTAssertEqual(mac.text(of: words.id), "private edit")
    }

    func testPutBackBeforeTheReadIsAnswered() throws {
        let mac = try takenOut()
        let late = mac.coordinator.unresolvedExitReads()
        XCTAssertEqual(late.count, 2)
        try move(mac, to: "shared", at: 60)
        for read in late { mac.coordinator.verifiedExit(read, record: nil, systemFields: nil) }
        mac.driver.sync()
        XCTAssertEqual(zoneTexts(), ["first"])
        XCTAssertEqual(server.records(of: .mediaItem).count, 1)
        XCTAssertEqual(mac.text(of: words.id), "first")
    }

    /// The zone keeps answering with an error: privacy goes first.
    func testARecordThatCannotBeReadStillLeaves() throws {
        let mac = try takenOut()
        for _ in 0..<SyncCoordinator.removalReadRefusals {
            XCTAssertTrue(mac.coordinator.outgoingBatch().isEmpty)
            for read in mac.coordinator.unresolvedExitReads() { mac.coordinator.exitReadRefused(read) }
        }
        mac.driver.send()
        expectLeft(mac)
    }

    /// Deleted here for good: no read, as before.
    func testADeletionHereDoesNotWait() throws {
        let mac = try takenOut()
        mac.delete(words.key)
        XCTAssertEqual(mac.coordinator.outgoingBatch().map(\.change.key), [words.key])
    }
}
