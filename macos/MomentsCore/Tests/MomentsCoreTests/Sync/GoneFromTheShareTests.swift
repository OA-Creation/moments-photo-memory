import Foundation
import XCTest
@testable import MomentsCore

/// The shared zone says that a record is gone when one of this person's
/// devices took it out of the share. Their own zone still has it: it stays.
final class GoneFromTheShareTests: XCTestCase {
    private typealias F = SyncFixtures

    private final class Mac {
        let local: InMemorySyncLocalStore
        let shared: SyncCoordinator, own: SyncCoordinator
        let sharedLink: InMemorySyncDriver, ownLink: InMemorySyncDriver

        init(_ rows: [SyncRecord], _ sharedZone: InMemorySyncServer, _ ownZone: InMemorySyncServer) throws {
            local = InMemorySyncLocalStore(rows)
            let root = F.temporaryFolder().appendingPathComponent("account-one", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try SyncStateStore(folder: root).saveSettings(.init(scope: .selectedTrips(["a"]), role: .owner))
            let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
            shared = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("owner")),
                                     database: .privateDatabase, space: .shared, local: local)
            own = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: root.appendingPathComponent("own")),
                                  database: .privateDatabase, space: .own, local: local)
            sharedLink = InMemorySyncDriver(coordinator: shared, server: sharedZone)
            ownLink = InMemorySyncDriver(coordinator: own, server: ownZone)
            shared.otherZonesHold = { [unowned own] (key: SyncRecordKey) -> Bool in own.isInZone(key) }
            own.otherZonesHold = { [unowned shared] (key: SyncRecordKey) -> Bool in shared.isInZone(key) }
        }

        func fetch() {
            sharedLink.fetch(); shared.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false }
            ownLink.fetch(); own.settleDroppedAfterFetch { (_: SyncRecord) -> Bool in false }
        }
        func pass() {
            let rows = Array(local.records.values)
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(["a"]), records: rows)
            shared.releaseHolds(outside: keys)
            shared.updateSharedKeys(keys)
            shared.reconcile(localRecords: rows)
            let ownKeys = OwnZoneScope(accounts: own.accounts, othersTrips: []).includedKeys(records: rows)
            own.releaseHolds(outside: ownKeys)
            own.updateSharedKeys(ownKeys)
            own.reconcile(localRecords: rows)
        }
        func sync() { fetch(); pass(); sharedLink.send(); ownLink.send() }
        func edit(_ key: SyncRecordKey, _ field: String, _ value: SyncValue, at seconds: Double) {
            guard var row = local.record(for: key) else { return XCTFail("missing") }
            row[field] = value
            row["updatedAt"] = .date(F.at(seconds))
            local.write(row)
        }
    }

    func testALateSaveOfAPhotoTakenOutElsewhereDeletesNothing() throws {
        let sharedZone = InMemorySyncServer(), ownZone = InMemorySyncServer()
        let rows = [F.trip("a"), F.trip("s"), F.media("p", trip: "a"), F.memory("m", media: "p", text: "first")]
        let photo = SyncRecordKey(.mediaItem, "p"), words = SyncRecordKey(.memory, "m")
        let one = try Mac(rows, sharedZone, ownZone), two = try Mac(rows, sharedZone, ownZone)
        for _ in 0..<3 { one.sync(); two.sync() }
        one.edit(photo, "tripID", .reference("s"), at: 20)
        one.sync(); one.sync()
        XCTAssertTrue(sharedZone.records(of: .mediaItem).isEmpty)
        // This one has not fetched that yet when it sends.
        two.edit(photo, "localDayKey", .string("2024-01-02"), at: 30)
        two.edit(words, "text", .string("later"), at: 30)
        two.pass(); two.sharedLink.send()
        for _ in 0..<4 { two.sync(); one.sync() }
        for mac in [one, two] {
            XCTAssertNotNil(mac.local.record(for: photo))
            XCTAssertEqual(mac.local.record(for: words)?.string("text"), "later")
        }
        XCTAssertEqual(ownZone.records(of: .mediaItem).count, 1)
    }

    func testAPhotoPutBackIntoTheShareIsNotHeldBack() throws {
        let sharedZone = InMemorySyncServer(), ownZone = InMemorySyncServer()
        let rows = [F.trip("a"), F.trip("s"), F.media("p", trip: "a"), F.memory("m", media: "p", text: "first")]
        let photo = SyncRecordKey(.mediaItem, "p"), words = SyncRecordKey(.memory, "m")
        let one = try Mac(rows, sharedZone, ownZone), two = try Mac(rows, sharedZone, ownZone)
        for _ in 0..<3 { one.sync(); two.sync() }
        one.edit(photo, "tripID", .reference("s"), at: 20)
        one.sync(); one.sync()
        // This one's save says gone; then the other puts the photo back.
        two.edit(photo, "localDayKey", .string("2024-01-02"), at: 30)
        two.edit(words, "text", .string("later"), at: 30)
        two.pass(); two.sharedLink.send()
        one.edit(photo, "tripID", .reference("a"), at: 40)
        for _ in 0..<4 { one.sync(); two.sync() }
        XCTAssertEqual(sharedZone.records(of: .mediaItem).count, 1)
        XCTAssertEqual(sharedZone.records(of: .memory).count, 1)
        for mac in [one, two] { XCTAssertTrue(mac.shared.heldBackKeys.isEmpty) }
    }

    func testAPhotoDeletedElsewhereStaysDeleted() throws {
        let sharedZone = InMemorySyncServer(), ownZone = InMemorySyncServer()
        let rows = [F.trip("a"), F.trip("s"), F.media("p", trip: "s")]
        let photo = SyncRecordKey(.mediaItem, "p")
        let one = try Mac(rows, sharedZone, ownZone), two = try Mac(rows, sharedZone, ownZone)
        for _ in 0..<3 { one.sync(); two.sync() }
        two.local.applyDeletion(photo)
        two.sync(); two.sync()
        XCTAssertTrue(ownZone.records(of: .mediaItem).isEmpty)
        // This one has not fetched that yet when it moves it into the share.
        one.edit(photo, "tripID", .reference("a"), at: 30)
        one.pass(); one.sharedLink.send(); one.ownLink.send()
        for _ in 0..<4 { one.sync(); two.sync() }
        for mac in [one, two] { XCTAssertNil(mac.local.record(for: photo)) }
        XCTAssertTrue(sharedZone.records(of: .mediaItem).isEmpty)
        XCTAssertTrue(ownZone.records(of: .mediaItem).isEmpty)
    }
}
