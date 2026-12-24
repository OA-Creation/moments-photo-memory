import Foundation
import XCTest
@testable import MomentsCore

/// Owner share: a change elsewhere that this Mac never fetched before the
/// removal of its record is due. The zone's copy is read by name first.
final class RemovalReadTests: XCTestCase {
    private typealias F = SyncFixtures
    private let trip = F.trip("chosen"), photo = F.media("photo", trip: "chosen")
    private let words = F.memory("words", media: "photo", text: "first")
    private var server: InMemorySyncServer!
    private var folder: URL!
    private var clock = F.t0

    override func setUp() { server = InMemorySyncServer(); folder = F.temporaryFolder(); clock = F.t0 }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func open(_ rows: [SyncRecord]) throws -> InMemorySyncDriver {
        let sync = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                                   state: try SyncStateStore(folder: folder), database: .privateDatabase,
                                   local: InMemorySyncLocalStore(rows), now: { self.clock })
        sync.readsBeforeRemoving = true
        return InMemorySyncDriver(coordinator: sync, server: server, token: server.latestToken)
    }

    private func rows(_ driver: InMemorySyncDriver) -> [SyncRecord] {
        Array((driver.coordinator.local as! InMemorySyncLocalStore).records.values)
    }

    private func share(_ trips: Set<String>, _ driver: InMemorySyncDriver) throws {
        let rows = rows(driver)
        driver.coordinator.reconcileSharedSnapshot(
            rows, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows), memoryChanges: nil)
        try driver.coordinator.flush(force: true)
    }

    /// In the zone, then unshared: every removal is queued.
    private func unshared() throws -> InMemorySyncDriver {
        let driver = try open([trip, photo, words])
        try share([trip.id], driver)
        driver.sync()
        XCTAssertEqual(server.records(of: .memory).count, 1)
        try share([], driver)
        XCTAssertEqual(driver.coordinator.pending.count, 3)
        return driver
    }

    private func name(_ key: SyncRecordKey) -> String { SyncRecordName.make(type: key.type, id: key.id) }

    private func elsewhere(_ text: String, at seconds: Double = 100) throws {
        let copy = try XCTUnwrap(server.read(name(words.key)))
        var row = copy.record
        row["text"] = .string(text)
        row["updatedAt"] = .date(F.at(seconds))
        guard case .saved? = server.save(row, recordName: name(words.key), systemFields: copy.fields)
        else { return XCTFail("The server should store the change") }
    }

    private func text(_ driver: InMemorySyncDriver) -> String? { driver.coordinator.local.record(for: words.key)?.string("text") }
    private var zoneIsEmpty: Bool { [SyncRecordType.trip, .mediaItem, .memory, .memoryRevision].allSatisfy { server.records(of: $0).isEmpty } }

    private func readAll(_ driver: InMemorySyncDriver) {
        for read in driver.coordinator.unresolvedExitReads() {
            let copy = server.read(read.recordName)
            driver.coordinator.verifiedExit(read, record: copy?.record, systemFields: copy?.fields)
        }
    }

    func testAnUnfetchedChangeIsMergedBeforeTheRemoval() throws {
        for restart in [false, true] {
            setUp()
            var driver = try unshared()
            try elsewhere("other Mac")
            if restart { driver = try open(rows(driver)); try share([], driver) }
            XCTAssertTrue(driver.coordinator.outgoingBatch().isEmpty, "nothing leaves unread")
            XCTAssertTrue(driver.coordinator.pendingRecordNames().isEmpty)
            driver.send()
            XCTAssertEqual(text(driver), "other Mac", "restart \(restart)")
            XCTAssertTrue(zoneIsEmpty, "restart \(restart)")
            XCTAssertTrue(driver.coordinator.pending.isEmpty)
            tearDown()
        }
    }

    func testWrittenOnBothSidesKeepsBothAndLeaksNothing() throws {
        let driver = try unshared()
        (driver.coordinator.local as! InMemorySyncLocalStore).write(F.memory(words.id, media: photo.id, text: "private", at: 200))
        try elsewhere("other Mac")
        driver.send()
        XCTAssertEqual(text(driver), "private")
        XCTAssertEqual(rows(driver).filter { $0.type == .memoryRevision }.map { $0.string("text") }, ["other Mac"])
        XCTAssertTrue(zoneIsEmpty)
    }

    /// Offline or busy: the removals wait, however long, and are read afresh.
    func testARemovalThatCannotBeSentIsReadAgain() throws {
        let driver = try unshared()
        readAll(driver)
        driver.coordinator.librarySaved()
        XCTAssertEqual(driver.coordinator.outgoingBatch().count, 3)
        // No answer. Meanwhile it changed.
        try elsewhere("other Mac")
        XCTAssertTrue(driver.coordinator.outgoingBatch().isEmpty)
        driver.send()
        XCTAssertEqual(text(driver), "other Mac")
        XCTAssertTrue(zoneIsEmpty)
    }

    func testAnOldReadDoesNotCount() throws {
        let driver = try unshared()
        readAll(driver)
        driver.coordinator.librarySaved()
        clock = F.at(SyncCoordinator.removalReadLifetime + 1)
        XCTAssertTrue(driver.coordinator.outgoingBatch().isEmpty)
        clock = F.at(-10)
        XCTAssertTrue(driver.coordinator.outgoingBatch().isEmpty, "the clock went back")
        XCTAssertEqual(driver.coordinator.unresolvedExitReads().count, 3)
    }

    /// The zone keeps answering the read with an error: privacy goes first.
    func testARecordThatCannotBeReadStillLeaves() throws {
        let driver = try unshared()
        for attempt in 1...SyncCoordinator.removalReadRefusals {
            XCTAssertTrue(driver.coordinator.outgoingBatch().isEmpty, "attempt \(attempt)")
            for read in driver.coordinator.unresolvedExitReads() { driver.coordinator.exitReadRefused(read) }
        }
        driver.send()
        XCTAssertTrue(zoneIsEmpty)
        XCTAssertEqual(text(driver), "first")
    }

    func testAlreadyGoneAndSharedAgain() throws {
        let gone = try unshared()
        server.delete(.memory, recordName: name(words.key))
        gone.send()
        XCTAssertEqual(text(gone), "first")
        XCTAssertTrue(gone.coordinator.pending.isEmpty)

        tearDown(); setUp()
        let again = try unshared()
        let late = again.coordinator.unresolvedExitReads()
        try share([trip.id], again)
        for read in late { again.coordinator.verifiedExit(read, record: nil, systemFields: nil) }
        again.sync()
        XCTAssertEqual(text(again), "first")
        XCTAssertEqual(server.records(of: .memory).count, 1, "a late answer takes nothing out")
    }

    /// Deleted here for good: no read, as before.
    func testADeletionHereDoesNotWait() throws {
        let driver = try unshared()
        (driver.coordinator.local as! InMemorySyncLocalStore).remove(words.key)
        driver.coordinator.localRecordDeleted(words.key)
        XCTAssertEqual(driver.coordinator.outgoingBatch().map(\.change.key), [words.key])
    }
}
