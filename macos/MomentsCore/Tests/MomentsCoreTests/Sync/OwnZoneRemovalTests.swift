import Foundation
import XCTest
@testable import MomentsCore

/// A photo on its way out of the share is read by name first. What that read
/// finds is only what the shared zone says: where the photo is, the person's
/// own zone still decides. Trip "b" is shared; "a" was, until now.
final class OwnZoneRemovalTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photo = SyncRecordKey(.mediaItem, "p")
    private let words = SyncRecordKey(.memory, "m")
    private var folder = F.temporaryFolder()
    private var sharedZone = InMemorySyncServer(), ownZone = InMemorySyncServer()

    override func setUp() {
        folder = F.temporaryFolder()
        sharedZone = InMemorySyncServer()
        ownZone = InMemorySyncServer()
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private enum Step: CaseIterable { case read, fetched, fetchedAfterARead }

    /// The owner's iPhone, wired as in the app.
    private final class Phone {
        let local: InMemorySyncLocalStore, shared: InMemorySyncDriver, own: InMemorySyncDriver
        let writer: PhoneSyncWriter, ownWriter: PhoneSyncWriter
        var trips: Set<String> = ["a", "b"], removed: Set<String> = []

        init(_ rows: [SyncRecord], folder: URL, sharedZone: InMemorySyncServer, ownZone: InMemorySyncServer) throws {
            let library = InMemorySyncLocalStore(rows)
            local = library
            let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
            func link(_ space: SyncSpace, _ zone: InMemorySyncServer) throws -> InMemorySyncDriver {
                InMemorySyncDriver(coordinator: SyncCoordinator(
                    accounts: accounts, state: try SyncStateStore(folder: folder.appendingPathComponent(space == .own ? "own" : "owner")),
                    database: .privateDatabase, space: space, local: library), server: zone)
            }
            let sharedLink = try link(.shared, sharedZone), ownLink = try link(.own, ownZone)
            shared = sharedLink
            own = ownLink
            let s: SyncCoordinator = sharedLink.coordinator, o: SyncCoordinator = ownLink.coordinator
            s.readsBeforeRemoving = true
            s.otherZonesHold = { [unowned o] (key: SyncRecordKey) -> Bool in o.isInZone(key) }
            o.otherZonesHold = { [unowned s] (key: SyncRecordKey) -> Bool in s.isInZone(key) }
            s.ownZoneDropped = { [unowned o] (key: SyncRecordKey) -> Bool in o.hasDropped(key) }
            SyncCoordinator.join(shared: s, own: o)
            var tripsNow: () -> Set<String> = { [] }
            writer = PhoneSyncWriter(coordinator: s, zone: .shared, libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { tripsNow() }))
            ownWriter = PhoneSyncWriter(coordinator: o, zone: .own(belongs: { (_: SyncRecord) -> Bool in true }),
                                        libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { tripsNow() }))
            tripsNow = { [unowned self] in trips }
            writer.ownerRemovalScope = { [unowned self] in .init(epoch: 1, ids: removed) }
            try choose(trips, in: folder)
        }
        func choose(_ trips: Set<String>, in folder: URL) throws {
            self.trips = trips
            for c in [shared.coordinator, own.coordinator] { try c.state.saveSettings(.init(scope: .selectedTrips(trips), role: .owner)) }
            try SyncStateStore(folder: folder).saveSettings(.init(scope: .selectedTrips(trips), role: .owner))
        }
        func catchUp() {
            for w in [writer, ownWriter] { w.catchUp(localRecords: Array(local.records.values)) }
            writer.refreshRemovals(force: false)
        }
        func sync() {
            own.fetch(); shared.fetch(); catchUp(); shared.send(); own.send()
        }
        var place: String? { local.record(for: SyncRecordKey(.mediaItem, "p"))?.string("tripID") }
    }

    /// Everything in both zones, then the phone stops sharing "a".
    private func phoneThatUnshared() throws -> Phone {
        let rows = [F.trip("a"), F.trip("b"), F.media("p", trip: "a"), F.memory("m", media: "p", text: "first")]
        for row in rows { put(row, in: ownZone) }
        let phone = try Phone(rows, folder: folder, sharedZone: sharedZone, ownZone: ownZone)
        phone.own.fetch()
        phone.writer.shareTrips(["a", "b"], localRecords: rows)
        for _ in 0..<3 { phone.sync() }
        XCTAssertEqual(sharedZone.records(of: .mediaItem).count, 1)
        try phone.choose(["b"], in: folder)
        phone.removed = ["a"]
        phone.writer.unshareTrips(["a"], remainingSharedTripIDs: ["b"])
        XCTAssertEqual(phone.shared.coordinator.pending.pending(photo)?.operation, .delete)
        return phone
    }

    private func put(_ record: SyncRecord, in zone: InMemorySyncServer) {
        let wire = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount).toWire(record)
        let name = SyncRecordName.make(type: record.type, id: record.id)
        guard case .saved? = zone.save(wire, recordName: name, systemFields: zone.read(name)?.fields)
        else { return XCTFail("The server should store the change") }
    }

    private func readByName(_ shared: SyncCoordinator) {
        for read in shared.unresolvedExitReads() {
            let copy = sharedZone.read(read.recordName)
            shared.verifiedExit(read, record: copy?.record, systemFields: copy?.fields)
        }
    }

    private func moved(to trip: String, at seconds: Double) -> SyncRecord {
        var row = F.media("p", trip: trip)
        row["updatedAt"] = .date(F.at(seconds))
        return row
    }

    /// An old copy in the shared zone has the photo in a trip that is still
    /// shared. The own zone does not: the photo stays private and leaves.
    func testAnOldCopyDoesNotMoveThePhotoIntoTheShare() throws {
        for step in Step.allCases {
            setUp()
            let phone = try phoneThatUnshared()
            if step == .fetchedAfterARead { readByName(phone.shared.coordinator) }
            put(moved(to: "b", at: 50), in: sharedZone)
            put(F.memory("m", media: "p", text: "private", at: 60), in: ownZone)
            if step == .read { phone.shared.send() } else { phone.shared.fetch() }
            XCTAssertEqual(phone.place, "a", "\(step)")
            for _ in 0..<5 {
                phone.sync()
                XCTAssertFalse(sharedZone.records(of: .memory).contains { $0.string("text") == "private" }, "\(step)")
            }
            XCTAssertEqual(phone.place, "a", "\(step)")
            XCTAssertEqual(ownZone.records(of: .mediaItem).map { $0.string("tripID") }, ["a"], "\(step)")
            XCTAssertEqual(sharedZone.records(of: .mediaItem).count, 0, "\(step)")
            XCTAssertTrue(phone.shared.coordinator.pending.isEmpty && phone.own.coordinator.pending.isEmpty, "\(step)")
            tearDown()
        }
    }

    /// Another device really moved it to a trip that is still shared: the
    /// own zone says so, and the photo never leaves the share.
    func testAMoveMadeElsewhereKeepsThePhotoInTheShare() throws {
        for step in Step.allCases {
            setUp()
            let phone = try phoneThatUnshared()
            if step == .fetchedAfterARead { readByName(phone.shared.coordinator) }
            for zone in [ownZone, sharedZone] { put(moved(to: "b", at: 50), in: zone) }
            if step == .read { phone.shared.send() } else { phone.shared.fetch() }
            if step == .fetchedAfterARead { phone.own.fetch(); phone.shared.send() }
            for round in 0..<5 {
                XCTAssertEqual(sharedZone.records(of: .mediaItem).map { $0.string("tripID") }, ["b"], "\(step), round \(round)")
                phone.sync()
            }
            XCTAssertEqual(phone.place, "b", "\(step)")
            XCTAssertEqual(sharedZone.records(of: .memory).count, 1, "\(step)")
            XCTAssertTrue(phone.shared.coordinator.pending.isEmpty && phone.own.coordinator.pending.isEmpty, "\(step)")
            tearDown()
        }
    }

    /// A Mac took the photo out, and another one put it into a shared trip
    /// since. The first learns that from the read by name, before its own
    /// zone was read: the removal waits for that zone.
    func testAReadByNameHoldsTheRemovalUntilTheOwnZoneIsRead() throws {
        for readsOwnZoneInThePass in [false, true] {
            setUp()
            let rows = [F.trip("b"), F.trip("s"), F.media("p", trip: "b"), F.memory("m", media: "p", text: "first")]
            let mac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: sharedZone, ownZone: ownZone, records: rows)
            let shared: SyncCoordinator = mac.shared.coordinator, own: SyncCoordinator = mac.own.coordinator
            mac.sharedTrips = ["b", "c"]
            for c in [shared, own] { try c.state.saveSettings(.init(scope: .selectedTrips(["b", "c"]), role: .owner)) }
            shared.readsBeforeRemoving = true
            SyncCoordinator.join(shared: shared, own: own)
            mac.local.write(F.trip("c"))
            for _ in 0..<4 { mac.macSync() }
            mac.macEdit(moved(to: "s", at: 20))
            mac.syncOwnZone()
            mac.syncSharedZone(sending: false)
            XCTAssertEqual(shared.pending.pending(photo)?.operation, .delete)
            for zone in [ownZone, sharedZone] { put(moved(to: "c", at: 50), in: zone) }
            readByName(shared)
            if readsOwnZoneInThePass { mac.fetch(mac.own) }
            mac.shared.driver.send()
            for round in 0..<5 {
                XCTAssertEqual(sharedZone.records(of: .mediaItem).map { $0.string("tripID") }, ["c"], "own zone read \(readsOwnZoneInThePass), round \(round)")
                mac.macSync()
            }
            XCTAssertEqual(mac.local.record(for: photo)?.string("tripID"), "c")
            XCTAssertTrue(mac.nothingQueued)
            tearDown()
        }
    }
}
