import XCTest
@testable import MomentsCore

/// The owner and today's partner do the same things twice: once alone, once
/// with a guest's things in the owner's library and a zone that waits after
/// each launch. What is the two people's own has to end the same.
final class PartnerZoneLossTests: XCTestCase {
    private typealias F = SyncFixtures
    private let guest = "acct-guest"

    private func run(seed: UInt64, withGuest: Bool) throws -> [SyncRecordKey: SyncRecord] {
        var random = GuestRunGenerator(seed: seed)
        let library = InMemorySyncLocalStore(), theirs = InMemorySyncLocalStore(), server = InMemorySyncServer()
        for store in [library, theirs] { store.deletesAlongAsTheAppDoes = true }
        let folders = [F.temporaryFolder(), F.temporaryFolder()]
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for trip in ["t", "u"] {
            library.write(F.trip(trip))
            for index in 0..<2 { library.write(F.media("\(trip)\(index)", trip: trip, place: "pin")) }
        }
        for place in ["pin", "other"] { library.write(F.place(place, name: "name of \(place)")) }

        // "pin" was the owner's and in the zone before the guest; then the
        // guest named it. That, and what the guest brought, is all that
        // differs between the two runs. (With two such places, a move from one to
        // the other is no move for the partner, so a place the partner chose
        // at the same time would win.)
        var guests = KnownGuests.none, waits = false, token = 0
        var owner: InMemorySyncDriver!
        var view: PartnerZoneView!
        func start() throws {
            if let owner { token = owner.token; try owner.coordinator.flush(force: true) }
            let state = try SyncStateStore(folder: folders[0])
            // Until the wait ends nobody knows who the guest is.
            view = PartnerZoneView(library: library, currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount, guests: waits ? .none : guests)
            view.zoneVersion = { state.base(for: $0) }
            let coordinator = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount), state: state,
                                              database: .privateDatabase, local: withGuest ? view : library)
            coordinator.isWaiting = { waits }
            owner = InMemorySyncDriver(coordinator: coordinator, server: server, token: token)
        }
        try start()
        let partner = InMemorySyncDriver(coordinator: SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: F.partnerAccount, partnerAccountID: F.ownerAccount), state: try SyncStateStore(folder: folders[1]),
            database: .sharedDatabase, local: theirs), server: server)
        func pass(_ driver: InMemorySyncDriver, _ store: InMemorySyncLocalStore, _ trips: Set<String>, at seconds: Double) {
            driver.fetch()
            let all = store.records.values.sorted { $0.key < $1.key }, seen = store === library && withGuest ? view.visible(all) : all
            driver.coordinator.reconcileSharedSnapshot(seen, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen), memoryChanges: nil)
            driver.send(now: F.at(seconds))
        }
        func passes(_ who: Int, at seconds: Double) {
            if who != 1 { pass(owner, library, trips, at: seconds) }
            if who != 0 { pass(partner, theirs, Set(theirs.records.values.filter { $0.type == .trip }.map(\.id)), at: seconds) }
        }
        var trips: Set<String> = ["t", "u"]
        passes(2, at: 1)
        if withGuest {
            guests = KnownGuests(ledgers: [.joined(guest)], ownZone: .readToItsEnd, isFlagOn: true)
            view.guests = guests
            var place = try XCTUnwrap(library.record(for: SyncRecordKey(.place, "pin")))
            place["updatedBy"] = .string(guest)
            library.write(place)
            var photo = F.media("guests", trip: "t", place: "pin")
            photo["ownerAccountID"] = .string(guest)
            library.write(photo)
            library.write(F.memory("guests", media: "guests", text: "for the guest", at: 2))
        }

        for step in 2..<90 {
            let clock = Double(step * 10), me = Bool.random(using: &random) ? library : theirs, isOwner = me === library
            func some(_ type: SyncRecordType, _ isWanted: (SyncRecord) -> Bool = { _ in true }) -> SyncRecord? {
                me.records.values.filter { $0.type == type && $0.id != "guests" && isWanted($0) }.sorted { $0.key < $1.key }.randomElement(using: &random)
            }
            func edit(_ row: SyncRecord?, _ field: String, _ value: SyncValue) {
                guard var row else { return }
                row[field] = value
                row["updatedAt"] = .date(F.at(clock))
                me.write(row)
            }
            func isMine(_ row: SyncRecord) -> Bool { row.string("ownerAccountID") == nil && row.string("authorAccountID") ?? SyncAccountMap.localAlias == SyncAccountMap.localAlias }
            switch Int.random(in: 0..<12, using: &random) {
            case 0, 1:
                // The partner cannot choose the place the guest named: they do not see it.
                let photo = some(.mediaItem), place = ["pin", "other", "p\(step)"].randomElement(using: &random)!
                edit(photo, "placeID", .reference(place == "pin" && !isOwner ? "other" : place))
            case 2, 3: edit(some(.mediaItem), "width", .int(step))
            case 4: edit(some(.memory, isMine), "text", .string("edit \(step)"))
            case 5, 6:
                if let photo = some(.mediaItem) { me.write(F.memory("m\(step)", media: photo.id, text: "words \(step)", at: clock)) }
            case 7:
                if let memory = some(.memory) { me.write(F.comment("c\(step)", memory: memory.id, parent: nil, text: "reply \(step)", at: clock)) }
            case 8:
                if let gone = some([.memory, .mediaItem].randomElement(using: &random)!, isMine) { _ = me.applyDeletion(gone.key) }
            case 9:
                // The partner brings a photo, at times one taken out before.
                if !isOwner, let trip = some(.trip) {
                    var photo = F.media("theirs\(Int.random(in: 0..<3, using: &random))", trip: trip.id, place: "other")
                    photo["updatedAt"] = .date(F.at(clock))
                    if me.record(for: photo.key) == nil { me.write(photo) }
                }
            case 10:
                waits = true
                try start()
            default:
                waits = false
                view.guests = guests
            }
            if Bool.random(using: &random) { passes(Int.random(in: 0..<3, using: &random), at: clock) }
        }
        waits = false
        view.guests = guests
        for _ in 0..<4 { passes(2, at: 2_000) }
        XCTAssertEqual(theirs.records.values.filter { $0.id == "guests" }, [], "seed \(seed)")
        // Not when: choosing the place a photo has already is a change for
        // someone who was not shown that place.
        return library.records.filter { $0.key.type != .place && $0.key.id != "guests" }.mapValues { row in
            var row = row
            row.fields["updatedAt"] = nil
            return row
        }
    }

    func testTheTwoPeoplesThingsEndTheSameWithAGuest() throws {
        for seed in 1...40 {
            let alone = try run(seed: UInt64(seed), withGuest: false), together = try run(seed: UInt64(seed), withGuest: true)
            XCTAssertGreaterThan(alone.count, 4)
            for key in Set(alone.keys).union(together.keys) where alone[key] != together[key] {
                XCTFail("seed \(seed): \(key) alone \(String(describing: alone[key]?.fields)), with a guest \(String(describing: together[key]?.fields))")
            }
        }
    }
}
