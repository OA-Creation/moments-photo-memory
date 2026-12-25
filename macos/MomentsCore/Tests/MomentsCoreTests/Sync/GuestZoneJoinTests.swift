import XCTest
@testable import MomentsCore

/// How a guest zone joins the zones there are: who was ever in it, and what
/// the own zone asks and answers. The flag that starts one stays off.
final class GuestZoneJoinTests: XCTestCase {
    private typealias F = SyncFixtures
    private let guest = "acct-guest"
    private let photo = SyncRecordKey(.mediaItem, "p")

    /// A guest who left is still a guest; so is a second person who came in
    /// through the same link, whichever device noted them.
    func testNobodyWhoEverJoinedIsForgotten() throws {
        var one = GuestLedger.joined(guest), two = GuestLedger()
        two.join(accountID: "acct-second", at: F.at(5))
        XCTAssertFalse(one.join(accountID: "acct-third", at: F.at(6)))
        one.close(at: F.at(9))
        XCTAssertFalse(one.join(accountID: "acct-fourth", at: F.at(10)))
        let everyone: Set<String> = [guest, "acct-second", "acct-third", "acct-fourth"]
        for merged in [GuestLedger.merge(one, two), .merge(two, one)] {
            XCTAssertEqual(merged.everyoneEverIn, everyone)
            XCTAssertEqual(merged.guestAccountID, guest)
            XCTAssertNotNil(merged.closedAt)
            XCTAssertEqual(try JSONDecoder().decode(GuestLedger.self, from: JSONEncoder().encode(merged)).everyoneEverIn, everyone)
        }
        XCTAssertEqual(GuestLedger.merge(one, two), .merge(two, one))
        // Written without the field, and nothing to write in it.
        let alone = GuestLedger.joined(guest), data = try JSONEncoder().encode(alone)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("strangers"))
        XCTAssertEqual(try JSONDecoder().decode(GuestLedger.self, from: data), alone)
        XCTAssertEqual(GuestLedger.merge(alone, alone), alone)
    }

    /// The owner shares with guests alone, so no `moments-shared` answers.
    /// This device lost what it knew of the own zone, and edited a photo that
    /// went private elsewhere: private wins over the later edit.
    func testPrivateWinsWithGuestsAlone() throws {
        for isTold in [true, false] {
            let folder = F.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            var here = F.media("p", trip: "with-guest"), there = F.media("p", trip: "private")
            here.set("updatedAt", F.at(30))
            there.set("updatedAt", F.at(20))
            let local = InMemorySyncLocalStore([F.trip("private"), F.trip("with-guest"), here])
            let own = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount), state: try SyncStateStore(folder: folder),
                                      database: .privateDatabase, space: .own, local: local)
            if isTold { own.isSharedWithGuest = { $0 == "with-guest" } }
            let server = InMemorySyncServer(), driver = InMemorySyncDriver(coordinator: own, server: server)
            own.updateSharedKeys(Set(local.records.keys))
            own.localRecordChanged(photo)
            _ = server.save(own.accounts.toWire(there), recordName: SyncRecordName.make(type: .mediaItem, id: "p"), systemFields: nil)
            driver.fetch()
            XCTAssertEqual(local.record(for: photo)?.string("tripID"), isTold ? "private" : "with-guest")
        }
    }

    // MARK: The own zone and the flag

    /// A photo went private here and into a chapter for a guest elsewhere, the
    /// later of the two. Private wins, as for the partner's chapters.
    func testAChapterForAGuestCountsAsSharedInTheOwnZone() throws {
        for isTold in [true, false] {
            let folder = F.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let local = InMemorySyncLocalStore([F.trip("private"), F.trip("with-guest"), F.trip("old"), F.media("p", trip: "old")])
            let own = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount), state: try SyncStateStore(folder: folder.appendingPathComponent("own")),
                                      database: .privateDatabase, space: .own, local: local)
            if isTold { own.isSharedWithGuest = { $0 == "with-guest" } }
            let server = InMemorySyncServer(), driver = InMemorySyncDriver(coordinator: own, server: server)
            own.updateSharedKeys(Set(local.records.keys))
            own.reconcile(localRecords: Array(local.records.values))
            driver.send()
            func moved(to trip: String, at seconds: Double) throws -> SyncRecord {
                var row = try XCTUnwrap(local.record(for: photo))
                row.setReference("tripID", trip)
                row.set("updatedAt", F.at(seconds))
                return row
            }
            let there = own.accounts.toWire(try moved(to: "with-guest", at: 30))
            local.write(try moved(to: "private", at: 20))
            own.localRecordChanged(photo)
            let name = SyncRecordName.make(type: .mediaItem, id: "p")
            _ = server.save(there, recordName: name, systemFields: server.read(name)?.fields)
            driver.fetch()
            XCTAssertEqual(local.record(for: photo)?.string("tripID"), isTold ? "private" : "with-guest")
        }
    }

    /// Guest zones ask the own zone through the board, and what the board
    /// knows of `moments-shared` stays.
    func testAGuestZoneDoesNotStandForTodaysZone() throws {
        let folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func coordinator(_ name: String, _ space: SyncSpace, holds rows: [SyncRecord]) throws -> SyncCoordinator {
            let state = try SyncStateStore(folder: folder.appendingPathComponent(name))
            for row in rows { state.setBase(row, recordName: row.id, systemFields: nil) }
            return SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount), state: state,
                                   database: space == .own ? .privateDatabase : .sharedDatabase, space: space, local: InMemorySyncLocalStore())
        }
        let own = try coordinator("own", .own, holds: [F.media("p", trip: "here")])
        let today = try coordinator("today", .shared, holds: [F.media("p", trip: "there")]), theirs = try coordinator("guest", .shared, holds: [])
        let board = PlaceBoard()
        board.attach(own)
        board.attach(today)
        board.attach(theirs, guests: true)
        XCTAssertEqual(own.sharedZoneVersion?(photo)?.string("tripID"), "there")
        XCTAssertEqual(theirs.ownZone?.version(photo)?.string("tripID"), "here")

        // The owner's own zone keeps asking the zone in its own engine.
        let another = try coordinator("another", .own, holds: [])
        SyncCoordinator.join(shared: today, own: another)
        SyncCoordinator.joinGuest(theirs, own: another)
        PlaceBoard().attach(another, guests: true)
        XCTAssertEqual(another.sharedZoneVersion?(photo)?.string("tripID"), "there")
    }

    func testTheFlagStaysOffWhileAPartIsMissing() throws {
        XCTAssertTrue(!GuestSharingFlag.defaultEnabled || GuestSharingFlag.unfinished.isEmpty)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-sharing-flag-tests"))
        defer { defaults.removePersistentDomain(forName: "guest-sharing-flag-tests") }
        defaults.set(true, forKey: GuestSharingFlag.defaultsKey)
        XCTAssertFalse(GuestSharingFlag.isEnabled(in: defaults, unfinished: [.makersOfTagsAndPlaces]))
        XCTAssertTrue(GuestSharingFlag.isEnabled(in: defaults, unfinished: []))
    }
}

extension GuestLedger {
    static func joined(_ account: String) -> GuestLedger {
        var ledger = GuestLedger()
        ledger.join(accountID: account, at: SyncFixtures.t0)
        return ledger
    }
}
