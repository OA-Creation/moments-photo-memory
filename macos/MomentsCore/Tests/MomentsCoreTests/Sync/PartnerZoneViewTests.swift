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

    /// The owner's end of `moments-shared`, with chapter "t" shared and "h" a
    /// chapter of someone whose guest the owner is. While the ledgers are not
    /// read no coordinator runs.
    private final class Owner {
        let library: InMemorySyncLocalStore, folder = SyncFixtures.temporaryFolder()
        let server = InMemorySyncServer()
        var trips: Set<String> = ["t"]
        private(set) var view: PartnerZoneView!
        private(set) var driver: InMemorySyncDriver?
        private var token = 0

        init(_ rows: [SyncRecord], _ guests: KnownGuests) throws {
            library = InMemorySyncLocalStore(rows)
            library.deletesAlongAsTheAppDoes = true
            try start(guests)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func start(_ guests: KnownGuests) throws {
            token = driver?.token ?? token
            try driver?.coordinator.flush(force: true)
            driver = nil
            let state = try SyncStateStore(folder: folder)
            view = PartnerZoneView(library: library, currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount, guests: guests) { $0 == "h" }
            view.zoneVersion = { state.base(for: $0) }
            guard guests.waitsFor == nil else { return }
            let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount)
            let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, local: view)
            driver = InMemorySyncDriver(coordinator: coordinator, server: server, token: token)
            reconcile()
        }

        func reconcile() {
            let seen = view.visible(library.records.values.sorted { $0.key < $1.key })
            driver?.coordinator.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen), memoryChanges: nil)
        }

        func pass() {
            driver?.fetch()
            reconcile()
            driver?.send()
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

    /// What was changed on either side while the zone was shut goes through
    /// once it opens, in one launch or the next; until then nothing moves. A
    /// photo deleted here stays deleted though the partner changed it.
    func testNothingIsLostWhileTheZoneIsShut() throws {
        let unread = KnownGuests(ledgers: [], ownZone: .notRead, isFlagOn: true), unreadable = KnownGuests(ledgers: [nil], ownZone: .readToItsEnd, isFlagOn: true)
        for waiting in [unread, unreadable] {
            let owner = try Owner([F.trip("t"), F.media("p", trip: "t"), F.media("gone", trip: "t"), F.media("theirs", trip: "t")].map {
                $0.id == "theirs" ? owned($0, "ownerAccountID", by: F.partnerAccount) : $0
            }, .none)
            owner.pass()
            try owner.start(waiting)
            owner.library.write(F.memory("mine", media: "p", text: "mine", at: 3))
            owner.library.remove(SyncRecordKey(.mediaItem, "gone"))
            owner.save(owned(F.memory("yours", media: "p", text: "yours", at: 4), "authorAccountID", by: F.partnerAccount))
            var changed = F.media("gone", trip: "t")
            changed["width"] = .int(5)
            changed["updatedAt"] = .date(F.at(6))
            owner.save(changed)
            owner.delete(SyncRecordKey(.mediaItem, "theirs"))
            let token = owner.server.latestToken, library = owner.library.records
            for _ in 0..<2 {
                owner.pass()
                XCTAssertEqual(owner.server.latestToken, token)
                XCTAssertEqual(owner.library.records, library)
                try owner.start(waiting)
            }
            try owner.start(known)
            for _ in 0..<2 { owner.pass() }
            XCTAssertEqual(Set(owner.server.records(of: .memory).map(\.id)), ["mine", "yours"])
            XCTAssertEqual(owner.server.records(of: .mediaItem).map(\.id), ["p"])
            XCTAssertNotNil(owner.library.record(for: SyncRecordKey(.memory, "yours")))
            XCTAssertEqual(owner.library.records.keys.filter { $0.type == .mediaItem }.map(\.id), ["p"])
        }
    }

    /// The ledger turns unreadable after a fetch: the pass is settled before
    /// the zone shuts, and what the partner took out does not come back.
    func testWhatAFetchBroughtIsSettledBeforeTheZoneShuts() throws {
        let tag = SyncRecordKey(.mediaTag, "p:g")
        let owner = try Owner([F.trip("t"), F.media("p", trip: "t"), F.tag("g", name: "g"), F.mediaTag(media: "p", tag: "g")], known)
        func hold() { owner.driver?.coordinator.otherZonesHold = { _ in true } }
        func settle() { owner.driver?.coordinator.settleDroppedAfterFetch { $0.type == .mediaTag } }
        owner.pass()
        hold()
        owner.delete(tag)
        owner.driver?.fetch()
        settle()
        try owner.start(KnownGuests(ledgers: [nil], ownZone: .readToItsEnd, isFlagOn: true))
        try owner.start(known)
        hold()
        owner.pass()
        settle()
        XCTAssertEqual(owner.server.records(of: .mediaTag), [])
        XCTAssertNil(owner.library.record(for: tag))
    }

    /// The person's own photo moves into another's chapter: it leaves this
    /// zone, as into a private one, and what the partner did to it before
    /// that takes neither the move nor an edit back.
    func testAPhotoMovedIntoAnothersChapterLeavesAndStays() throws {
        for hasGuests in [false, true] {
            let words = F.memory("m", media: "p", text: "mine", at: 1)
            let owner = try Owner([F.trip("t"), F.trip("h"), F.media("p", trip: "t"), words], hasGuests ? known : .none)
            owner.pass()
            var mine = try XCTUnwrap(owner.library.record(for: photo)), theirs = try XCTUnwrap(owner.server.records(of: .mediaItem).first)
            mine["tripID"] = .reference("h")
            mine["height"] = .int(77)
            mine["updatedAt"] = .date(F.at(5))
            owner.library.write(mine)
            theirs["width"] = .int(5)
            theirs["updatedAt"] = .date(F.at(6))
            owner.save(theirs)
            for _ in 0..<3 { owner.pass() }
            XCTAssertEqual(owner.server.records(of: .mediaItem), [])
            XCTAssertEqual(owner.server.records(of: .memory), [])
            XCTAssertEqual(owner.library.record(for: photo)?.string("tripID"), "h")
            XCTAssertEqual(owner.library.record(for: photo)?.fields["height"], .int(77))
            XCTAssertEqual(owner.library.record(for: words.key), words)
        }
    }

    /// The guest's copy of a file is here, and the owner wrote on the
    /// partner's copy on another device. When that copy leaves the share, by
    /// either hand, the words stay with the photo that stays.
    func testTheOwnersWordsStayWithTheGuestsCopyOfAFile() throws {
        for isUnshared in [true, false] {
            let owner = try Owner([F.trip("t"), F.trip("s"), owned(F.media("p", trip: "s"), "ownerAccountID", by: guest)], known)
            var words = owned(F.memory("m", media: "p", text: "mine", at: 1), "authorAccountID", by: F.ownerAccount)
            words["updatedBy"] = .string(F.ownerAccount)
            owner.save(owned(F.media("p", trip: "t"), "ownerAccountID", by: F.partnerAccount))
            owner.save(words)
            for _ in 0..<2 { owner.pass() }
            words["text"] = .string("edited there")
            words["updatedAt"] = .date(F.at(4))
            owner.save(words)
            owner.pass()
            XCTAssertEqual(owner.library.record(for: words.key)?.string("text"), "edited there")
            if isUnshared { owner.trips = [] } else { owner.delete(photo) }
            for _ in 0..<3 { owner.pass() }
            XCTAssertEqual(owner.library.record(for: photo)?.string("ownerAccountID"), guest)
            XCTAssertEqual(owner.library.record(for: words.key)?.string("text"), "edited there")
        }
    }

    /// A guest takes a photo back. The owner's words that came from it, and a
    /// cover choice, stay here as before.
    func testWhatWasAboutAGuestsPhotoStaysHereOnceItIsGone() throws {
        let me = SyncValue.string(SyncAccountMap.localAlias)
        var trip = F.trip("t")
        trip["splitOverrideDayKeys"] = .string(#"#moments.cover={"coverID":"guestphoto"}"#)
        let about: [String: SyncValue] = ["text": .string("about the guest"), "authorAccountID": me]
        func words(_ type: SyncRecordType, _ fields: [String: SyncValue]) -> SyncRecord { SyncRecord(type: type, id: "w", fields: about.merging(fields) { $1 }) }
        let owner = try Owner([
            trip, F.media("p", trip: "t", place: "cafe"), F.place("cafe", name: "Cafe"), owned(F.media("guestphoto", trip: "t"), "ownerAccountID", by: guest),
            words(.photoNote, ["mediaID": .reference("guestphoto")]),
            words(.placeNote, ["placeKey": .string("cafe"), "placeName": .string("Cafe"), "sourceNoteID": .reference("w")]),
            words(.collectionMemory, ["scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "sourceNoteID": .reference("w")])
        ], known)
        for isGone in [false, true] {
            if isGone { owner.library.applyDeletion(SyncRecordKey(.mediaItem, "guestphoto")) }
            for _ in 0..<2 { owner.pass() }
            XCTAssertEqual(owner.server.records(of: .mediaItem).map(\.id), ["p"])
            XCTAssertFalse(owner.holds("guest"))
        }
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
                try owner.start(KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd, isFlagOn: true))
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
        owner.driver?.coordinator.otherZonesHold = { _ in true }
        owner.pass()
        owner.delete(answer.key)
        owner.driver?.fetch()
        XCTAssertEqual(owner.library.record(for: answer.key), answer)
    }

    /// The owner's photo is at a guest's place; the partner picks another.
    func testAPlaceThePartnerChoosesIsTaken() throws {
        let owner = try Owner([F.trip("t"), F.media("p", trip: "t", place: "pin"), owned(F.place("pin", name: "x"), "updatedBy", by: guest)], known)
        owner.pass()
        var theirs = try XCTUnwrap(owner.server.records(of: .mediaItem).first)
        XCTAssertEqual(theirs.string("placeID"), "pin", "a place is no secret, who named it is")
        XCTAssertEqual(owner.server.records(of: .place).map(\.id), ["pin"])
        XCTAssertFalse(owner.holds(guest))
        theirs["width"] = .int(7)
        theirs["updatedAt"] = .date(F.at(5))
        owner.save(theirs)
        owner.pass()
        XCTAssertEqual(owner.library.record(for: photo)?.string("placeID"), "pin")
        XCTAssertEqual(owner.library.record(for: photo)?["width"], SyncValue.int(7))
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
            owner.driver?.coordinator.localRecordChanged(photo)
            owner.save(theirs)
            if conflicts { owner.driver?.send() }
            for _ in 0..<2 { owner.pass() }
            for photo in [owner.server.records(of: .mediaItem).first, owner.library.record(for: photo)] {
                XCTAssertEqual(photo?.string("placeID"), "chosen")
                XCTAssertEqual(photo?.fields["width"], .int(7))
            }
        }
    }

    /// With the whole library shared, a place where only a guest's photo is
    /// stays out, with what it lies in; one the owner has a photo at goes.
    func testAPlaceWhereOnlyAGuestsPhotoIsStaysOut() {
        var theirs = F.place("theirs", name: "x"), city = F.place("city", name: "their city")
        (theirs["parentID"], city["updatedBy"]) = (.reference("city"), .string(guest))
        let library = InMemorySyncLocalStore([
            F.trip("t"), theirs, city, F.place("both", name: "both"), F.place("unused", name: "unused"), F.media("p", trip: "t", place: "both"),
            owned(F.media("q", trip: "t", place: "theirs"), "ownerAccountID", by: guest), owned(F.media("r", trip: "t", place: "both"), "ownerAccountID", by: guest)
        ])
        let view = view(library, known), seen = view.visible(Array(library.records.values))
        XCTAssertEqual(Set(seen.map(\.id)), ["t", "p", "both", "unused"])
        XCTAssertNil(view.record(for: city.key))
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

    /// Words of a guest without an account beside them.
    func testCopiedWordsOfAGuestStayOut() throws {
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
        XCTAssertEqual(owner.server.records(of: .placeNote).map { $0.string("placeName") }, ["Guest Cafe"], "a place's name is no secret")
        XCTAssertFalse(owner.holds(guest))
        XCTAssertEqual(owner.library.record(for: photo), saved)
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
            XCTAssertFalse(shown.fields.values.contains { $0.stringValue == guest || $0.canonicalText.contains("theirs") }, "\(key)")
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
        // The date itself is this person's: it goes without the chapter.
        XCTAssertEqual(view(library, known, others: ["t"]).visible(Array(library.records.values)), [SyncRecord(type: .milestoneDate, id: "d")])
    }

    /// Today's partner is never taken for a guest, also when they were one.
    func testThePartnerIsNoGuest() {
        let library = InMemorySyncLocalStore([owned(F.media("p", trip: "t"), "ownerAccountID", by: guest)])
        XCTAssertNotNil(view(library, known, partner: guest).record(for: photo))
        XCTAssertNil(view(library, known, partner: nil).record(for: photo))
    }
}
