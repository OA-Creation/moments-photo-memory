import XCTest
@testable import MomentsCore

/// A device of mine that knows no guests (version 1.2.x) shares the own zone
/// with new ones. It would hand all it gets to today's partner, and delete
/// words about a host's chapter, so what may rest on a guest is written in a
/// format it refuses (``SyncFormat/guests``), once every device in use reads that.
/// The old device here is the package's coordinator without marks and guests;
/// v1.2.1's own package did the same in a run of its own.
final class GuestsFormatTests: XCTestCase {
    private typealias F = SyncFixtures
    private typealias W = SharedPeopleWorld
    private let x = "acct-xena"

    private func round(_ world: W, _ times: Int = 1) throws { for _ in 0..<times { world.clock += 5; for device in world.devices { try world.pass(device) } } }

    /// The old device, with the own zone and `moments-shared`.
    private final class Old {
        let library = InMemorySyncLocalStore(), own: InMemorySyncDriver, shared: InMemorySyncDriver, folder = F.temporaryFolder()
        let accounts = SyncAccountMap(currentAccountID: W.me, partnerAccountID: W.partner)
        var now = 0.0

        init(_ world: W) throws {
            library.deletesAlongAsTheAppDoes = true
            try SyncStateStore(folder: folder).saveSettings(.init(scope: .selectedTrips(world.scope[W.partner]!), partnerAccountID: W.partner, role: .owner, zoneOwnerName: nil))
            let (library, folder, accounts) = (library, folder, accounts)
            func end(_ zone: W.Zone, _ space: SyncSpace) throws -> InMemorySyncDriver {
                let state = try SyncStateStore(folder: space == .own ? SyncStateStore.engineFolder(accountFolder: folder, space: .own) : SyncStateStore.engineFolder(accountFolder: folder, role: .owner))
                let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: space, local: library)
                coordinator.coupleRitualsEnabled = { true }
                coordinator.formats = SyncDeviceRegistry(file: state.deviceListFile, deviceID: UUID().uuidString, platform: "iOS", appVersion: "1.2.1", reads: 1)
                return InMemorySyncDriver(coordinator: coordinator, server: zone.server)
            }
            own = try end(world.own, .own)
            shared = try end(world.zones[W.partner]!, .shared)
            shared.coordinator.ownZoneVersion = { [own] in own.coordinator.state.base(for: $0) }
            shared.coordinator.otherZonesHold = { [own] in own.coordinator.isInZone($0) }
            own.coordinator.otherZonesHold = { [shared] in shared.coordinator.isInZone($0) }
            SyncCoordinator.join(shared: shared.coordinator, own: own.coordinator)
        }
        deinit { try? FileManager.default.removeItem(at: folder) }

