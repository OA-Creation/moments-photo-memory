import XCTest
@testable import MomentsCore

/// An owner with today's partner in `moments-shared` and two guests in zones
/// of their own, all in one library. People join, leave and are stopped, and
/// the owner's app starts again, at times before it has read who the guests
/// are. Nothing of a guest may ever reach the partner.
final class PartnerZoneModelTests: XCTestCase {
    private typealias F = SyncFixtures
    private static let guestIDs = ["acct-xena", "acct-yuri"]

    private enum Filter { case off, on }

    /// One device's end of one zone.
    private final class End {
        let library: InMemorySyncLocalStore, folder = SyncFixtures.temporaryFolder()
        let me: String, other: String, server: InMemorySyncServer
        /// Wraps the library for a coordinator, given the zone's versions.
        let wrap: (@escaping (SyncRecordKey) -> SyncRecord?) -> SyncLocalStore
        let database: SyncDatabaseScope
        private(set) var driver: InMemorySyncDriver!

        init(_ library: InMemorySyncLocalStore, me: String, other: String, server: InMemorySyncServer, owner: Bool,
             wrap: @escaping (@escaping (SyncRecordKey) -> SyncRecord?) -> SyncLocalStore) throws {
            (self.library, self.me, self.other, self.server, self.wrap) = (library, me, other, server, wrap)
            database = owner ? .privateDatabase : .sharedDatabase
            try start()
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        /// The app starts, from what is on disk.
        func start() throws {
            let token = driver?.token ?? 0
            try driver?.coordinator.flush(force: true)
            let state = try SyncStateStore(folder: folder)
            let coordinator = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other), state: state,
                                              database: database, local: wrap { state.base(for: $0) })
            driver = InMemorySyncDriver(coordinator: coordinator, server: server, token: token)
        }

