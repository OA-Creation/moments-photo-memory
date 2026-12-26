import Foundation
@testable import MomentsCore

/// A random day of two people who share with nobody else, two devices each.
/// Written with nothing but what version 1.2.1 has, so that this very file
/// also runs there (``NoGuestTests`` says how).
final class TwoPeopleDay {
    private typealias F = SyncFixtures
    static let me = "acct-me", partner = "acct-partner"

    final class Device {
        let account: String, other: String, folder = SyncFixtures.temporaryFolder(), id: String
        let library = InMemorySyncLocalStore()
        var own: InMemorySyncDriver!, shared: InMemorySyncDriver!, isOnline = true
        init(_ account: String, _ other: String, _ id: String) {
            (self.account, self.other, self.id) = (account, other, id)
            library.deletesAlongAsTheAppDoes = true
        }
        deinit { try? FileManager.default.removeItem(at: folder) }
        var isMine: Bool { account == TwoPeopleDay.me }
        var rows: [SyncRecord] { library.records.values.sorted { $0.key < $1.key } }
    }

    /// What a version adds for people with guests, if there is anything.
    struct Additions {
        var begin: (Device) -> Void = { _ in }
        var sharedStore: (Device) throws -> SyncLocalStore = { $0.library }
        var ownRegistry: (Device, URL) -> SyncDeviceRegistry = { SyncDeviceRegistry(file: $1, deviceID: $0.id, platform: "macOS", appVersion: "x") }
        var connect: (Device) -> Void = { _ in }
        var wrote: (Device, SyncRecord) -> Void = { _, _ in }
        var look: (Device) -> Void = { _ in }
    }

    let devices: [Device], additions: Additions
    let ownServers = [me: InMemorySyncServer(), partner: InMemorySyncServer()], sharedServer = InMemorySyncServer()
    private var random: SplitMix, clock = 100.0, count = 0, scope: Set<String> = ["t0", "t1"]