        func pass(_ world: W) {
            now = world.clock
            for driver in [own, shared] { driver.fetch(); driver.coordinator.settleDroppedAfterFetch { _ in false } }
            let rows = Array(library.records.values), trips = world.scope[W.partner]!
            let keys = OwnZoneScope(accounts: accounts, coupleRitualsEnabled: true).includedKeys(records: rows)
            own.coordinator.releaseHolds(outside: keys); own.coordinator.updateSharedKeys(keys)
            own.coordinator.reconcile(localRecords: rows.filter { keys.contains($0.key) }); own.send(now: F.at(now))
            shared.coordinator.reconcileSharedSnapshot(rows, keys: SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows, coupleRitualsEnabled: true), memoryChanges: nil)
            shared.send(now: F.at(now))
        }
        var mustUpdate: Bool { own.coordinator.formats!.needsUpdate }
    }

    private func texts(_ server: InMemorySyncServer) -> [String] {
        [SyncRecordType.collectionMemory, .placeNote, .photoNote, .memory, .memoryRevision].flatMap { server.records(of: $0) }.compactMap { $0.string("text") }.sorted()
    }

    /// A text that is under way in the old format, then gets a guest's note
    /// under it, words on a guest's copy, and words about a host's chapter.
    private func writeAll(_ world: W, on device: W.Device) {
        world.write(world.note(id: "gn", on: "g", by: device), on: device)
        var text = device.library.record(for: SyncRecordKey(.collectionMemory, "day"))!
        text["text"] = .string("FROM A GUEST"); text["sourceNoteID"] = .reference("gn"); text["updatedAt"] = .date(F.at(world.clock))
        world.write(text, on: device)
        world.write(world.chapterText(id: "about-h", scope: "trip", key: "h", source: nil, by: device), on: device)
    }

    private func begin() throws -> W {
        let world = W(), device = world.mine[0]
        try round(world, 2)
        world.addPhoto("g", trip: "t0", on: world.device(of: x))
        world.write(world.chapterText(id: "day", scope: "day", key: "2023-11-14", source: nil, by: device), on: device)
        try round(world, 2)
        return world
    }

    /// While the old device is in use, all that waits here, over a restart and
    /// a restore. Once it is updated, it goes by itself.
    func testWhatRestsOnAGuestWaitsForMyOldDevice() throws {
        for restores in [false, true] {
            let world = try begin(), old = try Old(world), device = world.mine[0], day = SyncRecordKey(.collectionMemory, "day")
            old.pass(world); try round(world)
            let before = texts(world.own.server)
            writeAll(world, on: device)
            if restores { _ = try world.backUpOrRestore(device); _ = try world.backUpOrRestore(device) } else { try world.quit(device) }
            for _ in 0..<3 { try round(world); old.pass(world) }
            XCTAssertEqual(texts(world.own.server), before, "nothing of it is there")
            XCTAssertFalse(old.mustUpdate)
            XCTAssertEqual(device.library.record(for: day)?.string("text"), "FROM A GUEST")
            XCTAssertFalse(texts(world.zones[W.partner]!.server).contains("FROM A GUEST"))
            // The same device, updated.
            let entry = world.own.server.deviceEntries(since: 0)!.first { $0.recordName == old.own.coordinator.formats!.ownRecordName }!
            _ = world.own.server.saveDevice(SyncDeviceRegistration(deviceID: old.own.coordinator.formats!.deviceID, platform: "iOS", appVersion: "new", reads: 2, writes: 1, lastSeen: F.at(world.clock)), systemFields: entry.systemFields, now: F.at(world.clock))
            try round(world, 3)
            XCTAssertEqual(world.mine[1].library.record(for: day)?.string("text"), "FROM A GUEST")
            XCTAssertNotNil(world.mine[1].library.record(for: SyncRecordKey(.collectionMemory, "about-h")))
            XCTAssertFalse(texts(world.zones[W.partner]!.server).contains("FROM A GUEST"))
            XCTAssertEqual(world.leaks, [])
        }
    }

    /// Away for more than 30 days, with an edit of the same text and a photo deleted: it stops,
    /// and writes and deletes nothing in the own zone. In `moments-shared` only these two
    /// things it did itself arrive; nothing it was not told of is handed on or taken out.
    func testAnOldDeviceThatComesBackStops() throws {
        let world = try begin(), old = try Old(world), device = world.mine[0]
        old.pass(world); try round(world)
        XCTAssertNotNil(old.library.record(for: SyncRecordKey(.collectionMemory, "day")))
        world.clock += 40 * 24 * 60 * 60
        writeAll(world, on: device)
        world.addPhoto("new", trip: "t0", on: device)
        try round(world, 3)
        XCTAssertTrue(texts(world.own.server).contains("FROM A GUEST"), "nobody waits for it any more")
        // What it did meanwhile.
        var mine = old.library.record(for: SyncRecordKey(.collectionMemory, "day"))!
        mine["text"] = .string("by the old device"); mine["updatedAt"] = .date(F.at(world.clock + 1))
        old.library.write(mine); old.own.coordinator.localRecordChanged(mine.key)
        let photo = SyncRecordKey(.mediaItem, "p0")
        _ = old.library.applyDeletion(photo)
        let own = world.own.server.latestToken, partner = world.zones[W.partner]!.server, photos = Set(partner.records(of: .mediaItem).map(\.id)), words = texts(partner)
        XCTAssertTrue(photos.isSuperset(of: ["p0", "new"]))
        world.clock += 5
        for _ in 0..<3 { old.pass(world) }
        XCTAssertTrue(old.mustUpdate)
        XCTAssertEqual(world.own.server.latestToken, own, "it wrote or deleted in the own zone")
        XCTAssertNil(old.library.records.values.first { $0.string("text") == "FROM A GUEST" || $0.id == "about-h" })
        XCTAssertFalse(texts(partner).contains("FROM A GUEST"))
        XCTAssertEqual(Set(partner.records(of: .mediaItem).map(\.id)), photos.subtracting(["p0"]))
        XCTAssertEqual(Set(texts(partner)).subtracting(words), ["by the old device"])
    }

    /// Being somebody's guest is enough, and with neither the own zone never moves on.
    func testWordsAboutAHostsChapterAloneMoveTheZoneOnAndNothingElseDoes() throws {
        func formats(_ world: W) -> Set<Int> { Set(SyncRecordType.allCases.flatMap { world.own.server.records(of: $0) }.map(SyncFormat.format)) }
        let world = W(), device = world.mine[0]
        for guest in W.guests { world.end(guest) }
        try round(world, 2)
        world.write(F.memory("m", media: "p0", text: "mine", at: 1), on: device)
        try round(world, 2)
        XCTAssertEqual(formats(world), [1])
        world.write(world.chapterText(id: "about-h", scope: "trip", key: "h", source: nil, by: device), on: device)
        try round(world, 3)
        XCTAssertEqual(world.own.server.records(of: .collectionMemory).map(SyncFormat.format), [2])
        XCTAssertNotNil(world.mine[1].library.record(for: SyncRecordKey(.collectionMemory, "about-h")))
        XCTAssertEqual(world.zones[W.host]!.server.records(of: .collectionMemory).count, 0)
        let alone = W(isAlone: true)
        try round(alone, 2)
        alone.write(world.chapterText(id: "day", scope: "day", key: "2023-11-14", source: nil, by: alone.mine[0]), on: alone.mine[0])
        XCTAssertTrue(try alone.breakOrMendList(alone.mine[0]))
        alone.write(F.memory("m", media: "p0", text: "mine", at: 1), on: alone.mine[0])
        try round(alone, 3)
        XCTAssertEqual(formats(alone), [1])
        XCTAssertNotNil(alone.mine[1].library.record(for: SyncRecordKey(.memory, "m")))
    }
}
