import XCTest
@testable import MomentsCore

/// One owner and three guests, each in a zone of their own, doing whatever
/// people do in any order. No zone may ever hold anything of a third person.
final class GuestZoneModelTests: XCTestCase {
    private let ownerID = "acct-owner"
    private let guestIDs = ["acct-xena", "acct-yuri", "acct-zoe"]

    private var arrived = 0, versions = 0

    /// A favorite's ID holds its person's account.
    private func accountsKey(_ row: SyncRecord, me: String) -> SyncRecordKey {
        SyncRecordKey(row.type, row.id.replacingOccurrences(of: me, with: SyncAccountMap.localAlias))
    }

    private final class Side {
        let library: InMemorySyncLocalStore
        let view: GuestZoneView
        let coordinator: SyncCoordinator
        let driver: InMemorySyncDriver
        let folder = SyncFixtures.temporaryFolder()
        var trips: Set<String> = []
        private let isOwner: Bool

        init(library: InMemorySyncLocalStore, side: GuestZoneView.Side, me: String, other: String, server: InMemorySyncServer, brought: BroughtByOthers = BroughtByOthers()) throws {
            self.library = library
            isOwner = side == .owner
            let view = GuestZoneView(library: library, side: side, currentAccountID: me, otherAccountID: other, brought: brought)
            self.view = view
            coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other),
                state: try SyncStateStore(folder: folder),
                database: side == .owner ? .privateDatabase : .sharedDatabase, local: view
            )
            view.zoneVersion = { [weak coordinator] in coordinator?.state.base(for: $0) }
            driver = InMemorySyncDriver(coordinator: coordinator, server: server)
        }

        func pass(scope: Set<String>, at now: Date) {
            driver.fetch()
            let snapshot = view.visible(library.records.values.sorted { $0.key < $1.key }, sharedTrips: isOwner ? scope : nil)
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(scope), records: snapshot, coupleRitualsEnabled: true, voiceMemoriesEnabled: true)
            coordinator.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
            driver.send(now: now)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    func testNoZoneEverHoldsAnythingOfAThirdPerson() throws {
        for seed in 1...20 { try run(seed: UInt64(seed)) }
        XCTAssertGreaterThan(arrived, 40, "the runs share next to nothing")
        XCTAssertGreaterThan(versions, 10, "hardly an earlier version arrives")
    }

    private func place(_ id: String, by name: String, at seconds: Double) -> SyncRecord {
        var place = SyncFixtures.place(id, name: "place of \(name)")
        place.set("updatedBy", SyncAccountMap.localAlias)
        place.set("updatedAt", SyncFixtures.at(seconds))
        return place
    }

    private func run(seed: UInt64) throws {
        var random = GuestRunGenerator(seed: seed)
        let library = InMemorySyncLocalStore()
        let servers = guestIDs.map { _ in InMemorySyncServer() }
        let list = BroughtByOthers()
        let owners = try guestIDs.indices.map { try Side(library: library, side: .owner, me: ownerID, other: guestIDs[$0], server: servers[$0], brought: list) }
        let guests = try guestIDs.indices.map { try Side(library: InMemorySyncLocalStore(), side: .guest, me: guestIDs[$0], other: ownerID, server: servers[$0]) }
        var clock = 0.0
        for trip in 0..<3 {
            library.write(SyncFixtures.trip("trip\(trip)"))
            for photo in 0..<2 { library.write(SyncFixtures.media("p\(trip)\(photo)", trip: "trip\(trip)", place: "spot")) }
        }
        library.write(place("spot", by: "the owner", at: 0))
        for index in owners.indices { owners[index].trips = ["trip\(index)", "trip0"] }

        // Photos that left a zone at some time, and those there now.
        var left = guestIDs.map { _ in Set<SyncRecordKey>() }
        var there = left

        func check(_ step: Int) {
            for index in guestIDs.indices {
                let now = Set(servers[index].records(of: .mediaItem).map(\.key))
                left[index].formUnion(there[index].subtracting(now))
                there[index] = now
                let strangers = guestIDs.filter { $0 != guestIDs[index] }
                for type in SyncRecordType.allCases {
                    for record in servers[index].records(of: type) {
                        // What a place is called is no secret, who named it is.
                        let fields = record.fields.filter { !(record.type == .place && $0.key == "name") }
                        let text = record.id + fields.values.map(\.canonicalText).joined(separator: " ")
                        for stranger in strangers where text.contains(stranger) {
                            XCTFail("seed \(seed), step \(step): zone \(index) holds \(record.key) of \(stranger)")
                        }
                    }
                }
            }
        }

        for step in 0..<120 {
            clock += 1
            let who = Int.random(in: 0..<3, using: &random)
            let me = Bool.random(using: &random) ? library : guests[who].library
            let name = me === library ? ownerID : guestIDs[who]
            let photos = me.records.values.filter { $0.type == .mediaItem }.sorted { $0.key < $1.key }
            let memories = me.records.values.filter { $0.type == .memory }.sorted { $0.key < $1.key }
            let comments = me.records.values.filter { $0.type == .comment }.sorted { $0.key < $1.key }
            let id = "s\(step)"
            switch Int.random(in: 0..<15, using: &random) {
            case 13:
                // Words change and keep their earlier version.
                if var mine = memories.filter({ $0.string("authorAccountID") == SyncAccountMap.localAlias }).randomElement(using: &random), let text = mine.string("text") {
                    me.write(SyncRecord(type: .memoryRevision, id: id, fields: [
                        "memoryID": .reference(mine.id), "text": .string(text), "editedBy": .string(SyncAccountMap.localAlias),
                        "editedAt": .date(SyncFixtures.at(clock)), "baseRevision": .int(1), "reason": .string("edit")]))
                    mine["text"] = .string("later words of \(name)")
                    mine["updatedAt"] = .date(SyncFixtures.at(clock))
                    me.write(mine)
                }
            case 0:
                if let photo = photos.randomElement(using: &random) { me.write(SyncFixtures.memory(id, media: photo.id, text: "words of \(name)", at: clock)) }
            case 1, 2:
                if let memory = memories.randomElement(using: &random) {
                    let parent = comments.filter { $0.string("memoryID") == memory.id }.randomElement(using: &random)
                    me.write(SyncFixtures.comment(id, memory: memory.id, parent: parent?.id, text: "reply of \(name) to \(parent?.string("text") ?? "nobody")", at: clock))
                }
            case 3:
                if let photo = photos.randomElement(using: &random) {
                    // The app does not always note who made a tag.
                    for var row in [SyncFixtures.tag("tag-" + id, name: "tag of \(name)"), SyncFixtures.mediaTag(media: photo.id, tag: "tag-" + id)] {
                        if step % 2 == 0 { row["updatedBy"] = .string(SyncAccountMap.localAlias) }
                        me.write(row)
                    }
                    me.write(SyncFixtures.favorite(media: photo.id, on: true, at: clock))
                }
            case 4:
                if var trip = me.records.values.filter({ $0.type == .trip }).min(by: { $0.key < $1.key }) {
                    trip.set("name", "chapter by \(name)")
                    trip.set("updatedAt", SyncFixtures.at(clock))
                    trip.set("updatedBy", SyncAccountMap.localAlias)
                    me.write(trip)
                }
            case 5:
                if me !== library, let trip = me.records.values.sorted(by: { $0.key < $1.key }).first(where: { $0.type == .trip }) {
                    me.write(SyncFixtures.media("photo-" + id, trip: trip.id))
                }
            case 6:
                let trip = "trip\(Int.random(in: 0..<3, using: &random))"
                if owners[who].trips.remove(trip) == nil { owners[who].trips.insert(trip) }
            case 7:
                if let mine = (memories + comments).filter({ $0.string("authorAccountID") == SyncAccountMap.localAlias }).randomElement(using: &random) {
                    me.remove(mine.key)
                }
            case 8:
                owners[who].pass(scope: owners[who].trips, at: SyncFixtures.at(clock))
            case 9:
                guests[who].pass(scope: Set(guests[who].library.records.values.filter { $0.type == .trip }.map(\.id)), at: SyncFixtures.at(clock))
            case 10:
                // Anyone names a pin, the other side's too.
                if let known = me.records.values.filter({ $0.type == .place }).sorted(by: { $0.key < $1.key }).randomElement(using: &random) {
                    me.write(place(known.id, by: name, at: clock))
                }
            case 11:
                // A photo with a place of its own; the owner puts one of
                // their photos at a place a guest brought.
                if me !== library, let trip = me.records.values.sorted(by: { $0.key < $1.key }).first(where: { $0.type == .trip }) {
                    me.write(place("place-" + id, by: name, at: clock))
                    me.write(SyncFixtures.media("photo-" + id, trip: trip.id, place: "place-" + id))
                } else if var photo = photos.first(where: { $0.id.hasPrefix("p") && !$0.id.hasPrefix("photo") }),
                          let brought = me.records.values.sorted(by: { $0.key < $1.key }).first(where: { $0.type == .place && $0.id != "spot" }) {
                    photo.setReference("placeID", brought.id)
                    photo.set("updatedAt", SyncFixtures.at(clock))
                    me.write(photo)
                }
            case 12:
                // The guest imported the same file as the owner.
                if me !== library, let trip = me.records.values.sorted(by: { $0.key < $1.key }).first(where: { $0.type == .trip }) {
                    let file = "p\(Int.random(in: 0..<3, using: &random))0"
                    if me.record(for: SyncRecordKey(.mediaItem, file)) == nil {
                        var copy = SyncFixtures.media(file, trip: trip.id)
                        copy.set("updatedAt", SyncFixtures.at(clock))
                        me.write(copy)
                    }
                }
            default:
                servers[who].isReachable.toggle()
            }
            // Devices sync far more often than people write.
            for index in guestIDs.indices {
                if Int.random(in: 0..<3, using: &random) == 0 { owners[index].pass(scope: owners[index].trips, at: SyncFixtures.at(clock)) }
                if Int.random(in: 0..<3, using: &random) == 0 { guests[index].pass(scope: Set(guests[index].library.records.values.filter { $0.type == .trip }.map(\.id)), at: SyncFixtures.at(clock)) }
            }
            check(step)
        }
        for server in servers { server.isReachable = true }
        for round in 0..<4 {
            for index in guestIDs.indices {
                owners[index].pass(scope: owners[index].trips, at: SyncFixtures.at(clock + 1_000))
                guests[index].pass(scope: Set(guests[index].library.records.values.filter { $0.type == .trip }.map(\.id)), at: SyncFixtures.at(clock + 1_000))
            }
            check(1_000 + round)
        }
        for index in guestIDs.indices {
            let settled = servers[index].latestToken
            for _ in 0..<2 {
                owners[index].pass(scope: owners[index].trips, at: SyncFixtures.at(clock + 2_000))
                guests[index].pass(scope: Set(guests[index].library.records.values.filter { $0.type == .trip }.map(\.id)), at: SyncFixtures.at(clock + 2_000))
            }
            XCTAssertEqual(servers[index].latestToken, settled, "seed \(seed): the two sides keep sending")
            // Nobody took the owner's photos over or moved them.
            for trip in 0..<3 {
                let mine = library.record(for: SyncRecordKey(.mediaItem, "p\(trip)0"))
                XCTAssertEqual(mine?.string("tripID"), "trip\(trip)", "seed \(seed)")
                XCTAssertNil(mine?.string("ownerAccountID"), "seed \(seed)")
            }
            // Each guest has the chapters chosen for them, under the owner's
            // names, and no others.
            let trips = guests[index].library.records.values.filter { $0.type == .trip }
            XCTAssertEqual(Set(servers[index].records(of: .trip).map(\.id)), owners[index].trips, "seed \(seed)")
            for trip in library.records.values where trip.type == .trip {
                XCTAssertFalse(guestIDs.contains { trip.string("name")?.contains($0) == true }, "seed \(seed): a guest renamed the owner's chapter")
            }
            // What the owner wrote on their photos of these chapters arrived.
            let photos = Set(library.records.values.filter {
                $0.type == .mediaItem && $0.string("ownerAccountID") == nil && owners[index].trips.contains($0.string("tripID") ?? "")
            }.map(\.id))
            for word in library.records.values where word.type == .memory && word.string("authorAccountID") == SyncAccountMap.localAlias
                && photos.contains(word.string("mediaID") ?? "") {
                XCTAssertEqual(guests[index].library.record(for: word.key)?.string("text"), word.string("text"), "seed \(seed): \(word.key)")
                arrived += 1
            }
            // And nothing on their photos of other chapters, though the guest
            // has the same file in the zone.
            for word in servers[index].records(of: .memory) + servers[index].records(of: .favorite) + servers[index].records(of: .mediaTag) {
                guard let own = library.record(for: word.key), own.string("mediaID").map({ library.record(for: SyncRecordKey(.mediaItem, $0)) })??.string("ownerAccountID") == nil,
                      own.string("authorAccountID") ?? own.string("accountID") ?? own.editor == SyncAccountMap.localAlias else { continue }
                XCTAssertTrue(photos.contains(own.string("mediaID") ?? ""), "seed \(seed): \(word.key) is about a private photo")
            }
            // The owner has every word in the zone, except on a photo that was
            // taken out, also when it came back: what others hung on it may
            // stay behind, as in `moments-shared`.
            let photosThere = there[index].subtracting(left[index])
            let held = photosThere.union(servers[index].records(of: .memory).filter { $0.anchorKeys().allSatisfy(photosThere.contains) }.map(\.key))
            for word in servers[index].records(of: .memory) + servers[index].records(of: .comment)
                where word.anchorKeys().allSatisfy(held.contains) {
                XCTAssertNotNil(library.record(for: word.key), "seed \(seed): \(word.key)")
            }
            // A new device of either person's reads the zone from the start,
            // in the order of the last changes, and gets all of it that comes
            // this way: a photo often comes after what is on it.
            for side in [GuestZoneView.Side.owner, .guest] {
                let store = InMemorySyncLocalStore(library.records.values.filter { side == .owner && $0.type == .trip })
                let ids = side == .owner ? (ownerID, guestIDs[index]) : (guestIDs[index], ownerID)
                let device = try Side(library: store, side: side, me: ids.0, other: ids.1, server: servers[index])
                let zone = Dictionary(uniqueKeysWithValues: SyncRecordType.allCases.flatMap { servers[index].records(of: $0) }.map { ($0.key, $0) })
                // Words whose photo is gone are tidied up, as today.
                func isWhole(_ row: SyncRecord) -> Bool {
                    let rests = GuestZoneView.restsOn(row)
                    return rests.isEmpty || rests.contains { zone[$0].map(isWhole) ?? false }
                }
                // One's own things come through one's own zone, but not words on the other's.
                func comesHere(_ row: SyncRecord) -> Bool {
                    if row.type == .trip { return side == .guest }
                    return row.maker == ids.1 || row.anchorKeys(includingTrip: false).contains { zone[$0].map(comesHere) ?? false }
                }
                for _ in 0..<2 { device.pass(scope: owners[index].trips, at: SyncFixtures.at(clock + 3_000)) }
                for row in zone.values where isWhole(row) && comesHere(row) {
                    let key = accountsKey(row, me: ids.0)
                    XCTAssertNotNil(store.record(for: key), "seed \(seed): \(key) never reaches a new device of \(side)")
                    if row.type == .memoryRevision { versions += 1 }
                }
            }
            XCTAssertTrue(owners[index].trips.isSubset(of: Set(trips.map(\.id))), "seed \(seed)")
        }
    }
}

struct GuestRunGenerator: RandomNumberGenerator {
    var state: UInt64
    /// Not a multiple of the step below: the runs would then share one stream.
    init(seed: UInt64) { state = (seed &* 0xD134_2543_DE82_EF95) ^ (seed << 29) }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
