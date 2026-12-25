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

    /// After a restore the zone stays shut until the ledgers are read. What
    /// was deleted and changed here meanwhile holds, over two launches, and
    /// what the partner changed since the backup stays.
    func testChangesBeforeTheZoneOpensAfterARestoreHold() throws {
        let root = F.temporaryFolder(), account = SyncStateStore.accountFolder(root: root, accountID: F.ownerAccount)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["t"]), partnerAccountID: F.partnerAccount, role: .owner, zoneOwnerName: nil)
        try SyncStateStore(folder: account).saveSettings(settings)
        let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount), server = InMemorySyncServer()
        let trip = F.trip("t", name: "old", at: 0), tripName = SyncRecordName.make(type: .trip, id: "t")
        let library = InMemorySyncLocalStore([trip, F.media("p", trip: "t"), F.media("q", trip: "t"), F.media("r", trip: "t")])
        func rows() -> [SyncRecord] { library.records.values.sorted { $0.key < $1.key } }
        func keys() -> Set<SyncRecordKey> { SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: rows()) }
        func open() throws -> InMemorySyncDriver {
            let coordinator = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder), database: .privateDatabase, local: library)
            coordinator.reconcileSharedSnapshot(rows(), keys: keys(), memoryChanges: nil)
            return InMemorySyncDriver(coordinator: coordinator, server: server)
        }
        let before = try open()
        before.send()
        try before.coordinator.flush(force: true)
        var renamed = trip
        renamed["name"] = .string("the partner's name")
        renamed["updatedAt"] = .date(F.at(3))
        _ = server.save(renamed, recordName: tripName, systemFields: server.read(tripName)?.fields)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(10))

        // Two launches with the zone shut.
        for gone in ["q", "r"] {
            let state = try SyncStateStore(folder: folder)
            XCTAssertTrue(state.isCatchingUpAfterRestore)
            try SyncCoordinator.noteRestoredLibrary(rows(), sharedKeys: keys(), accounts: accounts, state: state, database: .privateDatabase)
            library.remove(SyncRecordKey(.mediaItem, gone))
            var edited = try XCTUnwrap(library.record(for: trip.key))
            edited["splitOverrideDayKeys"] = .string("day before \(gone)")
            edited["updatedAt"] = .date(F.at(20))
            library.write(edited)
        }
        let after = try open()
        after.fetch()
        XCTAssertTrue(after.coordinator.state.isCatchingUpAfterRestore)
        _ = try after.coordinator.finishCatchingUpAfterRestore(localRecords: rows(), sharedKeys: keys())
        after.coordinator.reconcileSharedSnapshot(rows(), keys: keys(), memoryChanges: nil)
        after.send(now: F.at(30))
        after.fetch()
        XCTAssertEqual(server.records(of: .mediaItem).map(\.id), ["p"])
        XCTAssertEqual(library.records.keys.filter { $0.type == .mediaItem }.map(\.id), ["p"])
        for row in [library.record(for: trip.key), server.records(of: .trip).first] {
            XCTAssertEqual(row?.string("name"), "the partner's name")
            XCTAssertEqual(row?.string("splitOverrideDayKeys"), "day before r")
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

    /// The guest's voice memory, and this person's from their own phone on the
    /// guest's photo, come before the photo, with passes in between. They are
    /// taken at once, stay in the zone, and nothing has to be asked for again.
    func testAVoiceBeforeItsPhotoStays() throws {
        let folder = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: guest)
        let library = InMemorySyncLocalStore([F.trip("t")]), state = try SyncStateStore(folder: folder)
        let view = GuestZoneView(library: library, side: .owner, currentAccountID: F.ownerAccount, otherAccountID: guest)
        view.zoneVersion = { [state] in state.base(for: $0) }
        let zone = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: view)
        zone.voiceMemoriesEnabled = { true }
        let server = InMemorySyncServer(), driver = InMemorySyncDriver(coordinator: zone, server: server)
        func pass() {
            let seen = view.visible(Array(library.records.values))
            zone.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: seen), memoryChanges: nil)
            driver.send()
            driver.fetch()
        }
        func arrives(_ type: SyncRecordType, _ id: String, _ fields: [String: SyncValue]) {
            var record = SyncRecord(type: type, id: id, fields: fields)
            record["updatedAt"] = .date(F.at(1))
            _ = server.save(record, recordName: SyncRecordName.make(type: type, id: id), systemFields: nil)
            driver.fetch()
        }
        pass()
        for author in [guest, F.ownerAccount] {
            arrives(.voiceMemory, "voice-" + author, ["mediaID": .reference("p"), "authorAccountID": .string(author)])
            pass()
            pass()
        }
        let voices = Set([guest, F.ownerAccount].map { SyncRecordKey(.voiceMemory, "voice-" + $0) })
        func here() -> Set<SyncRecordKey> { Set(library.records.keys.filter { $0.type == .voiceMemory }) }
        XCTAssertEqual(here(), voices)
        arrives(.mediaItem, "p", ["tripID": .reference("t"), "ownerAccountID": .string(guest), "updatedBy": .string(guest)])
        pass()
        pass()
        XCTAssertNotNil(library.record(for: photo))
        XCTAssertEqual(here(), voices)
        XCTAssertEqual(server.records(of: .voiceMemory).count, 2)
    }

    func testTheFlagStaysOffWhileAPartIsMissing() throws {
        XCTAssertTrue(!GuestSharingFlag.defaultEnabled || GuestSharingFlag.unfinished.isEmpty)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-sharing-flag-tests"))
        defer { defaults.removePersistentDomain(forName: "guest-sharing-flag-tests") }
        defaults.set(true, forKey: GuestSharingFlag.defaultsKey)
        XCTAssertFalse(GuestSharingFlag.isEnabled(in: defaults, unfinished: [.aiAndExports]))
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
