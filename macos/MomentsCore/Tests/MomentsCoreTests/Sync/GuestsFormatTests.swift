import XCTest
@testable import MomentsCore

/// From the first guest on, my own zone is written in a format that a device
/// knowing no guests refuses (``SyncFormat/guests``): it would hand all it gets
/// to today's partner. It stops, and asks for the update.
/// The old device here is the package's coordinator without marks and guests.
final class GuestsFormatTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias W = SharedPeopleWorld

    private func round(_ world: W, _ times: Int = 1) throws { for _ in 0..<times { world.clock += 5; for device in world.devices { try world.pass(device) } } }

    /// The old device, with the own zone and `moments-shared`.
    private final class Old {
        let library = InMemorySyncLocalStore(), folder = F.temporaryFolder(), id = UUID().uuidString
        let accounts = SyncAccountMap(currentAccountID: W.me, partnerAccountID: W.partner)
        private var own: InMemorySyncDriver, shared: InMemorySyncDriver

        init(_ world: W) throws {
            library.deletesAlongAsTheAppDoes = true
            try SyncStateStore(folder: folder).saveSettings(.init(scope: .selectedTrips(world.scope[W.partner]!), partnerAccountID: W.partner, role: .owner, zoneOwnerName: nil))
            let (library, folder, accounts, id) = (library, folder, accounts, id)
            func end(_ zone: W.Zone, _ space: SyncSpace) throws -> InMemorySyncDriver {
                let state = try SyncStateStore(folder: space == .own ? SyncStateStore.engineFolder(accountFolder: folder, space: .own) : SyncStateStore.engineFolder(accountFolder: folder, role: .owner))
                let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: space, local: library)
                coordinator.coupleRitualsEnabled = { true }
                if space == .own { coordinator.formats = SyncDeviceRegistry(file: state.deviceListFile, deviceID: id, platform: "iOS", appVersion: "1.2.1", reads: 1) }
                return InMemorySyncDriver(coordinator: coordinator, server: zone.server)
            }
            own = try end(world.own, .own)
            shared = try end(world.zones[W.partner]!, .shared)
            let (mine, ours) = (own.coordinator, shared.coordinator)
            ours.ownZoneVersion = { [weak mine] in mine?.state.base(for: $0) }
            ours.otherZonesHold = { [weak mine] in mine?.isInZone($0) == true }
            mine.otherZonesHold = { [weak ours] in ours?.isInZone($0) == true }
            SyncCoordinator.join(shared: ours, own: mine)
        }
        deinit { try? FileManager.default.removeItem(at: folder) }

        private func passOwn(at clock: Double) {
            own.fetch(); own.coordinator.settleDroppedAfterFetch { _ in false }
            let rows = Array(library.records.values), abroad = own.coordinator.marks?.wordsAboutHosts ?? []
            let keys = OwnZoneScope(accounts: accounts, wordsAboutHosts: abroad, coupleRitualsEnabled: true).includedKeys(records: rows)
            own.coordinator.releaseHolds(outside: keys); own.coordinator.updateSharedKeys(keys)
            own.coordinator.reconcile(localRecords: rows.filter { keys.contains($0.key) })
            own.send(now: F.at(clock))
        }

        func pass(_ world: W) {
            passOwn(at: world.clock)
            shared.fetch(); shared.coordinator.settleDroppedAfterFetch { _ in false }
            let rows = Array(library.records.values), given = SharingScopeResolver.includedKeys(scope: .selectedTrips(world.scope[W.partner]!), records: rows, coupleRitualsEnabled: true)
            shared.coordinator.reconcileSharedSnapshot(rows, keys: given, memoryChanges: nil)
            shared.send(now: F.at(world.clock))
        }

        /// The new version opens the same library, and syncs its own zone.
        func update(at clock: Double) throws {
            try own.coordinator.flush(force: true)
            let state = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: folder, space: .own)), list = BroughtByOthers.list(accountFolder: folder)
            let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: library)
            list.begin(Array(library.records.values), me: W.me, everHadGuests: false)
            coordinator.coupleRitualsEnabled = { true }
            coordinator.marks = list
            coordinator.formats = SyncDeviceRegistry(file: state.deviceListFile, deviceID: id, platform: "iOS", appVersion: "new", reads: SyncFormat.newest(in: .own))
            own = InMemorySyncDriver(coordinator: coordinator, server: own.server, token: own.token)
            for _ in 0..<2 { passOwn(at: clock) }
        }
        var mustUpdate: Bool { own.coordinator.formats!.needsUpdate }
    }

    private func texts(_ server: InMemorySyncServer) -> Set<String> {
        Set([SyncRecordType.collectionMemory, .placeNote, .photoNote, .memory, .memoryRevision].flatMap { server.records(of: $0) }.compactMap { $0.string("text") })
    }

    /// It read the zone while I shared with the partner alone. Then a guest comes, and it
    /// has an edit, new words and a deletion of its own to send.
    func testAnOldDeviceStopsAtTheFirstGuestAndLosesNothing() throws {
        let world = W(isAlone: true), device = world.mine[0], day = SyncRecordKey(.collectionMemory, "day")
        world.write(world.chapterText(id: "day", scope: "day", key: "2023-11-14", source: nil, by: device), on: device)
        try round(world, 2)
        let old = try Old(world)
        old.pass(world)
        XCTAssertNotNil(old.library.record(for: day))
        XCTAssertFalse(old.mustUpdate)

        // The guest is there, and what they wrote goes under the text.
        for device in world.mine { device.list.guestsBegan() }
        let own = world.own.server, partner = world.zones[W.partner]!.server
        var text = device.library.record(for: day)!
        text["text"] = .string("FROM A GUEST"); text["updatedAt"] = .date(F.at(world.clock))
        world.write(text, on: device)
        // Before anything else, my own zone hears of it.
        try world.pass(device, closesAfterOwnZone: true)
        XCTAssertEqual(own.records(of: .collectionMemory).first { $0.string("text") == "FROM A GUEST" }.map(SyncFormat.format), SyncFormat.guests)

        var mine = old.library.record(for: day)!
        mine["text"] = .string("by the old device"); mine["updatedAt"] = .date(F.at(world.clock + 1))
        old.library.write(mine)
        old.library.write(F.memory("late", media: "p1", text: "words of the old device", at: world.clock))
        _ = old.library.applyDeletion(SyncRecordKey(.mediaItem, "p0"))
        let before = own.latestToken, photos = Set(partner.records(of: .mediaItem).map(\.id)), words = texts(partner)
        world.clock += 5
        for _ in 0..<3 { old.pass(world) }
        XCTAssertTrue(old.mustUpdate)
        XCTAssertEqual(own.latestToken, before, "it writes and deletes nothing in the own zone")
        XCTAssertNil(old.library.records.values.first { $0.string("text") == "FROM A GUEST" }, "it never gets it")
        // `moments-shared` gets what it did itself, and nothing else.
        XCTAssertEqual(Set(partner.records(of: .mediaItem).map(\.id)), photos.subtracting(["p0"]))
        XCTAssertEqual(texts(partner).subtracting(words), ["by the old device", "words of the old device"])

        // Updated, it sends what it had, and gets all the rest.
        try old.update(at: world.clock)
        XCTAssertFalse(old.mustUpdate)
        XCTAssertTrue(texts(own).isSuperset(of: ["words of the old device", "by the old device", "FROM A GUEST"]), "\(texts(own))")
        XCTAssertTrue(old.library.records.values.contains { $0.string("text") == "FROM A GUEST" })
        XCTAssertNil(own.records(of: .mediaItem).first { $0.string(SyncSchema.idField) == "p0" })
    }

    /// Being somebody's guest is enough, also while the list can't be read. With neither, the own zone never moves on.
    func testTheOwnZoneMovesOnWithTheFirstGuestAndNeverWithoutOne() throws {
        func formats(_ world: W) -> Set<Int> { Set(SyncRecordType.allCases.flatMap { world.own.server.records(of: $0) }.map(SyncFormat.format)) }
        for breaksList in [false, true] {
            let alone = W(isAlone: true), device = alone.mine[0]
            try round(alone, 2)
            if breaksList { XCTAssertTrue(try alone.breakOrMendList(device)) }
            alone.write(F.memory("m", media: "p0", text: "mine", at: 1), on: device)
            try round(alone, 3)
            XCTAssertEqual(formats(alone), [1])
            XCTAssertNotNil(alone.mine[1].library.record(for: SyncRecordKey(.memory, "m")))

            device.list.guestsBegan()
            alone.write(F.memory("n", media: "p0", text: "mine too", at: 2), on: device)
            try round(alone, 3)
            XCTAssertTrue(formats(alone).contains(2))
            XCTAssertNotNil(alone.mine[1].library.record(for: SyncRecordKey(.memory, "n")))
        }
    }

    func testWordsAboutAHostsChapterReachMyOtherDeviceAndNoHost() throws {
        let world = W(), device = world.mine[0]
        for guest in W.guests { world.end(guest) }
        try round(world, 2)
        world.write(world.chapterText(id: "about-h", scope: "trip", key: "h", source: nil, by: device), on: device)
        try round(world, 3)
        XCTAssertNotNil(world.mine[1].library.record(for: SyncRecordKey(.collectionMemory, "about-h")))
        XCTAssertEqual(world.zones[W.host]!.server.records(of: .collectionMemory).count, 0)
    }
}
