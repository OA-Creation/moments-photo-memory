import XCTest
@testable import MomentsCore

/// An owner with an iPhone, with or without a Mac, who shares with today's
/// partner and with two guests, one of whom has only an iPhone too. They do
/// whatever people do in any order. No zone may ever hold anything of someone
/// who is not in it, and nobody loses what they wrote.
final class PhoneGuestZoneModelTests: XCTestCase {
    private typealias F = SyncFixtures
    private static let owner = "acct-owner"
    private static let partner = "acct-partner"
    private static let guests = ["acct-xena", "acct-yuri"]

    /// What the owner chose for each guest, the same on both their devices.
    private final class Ledgers {
        var all: [GuestLedger] = PhoneGuestZoneModelTests.guests.map { .joined($0) }
        var known: KnownGuests { KnownGuests(ledgers: all, ownZone: .readToItsEnd, isFlagOn: true) }
    }

    /// One device's end of one zone.
    private final class End {
        let library: InMemorySyncLocalStore
        let coordinator: SyncCoordinator
        let driver: InMemorySyncDriver
        let folder = SyncFixtures.temporaryFolder()
        let writer: PhoneSyncWriter?
        /// Of a guest's iPhone: how often their own zone was read, or iCloud
        /// said that they have none.
        private var ownReads = 0
        /// Nil for what somebody else chose: all there is here.
        let trips: (() -> Set<String>)?
        let isGuestZone: Bool

