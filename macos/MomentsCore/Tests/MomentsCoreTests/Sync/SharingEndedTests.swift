import Foundation
import XCTest
@testable import MomentsCore

/// The owner stops sharing a trip on the Mac and goes on in it at once. The
/// iPhone reads all of it from the own zone, and may not have heard yet that
/// the trip is no longer shared: nothing of it may reach the other person.
final class SharingEndedTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias R = PhoneRuleFixtures

    /// The owner's Mac and iPhone and the other person's Mac, with t1 and t3 shared.
    private struct Home {
        let zone = InMemorySyncServer(), ownZone = InMemorySyncServer()
        let mac: ModelDevice, phone: ModelDevice, partner: ModelDevice

        init() throws {
            let records = [
                F.trip("t1"), F.trip("t3", name: "Trip"), F.place("spot", name: "Spot"),
                F.media("one", trip: "t1", place: "spot"), F.media("third", trip: "t3", place: "spot"),
                F.memory("mine", media: "third", text: "open")
            ]
            mac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: zone, ownZone: ownZone, records: records, hasSharingList: true)
            phone = try ModelDevice(kind: .phone, isOwner: true, sharedZone: zone, ownZone: ownZone, hasSharingList: true)
            partner = try ModelDevice(kind: .mac, isOwner: false, sharedZone: zone, ownZone: InMemorySyncServer())
            for device in [mac, phone] { SyncCoordinator.join(shared: device.shared.coordinator, own: device.own.coordinator) }
            mac.sharedTrips = ["t1", "t3"]
            for _ in 0..<3 { sync() }
        }

        func sync() {
            mac.macSync()
            phoneSync()
            partner.macSync()
        }

        func phoneSync() {
            for link in phone.links { phone.fetch(link) }
            phone.phoneCatchUp()
            for link in phone.links { link.driver.send() }
        }

        /// Everything the shared zone holds, as text.
        var shown: String {
            SyncRecordType.allCases.flatMap { zone.records(of: $0) }.map { "\($0.type.rawValue) \($0.id) \($0.fields)" }.joined(separator: "\n")
        }
    }

    /// What the owner does in t3 after its sharing ended.
    private static let changes: [(name: String, rows: [SyncRecord])] = [
        ("a new photo", [F.media("secret", trip: "t3", place: "spot")]),
        ("a photo at a new place", [F.place("secret", name: "secret"), F.media("new", trip: "t3", place: "secret")]),
        ("the photo's new place", [F.place("secret", name: "secret"), later(F.media("third", trip: "t3", place: "secret"))]),
        ("the trip's name", [F.trip("t3", name: "secret", at: 50)]),
        ("words on a photo", [F.memory("mine", media: "third", text: "secret", at: 50)]),
        ("new words on a photo", [F.memory("secret", media: "third", text: "secret", at: 50)]),
        ("a comment", [F.comment("secret", memory: "mine", text: "secret")]),
        ("a day's line", [R.dayNote("secret", day: "2023-11-14", trip: "t3")]),
        ("the trip's words", [R.chapterNote("secret", trip: "t3")]),
        ("a photo note", [R.photoNote("secret", media: "third")]),
        ("a tag", [F.tag("secret", name: "secret"), F.mediaTag(media: "third", tag: "secret")])
    ]

    private static func later(_ record: SyncRecord) -> SyncRecord {
        var record = record
        record["updatedAt"] = .date(F.at(50))
        return record
    }

    /// `listLands`: whether the Mac's save of the list gets through at once.
    /// `actsAtOnce`: whether the iPhone acts on the list before it sends.
    private func leaks(listLands: Bool, actsAtOnce: Bool) throws -> [String] {
        var leaked: [String] = []
        for change in Self.changes {
            let home = try Home()
            XCTAssertFalse(home.shown.contains("secret"), change.name)
            XCTAssertTrue(home.phone.has(.trip, "t3"))
            if !listLands { home.mac.own.coordinator.holdLocalSave = { $0 == ModelDevice.sharingListKey } }
            home.phone.actsOnSharingList = actsAtOnce
            home.mac.sharedTrips = ["t1"]
            for row in change.rows { home.mac.macEdit(row) }
            home.mac.syncOwnZone()
            for _ in 0..<2 { home.phoneSync() }
            if home.shown.contains("secret") { leaked.append(change.name) }
            // Then everything gets through.
            home.mac.own.coordinator.holdLocalSave = nil
            home.phone.actsOnSharingList = true
            for _ in 0..<3 { home.sync() }
            if !leaked.contains(change.name), home.shown.contains("secret") { leaked.append(change.name + ", later") }
            for row in change.rows {
                XCTAssertEqual(home.phone.local.record(for: row.key)?.string("text"), row.string("text"), "\(change.name): on the iPhone")
                XCTAssertTrue(home.phone.has(row.type, row.id), "\(change.name): on the iPhone")
            }
        }
        return leaked
    }

    func testNothingGoesOutWhenTheIPhoneKnows() throws {
        XCTAssertEqual(try leaks(listLands: true, actsAtOnce: true), [])
    }

    func testNothingGoesOutBeforeTheListIsInTheOwnZone() throws {
        XCTAssertEqual(try leaks(listLands: false, actsAtOnce: true), [])
    }

    /// The same the other way round: the iPhone ends it, the Mac hears late.
    func testNothingGoesOutWhenTheIPhoneEndsTheSharing() throws {
        for listLands in [true, false] {
            let home = try Home()
            if !listLands { home.phone.own.coordinator.holdLocalSave = { $0 == ModelDevice.sharingListKey } }
            home.phone.sharedTrips = ["t1"]
            home.phone.phoneWrite(F.memory("mine", media: "third", text: "secret", at: 50))
            home.phone.phoneWrite(R.dayNote("line", day: "2023-11-14", trip: "t3"))
            home.phone.own.driver.send()
            for _ in 0..<2 { home.mac.macSync() }
            XCTAssertFalse(home.shown.contains("secret"), "lands: \(listLands)")
            XCTAssertFalse(home.shown.contains("line"), "lands: \(listLands)")
            home.phone.own.coordinator.holdLocalSave = nil
            for _ in 0..<3 { home.sync() }
            XCTAssertFalse(home.shown.contains("secret"), "lands: \(listLands)")
            XCTAssertEqual(home.mac.sharedTrips, ["t1"])
            XCTAssertEqual(home.mac.text(of: "mine"), "secret")
        }
    }

    /// Shared, ended and shared again before anything was sent.
    func testATripSharedAgainAtOnceGoesOn() throws {
        let home = try Home()
        home.mac.sharedTrips = ["t1"]
        home.mac.macEdit(F.memory("new", media: "third", text: "new", at: 50))
        home.mac.sharedTrips = ["t1", "t3"]
        for _ in 0..<3 { home.sync() }
        XCTAssertEqual(home.partner.text(of: "new"), "new")
        XCTAssertEqual(home.phone.text(of: "new"), "new")
    }

    func testNothingGoesOutBeforeTheIPhoneActsOnTheList() throws {
        XCTAssertEqual(try leaks(listLands: true, actsAtOnce: false), [])
    }

    /// The list was written again after the changes, and the iPhone's read of
    /// the own zone stops between them: it has the changes, not the list.
    func testNothingGoesOutAfterHalfARead() throws {
        for change in Self.changes {
            let home = try Home()
            home.mac.sharedTrips = ["t1"]
            home.mac.syncOwnZone()
            for row in change.rows { home.mac.macEdit(row) }
            home.mac.syncOwnZone()
            home.mac.sharedTrips = []
            home.mac.syncOwnZone()
            home.phone.own.driver.fetch(limit: change.rows.count)
            XCTAssertTrue(home.phone.has(change.rows[0].type, change.rows[0].id), change.name)
            XCTAssertTrue(home.phone.sharingList?.sharedTripIDs.contains("t3") == true, change.name)
            // As the app says it until a pass has read the zone to its end.
            home.phone.shared.coordinator.ownZoneUnreadInPass = { true }
            home.phone.phoneCatchUp()
            for link in home.phone.links { link.driver.send() }
            XCTAssertFalse(home.shown.contains("secret"), change.name)
            home.phone.shared.coordinator.ownZoneUnreadInPass = nil
            for _ in 0..<3 { home.sync() }
            XCTAssertFalse(home.shown.contains("secret"), "\(change.name), later")
        }
    }

    /// iCloud refused the iPhone's list for good: a pass queues it again, and
    /// the words behind it go.
    func testAListRefusedForGoodIsSentAgain() throws {
        let home = try Home()
        home.phone.sharedTrips = ["t1"]
        home.phone.phoneWrite(F.memory("new", media: "one", text: "new", at: 50))
        let own = home.phone.own.coordinator
        XCTAssertFalse(own.owesTheSharingList)
        let refused = try XCTUnwrap(own.outgoingBatch().first { $0.change.key == SyncCoordinator.sharingListKey })
        own.sendRefused(refused.change)
        XCTAssertTrue(own.owesTheSharingList)
        XCTAssertFalse(own.outgoingBatch().contains { $0.change.key.id == "new" })
        home.phone.phoneWrite(try XCTUnwrap(home.phone.local.record(for: SyncCoordinator.sharingListKey)))
        XCTAssertFalse(own.owesTheSharingList)
        for _ in 0..<3 { home.sync() }
        XCTAssertFalse(own.owesTheSharingList)
        XCTAssertEqual(home.partner.text(of: "new"), "new")
        XCTAssertEqual(home.mac.sharedTrips, ["t1"])
    }

    /// What the coordinator remembers of the list never hides a new one: words
    /// already waiting are changed again right after the trip ended, and a send
    /// starts before the list itself is queued. Also after a restart.
    func testARememberedListNeverHidesANewOne() throws {
        for restarts in [false, true] {
            let local = CountingStore([F.trip("t3"), F.media("third", trip: "t3"), F.memory("mine", media: "third", text: "open")])
            var list = OwnerSharingScopeLedger(shareEpoch: 1)
            list.record(tripID: "t3", shared: true, at: F.at(1))
            func row() -> SyncRecord {
                SyncRecord(type: .peopleGroup, id: SyncCoordinator.sharingListKey.id, fields: [
                    "name": .string("list"), "updatedAt": .date(F.at(1)), "memberPersonIDs": .string(SyncMerger.encodeOwnerSharingScope(list)!)
                ])
            }
            local.apply(row())
            let folder = F.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            func start() throws -> SyncCoordinator {
                try SyncCoordinator(
                    accounts: SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner"),
                    state: SyncStateStore(folder: folder), database: .privateDatabase, space: .own, local: local
                )
            }
            var own = try start()
            own.state.setBase(row(), recordName: "list", systemFields: nil)
            own.localRecordChanged(SyncRecordKey(.memory, "mine"))
            XCTAssertEqual(own.outgoingBatch(markInFlight: false).map(\.change.key.id), ["mine"])

            // Without a change nothing is read again.
            local.listReads = 0
            for _ in 0..<5 { _ = own.outgoingBatch(markInFlight: false) }
            XCTAssertEqual(local.listReads, 0)

            list.record(tripID: "t3", shared: false, at: F.at(2))
            local.apply(row())
            OwnerSharingScopeLedger.noteWrite()
            local.apply(F.memory("mine", media: "third", text: "secret", at: 3))
            if restarts {
                try own.flush(force: true)
                try own.state.flushBases()
                own = try start()
            }
            XCTAssertTrue(own.pending.hasPendingSave(SyncRecordKey(.memory, "mine")))
            XCTAssertEqual(own.outgoingBatch(markInFlight: false).map(\.change.key.id), [], "restarts: \(restarts)")

            own.localRecordChanged(SyncCoordinator.sharingListKey)
            XCTAssertEqual(own.outgoingBatch(markInFlight: false).map(\.change.key), [SyncCoordinator.sharingListKey])
        }
    }

    /// The same when the first list of all comes from another device, and is
    /// ahead of the own zone's after the two were merged.
    func testAFirstListFromTheOwnZoneIsNoticed() throws {
        let home = try Home()
        let fresh = try ModelDevice(kind: .phone, isOwner: true, sharedZone: home.zone, ownZone: home.ownZone, hasSharingList: true)
        SyncCoordinator.join(shared: fresh.shared.coordinator, own: fresh.own.coordinator)
        XCTAssertNil(fresh.sharingList)
        XCTAssertFalse(fresh.own.coordinator.owesTheSharingList)
        fresh.fetch(fresh.own)
        XCTAssertEqual(fresh.sharingList?.sharedTripIDs, ["t1", "t3"])
        // Its own choice does not land, and iCloud refuses it for good.
        fresh.sharedTrips = ["t1"]
        let list = try XCTUnwrap(fresh.own.coordinator.outgoingBatch().first { $0.change.key == SyncCoordinator.sharingListKey })
        fresh.own.coordinator.sendRefused(list.change)
        fresh.phoneWrite(F.memory("mine", media: "third", text: "secret", at: 50))
        XCTAssertFalse(fresh.own.coordinator.outgoingBatch().contains { $0.change.key.id == "mine" })
        XCTAssertTrue(fresh.own.coordinator.owesTheSharingList)
    }

    private final class CountingStore: SyncLocalStore {
        private let records: InMemorySyncLocalStore
        var listReads = 0
        init(_ records: [SyncRecord]) { self.records = InMemorySyncLocalStore(records) }
        func record(for key: SyncRecordKey) -> SyncRecord? {
            if key == SyncCoordinator.sharingListKey { listReads += 1 }
            return records.record(for: key)
        }
        func apply(_ record: SyncRecord) { records.apply(record) }
        func applyDeletion(_ key: SyncRecordKey) -> Set<SyncRecordKey> { records.applyDeletion(key) }
    }

    /// When another device's list is behind: a trip it does not name may
    /// still be shared for it, and a trip newly shared harms nobody.
    func testWhichListsAreBehind() {
        func list(_ trips: [String: Bool]) -> OwnerSharingScopeLedger {
            var list = OwnerSharingScopeLedger(shareEpoch: 1)
            for (id, shared) in trips { list.record(tripID: id, shared: shared, at: F.at(1)) }
            return list
        }
        XCTAssertTrue(list(["t1": true, "t3": false]).ends(sharingIn: list(["t1": true, "t3": true])))
        XCTAssertTrue(list(["t1": true, "t3": false]).ends(sharingIn: list(["t1": true])))
        XCTAssertTrue(list(["t3": false]).ends(sharingIn: nil))
        XCTAssertFalse(list(["t1": true, "t3": false]).ends(sharingIn: list(["t1": true, "t3": false])))
        XCTAssertFalse(list(["t1": true, "t3": true]).ends(sharingIn: list(["t1": true, "t3": false])))
        XCTAssertFalse(list(["t1": true]).ends(sharingIn: nil))
    }
}
