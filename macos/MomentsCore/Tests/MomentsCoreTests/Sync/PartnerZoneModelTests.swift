import XCTest
@testable import MomentsCore

/// An owner with today's partner in `moments-shared` and two guests in zones
/// of their own, all in one library. People join, leave and are stopped, and
/// the owner's app starts again, at times before it has read who the guests
/// are: `moments-shared` is then shut. The owner is a guest elsewhere too, and
/// puts photos into that chapter. Nothing of a guest, or of that chapter, may
/// ever reach the partner.
final class PartnerZoneModelTests: XCTestCase {
    private typealias F = SyncFixtures
    private static let guestIDs = ["acct-xena", "acct-yuri"]

    private static let hostsTrip = "acct-hosts-trip"

    private enum Filter { case off, on }

    /// One device's end of one zone.
    private final class End {
        let library: InMemorySyncLocalStore, folder = SyncFixtures.temporaryFolder()
        let me: String, other: String, server: InMemorySyncServer
        /// Wraps the library for a coordinator, given the zone's versions.
        let wrap: (@escaping (SyncRecordKey) -> SyncRecord?) -> SyncLocalStore
        let database: SyncDatabaseScope
        /// Nothing sees a zone that isn't open.
        let isOpen: () -> Bool
        /// Nil while the zone is shut.
        private(set) var driver: InMemorySyncDriver?
        private(set) var token = 0

        init(_ library: InMemorySyncLocalStore, me: String, other: String, server: InMemorySyncServer, owner: Bool, isOpen: @escaping () -> Bool = { true },
             wrap: @escaping (@escaping (SyncRecordKey) -> SyncRecord?) -> SyncLocalStore) throws {
            (self.library, self.me, self.other, self.server, self.wrap) = (library, me, other, server, wrap)
            (database, self.isOpen) = (owner ? .privateDatabase : .sharedDatabase, isOpen)
            try start()
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        /// The app starts, from what is on disk.
        func start() throws {
            token = driver?.token ?? token
            try driver?.coordinator.flush(force: true)
            driver = nil
            guard isOpen() else { return }
            let state = try SyncStateStore(folder: folder)
            let local = wrap { state.base(for: $0) }
            if let view = local as? PartnerZoneView, view.guests.waitsFor != nil { return }
            let coordinator = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other), state: state, database: database, local: local)
            driver = InMemorySyncDriver(coordinator: coordinator, server: server, token: token)
        }

        func pass(trips: Set<String>?, at now: Date) {
            guard let driver else { return }
            reconcile(trips)
            driver.fetch()
            driver.coordinator.settleDroppedAfterFetch { _ in false }
            reconcile(trips)
            driver.send(now: now)
        }

