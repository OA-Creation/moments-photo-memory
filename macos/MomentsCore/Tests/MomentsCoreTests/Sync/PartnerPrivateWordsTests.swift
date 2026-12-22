import Foundation
import XCTest
@testable import MomentsCore

/// The partner took their own photo out of the shared trip, and the zone
/// still holds it until the removal is sent. What they write on it from then
/// on is private: it never goes into the zone, not even for a moment.
final class PartnerPrivateWordsTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photo = F.media("photo", trip: "shared")
    private let words = F.memory("words", media: "photo", text: "first")
    private var server = InMemorySyncServer()
    /// Every text that went up, also what was taken out again right after.
    private var sent = SentTexts()

    private final class SentTexts { var all: [String] = [] }

    override func setUp() { server = InMemorySyncServer(); sent = SentTexts() }

    /// The owner's trip is in the zone; the partner's Mac has fetched it.
    private func partnerMac() throws -> SimulatedDevice {
        let owner = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                        database: .privateDatabase, records: [F.trip("shared")])
        owner.coordinator.updateSharedKeys([SyncRecordKey(.trip, "shared")])
        owner.driver.send()
        let sent = sent
        let mac = try SimulatedDevice(
            account: F.partnerAccount, partner: F.ownerAccount, server: server, database: .sharedDatabase,
            records: [F.trip("home")], transport: { (record: SyncRecord, _: String) -> SyncRecord in
                if let text = record.string("text") { sent.all.append(text) }
                return record
            })
        mac.driver.fetch()
        return mac
    }

    /// The photo and its words are in the zone.
    private func sharedPhoto() throws -> SimulatedDevice {
        let mac = try partnerMac()
        mac.local.write(photo)
        mac.local.write(words)
        pass(mac)
        mac.driver.sync()
        XCTAssertEqual(sent.all, ["first"])
        return mac
    }

    /// What the app does a moment after a save.
    private func pass(_ mac: SimulatedDevice) {
        mac.coordinator.putBackMoves(in: Array(mac.local.records.values))
        let rows = Array(mac.local.records.values)
        mac.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["shared"]), records: rows))
        mac.coordinator.reconcile(localRecords: rows)
    }

    private func move(_ mac: SimulatedDevice, to trip: String?, at seconds: Double) throws {
        var row = try XCTUnwrap(mac.local.record(for: photo.key))
        row["tripID"] = trip.map { .reference($0) }
        row["updatedAt"] = .date(F.at(seconds))
        mac.local.write(row)
    }

    private func write(_ id: String, _ text: String, at seconds: Double, on mac: SimulatedDevice) {
        mac.local.write(F.memory(id, media: photo.id, text: text, at: seconds))
    }

    private func expectLeft(_ mac: SimulatedDevice, line: UInt = #line) {
        XCTAssertTrue(server.records(of: .mediaItem).isEmpty, line: line)
        XCTAssertTrue(server.records(of: .memory).isEmpty, line: line)
        XCTAssertTrue(mac.coordinator.pending.isEmpty, line: line)
    }

    func testWordsWrittenWhileTheRemovalWaits() throws {
        for fetches in [false, true] {
            setUp()
            let mac = try sharedPhoto()
            try move(mac, to: "home", at: 50)
            pass(mac)
            XCTAssertEqual(mac.coordinator.pending.pending(photo.key)?.operation, .delete)
            write("fresh", "private new", at: 60, on: mac)
            write(words.id, "private edit", at: 60, on: mac)
            pass(mac)
            if fetches { mac.driver.fetch(); pass(mac) }
            for _ in 0..<2 { mac.driver.sync(); pass(mac) }
            XCTAssertEqual(sent.all, ["first"], "fetches \(fetches)")
            XCTAssertEqual(mac.text(of: "fresh"), "private new")
            XCTAssertEqual(mac.text(of: words.id), "private edit")
            expectLeft(mac)
        }
    }

    /// Moved and written on before the app looked, to a trip of their own or
    /// to none; also while a fetch is under way, when nothing may leave yet.
    func testMovedAndWrittenInOneGo() throws {
        for (trip, complete) in [("home", true), (nil, true), ("home", false), (nil, false)] as [(String?, Bool)] {
            setUp()
            let mac = try sharedPhoto()
            try move(mac, to: trip, at: 50)
            write(words.id, "private edit", at: 50, on: mac)
            write("fresh", "private new", at: 50, on: mac)
            mac.coordinator.zoneIsComplete = complete
            pass(mac)
            mac.driver.send()
            XCTAssertEqual(sent.all, ["first"], "\(trip ?? "no trip"), complete \(complete)")
            mac.driver.fetch()
            pass(mac)
            mac.driver.sync()
            XCTAssertEqual(sent.all, ["first"])
            XCTAssertEqual(mac.text(of: words.id), "private edit")
            XCTAssertEqual(mac.text(of: "fresh"), "private new")
            expectLeft(mac)
        }
    }

    /// Offline: a photo joins the trip, its first saves are queued, and it
    /// leaves again before they went out.
    func testQueuedFirstSavesOfAPhotoThatLeftAgain() throws {
        let mac = try partnerMac()
        mac.local.write(photo)
        mac.local.write(words)
        pass(mac)
        XCTAssertTrue(mac.coordinator.pending.hasPendingSave(words.key))
        try move(mac, to: "home", at: 50)
        mac.driver.sync()
        pass(mac)
        mac.driver.sync()
        XCTAssertEqual(sent.all, [])
        XCTAssertEqual(mac.text(of: words.id), "first")
        expectLeft(mac)
    }

    /// The zone stored the first saves but the answer was lost. The private
    /// edit made since is not replaced by the zone's copy.
    func testAnUnansweredFirstSaveDoesNotReplaceThePrivateEdit() throws {
        let mac = try partnerMac()
        mac.local.write(photo)
        mac.local.write(words)
        pass(mac)
        for case let .save(record, name, tag, _) in mac.coordinator.outgoingBatch() {
            _ = server.save(record, recordName: name, systemFields: tag)
        }
        XCTAssertEqual(server.records(of: .memory).count, 1)
        try move(mac, to: "home", at: 50)
        write(words.id, "private edit", at: 50, on: mac)
        for _ in 0..<3 { pass(mac); mac.driver.sync() }
        XCTAssertEqual(sent.all, [])
        XCTAssertEqual(mac.text(of: words.id), "private edit")
        XCTAssertEqual(mac.local.record(for: photo.key)?.string("tripID"), "home")
        expectLeft(mac)
    }

    /// The same, after a send was tried offline, when the other person has
    /// changed the photo's day since and the zone hands over the photo before
    /// the words. The app reads pages in no fixed order.
    func testThePhotoComingBackFirstDoesNotCostTheWords() throws {
        for asTheAppDoes in [false, true] {
            setUp()
            let mac = try partnerMac()
            func pass() {
                guard asTheAppDoes else { return self.pass(mac) }
                let rows = Array(mac.local.records.values)
                let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["shared"]), records: rows)
                mac.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
            }
            mac.local.write(photo)
            mac.local.write(words)
            pass()
            for case let .save(record, name, tag, _) in mac.coordinator.outgoingBatch() {
                _ = server.save(record, recordName: name, systemFields: tag)
            }
            try move(mac, to: "home", at: 50)
            write(words.id, "private edit", at: 60, on: mac)
            pass()
            _ = mac.coordinator.outgoingBatch()
            pass()
            let zone = try XCTUnwrap(server.changes(since: 0)).changes
            for case .saved(var row, let name, let tag) in zone where row.type == .mediaItem {
                row["localDayKey"] = .string("2023-11-20")
                row["updatedAt"] = .date(F.at(100))
                _ = server.save(row, recordName: name, systemFields: tag)
            }
            for type in [SyncRecordType.mediaItem, .memory] {
                for case let .saved(row, name, tag) in try XCTUnwrap(server.changes(since: 0)).changes where row.type == type {
                    mac.coordinator.fetched(row, recordName: name, systemFields: tag)
                }
            }
            XCTAssertEqual(mac.text(of: words.id), "private edit", "as the app does: \(asTheAppDoes)")
        }
    }

    /// Put back into the shared trip, the words are shared again.
    func testPutBackTheWordsGoOut() throws {
        let mac = try sharedPhoto()
        try move(mac, to: "home", at: 50)
        write(words.id, "edit", at: 50, on: mac)
        write("fresh", "new", at: 50, on: mac)
        pass(mac)
        mac.driver.sync()
        XCTAssertEqual(sent.all, ["first"])
        try move(mac, to: "shared", at: 60)
        pass(mac)
        mac.driver.sync()
        XCTAssertEqual(Set(server.records(of: .memory).compactMap { $0.string("text") }), ["edit", "new"])
        XCTAssertEqual(server.records(of: .mediaItem).count, 1)
    }

    /// Their words on the owner's photo, and on their own shared one, go out
    /// as before, also while the owner's trip is missing here.
    func testSharedWordsStillGoOut() throws {
        let mac = try sharedPhoto()
        mac.local.remove(SyncRecordKey(.trip, "shared"))
        write(words.id, "shared edit", at: 50, on: mac)
        for _ in 0..<2 { pass(mac); mac.driver.sync() }
        XCTAssertEqual(server.records(of: .memory).compactMap { $0.string("text") }, ["shared edit"])
    }
}