    private struct SplitMix {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(bound))
        }
    }

    init(seed: UInt64, additions: Additions = .init()) throws {
        (random, self.additions) = (SplitMix(state: seed), additions)
        devices = [Device(Self.me, Self.partner, "a"), Device(Self.me, Self.partner, "b"), Device(Self.partner, Self.me, "c"), Device(Self.partner, Self.me, "d")]
        for device in devices { try start(device) }
        for trip in ["t0", "t1", "private"] { save(F.trip(trip, name: trip), on: devices[0]) }
        save(F.place("home", name: "home"), on: devices[0])
        for index in 0..<4 { addPhoto("p\(index)", trip: index < 3 ? "t\(index / 2)" : "private", on: devices[0]) }
    }

    private func start(_ device: Device, tokens: (own: Int, shared: Int) = (0, 0)) throws {
        additions.begin(device)
        let accounts = SyncAccountMap(currentAccountID: device.account, partnerAccountID: device.other), isMine = device.isMine
        try SyncStateStore(folder: device.folder).saveSettings(.init(scope: .selectedTrips(scope), partnerAccountID: device.other, role: isMine ? .owner : .participant, zoneOwnerName: nil))
        let ownState = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: device.folder, space: .own))
        let own = SyncCoordinator(accounts: accounts, state: ownState, database: .privateDatabase, space: .own, local: device.library)
        let shared = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: device.folder, role: isMine ? .owner : .participant)),
                                     database: device.isMine ? .privateDatabase : .sharedDatabase, space: .shared, local: try additions.sharedStore(device))
        own.formats = additions.ownRegistry(device, ownState.deviceListFile)
        for coordinator in [own, shared] { coordinator.coupleRitualsEnabled = { true } }
        shared.ownZoneVersion = { [weak own] in own?.state.base(for: $0) }
        shared.otherZonesHold = { [weak own] in own?.isInZone($0) == true }
        shared.ownZoneDropped = { [weak own] in own?.hasDropped($0) == true }
        own.otherZonesHold = { [weak shared] in shared?.isInZone($0) == true }
        SyncCoordinator.join(shared: shared, own: own)
        device.own = InMemorySyncDriver(coordinator: own, server: ownServers[device.account]!, token: tokens.own)
        device.shared = InMemorySyncDriver(coordinator: shared, server: sharedServer, token: tokens.shared)
        additions.connect(device)
    }

    /// The app is closed and opened again: what is on disk stays.
    private func relaunch(_ device: Device) throws {
        let tokens = (device.own.token, device.shared.token)
        for driver in [device.own!, device.shared!] { try driver.coordinator.flush(force: true) }
        try start(device, tokens: tokens)
    }

    private func save(_ row: SyncRecord, on device: Device) {
        device.library.write(row)
        additions.wrote(device, row)
    }

    private func addPhoto(_ id: String, trip: String, on device: Device) {
        var photo = F.media(id, trip: trip, place: "home")
        photo["updatedAt"] = .date(F.at(clock))
        save(photo, on: device)
    }

    private func pass(_ device: Device) {
        guard device.isOnline else { return }
        device.own.fetch(); device.own.coordinator.settleDroppedAfterFetch { _ in false }
        device.shared.fetch(); device.shared.coordinator.settleDroppedAfterFetch { _ in false }
        additions.look(device)
        for _ in 0..<2 {
            let rows = device.rows, own = device.own.coordinator, shared = device.shared.coordinator
            let others = Set(rows.filter { $0.type == .trip && ($0.id.hasPrefix("h") == device.isMine) }.map(\.id))
            let keys = OwnZoneScope(accounts: own.accounts, othersTrips: others, coupleRitualsEnabled: true).includedKeys(records: rows)
            own.releaseHolds(outside: keys); own.updateSharedKeys(keys)
            own.reconcile(localRecords: rows.filter { keys.contains($0.key) })
            device.own.send(now: F.at(clock))
            let trips = device.isMine ? scope : Set(rows.filter { $0.type == .trip }.map(\.id))
            let given = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows, coupleRitualsEnabled: true)
            shared.releaseHolds(outside: given)
            shared.reconcileSharedSnapshot(rows, keys: given, memoryChanges: nil)
            device.shared.send(now: F.at(clock))
        }
    }

    private func pick(_ type: SyncRecordType, on device: Device, where fits: (SyncRecord) -> Bool = { _ in true }) -> SyncRecord? {
        let rows = device.rows.filter { $0.type == type && fits($0) }
        return rows.isEmpty ? nil : rows[random.next(rows.count)]
    }

    private func words(_ type: SyncRecordType, _ id: String, _ fields: [String: SyncValue]) -> SyncRecord {
        var record = SyncRecord(type: type, id: id, fields: ["createdAt": .date(F.at(clock)), "updatedAt": .date(F.at(clock)), "authorAccountID": .string(SyncAccountMap.localAlias), "updatedBy": .string(SyncAccountMap.localAlias)])
        for (name, value) in fields { record[name] = value }
        return SyncSchema.sanitized(record)
    }

    private func act(on device: Device) throws {
        clock += Double(1 + random.next(9)); count += 1
        let id = "s\(count)", now = SyncValue.date(F.at(clock)), text = SyncValue.string("text \(count)")
        switch random.next(18) {
        case 0: addPhoto(id, trip: device.isMine ? ["t0", "t1", "private"][random.next(3)] : ["t0", "t1"][random.next(2)], on: device)
        case 1, 2: if let photo = pick(.mediaItem, on: device) { save(F.memory(id, media: photo.id, text: "text \(count)", at: clock), on: device) }
        case 3: if let memory = pick(.memory, on: device) { save(F.comment(id, memory: memory.id, text: "text \(count)", at: clock), on: device) }
        case 4: if let photo = pick(.mediaItem, on: device) { save(F.favorite(media: photo.id, on: random.next(3) > 0, at: clock), on: device) }
        case 5: if let photo = pick(.mediaItem, on: device) { save(words(.photoNote, id, ["mediaID": .reference(photo.id), "text": text]), on: device) }
        case 6, 7:
            // A text about a place or a chapter, first written or changed.
            let isPlace = random.next(2) == 0, type: SyncRecordType = isPlace ? .placeNote : .collectionMemory
            if var there = pick(type, on: device, where: { [nil, SyncAccountMap.localAlias, device.account].contains($0.string("authorAccountID")) }) {
                let version = words(.memoryRevision, id, ["memoryID": .reference(there.id), "text": there["text"] ?? text, "editedBy": .string(SyncAccountMap.localAlias), "editedAt": now, "baseRevision": .int(1), "reason": .string("edit")])
                there["text"] = text; there["updatedAt"] = now
                if let note = pick(.photoNote, on: device) { there["sourceNoteID"] = .reference(note.id) }
                save(version, on: device); save(there, on: device)
            } else if isPlace {
                save(words(type, id, ["placeID": .reference("home"), "text": text]), on: device)
            } else if let trip = pick(.trip, on: device) {
                save(words(type, id, ["scopeRaw": .string("trip"), "scopeKey": .string(trip.id), "text": text]), on: device)
            }
        case 8, 9: if var memory = pick(.memory, on: device, where: { [SyncAccountMap.localAlias, device.account].contains($0.string("authorAccountID")) }) {
            memory["text"] = text; memory["updatedAt"] = now
            save(memory, on: device)
        }
        case 10: if let gone = pick([SyncRecordType.memory, .comment, .photoNote, .mediaItem, .placeNote][random.next(5)], on: device) { _ = device.library.applyDeletion(gone.key) }
        case 11: if device.isMine, var photo = pick(.mediaItem, on: device) {
            photo["tripID"] = .reference(["t0", "t1", "private"][random.next(3)]); photo["updatedAt"] = now
            save(photo, on: device)
        }
        case 12: if let photo = pick(.mediaItem, on: device) {
            let tag = F.tag("tag\(random.next(3))", name: "tag")
            if device.library.record(for: tag.key) == nil { save(tag, on: device) }
            save(F.mediaTag(media: photo.id, tag: tag.id), on: device)
        }
        case 13: if let link = pick(.mediaTag, on: device) { _ = device.library.applyDeletion(link.key) }
        case 14: if var trip = pick(.trip, on: device) { trip["name"] = text; trip["updatedAt"] = now; save(trip, on: device) }
        case 15: device.isOnline.toggle()
        case 16: try relaunch(device)
        default: if random.next(2) == 0 { scope = scope.contains("t1") ? ["t0"] : ["t0", "t1"] }
        }
    }

    /// Plays it, lets all devices meet, and says what each zone and each library ends with.
    func play(steps: Int = 60) throws -> [String] {
        for _ in 0..<steps {
            let device = devices[random.next(4)]
            try act(on: device)
            if random.next(2) == 0 { pass(devices[random.next(4)]) }
        }
        for device in devices { device.isOnline = true }
        for _ in 0..<4 { clock += 5; for device in devices { pass(device) } }
        func lines(_ rows: [SyncRecord]) -> [String] {
            // The one field a newer version adds, in the own zone.
            rows.map { row in "\(row.key) " + row.fields.filter { $0.key != "restsOn" }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") }.sorted()
        }
        func server(_ server: InMemorySyncServer) -> [String] { lines(SyncRecordType.allCases.flatMap { server.records(of: $0) }) }
        var all: [String] = ["own zone of me:"] + server(ownServers[Self.me]!)
        all += ["own zone of the partner:"] + server(ownServers[Self.partner]!)
        all += ["shared zone:"] + server(sharedServer)
        for device in devices { all += ["library \(device.id):"] + lines(device.rows) }
        return all
    }

    /// FNV-1a, the same in every version.
    static func digest(_ lines: [String]) -> String {
        String(lines.joined(separator: "\n").utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3 }, radix: 16)
    }
}