        private func reconcile(_ trips: Set<String>?) {
            guard let driver else { return }
            let all = library.records.values.sorted { $0.key < $1.key }
            let local = driver.coordinator.local
            let seen = (local as? PartnerZoneView)?.visible(all) ?? (local as? GuestZoneView)?.visible(all) ?? all
            let trips = trips ?? Set(all.filter { $0.type == .trip }.map(\.id))
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen, voiceMemoriesEnabled: true)
            driver.coordinator.reconcileSharedSnapshot(seen, keys: keys, memoryChanges: nil)
        }
    }

    private struct Outcome { var leaks: [String] = [], sent: [InMemorySyncServer.Change] = [], arrived = 0, ofGuests = 0 }

    /// Without `joining`, the owner shares with the partner alone, and
    /// `known` is what the filter is told. `more`: earlier versions, places
    /// that are renamed or taken off, and a phone of the owner's, which knows
    /// only what the zones bring.
    private func run(seed: UInt64, filter: Filter, joining: Bool = true, more: Bool = false, answering: Bool = true, known atFirst: KnownGuests = .none) throws -> Outcome {
        var random = GuestRunGenerator(seed: seed), outcome = Outcome()
        let library = InMemorySyncLocalStore()
        var ledgers = Self.guestIDs.map { _ in GuestLedger() }
        var known = atFirst
        // The app reads it anew at each start.
        let folder = F.temporaryFolder(), file = folder.appendingPathComponent(BroughtByOthers.fileName)
        defer { try? FileManager.default.removeItem(at: folder) }
        var list = BroughtByOthers(file: file)
        for trip in 0..<3 {
            library.write(F.trip("trip\(trip)"))
            for photo in 0..<2 { library.write(F.media("p\(trip)\(photo)", trip: "trip\(trip)")) }
        }
        // The deletions bring along what the app deletes with a photo.
        library.deletesAlongAsTheAppDoes = true
        if joining { library.write(F.trip(Self.hostsTrip)) }
        // The marks begin with an empty library: nothing here is from before.
        list.begin([], me: F.ownerAccount, everHadGuests: false)
        list.ownZoneWasRead()
        let shared = InMemorySyncServer(), servers = Self.guestIDs.map { _ in InMemorySyncServer() }
        let owner = try End(library, me: F.ownerAccount, other: F.partnerAccount, server: shared, owner: true) { version in
            guard filter == .on else { return library }
            let view = PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: known, isOthersTrip: { $0 == Self.hostsTrip }, brought: list)
            view.zoneVersion = version
            return view
        }
        let partnerLibrary = InMemorySyncLocalStore()
        let partner = try End(partnerLibrary, me: F.partnerAccount, other: F.ownerAccount, server: shared, owner: false) { _ in partnerLibrary }
        let phoneLibrary = InMemorySyncLocalStore(), phoneList = BroughtByOthers()
        phoneLibrary.deletesAlongAsTheAppDoes = true
        let phone = try End(phoneLibrary, me: F.ownerAccount, other: F.partnerAccount, server: shared, owner: true) { version in
            let view = PartnerZoneView(library: phoneLibrary, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: known, brought: phoneList)
            view.zoneVersion = version
            return view
        }
        func isOpen(_ index: Int) -> Bool { ledgers[index].guestAccountID != nil && ledgers[index].closedAt == nil }
        func guestEnd(_ index: Int, owner: Bool, store: InMemorySyncLocalStore, list: @escaping () -> BroughtByOthers) throws -> End {
            let me = owner ? F.ownerAccount : Self.guestIDs[index], other = owner ? Self.guestIDs[index] : F.ownerAccount
            return try End(store, me: me, other: other, server: servers[index], owner: owner, isOpen: { !owner || isOpen(index) }) { version in
                let view = GuestZoneView(library: store, side: owner ? .owner : .guest, currentAccountID: me, otherAccountID: other,
                                         isOthersTrip: { $0 == Self.hostsTrip }, brought: list())
                view.zoneVersion = version
                return view
            }
        }
        let hosts = try Self.guestIDs.indices.map { try guestEnd($0, owner: true, store: library) { list } }
        let guests = try Self.guestIDs.indices.map { try guestEnd($0, owner: false, store: InMemorySyncLocalStore()) { BroughtByOthers() } }
        let phoneHosts = try Self.guestIDs.indices.map { try guestEnd($0, owner: true, store: phoneLibrary) { phoneList } }
        var trips: Set<String> = ["trip0", "trip1"], guestTrips: [Set<String>] = [["trip0"], ["trip0", "trip1"]]
        /// The app learns from the ledgers it has read who the guests are.
        func tell(_ guests: KnownGuests) throws {
            known = guests
            for end in more ? [owner, phone] : [owner] {
                if let running = end.driver { (running.coordinator.local as? PartnerZoneView)?.guests = guests } else { try end.start() }
            }
        }
        /// Whose thing a row is, or rests on.
        func isGuests(_ row: SyncRecord?) -> Bool {
            guard let row else { return false }
            let maker = row.string("authorAccountID") ?? row.string("ownerAccountID") ?? row.editor ?? ""
            return Self.guestIDs.contains(maker) || row.anchorKeys(includingTrip: false).contains { isGuests(library.record(for: $0)) }
        }

        // All there ever was, and what the phone had of it. It can't know of a
        // guest's thing that was gone before it came: the owner's own words
        // about that are given up.
        var everything: [SyncRecordKey: SyncRecord] = [:], onPhone = Set<SyncRecordKey>()
        func phoneKnew(_ row: SyncRecord) -> Bool {
            GuestZoneView.restsOn(row).contains { onPhone.contains($0) && Self.guestIDs.contains(everything[$0]?.maker ?? "") || everything[$0].map(phoneKnew) == true }
        }

        var token = 0, clock = 0.0
        func check(_ step: Int, byPhone: Bool = false) {
            guard shared.latestToken != token, let new = shared.changes(since: token) else { return }
            token = new.token
            outcome.sent += new.changes
            for case .saved(let record, _, _) in new.changes {
                // What a place is called is no secret, who named it is.
                let isName: (String) -> Bool = { record.type == .place && $0 == "name" || record.type == .placeNote && ["placeKey", "placeName"].contains($0) }
                let text = record.id + record.fields.filter { !isName($0.key) }.values.map(\.canonicalText).joined(separator: " ")
                if byPhone, record.string("text")?.hasPrefix("the owner") == true, !phoneKnew(record) { continue }
                if text.contains("acct-") { outcome.leaks.append("seed \(seed), step \(step): \(record.key): \(text)") }
            }
        }

        for step in 0..<140 {
            clock += 1
            let now = F.at(clock), who = Int.random(in: 0..<2, using: &random), id = "s\(step)"
            let ends = [owner, partner, guests[who]] + (more ? [phone] : [])
            let end = ends[Int.random(in: 0..<ends.count, using: &random)]
            let me = end.library, mine = end === owner || end === phone ? "the owner" : end.me
            func some(_ type: SyncRecordType) -> SyncRecord? {
                me.records.values.filter { $0.type == type }.sorted { $0.key < $1.key }.randomElement(using: &random)
            }
            // The app notes what its person's words are on as it saves them.
            func write(_ row: SyncRecord) {
                me.write(row)
                if me === library || me === phoneLibrary { (me === library ? list : phoneList).wrote(row, me: F.ownerAccount, isOthersTrip: { $0 == Self.hostsTrip }, lookup: me.record(for:)) }
            }
            // The partner sees nothing of a guest's, only their own copy.
            func whose(_ rows: SyncRecord?...) -> String { me !== partnerLibrary && rows.contains(where: isGuests) ? "acct-" : "us" }
            switch Int.random(in: 0..<(more ? 21 : joining ? 16 : 13), using: &random) {
            case 0, 1, 18, 19:
                // Words name their subject, so that they show where they went.
                if let photo = some(.mediaItem) {
                    write(F.memory(id, media: photo.id, text: "\(mine) on a photo of \(whose(photo))", at: clock))
                }
            case 2:
                if let memory = some(.memory) {
                    let parent = !answering ? nil : me.records.values.filter { $0.type == .comment && $0.string("memoryID") == memory.id }.min { $0.key < $1.key }
                    write(F.comment(id, memory: memory.id, parent: parent?.id, text: "\(mine) to \(whose(memory, parent))", at: clock))
                }
            case 3:
                if let photo = some(.mediaItem) {
                    for var row in [F.tag("tag-" + id, name: "tag of \(mine)"), F.mediaTag(media: photo.id, tag: "tag-" + id)] {
                        row["updatedBy"] = .string(SyncAccountMap.localAlias)
                        write(row)
                    }
                    write(F.favorite(media: photo.id, on: true, at: clock))
                }
            case 4:
                if me !== library, me !== phoneLibrary, let trip = some(.trip) {
                    var place = F.place("place-" + id, name: "place of \(mine)")
                    place.set("updatedBy", SyncAccountMap.localAlias)
                    write(place)
                    write(F.media("photo-" + id, trip: trip.id, place: place.id))
                }
            case 5:
                // The owner puts a photo of theirs at any pin, and any photo in any trip.
                if var photo = library.records.values.filter({ $0.type == .mediaItem }).sorted(by: { $0.key < $1.key }).randomElement(using: &random) {
                    if photo.string("ownerAccountID") == nil, let place = library.records.values.filter({ $0.type == .place }).min(by: { $0.key < $1.key }) {
                        photo.setReference("placeID", place.id)
                    } else {
                        photo.setReference("tripID", "trip\(Int.random(in: 0..<3, using: &random))")
                    }
                    photo.set("updatedAt", now)
                    library.write(photo)
                }
            case 6:
                let trip = "trip\(Int.random(in: 0..<3, using: &random))"
                if Bool.random(using: &random) { trips.formSymmetricDifference([trip]) } else { guestTrips[who].formSymmetricDifference([trip]) }
            case 7:
                if let memory = some(.memory), memory.string("authorAccountID") == SyncAccountMap.localAlias { me.remove(memory.key) }
            case 8:
                // Joins; later leaves or is stopped, which closes the zone.
                guard joining else { break }
                if ledgers[who].guestAccountID == nil {
                    ledgers[who].join(accountID: Self.guestIDs[who], at: now)
                } else if step > 70, Int.random(in: 0..<3, using: &random) == 0 {
                    ledgers[who].close(at: now)
                }
                for end in [hosts[who], phoneHosts[who]] where (end.driver != nil) != isOpen(who) { try end.start() }
                try tell(KnownGuests(ledgers: ledgers, ownZone: known.waitsFor == nil ? .readToItsEnd : .notRead, isFlagOn: true))
            case 9:
                // The app starts; the ledgers come in some time after it.
                if joining { known = KnownGuests(ledgers: [], ownZone: .notRead, isFlagOn: true) }
                list = BroughtByOthers(file: file)
                try owner.start()
                for host in hosts { try host.start() }
            case 10 where me !== library && me !== phoneLibrary:
                // The partner and a guest have the same file.
                if let trip = some(.trip), me.record(for: SyncRecordKey(.mediaItem, "same")) == nil { write(F.media("same", trip: trip.id)) }
            case 10:
                shared.isReachable.toggle()
            case 13:
                // A guest takes a photo back, and not a file the partner has too.
                let mine = guests[who].library.records.values.filter { $0.type == .mediaItem && $0.string("ownerAccountID") == nil && $0.id != "same" }
                if let photo = mine.sorted(by: { $0.key < $1.key }).randomElement(using: &random) { guests[who].library.applyDeletion(photo.key) }
            case 14:
                // Words the owner copies from a photo to its place and its day.
                if me === library, let photo = some(.mediaItem) {
                    let about: [String: SyncValue] = ["text": .string("the owner about \(whose(photo))"), "authorAccountID": .string(SyncAccountMap.localAlias), "updatedAt": .date(now)]
                    let place = photo.string("placeID").flatMap { library.record(for: SyncRecordKey(.place, $0)) }?.string("name") ?? "place of the owner"
                    for (type, fields) in [(.photoNote, ["mediaID": .reference(photo.id)]),
                                           (.placeNote, ["placeKey": .string(SharingScopeResolver.placeNoteKey(place)), "placeName": .string(place), "sourceNoteID": .reference(id)]),
                                           (.collectionMemory, ["scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"), "sourceNoteID": .reference(id)])] as [(SyncRecordType, [String: SyncValue])] {
                        write(SyncRecord(type: type, id: id, fields: about.merging(fields) { $1 }))
                    }
                }
            case 15:
                // The owner's own photo, into the chapter of their host.
                if step % 3 == 0, var photo = library.records.values.filter({ $0.type == .mediaItem && $0.string("ownerAccountID") == nil }).sorted(by: { $0.key < $1.key }).randomElement(using: &random) {
                    photo.setReference("tripID", Self.hostsTrip)
                    photo.set("updatedAt", now)
                    library.write(photo)
                }
            case 16:
                // Words change and keep their earlier version.
                if var memory = some(.memory), memory.string("authorAccountID") == SyncAccountMap.localAlias, let text = memory.string("text") {
                    write(SyncRecord(type: .memoryRevision, id: id, fields: [
                        "memoryID": .reference(memory.id), "text": .string(text), "editedBy": .string(SyncAccountMap.localAlias),
                        "editedAt": .date(now), "baseRevision": .int(1), "reason": .string("edit")]))
                    memory["text"] = .string(text + " again")
                    memory["updatedAt"] = .date(now)
                    write(memory)
                }
            case 17:
                // A place gets another name, or the partner takes one off a photo.
                if me !== library, me !== phoneLibrary, var place = me.records.values.filter({ $0.type == .place && $0.editor == SyncAccountMap.localAlias }).sorted(by: { $0.key < $1.key }).randomElement(using: &random) {
                    place["name"] = .string("place of \(mine), renamed \(step)")
                    place["updatedAt"] = .date(now)
                    write(place)
                }
                if me === partnerLibrary, var photo = some(.mediaItem) {
                    photo["placeID"] = nil
                    photo["updatedAt"] = .date(now)
                    write(photo)
                }
            default:
                if joining { try tell(KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd, isFlagOn: true)) }
            }
            if Bool.random(using: &random) { owner.pass(trips: trips, at: now) }
            if Int.random(in: 0..<3, using: &random) == 0 { partner.pass(trips: nil, at: now) }
            for index in guests.indices where isOpen(index) && Bool.random(using: &random) {
                hosts[index].pass(trips: guestTrips[index], at: now)
                guests[index].pass(trips: nil, at: now)
            }
            check(step)
            guard more else { continue }
            for index in guests.indices where isOpen(index) && Bool.random(using: &random) { phoneHosts[index].pass(trips: guestTrips[index], at: now) }
            for store in [library, phoneLibrary, partnerLibrary] + guests.map(\.library) { everything.merge(store.records) { $1 } }
            onPhone.formUnion(phoneLibrary.records.keys)
            if Bool.random(using: &random) { phone.pass(trips: trips, at: now) }
            check(step, byPhone: true)
        }
        // The phone's own zone would settle the rest with the Mac.
        if more { return outcome }

        shared.isReachable = true
        if joining { try tell(KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd, isFlagOn: true)) }
        for round in 0..<4 {
            owner.pass(trips: trips, at: F.at(1_000))
            partner.pass(trips: nil, at: F.at(1_000))
            check(1_000 + round)
        }
        let settled = shared.latestToken
        owner.pass(trips: trips, at: F.at(2_000))
        partner.pass(trips: nil, at: F.at(2_000))
        XCTAssertEqual(shared.latestToken, settled, "seed \(seed): the two sides keep sending")
        // The partner has all that is the owner's, and the owner lost nothing.
        for row in library.records.values {
            if isGuests(row) { outcome.ofGuests += 1; continue }
            guard row.type == .mediaItem, row.string("ownerAccountID") == nil, trips.contains(row.string("tripID") ?? "") else { continue }
            XCTAssertEqual(partnerLibrary.record(for: row.key)?.string("tripID"), row.string("tripID"), "seed \(seed): \(row.key)")
            for word in library.records.values where word.type == .memory && word.string("mediaID") == row.id && word.string("authorAccountID") == SyncAccountMap.localAlias {
                XCTAssertEqual(partnerLibrary.record(for: word.key)?.string("text"), word.string("text"), "seed \(seed): \(word.key)")
                outcome.arrived += 1
            }
        }
        return outcome
    }

    func testNothingOfAGuestReachesThePartner() throws {
        var arrived = 0, ofGuests = 0
        // The last ones once let words out, or lost a photo, while the ledgers
        // were unread.
        for seed in Array(1...22) + [380, 1123, 1400] {
            let outcome = try run(seed: UInt64(seed), filter: .on)
            XCTAssertEqual(outcome.leaks, [])
            arrived += outcome.arrived
            ofGuests += outcome.ofGuests
        }
        XCTAssertGreaterThan(arrived, 24, "the runs share next to nothing")
        XCTAssertGreaterThan(ofGuests, 100, "the guests bring next to nothing")
    }

    /// With a phone, too, that guesses nothing about what it never had.
    func testNothingOfAGuestReachesThePartnerFromEitherDevice() throws {
        var sent = 0
        for seed in 1...16 {
            let outcome = try run(seed: UInt64(seed), filter: .on, more: true)
            XCTAssertEqual(outcome.leaks, [])
            sent += outcome.sent.count
        }
        XCTAssertGreaterThan(sent, 400, "the runs share next to nothing")
        XCTAssertGreaterThan(try (1...4).filter { try !run(seed: UInt64($0), filter: .off, more: true).leaks.isEmpty }.count, 1)
    }

    /// Else the test above would prove nothing.
    func testTheSameRunsLeakWithoutTheFilter() throws {
        let leaking = try (1...8).filter { try !run(seed: UInt64($0), filter: .off).leaks.isEmpty }
        XCTAssertGreaterThan(leaking.count, 4)
    }

    /// No guest, no change: the zone gets the same records, names and change
    /// tags in the same order. Also when the filter looks at every record, but
    /// for an answer to words deleted meanwhile, which then stays here.
    func testWithoutGuestsTheZoneGetsTheSame() throws {
        let filters = [KnownGuests.none, KnownGuests(ledgers: [], ownZone: .readToItsEnd, isFlagOn: true),
                       KnownGuests(ledgers: [.joined("acct-elsewhere")], ownZone: .readToItsEnd, isFlagOn: true)]
        for seed in 1...12 {
            for known in filters {
                func sent(_ filter: Filter) throws -> [InMemorySyncServer.Change] {
                    try run(seed: UInt64(seed), filter: filter, joining: false, answering: known.accountIDs.isEmpty, known: known).sent
                }
                let before = try sent(.off)
                XCTAssertGreaterThan(before.count, 10)
                XCTAssertEqual(try sent(.on), before, "seed \(seed)")
            }
        }
    }
}