        init(_ library: InMemorySyncLocalStore, view: SyncLocalStore, me: String, other: String, server: InMemorySyncServer,
             isPhone: Bool, trips: (() -> Set<String>)?, ledger: (() -> GuestLedger)?, isGuestZone: Bool, hasOwnZone: Bool = true) throws {
            (self.library, self.trips, self.isGuestZone) = (library, trips, isGuestZone)
            let state = try SyncStateStore(folder: folder)
            coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other), state: state,
                database: trips == nil ? .sharedDatabase : .privateDatabase, local: view
            )
            (view as? GuestZoneView)?.zoneVersion = { state.base(for: $0) }
            (view as? PartnerZoneView)?.zoneVersion = { state.base(for: $0) }
            coordinator.readsBeforeRemoving = true
            coordinator.zoneIsComplete = false
            // What is the owner's own is in their own zone too.
            if trips != nil {
                coordinator.otherZonesHold = { key in
                    let row = library.record(for: key)
                    let maker = row?.string("authorAccountID") ?? row?.string("ownerAccountID") ?? row?.string("accountID")
                    return row != nil && (maker == nil || maker == SyncAccountMap.localAlias)
                }
            }
            if !isPhone {
                writer = nil
            } else if isGuestZone {
                writer = PhoneSyncWriter(guestZone: coordinator, ledger: { ledger?() })
            } else {
                let chosen: () -> Set<String> = trips ?? { [] }
                writer = PhoneSyncWriter(coordinator: coordinator, zone: .shared, coupleRitualsEnabled: { false },
                                         libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: chosen))
                writer?.ownerRemovalScope = { .init(ids: Set(["trip0", "trip1", "trip2"]).subtracting(chosen())) }
            }
            driver = InMemorySyncDriver(coordinator: coordinator, server: server)
            guard isPhone, trips == nil else { return }
            coordinator.ownZone = .init(
                version: { hasOwnZone ? library.record(for: $0) : nil }, completedReads: { [unowned self] in hasOwnZone ? ownReads : 0 },
                knowsOnlyPart: { false })
            coordinator.ownZone?.isMissing = { !hasOwnZone }
            coordinator.ownZone?.missingAnswers = { [unowned self] in hasOwnZone ? 0 : ownReads }
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func pass(at now: Date) {
            ownReads += 1
            driver.fetch()
            coordinator.settleDroppedAfterFetch { _ in false }
            if driver.server.isReachable { coordinator.zoneIsComplete = true }
            guard coordinator.zoneIsComplete else { return }
            let all = library.records.values.sorted { $0.key < $1.key }
            if let writer {
                if isGuestZone {
                    writer.settleWholeZone(localRecords: all)
                } else {
                    writer.refreshRemovals()
                    writer.catchUp(localRecords: all)
                    writer.shareTrips(trips?() ?? [], localRecords: all)
                }
            } else {
                let view = coordinator.local
                let seen = (view as? PartnerZoneView)?.visible(all) ?? (view as? GuestZoneView)?.visible(all) ?? all
                let chosen: Set<String> = trips?() ?? Set(all.filter { $0.type == .trip }.map(\.id))
                let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(chosen), records: seen)
                coordinator.reconcileSharedSnapshot(seen, keys: keys, memoryChanges: nil)
            }
            driver.send(now: now)
        }
    }

    private struct Outcome { var leaks: [String] = [], arrived = 0, sentBack = 0, takenBack = 0, stillShared = 0 }

    private func run(seed: UInt64, hasMac: Bool) throws -> Outcome {
        var random = GuestRunGenerator(seed: seed), outcome = Outcome()
        let library = InMemorySyncLocalStore(), partnerLibrary = InMemorySyncLocalStore()
        let guestLibraries = Self.guests.map { _ in InMemorySyncLocalStore() }
        let ledgers = Ledgers()
        var partnerTrips: Set<String> = ["trip0"]
        for trip in 0..<3 {
            library.write(F.trip("trip\(trip)"))
            for photo in 0..<2 { library.write(F.media("p\(trip)\(photo)", trip: "trip\(trip)", place: "spot")) }
        }
        library.write(F.trip("private"))
        for guest in guestLibraries { guest.write(F.trip("guests-own")) }
        var spot = F.place("spot", name: "place of \(Self.owner)")
        spot.set("updatedBy", SyncAccountMap.localAlias)
        library.write(spot)
        for index in 0..<2 { ledgers.all[index].scope.record(tripIDs: ["trip0", "trip\(index)"], shared: true, at: F.at(0)) }

        let shared = InMemorySyncServer(), servers = Self.guests.map { _ in InMemorySyncServer() }
        func partnerEnd(isPhone: Bool) throws -> End {
            let view = PartnerZoneView(library: library, currentAccountID: Self.owner, partnerAccountID: Self.partner, guests: ledgers.known)
            return try End(library, view: view, me: Self.owner, other: Self.partner, server: shared, isPhone: isPhone,
                           trips: { partnerTrips }, ledger: nil, isGuestZone: false)
        }
        func guestEnd(_ index: Int, owner: Bool, isPhone: Bool) throws -> End {
            let store: InMemorySyncLocalStore = owner ? library : guestLibraries[index]
            let me: String = owner ? Self.owner : Self.guests[index], other: String = owner ? Self.guests[index] : Self.owner
            let view = GuestZoneView(library: store, side: owner ? .owner : .guest, currentAccountID: me, otherAccountID: other)
            let trips: (() -> Set<String>)? = owner ? { ledgers.all[index].sharedTripIDs } : nil
            return try End(store, view: view, me: me, other: other, server: servers[index], isPhone: isPhone,
                           trips: trips, ledger: owner ? { ledgers.all[index] } : nil, isGuestZone: true, hasOwnZone: seed % 2 == 0)
        }
        // Of each zone: the owner's iPhone, their Mac, and the other person.
        let phones = try [partnerEnd(isPhone: true)] + [0, 1].map { try guestEnd($0, owner: true, isPhone: true) }
        let macs = hasMac ? try [partnerEnd(isPhone: false)] + [0, 1].map { try guestEnd($0, owner: true, isPhone: false) } : []
        let others = try [End(partnerLibrary, view: partnerLibrary, me: Self.partner, other: Self.owner, server: shared, isPhone: false,
                              trips: nil, ledger: nil, isGuestZone: false)] + [0, 1].map { try guestEnd($0, owner: false, isPhone: $0 == 0) }
        let zones = [shared] + servers, people = [Self.partner] + Self.guests

        func check(_ step: Int) {
            for (index, server) in zones.enumerated() {
                let strangers: [String] = people.filter { $0 != people[index] }
                for type in SyncRecordType.allCases {
                    for record in server.records(of: type) {
                        let text: String = record.id + record.fields.values.map(\.canonicalText).joined(separator: " ")
                        for stranger in strangers where text.contains(stranger) {
                            outcome.leaks.append("seed \(seed), step \(step): zone of \(people[index]) holds \(record.key) of \(stranger)")
                        }
                    }
                }
            }
        }

        var clock = 0.0
        for step in 0..<120 {
            clock += 1
            let now = F.at(clock), who = Int.random(in: 0..<3, using: &random), isOwners = Bool.random(using: &random)
            let me: InMemorySyncLocalStore = isOwners ? library : others[who].library
            let name: String = isOwners ? Self.owner : people[who], id = "s\(step)"
            // Of the owner, only the iPhone in hand is told of an edit.
            let onPhone: [End] = isOwners ? (hasMac && Bool.random(using: &random) ? [] : phones) : [others[who]].filter { $0.writer != nil }
            func write(_ records: SyncRecord...) {
                for record in records {
                    var row = record
                    if row.type.spec.field("updatedAt") != nil { row.set("updatedAt", now) }
                    me.write(row)
                }
                for end in onPhone { end.writer?.saved(Set(records.map(\.key)), deleted: []) }
            }
            func some(_ type: SyncRecordType, _ isWanted: (SyncRecord) -> Bool = { _ in true }) -> SyncRecord? {
                me.records.values.filter { $0.type == type && isWanted($0) }.sorted { $0.key < $1.key }.randomElement(using: &random)
            }
            func isMine(_ record: SyncRecord) -> Bool { record.string("ownerAccountID") == nil || record.string("ownerAccountID") == SyncAccountMap.localAlias }
            switch Int.random(in: 0..<18, using: &random) {
            case 0, 1:
                if let photo = some(.mediaItem) { write(F.memory(id, media: photo.id, text: "words of \(name)", at: clock)) }
            case 2, 3:
                if let memory = some(.memory) {
                    let parent = some(.comment) { $0.string("memoryID") == memory.id }
                    let text = "reply of \(name) to \(parent?.string("text") ?? memory.string("text") ?? "nobody")"
                    write(F.comment(id, memory: memory.id, parent: parent?.id, text: text, at: clock))
                }
            case 4:
                if let photo = some(.mediaItem) {
                    var tag = F.tag("tag-" + id, name: "tag of \(name)"), link = F.mediaTag(media: photo.id, tag: "tag-" + id)
                    if step % 2 == 0 { tag.set("updatedBy", SyncAccountMap.localAlias); link.set("updatedBy", SyncAccountMap.localAlias) }
                    write(tag, link, F.favorite(media: photo.id, on: true, at: clock))
                }
            case 5:
                if isOwners, var trip = some(.trip) {
                    trip.set("name", "chapter by \(name)")
                    trip.set("updatedBy", SyncAccountMap.localAlias)
                    write(trip)
                }
            case 6:
                if !isOwners, let trip = some(.trip, { $0.id != "guests-own" }) {
                    var place = F.place("place-" + id, name: "place of \(name)")
                    place.set("updatedBy", SyncAccountMap.localAlias)
                    write(place, F.media("photo-" + id, trip: trip.id, place: place.id))
                }
            case 7:
                // The owner puts a photo of theirs at any pin, a guest's too.
                if isOwners, var photo = some(.mediaItem, isMine), let place = some(.place) {
                    photo.setReference("placeID", place.id)
                    write(photo)
                }
            case 8:
                let trip = "trip\(Int.random(in: 0..<3, using: &random))"
                if who == 0 {
                    partnerTrips.formSymmetricDifference([trip])
                } else {
                    let isShared: Bool = ledgers.all[who - 1].sharedTripIDs.contains(trip)
                    ledgers.all[who - 1].scope.record(tripID: trip, shared: !isShared, at: now)
                }
            case 9:
                if let word = some(.memory, { $0.string("authorAccountID") == SyncAccountMap.localAlias }) {
                    let answers: [SyncRecordKey] = me.records.values.filter { $0.type == .comment && $0.string("memoryID") == word.id }.map(\.key)
                    for key in [word.key] + answers { me.remove(key) }
                    for end in onPhone { end.writer?.saved([], deleted: Set([word.key] + answers)) }
                }
            case 10:
                // Two people have the same file.
                if !isOwners, who > 0, let trip = some(.trip, { $0.id != "guests-own" }), me.record(for: SyncRecordKey(.mediaItem, "p10")) == nil { write(F.media("p10", trip: trip.id)) }
            case 11:
                // Made private, or put back into any chapter.
                if isOwners, var photo = me.record(for: SyncRecordKey(.mediaItem, "p\(who)1")) {
                    photo.setReference("tripID", ["private", "trip0", "trip1", "trip2"].randomElement(using: &random))
                    write(photo)
                }
            case 12:
                // Into Recently Deleted, or out of it.
                if isOwners, var photo = me.record(for: SyncRecordKey(.mediaItem, "p\(who)1")) {
                    photo.fields["deletedAt"] = photo.fields["deletedAt"] == nil ? .date(now) : nil
                    write(photo)
                }
            case 13, 14:
                // A guest makes a photo of theirs private, or shares it again.
                if !isOwners, who > 0, var photo = some(.mediaItem, isMine),
                   let trip = some(.trip, { ($0.id == "guests-own") == (photo.string("tripID") != "guests-own") }) {
                    photo.setReference("tripID", trip.id)
                    write(photo)
                }
            default:
                zones[who].isReachable.toggle()
            }
            for end in phones + macs + others where Int.random(in: 0..<3, using: &random) == 0 { end.pass(at: now) }
            check(step)
        }

        for server in zones { server.isReachable = true }
        for round in 0..<5 {
            for end in phones + macs + others { end.pass(at: F.at(1_000)) }
            check(1_000 + round)
        }
        let settled = zones.map(\.latestToken)
        for _ in 0..<2 { for end in phones + macs + others { end.pass(at: F.at(2_000)) } }
        XCTAssertEqual(zones.map(\.latestToken), settled, "seed \(seed): the devices keep sending")

        for trip in 0..<3 {
            let mine = library.record(for: SyncRecordKey(.mediaItem, "p\(trip)0"))
            XCTAssertEqual(mine?.string("tripID"), "trip\(trip)", "seed \(seed)")
            XCTAssertTrue(mine.map(isOwn) == true, "seed \(seed)")
        }
        for (index, ledger) in ledgers.all.enumerated() {
            let guest = others[index + 1].library, server = servers[index]
            XCTAssertEqual(Set(server.records(of: .trip).map(\.id)), ledger.sharedTripIDs, "seed \(seed)")
            let photos: [SyncRecord] = library.records.values.filter {
                $0.type == .mediaItem && isOwn($0) && $0.fields["deletedAt"] == nil && ledger.sharedTripIDs.contains($0.string("tripID") ?? "")
            }
            for photo in photos where guest.record(for: photo.key).map(isOwn) != true {
                XCTAssertEqual(guest.record(for: photo.key)?.string("tripID"), photo.string("tripID"), "seed \(seed): \(photo.key)")
                for word in library.records.values where word.type == .memory && word.string("mediaID") == photo.id
                    && word.string("authorAccountID") == SyncAccountMap.localAlias {
                    XCTAssertEqual(guest.record(for: word.key)?.string("text"), word.string("text"), "seed \(seed): \(word.key)")
                    outcome.arrived += 1
                }
            }
            // Made private, a photo is gone with all the owner put on it.
            for row in server.records(of: .mediaItem) {
                guard let mine = library.record(for: row.key), isOwn(mine), row.string("ownerAccountID") == Self.owner else { continue }
                XCTAssertTrue(ledger.sharedTripIDs.contains(mine.string("tripID") ?? ""), "seed \(seed): \(row.key) is private")
                XCTAssertEqual(row.fields["deletedAt"], mine.fields["deletedAt"], "seed \(seed): \(row.key)")
            }
            // Not where the guest has the same file: their photo stays, and
            // so do the owner's words on it.
            let theirs: Set<String> = Set(server.records(of: .mediaItem).filter { $0.string("ownerAccountID") == Self.guests[index] }.map(\.id))
            for word in server.records(of: .memory) where word.string("authorAccountID") == Self.owner {
                guard let photo = library.record(for: SyncRecordKey(.mediaItem, word.string("mediaID") ?? "")),
                      isOwn(photo), !theirs.contains(photo.id) else { continue }
                XCTAssertTrue(ledger.sharedTripIDs.contains(photo.string("tripID") ?? ""), "seed \(seed): \(word.key) is private")
            }
            // Nor does the zone keep what a guest made private, or their words on it.
            for photo in guest.records.values where photo.type == .mediaItem && isOwn(photo) {
                let row = server.records(of: .mediaItem).first { $0.id == photo.id }
                if let row, row.string("ownerAccountID") != Self.guests[index] { continue }
                guard server.records(of: .trip).contains(where: { $0.id == photo.string("tripID") }) else {
                    XCTAssertNil(row, "seed \(seed): \(photo.key) of \(Self.guests[index]) is private")
                    for word in server.records(of: .memory) where word.string("mediaID") == photo.id {
                        XCTAssertNotEqual(word.string("authorAccountID"), Self.guests[index], "seed \(seed): \(word.key) is private")
                    }
                    outcome.takenBack += 1
                    continue
                }
                XCTAssertNotNil(row, "seed \(seed): \(photo.key) of \(Self.guests[index]) is shared")
                outcome.stillShared += 1
            }
            // What a guest wrote on the owner's photo came here.
            for word in server.records(of: .memory) + server.records(of: .comment) where library.record(for: word.key) != nil {
                if word.string("authorAccountID") == Self.guests[index] { outcome.sentBack += 1 }
            }
        }
        return outcome
    }

    private func isOwn(_ photo: SyncRecord) -> Bool {
        let account: String? = photo.string("ownerAccountID")
        return account == nil || account == SyncAccountMap.localAlias
    }

    private func check(hasMac: Bool, seeds: ClosedRange<Int>) throws {
        var arrived = 0, sentBack = 0, takenBack = 0, stillShared = 0
        for seed in seeds {
            let outcome = try run(seed: UInt64(seed), hasMac: hasMac)
            XCTAssertEqual(outcome.leaks.prefix(3), [])
            arrived += outcome.arrived
            sentBack += outcome.sentBack
            takenBack += outcome.takenBack
            stillShared += outcome.stillShared
        }
        XCTAssertGreaterThan(arrived, 20, "the runs share next to nothing")
        XCTAssertGreaterThan(sentBack, 20, "the guests bring next to nothing")
        XCTAssertGreaterThan(takenBack, 10, "the guests take next to nothing back")
        XCTAssertGreaterThan(stillShared, 10, "the guests share next to nothing")
    }

    func testAnOwnerWithOnlyAnIPhone() throws { try check(hasMac: false, seeds: 1...16) }
    func testAnOwnerWithAnIPhoneAndAMac() throws { try check(hasMac: true, seeds: 1...16) }
}
