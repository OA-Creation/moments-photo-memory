import Foundation
import XCTest
@testable import MomentsCore

/// The invited person's two zones run in two engines and ask each other
/// through a ``PlaceBoard``. The rule they follow is in `PhotoPlaceTests`.
final class PlaceBoardTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photo = SyncRecordKey(.mediaItem, "p")
    private let words = SyncRecordKey(.memory, "m")

    /// One of the invited person's Macs. Trip "a" is the other person's and
    /// shared; "s" is only here.
    private final class Mac {
        let local: InMemorySyncLocalStore
        let shared: SyncCoordinator, own: SyncCoordinator
        let sharedLink: InMemorySyncDriver, ownLink: InMemorySyncDriver
        let board = PlaceBoard()
        let folder = SyncFixtures.temporaryFolder()

        init(_ sharedZone: InMemorySyncServer, _ ownZone: InMemorySyncServer, _ rows: [SyncRecord]) throws {
            local = InMemorySyncLocalStore(rows)
            let accounts = SyncAccountMap(currentAccountID: F.partnerAccount, partnerAccountID: F.ownerAccount)
            shared = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder.appendingPathComponent("shared")),
                                     database: .sharedDatabase, space: .shared, local: local)
            own = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder.appendingPathComponent("own")),
                                  database: .privateDatabase, space: .own, local: local)
            shared.otherZonesHold = { [unowned own] (key: SyncRecordKey) -> Bool in own.isInZone(key) }
            own.otherZonesHold = { [unowned shared] (key: SyncRecordKey) -> Bool in shared.isInZone(key) }
            sharedLink = InMemorySyncDriver(coordinator: shared, server: sharedZone)
            ownLink = InMemorySyncDriver(coordinator: own, server: ownZone)
            board.attach(own)
            board.attach(shared)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func reconcile() {
            let rows: [SyncRecord] = Array(local.records.values)
            let trips = Set(rows.filter { $0.type == .trip && shared.isInZone($0.key) }.map(\.id))
            shared.reconcileSharedSnapshot(
                rows, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows), memoryChanges: nil)
            let ownKeys = OwnZoneScope(accounts: own.accounts, othersTrips: ["a"]).includedKeys(records: rows)
            own.updateSharedKeys(ownKeys)
            own.reconcile(localRecords: rows.filter { ownKeys.contains($0.key) })
        }

        /// As the app does it: the own zone first, then the shared zone.
        func pass(readingOwnZone: Bool = true, noOwnZone: Bool = false) {
            reconcile()
            board.beginPass()
            if readingOwnZone { ownLink.fetch(); ownLink.send() }
            if noOwnZone { board.noteOwnZoneMissing() }
            sharedLink.fetch()
            sharedLink.send()
            board.endPass()
        }
    }

    private func zones() throws -> (InMemorySyncServer, InMemorySyncServer) {
        let shared = InMemorySyncServer()
        let host = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: shared,
                                       database: .privateDatabase, records: [F.trip("a")])
        host.coordinator.updateSharedKeys([SyncRecordKey(.trip, "a")])
        host.driver.send()
        return (shared, InMemorySyncServer())
    }

    private func edit(_ mac: Mac, _ key: SyncRecordKey, _ field: String, _ value: SyncValue, at seconds: Double) throws {
        var row = try XCTUnwrap(mac.local.record(for: key))
        row[field] = value
        row["updatedAt"] = .date(F.at(seconds))
        mac.local.write(row)
    }

    private func sharedWords(_ zone: InMemorySyncServer) -> [String] {
        (zone.records(of: .memory) + zone.records(of: .memoryRevision)).compactMap { $0.string("text") }.sorted()
    }

    private var rows: [SyncRecord] { [F.trip("s"), F.media("p", trip: "a"), F.memory("m", media: "p", text: "first", at: 10)] }

    /// Nothing goes out between passes or in one that could not read the own zone.
    func testWordsWaitForAPassThatReadTheOwnZone() throws {
        let (shared, own) = try zones()
        let mac = try Mac(shared, own, rows)
        for _ in 0..<4 { mac.pass() }
        XCTAssertEqual(sharedWords(shared), ["first"])
        XCTAssertTrue(mac.shared.pending.isEmpty)

        try edit(mac, words, "text", .string("later"), at: 20)
        mac.reconcile()
        mac.board.noteShare(waits: true)
        XCTAssertTrue(mac.board.shareAwaitsRead)
        mac.sharedLink.send()
        mac.pass(readingOwnZone: false)
        XCTAssertEqual(sharedWords(shared), ["first"])
        for _ in 0..<2 { mac.pass() }
        XCTAssertEqual(sharedWords(shared), ["later"])
    }

    /// The other Mac made the photo private and wrote on it; this one only
    /// changed its date, later. It stays private, and so do the words.
    func testAPhotoMadePrivateOnTheOtherMacStaysPrivate() throws {
        let (shared, own) = try zones()
        let one = try Mac(shared, own, rows), two = try Mac(shared, own, [])
        for _ in 0..<4 { one.pass(); two.pass() }
        try edit(one, photo, "tripID", .reference("s"), at: 20)
        try edit(one, words, "text", .string("private"), at: 21)
        try edit(two, photo, "localDayKey", .string("2024-01-02"), at: 40)
        for _ in 0..<5 { two.pass(); one.pass() }
        for mac in [one, two] {
            XCTAssertEqual(mac.local.record(for: photo)?.string("tripID"), "s")
            XCTAssertEqual(mac.local.record(for: words)?.string("text"), "private")
            XCTAssertTrue(mac.shared.pending.isEmpty && mac.own.pending.isEmpty)
        }
        XCTAssertFalse(sharedWords(shared).contains("private"))
    }

    /// The own zone's record of one photo could not be read: it may have moved
    /// there. That photo and its words wait here, and nothing else does.
    func testAPhotoTheOwnZoneCouldNotReadWaitsAlone() throws {
        let (shared, own) = try zones()
        let mac = try Mac(shared, own, rows + [F.media("q", trip: "a"), F.memory("n", media: "q", text: "other", at: 10)])
        for _ in 0..<4 { mac.pass() }
        XCTAssertEqual(sharedWords(shared), ["first", "other"])
        mac.own.unreadPhotos = [photo]
        try edit(mac, words, "text", .string("held"), at: 20)
        try edit(mac, SyncRecordKey(.memory, "n"), "text", .string("sent"), at: 20)
        for _ in 0..<2 { mac.pass() }
        XCTAssertEqual(sharedWords(shared), ["first", "sent"])
        // Known from the start by a board made later, too.
        let later = PlaceBoard()
        later.attach(mac.own)
        later.attach(mac.shared)
        XCTAssertEqual(mac.shared.ownZone?.isUnread(photo), true)
        mac.board.attach(mac.own)
        mac.board.attach(mac.shared)

        mac.own.unreadPhotos = []
        for _ in 0..<2 { mac.pass() }
        XCTAssertEqual(sharedWords(shared), ["held", "sent"])
        XCTAssertTrue(mac.shared.pending.isEmpty)
    }

    /// Some of what could not be read is unknown here: the other zone's
    /// engine, and a guest zone's, hear of it, also on a board made later.
    func testAGuestZoneHearsThatUnknownRecordsAreMissed() throws {
        let (shared, own) = try zones()
        let mac = try Mac(shared, own, rows)
        XCTAssertEqual(mac.shared.ownZone?.missesUnknownRecords(), false)
        mac.own.missesUnknownRecords = true
        XCTAssertEqual(mac.shared.ownZone?.missesUnknownRecords(), true)
        let later = PlaceBoard()
        later.attach(mac.own, guests: true)
        later.attach(mac.shared, guests: true)
        XCTAssertEqual(mac.shared.ownZone?.missesUnknownRecords(), true)
        mac.own.missesUnknownRecords = false
        XCTAssertEqual(mac.shared.ownZone?.missesUnknownRecords(), false)
    }

    /// An iPhone alone never makes the own zone. Told that there is none, the
    /// shared zone goes by itself in that pass, and in no other.
    func testWithoutAnOwnZoneWordsGoOnceICloudSaysSo() throws {
        let (shared, own) = try zones()
        let phone = try Mac(shared, own, rows)
        for _ in 0..<3 { phone.pass(readingOwnZone: false) }
        XCTAssertEqual(sharedWords(shared), [])
        for _ in 0..<3 { phone.pass(readingOwnZone: false, noOwnZone: true) }
        XCTAssertEqual(sharedWords(shared), ["first"])
        XCTAssertTrue(phone.shared.pending.isEmpty)

        // The answer is over with its pass, and one between passes counts for nothing.
        try edit(phone, words, "text", .string("later"), at: 20)
        phone.board.noteOwnZoneMissing()
        phone.reconcile()
        phone.sharedLink.send()
        phone.pass(readingOwnZone: false)
        XCTAssertEqual(sharedWords(shared), ["first"])

        // A photo made private here leaves the share, and its words stay here.
        try edit(phone, photo, "tripID", .reference("s"), at: 30)
        try edit(phone, words, "text", .string("private"), at: 31)
        for _ in 0..<3 { phone.pass(readingOwnZone: false, noOwnZone: true) }
        XCTAssertEqual(sharedWords(shared), [])
        XCTAssertEqual(phone.local.record(for: words)?.string("text"), "private")

        // A Mac made the zone meanwhile: from then on it decides again.
        try edit(phone, photo, "tripID", .reference("a"), at: 40)
        phone.pass(readingOwnZone: false)
        XCTAssertEqual(sharedWords(shared), [])
        for _ in 0..<4 { phone.pass() }
        XCTAssertEqual(sharedWords(shared), ["private"])
        XCTAssertEqual(own.records(of: .mediaItem).first?.string("tripID"), "a")
    }

    /// Opened again, a zone tells what it already held; forgotten, nothing.
    func testAttachingFillsTheBoardAndAResetEmptiesIt() throws {
        let (shared, own) = try zones()
        let mac = try Mac(shared, own, rows)
        for _ in 0..<4 { mac.pass() }
        try mac.own.flush(force: true)
        let again = SyncCoordinator(accounts: mac.own.accounts, state: try SyncStateStore(folder: mac.folder.appendingPathComponent("own")),
                                    database: .privateDatabase, space: .own, local: mac.local)
        let board = PlaceBoard()
        board.attach(again)
        board.attach(mac.shared)
        let view = try XCTUnwrap(mac.shared.ownZone)
        XCTAssertEqual(view.version(photo)?.string("tripID"), "a")
        XCTAssertNil(view.version(photo)?["localDayKey"])
        XCTAssertEqual(view.version(words)?.string("text"), "first")
        XCTAssertEqual(view.completedReads(), 0)
        try again.state.reset()
        XCTAssertNil(view.version(photo))
    }
}
