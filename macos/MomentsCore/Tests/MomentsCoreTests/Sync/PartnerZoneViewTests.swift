import XCTest
@testable import MomentsCore

/// What `moments-shared` sees of a library that guests brought things into.
/// `PartnerZoneModelTests` has the random runs.
final class PartnerZoneViewTests: XCTestCase {
    private typealias F = SyncFixtures
    private let guest = "acct-guest"
    private let photo = SyncRecordKey(.mediaItem, "p")

    private func owned(_ record: SyncRecord, _ field: String, by account: String) -> SyncRecord {
        var record = record
        record[field] = .string(account)
        return record
    }

    private func view(_ library: InMemorySyncLocalStore, _ guests: KnownGuests, partner: String? = F.partnerAccount, others: Set<String> = []) -> PartnerZoneView {
        PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: partner, guests: guests, isOthersTrip: others.contains)
    }

    private var known: KnownGuests { KnownGuests(ledgers: [.joined(guest)], ownZone: .readToItsEnd) }

    /// The one condition behind the wait, and that each kind of it ends.
    func testAnUnknownMakerWaitsOnlyUntilTheLedgersAreRead() {
        let library = InMemorySyncLocalStore([owned(F.media("p", trip: "t"), "ownerAccountID", by: "acct-former-partner")])
        XCTAssertNil(view(library, KnownGuests(ledgers: [], ownZone: .notRead)).record(for: photo))
        for answer in [KnownGuests.OwnZone.readToItsEnd, .doesNotExist] {
            let guests = KnownGuests(ledgers: [.joined(guest)], ownZone: answer)
            XCTAssertNil(guests.waitsFor)
            XCTAssertEqual(view(library, guests).record(for: photo), library.record(for: photo))
        }
        // A ledger nobody can read still counts, and the app can tell.
        let unreadable = KnownGuests(ledgers: [nil, .joined(guest)], ownZone: .readToItsEnd)
        XCTAssertEqual(unreadable.waitsFor, .unreadableLedger)
        XCTAssertNil(view(library, unreadable).record(for: photo))
    }

    /// The owner's end of `moments-shared`, with chapter "t" shared.
    private final class Owner {
        let library: InMemorySyncLocalStore, folder = SyncFixtures.temporaryFolder()
        let server = InMemorySyncServer()
        private(set) var view: PartnerZoneView!
        private(set) var driver: InMemorySyncDriver!

        init(_ rows: [SyncRecord], _ guests: KnownGuests) throws {
            library = InMemorySyncLocalStore(rows)
            library.deletesAlongAsTheAppDoes = true
            try start(guests)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func start(_ guests: KnownGuests) throws {
            try driver?.coordinator.flush(force: true)
            let state = try SyncStateStore(folder: folder)
            view = PartnerZoneView(library: library, currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount, guests: guests)
            view.zoneVersion = { state.base(for: $0) }
            let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
            driver = InMemorySyncDriver(coordinator: SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: view),
                                        server: server, token: driver?.token ?? 0)
        }

        func pass() {
            driver.fetch()
            let seen = view.visible(library.records.values.sorted { $0.key < $1.key })
            driver.coordinator.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: seen), memoryChanges: nil)
            driver.send()
        }

        /// The partner saves a row, or takes it out.
        func save(_ row: SyncRecord) {
            let name = SyncRecordName.make(type: row.type, id: row.id)
            _ = server.save(row, recordName: name, systemFields: server.read(name)?.fields)
        }

        func delete(_ key: SyncRecordKey) { server.delete(key.type, recordName: SyncRecordName.make(type: key.type, id: key.id)) }

        func holds(_ text: String) -> Bool {
            SyncRecordType.allCases.contains { type in
                server.records(of: type).contains { $0.fields.values.contains { $0.canonicalText.contains(text) } }
            }
        }
    }

    func testWhatWaitedGoesOutOnceTheOwnZoneWasRead() throws {
        let owner = try Owner([F.trip("t"), owned(F.media("p", trip: "t"), "ownerAccountID", by: "acct-former-partner")], KnownGuests(ledgers: [], ownZone: .notRead))
        owner.pass()
        XCTAssertEqual(owner.server.records(of: .mediaItem), [])
        owner.view.guests = KnownGuests(ledgers: [], ownZone: .readToItsEnd)
        owner.pass()
        XCTAssertEqual(owner.server.records(of: .mediaItem).map(\.id), ["p"])
    }

    /// What was shared before the update stays as it is, at every launch,
    /// whoever made it: nothing is sent or deleted.
    func testALaunchTakesNothingOutOfTheZone() throws {
        for (maker, ledgers) in [("acct-former-partner", []), (guest, [GuestLedger.joined(guest)])] {
            var mine = owned(F.media("p", trip: "t", place: "pin"), "updatedBy", by: maker), trip = owned(F.trip("t"), "updatedBy", by: maker)
            mine["dailySourceJSON"] = .string("{}")
            trip["splitOverrideDayKeys"] = .string(#"#moments.cover={"coverID":"q"}"#)
            let owner = try Owner([trip, mine, owned(F.place("pin", name: "x"), "updatedBy", by: maker), owned(F.media("q", trip: "t"), "ownerAccountID", by: maker)], .none)
            owner.pass()
            let before = owner.server.latestToken
            XCTAssertEqual(before, 4)
            for _ in 0..<3 {
                try owner.start(KnownGuests(ledgers: ledgers, ownZone: .notRead))
                owner.pass()
                owner.view.guests = KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd)
                owner.pass()
            }
            XCTAssertEqual(owner.server.latestToken, before, maker)
        }
    }

    /// The partner shares the same file as the guest, and takes it back. Also
    /// while the ledger that names the guest cannot be read.
    func testTheSameFileFromThePartnerDoesNotReplaceTheGuests() throws {
        for guests in [known, KnownGuests(ledgers: [nil], ownZone: .readToItsEnd)] {
            let owner = try Owner([F.trip("t"), owned(F.media("p", trip: "t"), "ownerAccountID", by: guest), F.memory("m", media: "p", text: "for the guest", at: 1)], guests)
            let theirs = owned(F.media("p", trip: "t"), "ownerAccountID", by: F.partnerAccount)
            owner.pass()
            owner.save(theirs)
            for _ in 0..<2 { owner.pass() }
            XCTAssertEqual(owner.library.record(for: photo)?.string("ownerAccountID"), guest)
            XCTAssertFalse(owner.holds("for the guest"))
            XCTAssertEqual(owner.server.records(of: .mediaItem), [theirs])
            owner.delete(photo)
            for _ in 0..<2 { owner.pass() }
            XCTAssertEqual(owner.library.records.count, 3)
            XCTAssertEqual(owner.server.records(of: .mediaItem), [])
        }
    }

    /// Another of the owner's devices takes an answer out of the share. Its
    /// comment is gone, so it would not be sent anew, but it stays here.
    func testWhatLeavesTheZoneStaysInTheLibrary() throws {
        let answer = F.comment("c", memory: "m", parent: "gone", text: "mine", at: 2)
        let owner = try Owner([F.trip("t"), F.media("p", trip: "t"), F.memory("m", media: "p", text: "x", at: 1), F.comment("gone", memory: "m", parent: nil, text: "y", at: 1), answer], .none)
        owner.pass()
        owner.library.remove(SyncRecordKey(.comment, "gone"))
        owner.pass()
        XCTAssertEqual(owner.server.records(of: .comment).count, 1)
        for guests in [known, KnownGuests(ledgers: [], ownZone: .notRead)] {
            try owner.start(guests)
            owner.driver.coordinator.otherZonesHold = { _ in true }
            owner.pass()
            owner.delete(answer.key)
            owner.driver.fetch()
            XCTAssertEqual(owner.library.record(for: answer.key), answer)
            try owner.start(.none)
            owner.pass()
            XCTAssertEqual(owner.server.records(of: .comment).count, 1)
        }
    }

    /// The owner's photo is at a guest's place; the partner picks another.
    func testAPlaceThePartnerChoosesIsTaken() throws {
        let owner = try Owner([F.trip("t"), F.media("p", trip: "t", place: "pin"), owned(F.place("pin", name: "x"), "updatedBy", by: guest)], known)
        owner.pass()
        var theirs = try XCTUnwrap(owner.server.records(of: .mediaItem).first)
        XCTAssertNil(theirs.string("placeID"))
        theirs["width"] = .int(7)
        theirs["updatedAt"] = .date(F.at(5))
        owner.save(theirs)
        owner.pass()
        XCTAssertEqual(owner.library.record(for: photo)?.string("placeID"), "pin")
        XCTAssertEqual(owner.library.record(for: photo)?.fields["width"], .int(7))
        theirs["placeID"] = .reference("chosen")
        theirs["updatedAt"] = .date(F.at(6))
        owner.save(theirs)
        for _ in 0..<2 { owner.pass() }
        XCTAssertEqual(owner.library.record(for: photo)?.string("placeID"), "chosen")
    }

    /// A cover choice that names a guest's photo: each side keeps its own, and
    /// the partner's app, which writes the field anew, starts no ping-pong.
    func testACoverChoiceWithAGuestsPhotoSettles() throws {
        let field = "splitOverrideDayKeys", mine = "2023-11-14\n#moments.cover={\"focus\":{\"q\":{\"x\":0.5,\"y\":0.5}}}"
        for theirs in [nil, #"#moments.cover={"coverID":"p"}"#] as [String?] {
            var trip = F.trip("t")
            trip.set(field, mine)
            let owner = try Owner([trip, F.media("p", trip: "t"), owned(F.media("q", trip: "t"), "ownerAccountID", by: guest)], known)
            owner.pass()
            XCTAssertEqual(owner.server.records(of: .trip).first?.string(field), "2023-11-14")
            var edited = try XCTUnwrap(owner.server.records(of: .trip).first)
            edited.set(field, ["2023-11-15", theirs].compactMap { $0 }.joined(separator: "\n"))
            edited["updatedAt"] = .date(F.at(5))
            owner.save(edited)
            let token = owner.server.latestToken
            for _ in 0..<3 { owner.pass() }
            XCTAssertEqual(owner.server.latestToken, token)
            XCTAssertEqual(owner.library.record(for: trip.key)?.string(field), mine.replacingOccurrences(of: "11-14", with: "11-15"))
        }
    }

    /// Text that names a guest or their place without an account beside it.
    func testCopiedWordsAndPlaceNamesOfAGuestStayOut() throws {
        var saved = F.media("p", trip: "t", place: "pin"), note = SyncRecord(type: .placeNote, id: "n", fields: [:])
        saved["dailySourceJSON"] = .string("words of the guest")
        note["placeName"] = .string("Guest Cafe")
        note["placeKey"] = .string("guest cafe")
        note["authorAccountID"] = .string(SyncAccountMap.localAlias)
        note["sourceNoteID"] = .reference("source")
        let source = SyncRecord(type: .photoNote, id: "source", fields: ["mediaID": .reference("p"), "text": .string("mine"), "authorAccountID": .string(SyncAccountMap.localAlias)])
        let owner = try Owner([F.trip("t"), saved, note, source, owned(F.place("pin", name: "Guest Cafe"), "updatedBy", by: guest)], known)
        for _ in 0..<2 { owner.pass() }
        XCTAssertTrue(owner.holds("mine"))
        XCTAssertFalse(owner.holds("words of the guest"))
        XCTAssertFalse(owner.holds("uest "))
        XCTAssertEqual(owner.library.record(for: photo), saved)
        // A place of that name the partner may see: the note says nothing new.
        owner.library.write(F.place("other", name: "guest cafe"))
        owner.pass()
        XCTAssertEqual(owner.server.records(of: .placeNote).count, 1)
    }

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
        let library = InMemorySyncLocalStore([owned(F.media("p", trip: "t"), "ownerAccountID", by: "acct-third")])
        XCTAssertNil(view(library, KnownGuests(ledgers: [one], ownZone: .readToItsEnd)).record(for: photo))
    }

    /// The person's own photo goes without what points at a guest, and the
    /// zone's answer does not take those from the library.
    func testThePointersToAGuestStayHereAndOnlyHere() {
        var mine = F.media("p", trip: "t", place: "pin"), trip = F.trip("t")
        mine["updatedBy"] = .string(guest)
        trip["splitOverrideDayKeys"] = .string(#"#moments.cover={"coverID":"theirs"}"#)
        let library = InMemorySyncLocalStore([
            mine, trip, owned(F.place("pin", name: "x"), "updatedBy", by: guest), owned(F.media("theirs", trip: "t"), "ownerAccountID", by: guest)
        ])
        let view = view(library, known)
        for key in [photo, SyncRecordKey(.trip, "t")] {
            guard var shown = view.record(for: key) else { return XCTFail("\(key) is hidden") }
            XCTAssertFalse(shown.fields.values.contains { ["pin", guest].contains($0.stringValue) || $0.canonicalText.contains("theirs") }, "\(key)")
            shown["updatedAt"] = .date(F.at(9))
            view.apply(shown)
            var expected = key == photo ? mine : trip
            expected["updatedAt"] = .date(F.at(9))
            XCTAssertEqual(library.record(for: key), expected)
        }
        // A place the partner chose is a change, and is taken.
        var moved = mine
        moved["placeID"] = .reference("elsewhere")
        view.apply(moved)
        XCTAssertEqual(library.record(for: photo)?.string("placeID"), "elsewhere")
    }

    /// What the zone holds already stays as it is there: not sent again, not
    /// deleted, and its removal there takes nothing from the library.
    func testWhatTheZoneHoldsIsLeftAlone() {
        let theirs = owned(F.media("p", trip: "t"), "ownerAccountID", by: guest)
        let library = InMemorySyncLocalStore([theirs]), view = view(library, known)
        var there = theirs
        there["width"] = .int(1)
        view.zoneVersion = { [photo] in $0 == photo ? there : nil }
        XCTAssertEqual(view.record(for: photo), there)
        XCTAssertEqual(view.visible([theirs]), [there])
        XCTAssertEqual(view.applyDeletion(photo), [])
        XCTAssertNotNil(library.record(for: photo))
    }

    /// Chapters of someone whose guest this person is, with their own photos in them.
    func testAnotherPersonsChapterStaysOut() {
        let library = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t"), F.memory("m", media: "p", text: "x", at: 1),
                                              SyncRecord(type: .milestoneDate, id: "d", fields: ["linkedTripID": .reference("t")])])
        XCTAssertEqual(view(library, known, others: ["t"]).visible(Array(library.records.values)), [])
    }

    /// Today's partner is never taken for a guest, also when they were one.
    func testThePartnerIsNoGuest() {
        let library = InMemorySyncLocalStore([owned(F.media("p", trip: "t"), "ownerAccountID", by: guest)])
        XCTAssertNotNil(view(library, known, partner: guest).record(for: photo))
        XCTAssertNil(view(library, known, partner: nil).record(for: photo))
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
            own.sharedZoneVersion = { _ in nil }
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
