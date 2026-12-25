import XCTest
@testable import MomentsCore

/// One owner and three guests, each in a zone of their own, doing whatever
/// people do in any order. No zone may ever hold anything of a third person.
final class GuestZoneModelTests: XCTestCase {
    private let ownerID = "acct-owner"
    private let guestIDs = ["acct-xena", "acct-yuri", "acct-zoe"]

    private final class Side {
        let library: InMemorySyncLocalStore
        let view: GuestZoneView
        let coordinator: SyncCoordinator
        let driver: InMemorySyncDriver
        let folder = SyncFixtures.temporaryFolder()
        var trips: Set<String> = []

        init(library: InMemorySyncLocalStore, side: GuestZoneView.Side, me: String, other: String, server: InMemorySyncServer) throws {
            self.library = library
            let view = GuestZoneView(library: library, side: side, currentAccountID: me, otherAccountID: other)
            self.view = view
            coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: me, partnerAccountID: other),
                state: try SyncStateStore(folder: folder),
                database: side == .owner ? .privateDatabase : .sharedDatabase, local: view
            )
            coordinator.pushOnly = { view.maySend($0) }
            view.isInZone = { [weak coordinator] in coordinator?.isInZone($0) == true }
            driver = InMemorySyncDriver(coordinator: coordinator, server: server)
        }

        func pass(scope: Set<String>, at now: Date) {
            driver.fetch()
            let snapshot = view.visible(library.records.values.sorted { $0.key < $1.key })
            let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(scope), records: snapshot, coupleRitualsEnabled: true, voiceMemoriesEnabled: true)
            coordinator.reconcileSharedSnapshot(snapshot, keys: keys, memoryChanges: nil)
            driver.send(now: now)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    func testNoZoneEverHoldsAnythingOfAThirdPerson() throws {
        for seed in 1...40 { try run(seed: UInt64(seed)) }
    }

    private func run(seed: UInt64) throws {
        var random = SeededGenerator(seed: seed)
        let library = InMemorySyncLocalStore()
        let servers = guestIDs.map { _ in InMemorySyncServer() }
        let owners = try guestIDs.indices.map { try Side(library: library, side: .owner, me: ownerID, other: guestIDs[$0], server: servers[$0]) }
        let guests = try guestIDs.indices.map { try Side(library: InMemorySyncLocalStore(), side: .guest, me: guestIDs[$0], other: ownerID, server: servers[$0]) }
        var clock = 0.0
        for trip in 0..<3 {
            library.write(SyncFixtures.trip("trip\(trip)"))
            for photo in 0..<2 { library.write(SyncFixtures.media("p\(trip)\(photo)", trip: "trip\(trip)", place: "spot")) }
        }
        library.write(SyncFixtures.place("spot", name: "Spot"))
        for index in owners.indices { owners[index].trips = ["trip\(index)", "trip0"] }

        func check(_ step: Int) {
            for index in guestIDs.indices {
                let strangers = guestIDs.filter { $0 != guestIDs[index] }
                for type in SyncRecordType.allCases {
                    for record in servers[index].records(of: type) {
                        let text = record.id + record.fields.values.map(\.canonicalText).joined(separator: " ")
                        for stranger in strangers where text.contains(stranger) {
                            XCTFail("seed \(seed), step \(step): zone \(index) holds \(record.key) of \(stranger)")
                        }
                    }
                }
            }
        }

        for step in 0..<60 {
            clock += 1
            let who = Int.random(in: 0..<3, using: &random)
            let me = Bool.random(using: &random) ? library : guests[who].library
            let name = me === library ? ownerID : guestIDs[who]
            let photos = me.records.values.filter { $0.type == .mediaItem }.sorted { $0.key < $1.key }
            let memories = me.records.values.filter { $0.type == .memory }.sorted { $0.key < $1.key }
            let comments = me.records.values.filter { $0.type == .comment }.sorted { $0.key < $1.key }
            let id = "s\(step)"
            switch Int.random(in: 0..<11, using: &random) {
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
                if me !== library, let trip = me.records.values.first(where: { $0.type == .trip }) {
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
            default:
                servers[who].isReachable.toggle()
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
            // Each guest has the chapters chosen for them, under the owner's
            // names, and no others.
            let trips = guests[index].library.records.values.filter { $0.type == .trip }
            XCTAssertEqual(Set(servers[index].records(of: .trip).map(\.id)), owners[index].trips, "seed \(seed)")
            for trip in library.records.values where trip.type == .trip {
                XCTAssertFalse(guestIDs.contains { trip.string("name")?.contains($0) == true }, "seed \(seed): a guest renamed the owner's chapter")
            }
            // The owner has every word that is in the zone.
            for word in servers[index].records(of: .memory) + servers[index].records(of: .comment) {
                XCTAssertNotNil(library.record(for: word.key), "seed \(seed): \(word.key)")
            }
            XCTAssertTrue(owners[index].trips.isSubset(of: Set(trips.map(\.id))), "seed \(seed)")
        }
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
