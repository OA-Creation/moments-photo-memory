import XCTest
@testable import MomentsCore

/// What the review of the first shape of this filter proved, each as it was
/// found. ``SharedPeopleModelTests`` finds the same with random days.
final class SharedPeopleReviewTests: XCTestCase {
    typealias F = SyncFixtures
    static let guest = "acct-guest", y = "acct-y"
    let guest = "acct-guest", me = SyncValue.string(SyncAccountMap.localAlias)
    static func knowing(_ unread: Set<String> = [], isListRead: Bool = true) -> KnownGuests { KnownGuests(ledgers: [.joined(guest), .joined(y)], ownZone: .readToItsEnd, isFlagOn: true, isListRead: isListRead, unread: unread) }
    func by(_ who: String, _ row: SyncRecord) -> SyncRecord {
        var row = row
        for field in [SyncRecord.makerField(of: row.type), row.type.spec.editorField].compactMap({ $0 }) { row.set(field, who) }
        return row
    }

    final class Zone {
        let server: InMemorySyncServer, library: InMemorySyncLocalStore, folder = SyncFixtures.temporaryFolder(), guest: String?, hosts: String?
        var driver: InMemorySyncDriver!, guests: KnownGuests, list: BroughtByOthers
        var guestView: GuestZoneView?, partnerView: PartnerZoneView?
        var trips: Set<String> = ["t"]
        /// `guest` nil: today's partner.
        init(_ library: InMemorySyncLocalStore, _ list: BroughtByOthers, guests: KnownGuests, guest: String? = nil, server: InMemorySyncServer = .init(), hosts: String? = nil) throws {
            (self.library, self.server, self.guest, self.guests, self.list, self.hosts) = (library, server, guest, guests, list, hosts)
            library.deletesAlongAsTheAppDoes = true
            try open()
        }
        func open(token: Int = 0) throws {
            let state = try SyncStateStore(folder: folder), local: SyncLocalStore, hosts = hosts
            if let guest {
                let view = try GuestZoneView(library: library, side: .owner, currentAccountID: SyncFixtures.ownerAccount, otherAccountID: guest, guests: guests, isOthersTrip: { $0 == hosts }, brought: list, everything: { [library] in Array(library.records.values) })
                (local, guestView) = (view, view)
            } else {
                let view = try PartnerZoneView(library: library, currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount, guests: guests, isOthersTrip: { $0 == hosts }, brought: list, everything: { [library] in Array(library.records.values) })
                (local, partnerView) = (view, view)
            }
            driver = InMemorySyncDriver(coordinator: SyncCoordinator(accounts: SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: guest ?? SyncFixtures.partnerAccount), state: state, database: .privateDatabase, local: local), server: server, token: token)
        }
        func relaunch() throws { let token = driver.token; try driver.coordinator.flush(force: true); (driver, guestView, partnerView) = (nil, nil, nil); try open(token: token) }
        deinit { try? FileManager.default.removeItem(at: folder) }
        func reconcile() {
            let rows = library.records.values.sorted { $0.key < $1.key }
            let seen = guestView?.visible(rows, sharedTrips: trips) ?? partnerView!.visible(rows, sharedTrips: trips)
            driver.coordinator.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen, coupleRitualsEnabled: true), memoryChanges: nil)
        }
        func pass(_ at: Double = 10) { driver.fetch(); driver.coordinator.settleDroppedAfterFetch { _ in false }; reconcile(); driver.send(now: SyncFixtures.at(at)) }
        func save(_ row: SyncRecord) { let name = SyncRecordName.make(type: row.type, id: row.id); _ = server.save(row, recordName: name, systemFields: server.read(name)?.fields) }
        func delete(_ type: SyncRecordType, _ id: String) { server.delete(type, recordName: SyncRecordName.make(type: type, id: id)) }
        func texts() -> [String] { server.records(of: .memory).compactMap { $0.string("text") }.sorted() }
    }
    func texts(_ l: InMemorySyncLocalStore) -> [String] { l.records.values.filter { $0.type == .memory || $0.type == .memoryRevision }.map { "\($0.type):\($0.string("text") ?? "")" }.sorted() }
    func owner(_ l: InMemorySyncLocalStore, _ id: String) -> String { l.record(for: SyncRecordKey(.mediaItem, id)).map { $0.string("ownerAccountID") ?? "me" } ?? "GONE" }

    /// Held back, my unsent edit meets one of my other device.
    func testHeldBackEditMeetsOtherDevice() throws {
        for (label, person, guests) in [("partner alone", nil, KnownGuests.none), ("guest, open", guest, Self.knowing()), ("guest, held back", guest, Self.knowing([Self.y]))] {
            for deletes in [false, true] {
                let other = person ?? F.partnerAccount
                let library = InMemorySyncLocalStore([F.trip("t")]), z = try Zone(library, BroughtByOthers(), guests: person == nil ? .none : Self.knowing(), guest: person)
                z.save(by(other, F.media("f", trip: "t")))
                z.save(by(F.ownerAccount, F.memory("m", media: "f", text: "first", at: 1)))
                for _ in 0..<2 { z.pass() }
                z.guests = guests; z.guestView?.guests = guests
                for _ in 0..<2 { z.pass() }
                var mine = try XCTUnwrap(library.record(for: SyncRecordKey(.memory, "m")))
                mine["text"] = .string("LATER EDIT HERE"); mine["updatedAt"] = .date(F.at(30))
                library.write(mine)
                z.reconcile() // edits settled
                if deletes { z.delete(.memory, "m") } else {
                    var theirs = by(F.ownerAccount, F.memory("m", media: "f", text: "from my phone", at: 1)); theirs["updatedAt"] = .date(F.at(25))
                    z.save(theirs)
                }
                z.pass(40)
                z.guests = Self.knowing(); if person != nil { z.guestView?.guests = z.guests }
                for _ in 0..<2 { z.pass(50) }
                XCTAssertEqual(texts(library), deletes ? ["memoryRevision:LATER EDIT HERE"] : ["memory:LATER EDIT HERE", "memoryRevision:from my phone"], label)
                XCTAssertEqual(z.texts(), deletes ? [] : ["LATER EDIT HERE"], label)
            }
        }
    }

    /// T2/T3. The list can't be read at a launch.
    func testUnreadableListLeaksWordsToTheGuest() throws {
        for broken in [false, true] {
            let folder = F.temporaryFolder(), file = folder.appendingPathComponent(BroughtByOthers.fileName)
            defer { try? FileManager.default.removeItem(at: folder) }
            let list = BroughtByOthers(file: file), library = InMemorySyncLocalStore([F.trip("t")])
            let p = try Zone(library, list, guests: Self.knowing()), x = try Zone(library, list, guests: Self.knowing(), guest: guest)
            p.save(by(F.partnerAccount, F.media("f", trip: "t")))
            for _ in 0..<2 { p.pass(); x.pass() }
            library.write(F.memory("m", media: "f", text: "for the partner only", at: 2))
            for _ in 0..<2 { p.pass(); x.pass() }
            x.save(by(guest, F.media("f", trip: "t")))
            for _ in 0..<2 { p.pass(); x.pass() }
            p.delete(.mediaItem, "f")
            for _ in 0..<2 { p.pass(20); x.pass(20) }
            XCTAssertEqual(owner(library, "f"), guest)
            XCTAssertEqual(texts(library), ["memory:for the partner only"])
            let good = try Data(contentsOf: file)
            if broken { try (good + Data("garbage\n".utf8)).write(to: file) }
            x.list = BroughtByOthers(file: file)
            x.guests = Self.knowing(isListRead: x.list.isReadable)
            if broken {
                XCTAssertThrowsError(try x.relaunch(), "no guest zone runs")
                try good.write(to: file)
            }
            if x.driver == nil { try x.open() } else { try x.relaunch() }
            for _ in 0..<2 { x.pass(30) }
            XCTAssertEqual(x.texts(), [])
        }
    }
    /// The guest takes theirs back meanwhile, and the partner's photo stays.
    func testNothingIsLostAfterTheListWasUnreadable() throws {
        let folder = F.temporaryFolder(), file = folder.appendingPathComponent(BroughtByOthers.fileName)
        defer { try? FileManager.default.removeItem(at: folder) }
        var list = BroughtByOthers(file: file)
        let library = InMemorySyncLocalStore([F.trip("t")])
        let x = try Zone(library, list, guests: Self.knowing(), guest: guest), p = try Zone(library, list, guests: Self.knowing())
        x.save(by(guest, F.media("f", trip: "t")))
        for _ in 0..<2 { x.pass(); p.pass() }
        p.save(by(F.partnerAccount, F.media("f", trip: "t")))
        p.save(by(F.partnerAccount, F.memory("pw", media: "f", text: "partner's words", at: 2)))
        p.save(by(F.ownerAccount, F.memory("m", media: "f", text: "mine to the partner", at: 2)))
        for _ in 0..<2 { x.pass(); p.pass() }
        let good = try Data(contentsOf: file), token = x.driver.token
        try (good + Data("garbage\n".utf8)).write(to: file)
        list = BroughtByOthers(file: file)
        (x.list, x.guests) = (list, Self.knowing(isListRead: list.isReadable))
        XCTAssertThrowsError(try x.relaunch())
        x.delete(.mediaItem, "f")
        try good.write(to: file)
        try x.open(token: token)
        for z in [p] { z.list = list; try z.relaunch() }
        for _ in 0..<3 { x.pass(30); p.pass(30) }
        XCTAssertEqual(owner(library, "f"), F.partnerAccount)
        XCTAssertEqual(texts(library), ["memory:mine to the partner", "memory:partner's words"])
    }

    /// T4. The chapter leaves the guest's share and is back before their device acted; then the partner takes theirs back.
    func testSharedAgainThenPartnerTakesBack() throws {
        for toggles in [false, true] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            let p = try Zone(library, list, guests: Self.knowing()), x = try Zone(library, list, guests: Self.knowing(), guest: guest)
            p.save(by(F.partnerAccount, F.media("f", trip: "t")))
            for _ in 0..<2 { p.pass(); x.pass() }
            x.save(by(guest, F.media("f", trip: "t"))); x.save(by(guest, F.memory("gw", media: "f", text: "guest's words", at: 2)))
            x.save(by(F.ownerAccount, F.memory("m", media: "f", text: "mine to the guest", at: 2)))
            for _ in 0..<2 { p.pass(); x.pass() }
            if toggles { x.trips = []; x.reconcile(); x.trips = ["t"]; for _ in 0..<2 { x.pass(20) } }
            p.delete(.mediaItem, "f")
            for _ in 0..<3 { p.pass(30); x.pass(30) }
            XCTAssertEqual(owner(library, "f"), guest)
            XCTAssertEqual(texts(library), ["memory:guest's words", "memory:mine to the guest"])
        }
    }

    /// T5. I deleted my words elsewhere; the app closes after the fetch.
    func testDeletedWordsComeBackWhenClosedAfterFetch() throws {
        for (label, closes, both) in [("one copy, closed", true, false), ("two copies", false, true), ("two copies, closed", true, true)] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            let p = try Zone(library, list, guests: Self.knowing()), x = try Zone(library, list, guests: Self.knowing(), guest: guest)
            if both { p.save(by(F.partnerAccount, F.media("f", trip: "t"))) }
            for _ in 0..<2 { p.pass(); x.pass() }
            x.save(by(guest, F.media("f", trip: "t")))
            x.save(by(F.ownerAccount, F.memory("m", media: "f", text: "deleted by me", at: 2)))
            for _ in 0..<2 { p.pass(); x.pass() }
            x.delete(.memory, "m")
            x.driver.fetch()
            if closes { try x.relaunch() }
            for _ in 0..<3 { x.pass(30); p.pass(30) }
            XCTAssertEqual(texts(library), [], label)
            XCTAssertEqual(x.texts(), [], label)
        }
    }

    /// T6. An edit here that was not sent, and my other device deleted the words.
    func testUnsentEditOfDeletedWords() throws {
        for both in [false, true] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            let p = try Zone(library, list, guests: Self.knowing()), x = try Zone(library, list, guests: Self.knowing(), guest: guest)
            if both { p.save(by(F.partnerAccount, F.media("f", trip: "t"))) }
            for _ in 0..<2 { p.pass(); x.pass() }
            x.save(by(guest, F.media("f", trip: "t")))
            x.save(by(F.ownerAccount, F.memory("m", media: "f", text: "first", at: 2)))
            for _ in 0..<2 { p.pass(); x.pass() }
            var mine = try XCTUnwrap(library.record(for: SyncRecordKey(.memory, "m")))
            mine["text"] = .string("EDITED OFFLINE"); mine["updatedAt"] = .date(F.at(30)); library.write(mine)
            x.reconcile()
            x.delete(.memory, "m")
            for _ in 0..<3 { x.pass(40); p.pass(40) }
            XCTAssertEqual(texts(library), ["memoryRevision:EDITED OFFLINE"], "two copies \(both)")
        }
    }

    /// Until every open zone was read since the launch, nobody can say that
    /// nobody else has a photo: it stays, and my words on it.
    func testNothingGoesBeforeEveryZoneWasRead() throws {
        for guestHasIt in [false, true] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            let p = try Zone(library, list, guests: Self.knowing()), x = try Zone(library, list, guests: Self.knowing(), guest: guest)
            p.save(by(F.partnerAccount, F.media("f", trip: "t")))
            p.save(by(F.ownerAccount, F.memory("m", media: "f", text: "mine to the partner", at: 2)))
            for _ in 0..<2 { p.pass(); x.pass() }
            // The guest shared it while the app was closed.
            if guestHasIt { x.save(by(guest, F.media("f", trip: "t"))) }
            try p.relaunch(); try x.relaunch()
            p.delete(.memory, "m"); p.delete(.mediaItem, "f")
            p.pass(20)
            XCTAssertEqual(owner(library, "f"), F.partnerAccount)
            XCTAssertEqual(texts(library), ["memory:mine to the partner"])
            for _ in 0..<2 { x.pass(30); p.pass(30) }
            XCTAssertEqual(owner(library, "f"), guestHasIt ? guest : "GONE")
            XCTAssertEqual(texts(library), guestHasIt ? ["memory:mine to the partner"] : [])
            XCTAssertEqual(x.texts(), [], "the guest never gets them")
        }
    }

    /// The partner takes the photo back and shares it again, or moves it, and
    /// that comes in the same read as words of mine that left the zone.
    func testWordsGoneInTheReadThatReplacesOrMovesTheirPhoto() throws {
        for isReplaced in [false, true] {
            let library = InMemorySyncLocalStore([F.trip("t"), F.trip("t2")]), list = BroughtByOthers()
            let p = try Zone(library, list, guests: Self.knowing()), x = try Zone(library, list, guests: Self.knowing(), guest: guest)
            p.save(by(F.partnerAccount, F.media("f", trip: "t")))
            p.save(by(F.ownerAccount, F.memory("m", media: "f", text: "mine to the partner", at: 2)))
            for _ in 0..<2 { p.pass(); x.pass() }
            x.save(by(guest, F.media("f", trip: "t")))
            for _ in 0..<2 { p.pass(); x.pass() }
            (p.trips, x.trips) = (["t", "t2"], ["t", "t2"])
            p.delete(.memory, "m")
            if isReplaced { p.delete(.mediaItem, "f") }
            p.save(by(F.partnerAccount, F.media("f", trip: isReplaced ? "t" : "t2")))
            for _ in 0..<2 { p.pass(20); x.pass(20) }
            // The zone says only what it has at the end: the photo, not the words. I deleted them elsewhere.
            XCTAssertEqual(owner(library, "f"), F.partnerAccount)
            XCTAssertEqual(texts(library), [])
            XCTAssertEqual(x.texts(), [])
        }
    }

    /// T12. Deleted and saved again, seen in two reads before a look.
    func testDeletedAndSavedAgainInTwoReads() throws {
        for both in [false, true] {
            let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers()
            let p = try Zone(library, list, guests: Self.knowing()), x = try Zone(library, list, guests: Self.knowing(), guest: guest)
            if both { p.save(by(F.partnerAccount, F.media("f", trip: "t"))) }
            for _ in 0..<2 { p.pass(); x.pass() }
            x.save(by(guest, F.media("f", trip: "t")))
            let m = by(F.ownerAccount, F.memory("m", media: "f", text: "still wanted", at: 2))
            x.save(m)
            for _ in 0..<2 { p.pass(); x.pass() }
            x.delete(.memory, "m"); x.driver.fetch()
            x.save(m); x.driver.fetch()
            for _ in 0..<3 { x.pass(40); p.pass(40) }
            XCTAssertEqual(texts(library), ["memory:still wanted"], "two copies \(both)")
            XCTAssertEqual(x.texts(), ["still wanted"], "two copies \(both)")
        }
    }

    /// T8. My own copy, in a chapter of mine, is on this device; my other one wrote on theirs.
    func testWordsOnTheirCopyWhereMyOwnIs() throws {
        for person in [nil, guest] {
            let library = InMemorySyncLocalStore([F.trip("t"), F.trip("private"), F.media("f", trip: "private")]), list = BroughtByOthers()
            let z = try Zone(library, list, guests: person == nil ? .none : Self.knowing(), guest: person)
            z.save(by(person ?? F.partnerAccount, F.media("f", trip: "t")))
            z.save(by(F.ownerAccount, F.memory("m", media: "f", text: "mine on their copy", at: 2)))
            z.save(by(person ?? F.partnerAccount, F.memory("tw", media: "f", text: "their words", at: 2)))
            for _ in 0..<3 { z.pass() }
            XCTAssertEqual(owner(library, "f"), "me")
            XCTAssertEqual(texts(library), ["memory:mine on their copy", "memory:their words"], person ?? "partner alone")
        }
        // And from moments-shared: words to the partner beside my own copy, which then goes to the guest's chapter.
        do {
            let library = InMemorySyncLocalStore([F.trip("t"), F.trip("u"), F.media("f", trip: "private")]), list = BroughtByOthers()
            let p = try Zone(library, list, guests: Self.knowing()), x = try Zone(library, list, guests: Self.knowing(), guest: guest)
            x.trips = ["u"]
            p.save(by(F.partnerAccount, F.media("f", trip: "t")))
            p.save(by(F.ownerAccount, F.memory("m", media: "f", text: "TO THE PARTNER ON THEIR COPY", at: 2)))
            for _ in 0..<2 { p.pass(); x.pass() }
            library.write(F.media("f", trip: "u"))
            for _ in 0..<2 { p.pass(20); x.pass(20) }
            XCTAssertEqual(x.texts(), [])
        }
    }

    /// T10. The partner's record replaced mine; the own zone still has mine.
    func testPartnerTakesBackAFileMyOwnZoneHolds() throws {
        for guests in [KnownGuests.none, Self.knowing()] {
            let library = InMemorySyncLocalStore([F.trip("t"), F.media("f", trip: "t"), F.memory("m", media: "f", text: "my words on my photo", at: 2)])
            let p = try Zone(library, BroughtByOthers(), guests: guests)
            for _ in 0..<2 { p.pass() }
            p.driver.coordinator.otherZonesHold = { ["f", "m"].contains($0.id) }
            p.save(by(F.partnerAccount, F.media("f", trip: "t")))
            p.driver.fetch()
            p.delete(.mediaItem, "f")
            p.driver.fetch(); p.driver.coordinator.settleDroppedAfterFetch { _ in false }
            XCTAssertEqual(texts(library), ["memory:my words on my photo"], "guests \(guests.accountIDs.count)")
        }
    }

    /// T11. A chapter of mine merged into a host's.
    func testMergeOverrideNamesAHostsChapter() throws {
        var trip = F.trip("t"); trip["mergeOverrideID"] = .string("h")
        let library = InMemorySyncLocalStore([trip, F.trip("h"), F.media("p", trip: "t")])
        for person in [nil, guest] {
            let z = try Zone(library, BroughtByOthers(), guests: Self.knowing(), guest: person, hosts: "h")
            for _ in 0..<2 { z.pass() }
            XCTAssertEqual(z.server.records(of: .trip).map { $0.string("mergeOverrideID") }, [nil])
        }
    }

    /// T7. A guest took theirs back before a restore: nobody says so any more.
    func testStaleCopyAfterTheRealRestore() throws {
        let root = F.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = SyncStateStore.accountFolder(root: root, accountID: F.ownerAccount), folder = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let library = InMemorySyncLocalStore([F.trip("t")]), list = BroughtByOthers(file: account.appendingPathComponent(BroughtByOthers.fileName))
        library.deletesAlongAsTheAppDoes = true
        let p = try Zone(library, list, guests: Self.knowing()), server = InMemorySyncServer()
        try SyncStateStore(folder: account).saveSettings(.init(scope: .selectedTrips(["t"]), partnerAccountID: guest, role: .owner, zoneOwnerName: nil))
        var driver: InMemorySyncDriver!, view: GuestZoneView!
        func open() throws {
            let state = try SyncStateStore(folder: folder)
            view = try GuestZoneView(library: library, side: .owner, currentAccountID: F.ownerAccount, otherAccountID: guest, guests: Self.knowing(), brought: list, everything: { Array(library.records.values) })
            driver = InMemorySyncDriver(coordinator: SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: guest), state: state, database: .privateDatabase, local: view), server: server)
        }
        func seen() -> [SyncRecord] { view.visible(library.records.values.sorted { $0.key < $1.key }, sharedTrips: ["t"]) }
        func keys(_ s: [SyncRecord]) -> Set<SyncRecordKey> { SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: s) }
        func pass(_ at: Double) throws {
            driver.fetch(); driver.coordinator.settleDroppedAfterFetch { _ in false }
            if driver.coordinator.state.isCatchingUpAfterRestore { let s = seen(); _ = try driver.coordinator.finishCatchingUpAfterRestore(localRecords: s, sharedKeys: keys(s)) }
            let s = seen(); driver.coordinator.reconcileSharedSnapshot(s, keys: keys(s), memoryChanges: nil); driver.send(now: F.at(at))
        }
        try open()
        p.save(by(F.partnerAccount, F.media("f", trip: "t"))); p.save(by(F.partnerAccount, F.media("own", trip: "t")))
        p.pass(); try pass(1)
        _ = server.save(by(guest, F.media("f", trip: "t")), recordName: SyncRecordName.make(type: .mediaItem, id: "f"), systemFields: nil)
        _ = server.save(by(guest, F.media("g", trip: "t")), recordName: SyncRecordName.make(type: .mediaItem, id: "g"), systemFields: nil)
        for i in 0..<2 { p.pass(); try pass(Double(i + 2)) }
        try driver.coordinator.flush(force: true); driver = nil
        // The guest takes both back; this device restores a backup from just now.
        for id in ["f", "g"] { server.delete(.mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: id)) }
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: F.at(10))
        _ = list.look(Array(library.records.values), me: F.ownerAccount)
        try open()
        for i in 0..<3 { try pass(Double(20 + i)); p.pass(20) }
        XCTAssertEqual(owner(library, "g"), "GONE")
        XCTAssertEqual(owner(library, "f"), F.partnerAccount)
        p.delete(.mediaItem, "f")
        for i in 0..<3 { p.pass(30); try pass(Double(30 + i)) }
        XCTAssertEqual(owner(library, "f"), "GONE")
    }

    typealias W = SharedPeopleWorld
    func round(_ w: W, _ times: Int = 1) throws { for _ in 0..<times { w.clock += 5; for d in w.devices { try w.pass(d) } } }

    /// W8b. Device 1 has my own copy, not synced yet, and device 2 writes on the
    /// partner's. My own then goes into the guest's chapter.
    func testWordsToThePartnerReachAGuest() throws {
        let w = W(), p = w.device(of: W.partner), yuri = W.guests[1]
        w.scope[W.partner] = ["t0"]
        try round(w, 2)
        w.mine[0].isOnline = false
        w.addPhoto("f0", trip: "private", on: w.mine[0])
        w.addPhoto("f0", trip: "t0", on: p)
        try round(w, 2)
        w.write(F.memory("mw", media: "f0", text: "TO THE PARTNER", at: w.clock), on: w.mine[1])
        try round(w, 2)
        w.mine[0].isOnline = true
        try round(w, 3)
        var photo = w.mine[0].library.record(for: SyncRecordKey(.mediaItem, "f0"))!
        photo["tripID"] = .reference("t1"); photo["updatedAt"] = .date(F.at(w.clock)); photo["updatedBy"] = me
        w.mine[0].library.write(photo)
        try round(w, 3)
XCTAssertEqual(w.zones[yuri]!.server.records(of: .memory).map { $0.string("text")! }, [])
        XCTAssertEqual(w.leaks, [])
        for device in w.mine { XCTAssertTrue(device.rows.contains { $0.string("text") == "TO THE PARTNER" }) }
    }
}
