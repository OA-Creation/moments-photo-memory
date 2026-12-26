import XCTest
@testable import MomentsCore

/// What the review of the first filter proved, one case each, and what the
/// second filter promised beyond it. ``SharedPeopleModelTests`` looks for more.
final class SharedPeopleCaseTests: XCTestCase {
    private typealias F = SyncFixtures
    private let guest = "acct-guest", me = SyncValue.string(SyncAccountMap.localAlias)
    private var known: KnownGuests { knowing(unread: []) }
    private func knowing(unread: Set<String>) -> KnownGuests { KnownGuests(ledgers: [.joined("acct-guest"), .joined("acct-y")], ownZone: .readToItsEnd, isFlagOn: true, unread: unread) }

    private func by(_ who: String, _ row: SyncRecord) -> SyncRecord {
        var row = row
        for field in [SyncRecord.makerField(of: row.type), row.type.spec.editorField].compactMap({ $0 }) { row.set(field, who) }
        return row
    }

    private final class Zone {
        let server: InMemorySyncServer, driver: InMemorySyncDriver, visible: ([SyncRecord], Set<String>) -> [SyncRecord], library: InMemorySyncLocalStore
        let folder = SyncFixtures.temporaryFolder()
        private(set) var guestView: GuestZoneView?, partnerView: PartnerZoneView?
        var trips: Set<String> = ["t"]
        init(_ library: InMemorySyncLocalStore, _ list: BroughtByOthers, guests: KnownGuests, guest: String? = nil, server: InMemorySyncServer = .init(), hosts: String? = nil) throws {
            self.library = library; self.server = server
            let state = try SyncStateStore(folder: folder), local: SyncLocalStore
            if let guest {
                let view = GuestZoneView(library: library, side: .owner, currentAccountID: SyncFixtures.ownerAccount, otherAccountID: guest, guests: guests, isOthersTrip: { $0 == hosts }, brought: list)
                view.zoneVersion = { state.base(for: $0) }
                (local, guestView) = (view, view)
                visible = { view.visible($0, sharedTrips: $1) }
            } else {
                let view = PartnerZoneView(library: library, currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount, guests: guests, isOthersTrip: { $0 == hosts }, brought: list)
                view.zoneVersion = { state.base(for: $0) }
                (local, partnerView) = (view, view)
                visible = { view.visible($0, sharedTrips: $1) }
            }
            driver = InMemorySyncDriver(coordinator: SyncCoordinator(accounts: SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: guest ?? SyncFixtures.partnerAccount), state: state, database: .privateDatabase, local: local), server: server)
        }
        deinit { try? FileManager.default.removeItem(at: folder) }
        func reconcile() {
            let seen = visible(library.records.values.sorted { $0.key < $1.key }, trips)
            driver.coordinator.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen, coupleRitualsEnabled: true), memoryChanges: nil)
        }
        func pass(_ at: Double = 10) { driver.fetch(); driver.coordinator.settleDroppedAfterFetch { _ in false }; reconcile(); driver.send(now: SyncFixtures.at(at)) }
        func save(_ row: SyncRecord) {
            let name = SyncRecordName.make(type: row.type, id: row.id)
            _ = server.save(row, recordName: name, systemFields: server.read(name)?.fields)
        }
        func text() -> String {
            SyncRecordType.allCases.flatMap { type in server.records(of: type).map { r in "\(r.key) " + r.fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.canonicalText)" }.joined(separator: " ") } }.joined(separator: "\n")
        }
    }

    /// 1, 3 and 10. A place is no secret, and who named it is: a guest's pin
    /// the owner named, and a name taken over in a merge, go with the owner's
    /// own photo, and say nothing of the guest.
    func testAPlaceOfAGuestGoesOnlyWithMyPhotoAndWithoutTheirName() throws {
        let library = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t")]), list = BroughtByOthers()
        let x = try Zone(library, list, guests: known, guest: guest), y = try Zone(library, list, guests: known, guest: "acct-y"), partner = try Zone(library, list, guests: known)
        x.pass()
        x.save(by(guest, F.place("manual-x", name: "Hideout"))); x.save(by(guest, F.media("theirs", trip: "t", place: "manual-x")))
        for _ in 0..<2 { x.pass(); y.pass(); partner.pass() }
        for zone in [y, partner] { XCTAssertEqual(zone.server.records(of: .place), [], "only the guest's photo is there") }
        var photo = try XCTUnwrap(library.record(for: SyncRecordKey(.mediaItem, "p")))
        photo["placeID"] = .reference("manual-x"); photo["updatedAt"] = .date(F.at(20)); photo["updatedBy"] = me
        library.write(photo)
        library.write(SyncRecord(type: .placeOverride, id: "manual-x:local-me", fields: ["placeID": .reference("manual-x"), "accountID": me, "nameOverride": .string("Hideout"), "updatedAt": .date(F.at(20)), "updatedBy": me]))
        for _ in 0..<2 { x.pass(30); y.pass(30); partner.pass(30) }
        for zone in [y, partner] {
            XCTAssertEqual(zone.server.records(of: .place).map { $0.string("name") }, ["Hideout"])
            XCTAssertFalse(zone.text().contains(guest))
            XCTAssertFalse(zone.text().contains("theirs"))
        }
    }

    /// 2. A new device has read its own zone, and the guest's not yet.
    func testANewDeviceWaitsForTheGuestsZone() throws {
        var trip = F.trip("t")
        trip["splitOverrideDayKeys"] = .string(#"#moments.cover={"coverID":"guestphoto"}"#)
        let day = SyncRecord(type: .collectionMemory, id: "w", fields: ["scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "text": .string("about the guest"),
            "authorAccountID": me, "createdAt": .date(F.at(1)), "sourceNoteID": .reference("note"), "updatedAt": .date(F.at(1))])
        let note = SyncRecord(type: .photoNote, id: "note", fields: ["mediaID": .reference("guestphoto"), "text": .string("n"), "authorAccountID": me, "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1))])
        let all = [trip, F.media("p", trip: "t"), day, note, by(guest, F.media("guestphoto", trip: "t"))]
        // What the own zone holds of it.
        let own = OwnZoneScope(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)).includedKeys(records: all)
        XCTAssertEqual(own, [trip.key, SyncRecordKey(.mediaItem, "p"), day.key])
        let mac = try Zone(InMemorySyncLocalStore(all), BroughtByOthers(), guests: known)
        for _ in 0..<2 { mac.pass() }
        XCTAssertFalse(mac.text().contains("guest"), "the first Mac")
        let phone = InMemorySyncLocalStore(all.filter { own.contains($0.key) })
        // It waits, and the guest zone brings the photo before it opens.
        XCTAssertEqual(knowing(unread: [guest]).waitsFor, .zones(of: [guest]))
        XCTAssertNil(known.waitsFor)
        phone.write(note)
        phone.write(all[4])
        let second = try Zone(phone, BroughtByOthers(), guests: known, server: mac.server)
        for _ in 0..<2 { second.pass() }
        XCTAssertEqual(phone.record(for: trip.key)?.string("splitOverrideDayKeys"), trip.string("splitOverrideDayKeys"), "the cover choice on the second device")
        for line in mac.text().split(separator: "\n") where line.contains("guest") { XCTFail("the second device sent: \(line)") }
    }

    /// 4. The partner's wish, marked visited in a host's chapter: what the partner does to it later.
    func testThePartnersWishVisitedInAHostsChapter() throws {
        for guests in [KnownGuests.none, known] {
            let library = InMemorySyncLocalStore([F.trip("t"), F.trip("h")])
            let partner = try Zone(library, BroughtByOthers(), guests: guests, hosts: "h")
            partner.driver.coordinator.coupleRitualsEnabled = { true }
            var wish = SyncRecord(type: .wishlistPlace, id: "w", fields: ["displayName": .string("Lake"), "proposedByAccountID": .string(F.partnerAccount), "reason": .string("first"), "createdAt": .date(F.t0), "updatedAt": .date(F.at(1)), "updatedBy": .string(F.partnerAccount)])
            partner.save(wish)
            for _ in 0..<2 { partner.pass() }
            var mine = try XCTUnwrap(library.record(for: wish.key), "arrives")
            mine["visitedAt"] = .date(F.at(20)); mine["visitedTripID"] = .reference("h"); mine["updatedAt"] = .date(F.at(20)); mine["updatedBy"] = me
            library.write(mine)
            for _ in 0..<2 { partner.pass(21) }
            XCTAssertNotNil(partner.server.records(of: .wishlistPlace).first?.date("visitedAt"), "visited reaches the partner, guests: \(guests.accountIDs)")
            wish = try XCTUnwrap(partner.server.records(of: .wishlistPlace).first)
            wish["reason"] = .string("edited by the partner"); wish["updatedAt"] = .date(F.at(30)); wish["updatedBy"] = .string(F.partnerAccount)
            partner.save(wish)
            for _ in 0..<2 { partner.pass(31) }
            XCTAssertEqual(library.record(for: wish.key)?.string("reason"), "edited by the partner", "guests: \(guests.accountIDs)")
            partner.server.delete(.wishlistPlace, recordName: SyncRecordName.make(type: .wishlistPlace, id: "w"))
            for _ in 0..<2 { partner.pass(41) }
            XCTAssertNil(library.record(for: wish.key), "taken back by the partner, guests: \(guests.accountIDs)")
        }
    }

    /// 5. The list's file goes away under the running app.
    func testTheListsFileGoesWhileTheAppRuns() throws {
        let folder = F.temporaryFolder(), file = folder.appendingPathComponent(BroughtByOthers.fileName)
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = BroughtByOthers(file: file)
        list.note([SyncRecordKey(.comment, "one")], by: guest)
        try FileManager.default.removeItem(at: file)
        list.note([SyncRecordKey(.comment, "two")], by: guest)
        try list.save()
        let next = BroughtByOthers(file: file)
        XCTAssertTrue(next.isReadable, "the next launch can't read what save() said was written")
        XCTAssertTrue(next.has(SyncRecordKey(.comment, "one")) { $0 == guest })
    }

    /// 6. The same file from a guest and the partner: the guest takes theirs back.
    func testAGuestTakesBackAFileThePartnerHasToo() throws {
        for holds in [false, true] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            library.deletesAlongAsTheAppDoes = true
            let x = try Zone(library, list, guests: known, guest: guest), partner = try Zone(library, list, guests: known)
            if holds {
                x.driver.coordinator.otherZonesHold = { [unowned partner] in partner.driver.coordinator.isInZone($0) }
                partner.driver.coordinator.otherZonesHold = { [unowned x] in x.driver.coordinator.isInZone($0) }
            }
            func settle() { for z in [x, partner] { z.driver.coordinator.settleDroppedAfterFetch { _ in false } } }
            x.pass(); partner.pass()
            x.save(by(guest, F.media("same", trip: "t")))
            x.pass(); partner.pass(); settle()
            partner.save(by(F.partnerAccount, F.media("same", trip: "t")))
            partner.save(by(F.partnerAccount, F.memory("pw", media: "same", text: "partner's words", at: 2)))
            partner.save(by(F.ownerAccount, F.memory("mw", media: "same", text: "my words to the partner, from my phone", at: 2)))
            for _ in 0..<2 { partner.pass(); x.pass(); settle() }
            XCTAssertEqual(library.records.keys.filter { $0.type == .memory }.count, 2)
            XCTAssertFalse(x.text().contains("my words to the partner"), "sent to the guest, holds: \(holds)")
            x.server.delete(.mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "same"))
            for i in 0..<3 {
                x.driver.fetch(); settle(); x.reconcile(); x.driver.send(now: F.at(Double(20 + i)))
                partner.driver.fetch(); partner.reconcile(); partner.driver.send(now: F.at(Double(20 + i))); settle()
            }
            XCTAssertEqual(Set(partner.server.records(of: .memory).map(\.id)), ["pw", "mw"], "in moments-shared, holds: \(holds)")
            XCTAssertEqual(Set(library.records.keys.filter { $0.type == .memory }.map(\.id)), ["pw", "mw"], "here, holds: \(holds)")
            XCTAssertNotNil(library.record(for: SyncRecordKey(.mediaItem, "same")), "the partner's photo here, holds: \(holds)")
            XCTAssertEqual(library.record(for: SyncRecordKey(.mediaItem, "same"))?.string("ownerAccountID"), F.partnerAccount, "holds: \(holds)")
        }
    }

    /// 7. The partner's copy was here first; the partner takes it back, the guest's stays shared.
    func testThePartnerTakesBackAFileTheGuestHasToo() throws {
        for holds in [false, true] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            library.deletesAlongAsTheAppDoes = true
            let x = try Zone(library, list, guests: known, guest: guest), partner = try Zone(library, list, guests: known)
            if holds {
                x.driver.coordinator.otherZonesHold = { [unowned partner] in partner.driver.coordinator.isInZone($0) }
                partner.driver.coordinator.otherZonesHold = { [unowned x] in x.driver.coordinator.isInZone($0) }
            }
            func settle() { for z in [x, partner] { z.driver.coordinator.settleDroppedAfterFetch { _ in false } } }
            x.pass(); partner.pass()
            partner.save(by(F.partnerAccount, F.media("same", trip: "t")))
            partner.pass(); x.pass(); settle()
            x.save(by(guest, F.media("same", trip: "t")))
            x.save(by(guest, F.memory("gw", media: "same", text: "guest's words", at: 2)))
            for _ in 0..<2 { partner.pass(); x.pass(); settle() }
            partner.server.delete(.mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "same"))
            for i in 0..<3 { partner.pass(Double(20 + i)); settle(); x.pass(Double(20 + i)); settle() }
            XCTAssertEqual(library.record(for: SyncRecordKey(.mediaItem, "same"))?.string("ownerAccountID"), guest, "the guest's photo here, holds: \(holds)")
            XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "gw")), "the guest's words here, holds: \(holds)")
        }
    }

    /// 8. The two people answer each other more than 64 times under one photo.
    func testALongTalkOfTheTwoStillGoes() throws {
        for guests in [KnownGuests.none, known] {
            var rows = [F.trip("t"), F.media("p", trip: "t"), F.memory("m", media: "p", text: "x", at: 1)]
            for i in 0..<70 { rows.append(F.comment("c\(100 + i)", memory: "m", parent: i == 0 ? nil : "c\(99 + i)", text: "n\(i)", author: i % 2 == 0 ? SyncAccountMap.localAlias : F.partnerAccount, at: Double(i))) }
            let library = InMemorySyncLocalStore(rows), partner = try Zone(library, BroughtByOthers(), guests: guests)
            for row in rows where row.string("authorAccountID") == F.partnerAccount { partner.save(row) }
            for _ in 0..<3 { partner.pass() }
            XCTAssertEqual(partner.server.records(of: .comment).count, 70, "moments-shared, guests: \(guests.accountIDs.count)")
        }
    }

    /// 9. A name of one's own the partner already knows, that a guest gives a place too.
    func testANameThePartnerKnowsStillGoesOnceAGuestUsesIt() throws {
        for guests in [KnownGuests.none, known] {
            let library = InMemorySyncLocalStore([F.trip("t"), F.place("own", name: "Spot 1"), F.media("p", trip: "t", place: "own"),
                SyncRecord(type: .placeOverride, id: "own:local-me", fields: ["placeID": .reference("own"), "accountID": me, "nameOverride": .string("Paris"), "updatedAt": .date(F.at(1)), "updatedBy": me]),
                SyncRecord(type: .photoNote, id: "s", fields: ["mediaID": .reference("p"), "text": .string("n"), "authorAccountID": me, "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1))])])
            let list = BroughtByOthers(), partner = try Zone(library, list, guests: guests)
            partner.pass()
            XCTAssertTrue(partner.text().contains("nameOverride=s:Paris"))
            library.write(by(guest, F.place("g", name: "Paris")))
            library.write(SyncRecord(type: .placeNote, id: "n", fields: ["placeKey": .string("paris"), "placeName": .string("Paris"), "text": .string("mine"), "authorAccountID": me, "sourceNoteID": .reference("s"), "updatedAt": .date(F.at(9))]))
            for _ in 0..<2 { partner.pass(20) }
            XCTAssertEqual(partner.server.records(of: .placeNote).count, 1, "guests: \(guests.accountIDs.count)")
        }
    }

    /// 11. As 2, whether the cover choice survives on a new device, and in the own zone.
    func testTheCoverChoiceOnANewDevice() throws {
        for (name, guests, guestsReadFirst) in [("nobody else", KnownGuests.none, false), ("guest zone read first", known, true)] {
            var trip = F.trip("t")
            trip["splitOverrideDayKeys"] = .string(#"#moments.cover={"coverID":"guestphoto"}"#)
            let photo = by(guest, F.media("guestphoto", trip: "t")), accounts = SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount)
            let mac = try Zone(InMemorySyncLocalStore([trip, F.media("p", trip: "t"), photo]), BroughtByOthers(), guests: guests)
            for _ in 0..<2 { mac.pass() }
            let ownRows = [trip, F.media("p", trip: "t")]
            let phone = InMemorySyncLocalStore(ownRows + (guestsReadFirst ? [photo] : []))
            let second = try Zone(phone, BroughtByOthers(), guests: guests, server: mac.server)
            second.driver.coordinator.ownZoneVersion = { key in ownRows.first { $0.key == key } }
            _ = accounts
            for _ in 0..<2 { second.pass() }
            XCTAssertEqual(phone.record(for: trip.key)?.string("splitOverrideDayKeys"), trip.string("splitOverrideDayKeys"), name)
        }
    }

    // MARK: Beyond the review

    /// The other way round from 2: words about the partner's photo do not go
    /// to a guest while `moments-shared` was not read here.
    func testAGuestGetsNothingNewBeforeThePartnersZoneWasRead() throws {
        let day = SyncRecord(type: .collectionMemory, id: "w", fields: ["scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "text": .string("about the partner"),
            "authorAccountID": me, "createdAt": .date(F.at(1)), "sourceNoteID": .reference("note"), "updatedAt": .date(F.at(1))])
        let note = SyncRecord(type: .photoNote, id: "note", fields: ["mediaID": .reference("q"), "text": .string("n"), "authorAccountID": me, "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1))])
        let photo = F.media("p", trip: "t"), library = InMemorySyncLocalStore([F.trip("t"), photo, day])
        let x = try Zone(library, BroughtByOthers(), guests: known, guest: guest)
        x.guestView?.guests = KnownGuests(ledgers: [.joined(guest)], hosts: [], ownZone: .readToItsEnd, isFlagOn: true, isListRead: true, unread: [], isPartnersZoneUnread: true)
        for _ in 0..<2 { x.pass() }
        XCTAssertEqual(x.text(), "")
        // It was read: the note and its photo came.
        library.write(note); library.write(by(F.partnerAccount, F.media("q", trip: "t")))
        x.guestView?.guests = known
        for _ in 0..<2 { x.pass(20) }
        XCTAssertEqual(Set(x.server.records(of: .mediaItem).map(\.id)), ["p"])
        XCTAssertEqual(x.server.records(of: .collectionMemory), [])
        // Held back again, what leaves the chapter and what is deleted still go.
        x.guestView?.guests = knowing(unread: ["acct-y"])
        library.write(F.media("new", trip: "t"))
        var moved = photo
        moved["tripID"] = .reference("private"); moved["updatedAt"] = .date(F.at(30))
        library.write(moved)
        for _ in 0..<2 { x.pass(30) }
        XCTAssertEqual(x.server.records(of: .mediaItem), [], "one left, the new one waits")
    }

    /// Words of mine that a held-back zone has are known to be there, so
    /// deleting them still takes them out.
    func testWhatAHeldBackZoneHasCanStillBeDeleted() throws {
        let words = by(SyncAccountMap.localAlias, F.memory("m", media: "p", text: "mine", at: 1))
        let library = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t"), words]), list = BroughtByOthers()
        let first = try Zone(library, list, guests: known, guest: guest)
        for _ in 0..<2 { first.pass() }
        XCTAssertEqual(first.server.records(of: .memory).count, 1)
        let anew = try Zone(library, list, guests: known, guest: guest, server: first.server)
        anew.guestView?.guests = knowing(unread: ["acct-y"])
        anew.pass()
        library.remove(words.key)
        for _ in 0..<2 { anew.pass(20) }
        XCTAssertEqual(anew.server.records(of: .memory), [])
    }

    /// No two zones wait for each other, on any of three devices, also when
    /// one zone can never be read. What waits says for whom; the rest goes on.
    func testNoTwoZonesWaitForEachOther() throws {
        let people = [F.partnerAccount, guest, "acct-y"]
        for never in [String?.none] + people.map(Optional.some) {
            for device in 0..<3 {
                var read = Set<String>()
                func now() -> KnownGuests {
                    KnownGuests(ledgers: [.joined(guest), .joined("acct-y")], hosts: [], ownZone: .readToItsEnd, isFlagOn: true, isListRead: true,
                                unread: Set(people.dropFirst()).subtracting(read), isPartnersZoneUnread: !read.contains(F.partnerAccount))
                }
                // Every zone is read whatever the others do, in any order.
                for step in 0..<people.count {
                    let person = people[(step + device) % people.count]
                    if person != never { read.insert(person) }
                }
                let guests = now()
                XCTAssertEqual(guests.waitsFor, never.flatMap { $0 == F.partnerAccount ? nil : .zones(of: [$0]) }, "\(never ?? "-")")
                for person in people.dropFirst() {
                    // The zone nobody can read is not held back by itself.
                    XCTAssertEqual(guests.holdsBack(from: person), never != nil && never != person, "\(person), \(never ?? "-") can't be read")
                }
            }
        }
    }

    /// A zone was read once: that outlives a relaunch, and not a restore.
    func testThatAZoneWasReadOnceIsRemembered() throws {
        let root = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = SyncStateStore.engineFolder(accountFolder: SyncStateStore.accountFolder(root: root, accountID: F.ownerAccount), role: .owner)
        let state = try SyncStateStore(folder: folder)
        XCTAssertFalse(state.wasReadToItsEnd)
        try state.noteReadToItsEnd()
        XCTAssertTrue(try SyncStateStore(folder: folder).wasReadToItsEnd)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(1))
        XCTAssertFalse(try SyncStateStore(folder: folder).wasReadToItsEnd)
    }

    /// The guest's share is over, not taken back photo by photo: their copy
    /// steps in for nothing any more.
    func testACopyOfAnEndedShareDoesNotStepIn() throws {
        for isOver in [false, true] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            let partner = try Zone(library, list, guests: known)
            var x: Zone? = try Zone(library, list, guests: known, guest: guest)
            partner.save(by(F.partnerAccount, F.media("same", trip: "t")))
            for _ in 0..<2 { partner.pass(); x?.pass() }
            x?.save(by(guest, F.media("same", trip: "t")))
            for _ in 0..<2 { partner.pass(); x?.pass() }
            // Nothing sees that zone any more.
            if isOver { x = nil }
            partner.server.delete(.mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "same"))
            partner.pass(20)
            XCTAssertEqual(library.record(for: SyncRecordKey(.mediaItem, "same"))?.string("ownerAccountID"), isOver ? nil : guest)
        }
    }

    /// A device begun anew gets words from `moments-shared` whose photo the
    /// partner took back since. The next person to bring that file does not
    /// get them. Nor does it go by this person's own copy, until the own zone
    /// says that they were written on it.
    func testWordsWithoutTheirPhotoWaitForTheirMark() throws {
        for (isMine, isMarked) in [(false, false), (true, false), (true, true)] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            let x = try Zone(library, list, guests: known, guest: guest), partner = try Zone(library, list, guests: known)
            partner.save(by(F.ownerAccount, F.memory("m", media: "f", text: "mine", at: 1)))
            partner.pass()
            if isMine { library.write(F.media("f", trip: "t")) } else { x.save(by(guest, F.media("f", trip: "t"))) }
            if isMarked { list.arrived(F.memory("m", media: "f", text: "mine", at: 1), mark: #"{"on":[]}"#, from: .ownZone(format: 2), here: nil) }
            for _ in 0..<2 { x.pass() }
            XCTAssertNotNil(library.record(for: SyncRecordKey(.memory, "m")))
            XCTAssertEqual(x.server.records(of: .memory).count, isMarked ? 1 : 0)
        }
    }

    /// What this person wrote about a chapter from a note on a photo of
    /// theirs goes on to the partner, also once that photo is gone. No guest gets such a text.
    func testWordsFromANoteOnMyOwnDeletedPhotoStillGo() throws {
        let note = SyncRecord(type: .photoNote, id: "note", fields: ["mediaID": .reference("p"), "text": .string("n"), "authorAccountID": me, "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1))])
        let words = SyncRecord(type: .collectionMemory, id: "w", fields: ["scopeRaw": .string("trip"), "scopeKey": .string("t"), "text": .string("a good day"),
            "authorAccountID": me, "createdAt": .date(F.at(1)), "sourceNoteID": .reference("note"), "updatedAt": .date(F.at(1))])
        for person in [nil, guest] {
            let library = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "private"), note, words]), list = BroughtByOthers()
            _ = list.look(Array(library.records.values), me: F.ownerAccount)
            library.remove(SyncRecordKey(.mediaItem, "p"))
            let zone = try Zone(library, list, guests: known, guest: person)
            for _ in 0..<2 { zone.pass() }
            XCTAssertEqual(zone.server.records(of: .collectionMemory).count, person == nil ? 1 : 0, person ?? "the partner")
        }
    }

    /// Every type and every field the schema has, now and later: what a
    /// guest made does not go, and their account goes with nothing.
    func testNoTypeAndNoFieldNamesAGuest() throws {
        let secret = "words of the guest"
        for type in SyncRecordType.allCases where type.spaces.contains(.shared) {
            func row(by who: String, on photo: String) -> SyncRecord {
                var row = SyncRecord(type: type, id: "row", fields: [:])
                for field in type.spec.fields {
                    switch field.kind {
                    case .string: row[field.name] = .string(field.isAccount ? guest : secret)
                    case .date: row[field.name] = .date(F.at(1))
                    case .reference: row[field.name] = .reference(field.target == .mediaItem ? photo : field.target == .trip ? "t" : "none")
                    default: break
                    }
                }
                for field in [SyncRecord.makerField(of: type), type.spec.editorField].compactMap({ $0 }) { row.set(field, who) }
                if type == .collectionMemory { row["scopeRaw"] = .string("trip"); row["scopeKey"] = .string("t") }
                return row
            }
            let rows = [F.trip("t"), F.media("p", trip: "t"), by(guest, F.media("theirs", trip: "t"))]
            func shown(_ row: SyncRecord) throws -> [(String, SyncRecord?)] {
                try [("the partner", nil), ("the other guest", "acct-y")].map { name, person in
                    let zone = try Zone(InMemorySyncLocalStore(rows + [row]), BroughtByOthers(), guests: known, guest: person)
                    return (name, zone.visible(rows + [row], ["t"]).first { $0.key == row.key })
                }
            }
            // A chapter is always this person's; a place is no secret.
            if type != .trip, type != .place, SyncRecord.makerField(of: type) != nil || type.spec.references.contains(where: { $0.target == .mediaItem }) {
                for (name, seen) in try shown(row(by: guest, on: "theirs")) { XCTAssertNil(seen, "\(type) of the guest for \(name)") }
            }
            for (name, seen) in try shown(row(by: SyncAccountMap.localAlias, on: "p")) {
                XCTAssertFalse(seen?.fields.values.contains { $0.stringValue == guest } == true, "\(type) for \(name)")
            }
        }
    }

    /// The partner's copy of a file leaves with its chapter. This person's
    /// own copy of it, in a chapter nobody has, does not go with it.
    func testMyOwnCopyStaysWhenThePartnersLeavesWithItsChapter() throws {
        let library = InMemorySyncLocalStore([F.trip("t"), F.trip("private"), by(guest, F.media("same", trip: "h"))]), list = BroughtByOthers()
        let partner = try Zone(library, list, guests: known)
        partner.save(by(F.partnerAccount, F.media("same", trip: "t")))
        for _ in 0..<2 { partner.pass() }
        // The own zone brings it from the other device.
        let own = F.media("same", trip: "private")
        library.write(own)
        partner.trips = []
        for _ in 0..<2 { partner.pass(20) }
        XCTAssertEqual(library.record(for: own.key), own)
    }

    /// Two people's copies of one file go: the partner's with its chapter,
    /// which the zone holds a while longer, and then the guest's.
    func testNoCopyStaysWhenBothPeopleTookTheirsOut() throws {
        let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
        let x = try Zone(library, list, guests: known, guest: guest), partner = try Zone(library, list, guests: known)
        x.driver.coordinator.otherZonesHold = { [unowned partner] in partner.driver.coordinator.isInZone($0) }
        x.save(by(guest, F.media("same", trip: "t")))
        x.pass()
        partner.save(by(F.partnerAccount, F.media("same", trip: "t")))
        for _ in 0..<2 { partner.pass(); x.pass() }
        partner.trips = []
        partner.reconcile()
        x.server.delete(.mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "same"))
        x.pass(20)
        x.driver.coordinator.settleDroppedAfterFetch { _ in false }
        XCTAssertNil(library.record(for: SyncRecordKey(.mediaItem, "same")))
    }

    /// Words follow the copy they were written on, also once that copy is
    /// gone and somebody else's is here.
    func testWordsStayWithTheCopyTheyWereWrittenOn() throws {
        let words = by(SyncAccountMap.localAlias, F.memory("m", media: "same", text: "to the partner", at: 1))
        let library = InMemorySyncLocalStore([F.trip("t"), by(F.partnerAccount, F.media("same", trip: "t")), words]), list = BroughtByOthers()
        let x = try Zone(library, list, guests: known, guest: guest)
        for _ in 0..<2 { x.pass() }
        library.remove(SyncRecordKey(.mediaItem, "same"))
        x.save(by(guest, F.media("same", trip: "t")))
        for _ in 0..<2 { x.pass(20) }
        XCTAssertEqual(library.record(for: SyncRecordKey(.mediaItem, "same"))?.string("ownerAccountID"), guest)
        XCTAssertEqual(x.server.records(of: .memory), [])
        // And they are still the partner's to read.
        let partner = try Zone(library, list, guests: known)
        partner.save(by(F.partnerAccount, F.media("same", trip: "t"))); partner.save(by(F.ownerAccount, words))
        partner.pass(30)
        var edited = words
        edited["text"] = .string("edited"); edited["updatedAt"] = .date(F.at(40))
        library.write(edited)
        for _ in 0..<2 { partner.pass(40) }
        XCTAssertEqual(partner.server.records(of: .memory).first?.string("text"), "edited")
    }

    /// Two apps have the same place, and each as named by the other: neither
    /// sends it again.
    func testTwoAppsDoNotSwapTheNamesOfAPlaceForever() throws {
        let server = InMemorySyncServer()
        let mine = InMemorySyncLocalStore([F.trip("t"), F.media("p", trip: "t", place: "here"), by(SyncAccountMap.localAlias, F.place("here", name: "Cafe"))])
        let x = try Zone(mine, BroughtByOthers(), guests: known, guest: guest, server: server)
        for _ in 0..<2 { x.pass() }
        mine.write(by(guest, F.place("here", name: "Bar")))
        x.pass(20)
        let token = server.latestToken
        for _ in 0..<3 { x.pass(30) }
        XCTAssertEqual(server.latestToken, token)
        XCTAssertEqual(server.records(of: .place).map { $0.string("name") }, ["Cafe"])
    }

    /// Two devices of this person don't agree whose copy of a file is here,
    /// so whether a guest may see it named as the cover. They don't take turns.
    func testTwoDevicesDoNotSwapTheCoverForever() throws {
        var trip = F.trip("t")
        trip["splitOverrideDayKeys"] = .string(##"#moments.cover={"coverID":"same"}"##)
        let server = InMemorySyncServer()
        let devices = try [F.media("same", trip: "t"), by(F.partnerAccount, F.media("same", trip: "private"))].map {
            try Zone(InMemorySyncLocalStore([trip, $0]), BroughtByOthers(), guests: known, guest: guest, server: server)
        }
        for _ in 0..<2 { for device in devices { device.pass() } }
        // The second one forgets that the photo is in the zone.
        devices[1].driver.coordinator.fetchedDeletion(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "same"))
        for _ in 0..<2 { for device in devices { device.pass(20) } }
        let token = server.latestToken
        for _ in 0..<2 { for device in devices { device.pass(30) } }
        XCTAssertEqual(server.latestToken, token)
    }

    /// The cover this person chose is a photo of the partner's that left with
    /// its chapter. The chapter comes back, and the choice is still theirs.
    func testACoverChoiceOfThePartnersPhotoOutlivesThePhoto() throws {
        var trip = F.trip("t")
        trip["splitOverrideDayKeys"] = .string(##"#moments.cover={"coverID":"theirs"}"##)
        let photo = by(F.partnerAccount, F.media("theirs", trip: "t")), library = InMemorySyncLocalStore([trip, photo]), list = BroughtByOthers()
        _ = list.look([trip, photo], me: F.ownerAccount)
        library.remove(photo.key)
        let partner = try Zone(library, list, guests: known)
        for _ in 0..<2 { partner.pass() }
        XCTAssertEqual(partner.server.records(of: .trip).first?.string("splitOverrideDayKeys"), trip.string("splitOverrideDayKeys"))
    }

    /// A date that belongs to a host's chapter: it goes, the chapter's name
    /// tag does not, also while no record of that chapter is here.
    func testADateGoesWithoutTheHostsChapterItNames() throws {
        let day = SyncRecord(type: .milestoneDate, id: "d", fields: ["title": .string("trip day"), "createdByAccountID": me, "linkedTripID": .reference("h"), "updatedAt": .date(F.at(1))])
        let library = InMemorySyncLocalStore([day]), partner = try Zone(library, BroughtByOthers(), guests: known, hosts: "h")
        partner.driver.coordinator.coupleRitualsEnabled = { true }
        for _ in 0..<2 { partner.pass() }
        let sent = partner.server.records(of: .milestoneDate)
        XCTAssertEqual(sent.map { $0.string("title") }, ["trip day"])
        XCTAssertFalse(partner.text().contains("r:h"))
        XCTAssertEqual(library.record(for: day.key), day)
    }

    /// Words on my photo in a host's chapter stay when they leave
    /// `moments-shared`, and go when another device of mine deleted them.
    func testWordsOnMyPhotoInAHostsChapterGoOnlyWhenIDeletedThem() throws {
        for isDeleted in [false, true] {
            let words = by(SyncAccountMap.localAlias, F.memory("m", media: "p", text: "mine", at: 1))
            let library = InMemorySyncLocalStore([F.trip("t"), F.trip("h"), F.media("p", trip: "t"), words])
            let partner = try Zone(library, BroughtByOthers(), guests: known, hosts: "h")
            for _ in 0..<2 { partner.pass() }
            library.write(F.media("p", trip: "h"))
            partner.partnerView?.ownZoneDropped = { isDeleted && $0 == words.key }
            partner.server.delete(.memory, recordName: SyncRecordName.make(type: .memory, id: "m"))
            partner.driver.fetch()
            XCTAssertEqual(library.record(for: words.key) == nil, isDeleted)
        }
    }
}