        func pass(trips: Set<String>?, at now: Date) {
            driver.fetch()
            let all = library.records.values.sorted { $0.key < $1.key }
            let local = driver.coordinator.local
            let seen = (local as? PartnerZoneView)?.visible(all) ?? (local as? GuestZoneView)?.visible(all) ?? all
            let trips = trips ?? Set(all.filter { $0.type == .trip }.map(\.id))
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen, voiceMemoriesEnabled: true)
            driver.coordinator.reconcileSharedSnapshot(seen, keys: keys, memoryChanges: nil)
            driver.send(now: now)
        }
    }

    private struct Outcome { var leaks: [String] = [], sent: [InMemorySyncServer.Change] = [], arrived = 0, ofGuests = 0 }

    /// Without `joining`, the owner shares with the partner alone, and
    /// `known` is what the filter is told.
    private func run(seed: UInt64, filter: Filter, joining: Bool = true, answering: Bool = true, known atFirst: KnownGuests = .none) throws -> Outcome {
        var random = GuestRunGenerator(seed: seed), outcome = Outcome()
        let library = InMemorySyncLocalStore()
        var ledgers = Self.guestIDs.map { _ in GuestLedger() }
        var known = atFirst
        for trip in 0..<3 {
            library.write(F.trip("trip\(trip)"))
            for photo in 0..<2 { library.write(F.media("p\(trip)\(photo)", trip: "trip\(trip)")) }
        }
        let shared = InMemorySyncServer(), servers = Self.guestIDs.map { _ in InMemorySyncServer() }
        let owner = try End(library, me: F.ownerAccount, other: F.partnerAccount, server: shared, owner: true) { version in
            guard filter == .on else { return library }
            let view = PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: known)
            view.zoneVersion = version
            return view
        }
        let partnerLibrary = InMemorySyncLocalStore()
        let partner = try End(partnerLibrary, me: F.partnerAccount, other: F.ownerAccount, server: shared, owner: false) { _ in partnerLibrary }
        func guestEnd(_ index: Int, owner: Bool) throws -> End {
            let store = owner ? library : InMemorySyncLocalStore()
            let me = owner ? F.ownerAccount : Self.guestIDs[index], other = owner ? Self.guestIDs[index] : F.ownerAccount
            return try End(store, me: me, other: other, server: servers[index], owner: owner) { version in
                let view = GuestZoneView(library: store, side: owner ? .owner : .guest, currentAccountID: me, otherAccountID: other)
                view.zoneVersion = version
                return view
            }
        }
        let hosts = try Self.guestIDs.indices.map { try guestEnd($0, owner: true) }
        let guests = try Self.guestIDs.indices.map { try guestEnd($0, owner: false) }
        var trips: Set<String> = ["trip0", "trip1"], guestTrips: [Set<String>] = [["trip0"], ["trip0", "trip1"]]
        func isOpen(_ index: Int) -> Bool { ledgers[index].guestAccountID != nil && ledgers[index].closedAt == nil }
        /// The app learns from the ledgers it has read who the guests are.
        func tell(_ guests: KnownGuests) {
            known = guests
            (owner.driver.coordinator.local as? PartnerZoneView)?.guests = guests
        }
        /// Whose thing a row is, or rests on.
        func isGuests(_ row: SyncRecord?) -> Bool {
            guard let row else { return false }
            let maker = row.string("authorAccountID") ?? row.string("ownerAccountID") ?? row.editor ?? ""
            return Self.guestIDs.contains(maker) || row.anchorKeys(includingTrip: false).contains { isGuests(library.record(for: $0)) }
        }

        var token = 0, clock = 0.0
        func check(_ step: Int) {
            guard shared.latestToken != token, let new = shared.changes(since: token) else { return }
            token = new.token
            outcome.sent += new.changes
            for case .saved(let record, _, _) in new.changes {
                let text = record.id + record.fields.values.map(\.canonicalText).joined(separator: " ")
                if text.contains("acct-") { outcome.leaks.append("seed \(seed), step \(step): \(record.key): \(text)") }
            }
        }

        for step in 0..<140 {
            clock += 1
            let now = F.at(clock), who = Int.random(in: 0..<2, using: &random), id = "s\(step)"
            let end = [owner, partner, guests[who]][Int.random(in: 0..<3, using: &random)]
            let me = end.library, mine = me === library ? "the owner" : end.me
            func some(_ type: SyncRecordType) -> SyncRecord? {
                me.records.values.filter { $0.type == type }.sorted { $0.key < $1.key }.randomElement(using: &random)
            }
            // The partner sees nothing of a guest's, only their own copy.
            func whose(_ rows: SyncRecord?...) -> String { me !== partnerLibrary && rows.contains(where: isGuests) ? "acct-" : "us" }
            switch Int.random(in: 0..<13, using: &random) {
            case 0, 1:
                // Words name their subject, so that they show where they went.
                if let photo = some(.mediaItem) {
                    me.write(F.memory(id, media: photo.id, text: "\(mine) on a photo of \(whose(photo))", at: clock))
                }
            case 2:
                if let memory = some(.memory) {
                    let parent = !answering ? nil : me.records.values.filter { $0.type == .comment && $0.string("memoryID") == memory.id }.min { $0.key < $1.key }
                    me.write(F.comment(id, memory: memory.id, parent: parent?.id, text: "\(mine) to \(whose(memory, parent))", at: clock))
                }
            case 3:
                if let photo = some(.mediaItem) {
                    for var row in [F.tag("tag-" + id, name: "tag of \(mine)"), F.mediaTag(media: photo.id, tag: "tag-" + id)] {
                        row["updatedBy"] = .string(SyncAccountMap.localAlias)
                        me.write(row)
                    }
                    me.write(F.favorite(media: photo.id, on: true, at: clock))
                }
            case 4:
                if me !== library, let trip = some(.trip) {
                    var place = F.place("place-" + id, name: "place of \(mine)")
                    place.set("updatedBy", SyncAccountMap.localAlias)
                    me.write(place)
                    me.write(F.media("photo-" + id, trip: trip.id, place: place.id))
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
                tell(KnownGuests(ledgers: ledgers, ownZone: known.isComplete ? .readToItsEnd : .notRead))
            case 9:
                // The app starts; the ledgers come in some time after it.
                // Another device may have a guest's tag before the ledger, but
                // a photo only after it: the guest's zone brings those.
                let needsLedger = library.records.values.contains { $0.type == .mediaItem && isGuests($0) }
                if joining { known = KnownGuests(ledgers: needsLedger && step % 2 == 0 || isGuests(library.record(for: SyncRecordKey(.mediaItem, "same"))) ? ledgers : [], ownZone: .notRead) }
                try owner.start()
            case 10 where me !== library:
                // The partner and a guest have the same file.
                if let trip = some(.trip), me.record(for: SyncRecordKey(.mediaItem, "same")) == nil { me.write(F.media("same", trip: trip.id)) }
            case 10:
                shared.isReachable.toggle()
            default:
                if joining { tell(KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd)) }
            }
            if Bool.random(using: &random) { owner.pass(trips: trips, at: now) }
            if Int.random(in: 0..<3, using: &random) == 0 { partner.pass(trips: nil, at: now) }
            for index in guests.indices where isOpen(index) && Bool.random(using: &random) {
                hosts[index].pass(trips: guestTrips[index], at: now)
                guests[index].pass(trips: nil, at: now)
            }
            check(step)
        }

        shared.isReachable = true
        if joining { tell(KnownGuests(ledgers: ledgers, ownZone: .readToItsEnd)) }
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
        // The last two once let an answer out while the ledgers were unread.
        for seed in Array(1...22) + [1123, 1400] {
            let outcome = try run(seed: UInt64(seed), filter: .on)
            XCTAssertEqual(outcome.leaks, [])
            arrived += outcome.arrived
            ofGuests += outcome.ofGuests
        }
        XCTAssertGreaterThan(arrived, 24, "the runs share next to nothing")
        XCTAssertGreaterThan(ofGuests, 100, "the guests bring next to nothing")
    }

    /// Else the test above would prove nothing.
    func testTheSameRunsLeakWithoutTheFilter() throws {
        let leaking = try (1...8).filter { try !run(seed: UInt64($0), filter: .off).leaks.isEmpty }
        XCTAssertGreaterThan(leaking.count, 4)
    }

    /// No guest, no change: the zone gets the same records, names and change
    /// tags in the same order. Also when the filter looks at every record, but
    /// for an answer to words deleted meanwhile, which then waits.
    func testWithoutGuestsTheZoneGetsTheSame() throws {
        let nobody = KnownGuests(ledgers: [], ownZone: .readToItsEnd)
        let filters = [KnownGuests.none, nobody, KnownGuests(ledgers: [], ownZone: .notRead), KnownGuests(ledgers: [.joined("acct-elsewhere")], ownZone: .readToItsEnd)]
        for seed in 1...12 {
            for known in filters {
                func sent(_ filter: Filter) throws -> [InMemorySyncServer.Change] {
                    try run(seed: UInt64(seed), filter: filter, joining: false, answering: known == .none || known == nobody, known: known).sent
                }
                let before = try sent(.off)
                XCTAssertGreaterThan(before.count, 10)
                XCTAssertEqual(try sent(.on), before, "seed \(seed)")
            }
        }
    }
}

extension GuestLedger {
    static func joined(_ account: String) -> GuestLedger {
        var ledger = GuestLedger()
        ledger.join(accountID: account, at: SyncFixtures.t0)
        return ledger
    }
}
