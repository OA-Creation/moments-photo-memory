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

    private var known: KnownGuests { KnownGuests(ledgers: [.joined(guest)], ownZone: .readToItsEnd, isFlagOn: true) }

    /// Who waits, and that each kind of wait ends.
    func testOnlySomeoneWithAGuestWaitsAndOnlyForTheLedgers() {
        typealias K = KnownGuests
        for zone in [K.OwnZone.notRead, .readToItsEnd, .doesNotExist] {
            let wait: K.Wait? = zone == .notRead ? .ownZone : nil
            XCTAssertNil(K(ledgers: [], ownZone: zone, isFlagOn: false).waitsFor)
            XCTAssertEqual(K(ledgers: [], ownZone: zone, isFlagOn: true).waitsFor, wait)
            XCTAssertEqual(K(ledgers: [.joined(guest)], ownZone: zone, isFlagOn: false).waitsFor, wait)
            XCTAssertEqual(K(ledgers: [], hosts: ["acct-host"], ownZone: zone, isFlagOn: false).waitsFor, wait)
            XCTAssertEqual(K(ledgers: [nil, .joined(guest)], ownZone: zone, isFlagOn: false).waitsFor, .unreadableLedger)
        }
        // Someone unknown who is no guest goes on as before.
        let library = InMemorySyncLocalStore([owned(F.media("p", trip: "t"), "ownerAccountID", by: "acct-former-partner")])
        XCTAssertEqual(view(library, known).record(for: photo), library.record(for: photo))
    }

    /// The owner's end of `moments-shared`, with chapter "t" shared.
    private final class Owner {
        let library: InMemorySyncLocalStore, folder = SyncFixtures.temporaryFolder()
        let server = InMemorySyncServer()
        var trips: Set<String> = ["t"]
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
            let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: view)
            coordinator.isWaiting = { [view] in view?.guests.waitsFor != nil }
            driver = InMemorySyncDriver(coordinator: coordinator, server: server, token: driver?.token ?? 0)
        }

        func pass() {
            driver.fetch()
            let seen = view.visible(library.records.values.sorted { $0.key < $1.key })
            driver.coordinator.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen), memoryChanges: nil)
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

    /// What was changed on either side goes through once the ledgers are
    /// read, in one launch or the next; until then nothing moves.
    func testNothingIsLostWhileTheZoneWaits() throws {
        let unread = KnownGuests(ledgers: [], ownZone: .notRead, isFlagOn: true), unreadable = KnownGuests(ledgers: [nil], ownZone: .readToItsEnd, isFlagOn: true)
        for (waiting, restarts) in [(unread, false), (unread, true), (unreadable, false), (unreadable, true)] {
            let owner = try Owner([F.trip("t"), F.media("p", trip: "t"), F.media("gone", trip: "t"), F.media("theirs", trip: "t")].map {
                $0.id == "theirs" ? owned($0, "ownerAccountID", by: F.partnerAccount) : $0
            }, .none)
            owner.pass()
            if restarts { try owner.start(waiting) } else { owner.view.guests = waiting }
            owner.library.write(F.memory("mine", media: "p", text: "mine", at: 3))
            owner.library.remove(SyncRecordKey(.mediaItem, "gone"))
            owner.driver.coordinator.localRecordDeleted(SyncRecordKey(.mediaItem, "gone"))
            owner.save(owned(F.memory("yours", media: "p", text: "yours", at: 4), "authorAccountID", by: F.partnerAccount))
            owner.delete(SyncRecordKey(.mediaItem, "theirs"))
            let token = owner.server.latestToken, library = owner.library.records
            for _ in 0..<2 {
                owner.pass()
                XCTAssertEqual(owner.server.latestToken, token)
                XCTAssertEqual(owner.library.records, library)
                if restarts { try owner.start(waiting) }
            }
            if restarts { try owner.start(known) } else { owner.view.guests = known }
            for _ in 0..<2 { owner.pass() }
            XCTAssertEqual(Set(owner.server.records(of: .memory).map(\.id)), ["mine", "yours"])
            XCTAssertEqual(owner.server.records(of: .mediaItem).map(\.id), ["p"])
            XCTAssertNotNil(owner.library.record(for: SyncRecordKey(.memory, "yours")))
            XCTAssertNil(owner.library.record(for: SyncRecordKey(.mediaItem, "theirs")))
        }
    }

    /// A transport that delivers all the same is refused, and can tell.
    func testAChangeThatComesInWhileWaitingIsAskedForAgain() throws {
        let owner = try Owner([F.trip("t")], KnownGuests(ledgers: [nil], ownZone: .readToItsEnd, isFlagOn: true)), coordinator = owner.driver.coordinator
        XCTAssertNil(coordinator.fetched(F.media("p", trip: "t"), recordName: "MediaItem-p", systemFields: nil))
        XCTAssertNil(owner.library.record(for: photo))
        XCTAssertFalse(coordinator.state.hasBase(for: photo))
        XCTAssertTrue(coordinator.missedWhileWaiting)
        coordinator.noteCompletedRead()
        XCTAssertFalse(coordinator.missedWhileWaiting)
    }

    /// The phone has no reconcile that would find the change after the wait.
    func testThePhoneKeepsAChangeMadeDuringTheWaitQueued() throws {
        let owner = try Owner([F.trip("t"), F.media("p", trip: "t")], KnownGuests(ledgers: [nil], ownZone: .readToItsEnd, isFlagOn: true)), coordinator = owner.driver.coordinator
        coordinator.isPhoneMode = true
        let words = F.memory("m", media: "p", text: "mine", at: 1)
        owner.library.write(words)
        coordinator.localRecordChanged(words.key)
        XCTAssertEqual(coordinator.outgoingBatch().count, 0)
        owner.view.guests = known
        XCTAssertEqual(coordinator.outgoingBatch().count, 1)
    }

    /// Before the ledgers are read the guest's copy of a file the partner
    /// has too looks like the partner's photo, moved out of the share here.
    /// No pass over the library puts it back, or takes it for the partner's.
    func testAPassDuringTheWaitLeavesTheLibraryAlone() throws {
        let theirs = owned(F.media("p", trip: "t"), "ownerAccountID", by: F.partnerAccount)
        let owner = try Owner([F.trip("t"), F.trip("s"), owned(F.media("p", trip: "s"), "ownerAccountID", by: guest)], known)
        owner.save(theirs)
        owner.trips = ["t", "s"]
        for _ in 0..<2 { owner.pass() }
        try owner.start(KnownGuests(ledgers: [], ownZone: .notRead, isFlagOn: true))
        let coordinator = owner.driver.coordinator, library = owner.library.records, rows = Array(library.values)
        // With both chapters shared, with one, and with none.
        for trips in [["t", "s"], ["t"], []] {
            owner.trips = Set(trips)
            owner.pass()
        }
        coordinator.updateSharedKeys(Set(library.keys))
        coordinator.reconcile(localRecords: rows)
        coordinator.localRecordChanged(photo)
        XCTAssertFalse(coordinator.putBackMoves(in: rows))
        // Answers to what was sent before the wait.
        let change = SyncPendingChange(key: photo, operation: .save, sequence: 1)
        XCTAssertNil(coordinator.saveConflicted(change, serverRecord: theirs, recordName: "MediaItem-p", systemFields: nil))
        coordinator.saveFailedBecauseRecordIsGone(change)
        XCTAssertEqual(owner.library.records, library)
        XCTAssertTrue(coordinator.state.hasBase(for: photo))
        owner.view.guests = known
        owner.trips = ["t", "s"]
        for _ in 0..<2 { owner.pass() }
        XCTAssertEqual(owner.library.records, library)
        XCTAssertEqual(owner.server.records(of: .mediaItem).map { $0.string("tripID") }, ["t"])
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
                try owner.start(KnownGuests(ledgers: ledgers, ownZone: .notRead, isFlagOn: true))
                owner.pass()
                owner.view.guests = KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd, isFlagOn: true)
                owner.pass()
            }
            XCTAssertEqual(owner.server.latestToken, before, maker)
        }
    }

    /// The partner shares the same file as the guest, and takes it back, the
    /// photo before its preview. The same for a former partner's copy goes on
    /// as before: the partner's replaces it, and leaves with them.
    func testTheSameFileFromThePartnerDoesNotReplaceTheGuests() throws {
        let preview = SyncRecord(type: .previewAsset, id: "p", fields: ["mediaID": .reference("p"), "updatedAt": .date(F.t0)])
        for maker in [guest, "acct-former-partner"] {
            let owner = try Owner([F.trip("t"), owned(F.media("p", trip: "s"), "ownerAccountID", by: maker), preview, F.memory("m", media: "p", text: "for the guest", at: 1)], known)
            let theirs = owned(F.media("p", trip: "t"), "ownerAccountID", by: F.partnerAccount), isGuests = maker == guest
            owner.pass()
            owner.save(theirs)
            owner.save(preview)
            for _ in 0..<2 { owner.pass() }
            XCTAssertEqual(owner.library.record(for: photo)?.string("ownerAccountID"), isGuests ? guest : F.partnerAccount)
            XCTAssertEqual(owner.holds("for the guest"), !isGuests)
            XCTAssertEqual(owner.server.records(of: .mediaItem).map { $0.string("ownerAccountID") }, [F.partnerAccount])
            owner.delete(photo)
            owner.pass()
            owner.delete(preview.key)
            for _ in 0..<2 { owner.pass() }
            XCTAssertEqual(owner.server.records(of: .mediaItem), [])
            XCTAssertEqual(owner.library.record(for: photo) != nil, isGuests)
            XCTAssertEqual(owner.library.record(for: preview.key) != nil, isGuests)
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
        try owner.start(known)
        owner.driver.coordinator.otherZonesHold = { _ in true }
        owner.pass()
        owner.delete(answer.key)
        owner.driver.fetch()
        XCTAssertEqual(owner.library.record(for: answer.key), answer)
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

    /// So it is while an edit of the owner's waits, by a fetch or a conflict,
    /// when the zone had the guest's place from before.
    func testAPlaceThePartnerChoosesOutlivesAnEditThatWaits() throws {
        for conflicts in [false, true] {
            let pin = owned(F.place("pin", name: "x"), "updatedBy", by: guest)
            let owner = try Owner([F.trip("t"), F.media("p", trip: "t", place: "pin"), pin], .none)
            owner.pass()
            try owner.start(known)
            owner.pass()
            var theirs = try XCTUnwrap(owner.server.records(of: .mediaItem).first), mine = try XCTUnwrap(owner.library.record(for: photo))
            theirs["placeID"] = .reference("chosen")
            theirs["updatedAt"] = .date(F.at(5))
            mine["width"] = .int(7)
            mine["updatedAt"] = .date(F.at(6))
            owner.library.write(mine)
            owner.driver.coordinator.localRecordChanged(photo)
            owner.save(theirs)
            if conflicts { owner.driver.send() }
            for _ in 0..<2 { owner.pass() }
            for photo in [owner.server.records(of: .mediaItem).first, owner.library.record(for: photo)] {
                XCTAssertEqual(photo?.string("placeID"), "chosen")
                XCTAssertEqual(photo?.fields["width"], .int(7))
            }
        }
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
    /// Also what somebody made who got in through another's link.
    func testAThirdPersonsPhotoStaysOut() {
        var ledger = GuestLedger.joined(guest)
        ledger.join(accountID: "acct-third", at: F.at(6))
        let library = InMemorySyncLocalStore([owned(F.media("p", trip: "t"), "ownerAccountID", by: "acct-third")])
        XCTAssertNil(view(library, KnownGuests(ledgers: [ledger], ownZone: .readToItsEnd, isFlagOn: true)).record(for: photo))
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
}
