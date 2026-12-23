import Foundation
import XCTest
@testable import MomentsCore

/// Owner share: a trip left the share and its removal is still queued here
/// when a change from elsewhere arrives. The change is merged into the
/// library first; the removal waits until the library is saved, and still
/// goes out. Nothing written here since goes into the zone.
final class LateExitChangeTests: XCTestCase {
    private typealias F = SyncFixtures
    private let trip = F.trip("chosen"), next = F.trip("next"), secret = F.trip("secret")
    private let photo = F.media("photo", trip: "chosen")
    private let words = F.memory("words", media: "photo", text: "first")

    private var server: InMemorySyncServer!
    private var folders: [URL] = []

    override func setUp() { server = InMemorySyncServer() }

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    private func open(_ rows: [SyncRecord], folder: URL? = nil) throws -> SimulatedDevice {
        let place = folder ?? F.temporaryFolder()
        if folder == nil { folders.append(place) }
        return try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                   database: .privateDatabase, records: rows, stateFolder: place)
    }

    private func rows(of device: SimulatedDevice) -> [SyncRecord] { Array(device.local.records.values) }

    private func resolve(_ device: SimulatedDevice, trips: Set<String>, snapshot: Bool) {
        let rows = rows(of: device)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows)
        if snapshot {
            device.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
        } else {
            device.coordinator.updateSharedKeys(keys)
            device.coordinator.reconcile(localRecords: rows)
        }
    }

    private func share(_ trips: Set<String>, on device: SimulatedDevice) throws {
        var settings = device.coordinator.state.loadSettings()
        settings.scope = .selectedTrips(trips)
        try device.coordinator.state.saveSettings(settings)
    }

    /// `chosen` was shared and in the zone, then left the share. Its
    /// removal is queued and saved, not sent.
    private func unshared(_ more: [SyncRecord] = [], keeping kept: Set<String> = [], snapshot: Bool) throws -> SimulatedDevice {
        let device = try open([trip, photo, words] + more)
        try share(kept.union([trip.id]), on: device)
        resolve(device, trips: kept.union([trip.id]), snapshot: snapshot)
        device.driver.sync()
        XCTAssertTrue(inZone(words.key))
        try share(kept, on: device)
        resolve(device, trips: kept, snapshot: snapshot)
        XCTAssertEqual(device.coordinator.pending.pending(words.key)?.operation, .delete)
        try device.coordinator.flush(force: true)
        return device
    }

    private func reopen(_ device: SimulatedDevice) throws -> SimulatedDevice {
        try open(rows(of: device), folder: device.folder)
    }

    private func zoneCopy(_ key: SyncRecordKey) -> (row: SyncRecord, name: String, tag: Data)? {
        for case let .saved(row, name, tag) in server.changes(since: 0)?.changes ?? []
        where row.type == key.type && (row.string(SyncSchema.idField) ?? row.id) == key.id {
            return (row, name, tag)
        }
        return nil
    }

    private func inZone(_ key: SyncRecordKey) -> Bool { zoneCopy(key) != nil }

    /// Another device's save over the zone's copy.
    private func elsewhere(_ key: SyncRecordKey, at seconds: Double, _ fields: [String: SyncValue]) throws {
        var copy = try XCTUnwrap(zoneCopy(key))
        for (name, value) in fields { copy.row[name] = value }
        copy.row["updatedAt"] = .date(F.at(seconds))
        guard case .saved? = server.save(copy.row, recordName: copy.name, systemFields: copy.tag)
        else { return XCTFail("The server should store the change") }
    }

    private func tripID(_ device: SimulatedDevice) -> String? { device.local.record(for: photo.key)?.string("tripID") }

    private func keptWords(_ device: SimulatedDevice) -> [String] {
        rows(of: device).filter { $0.type == .memoryRevision }.compactMap { $0.string("text") }.sorted()
    }

    private func expectNothingLeft(_ device: SimulatedDevice, _ name: String, line: UInt = #line) {
        for row in [trip, photo, words] { XCTAssertFalse(inZone(row.key), "\(row.key), \(name)", line: line) }
        XCTAssertTrue(server.records(of: .memoryRevision).isEmpty, name, line: line)
        XCTAssertTrue(device.coordinator.pending.isEmpty, name, line: line)
        XCTAssertNil(device.coordinator.pending.exitedWrites, name, line: line)
    }

    private func eachMode(_ body: (Bool, String) throws -> Void) rethrows {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            try body(snapshot, "snapshot \(snapshot)")
        }
    }

    func testAChangeThatArrivesBeforeTheRemovalGoesOutIsKept() throws {
        for (order, restart) in [("fetch first", false), ("fetch first", true), ("scope first", true), ("queue lost", true)] {
            try eachMode { snapshot, mode in
                let name = "\(order), restart \(restart), \(mode)"
                var device = try unshared(snapshot: snapshot)
                try elsewhere(trip.key, at: 100, ["name": .string("Renamed by them")])
                try elsewhere(words.key, at: 100, ["text": .string("other Mac")])
                if order == "queue lost" { try device.coordinator.state.savePending(SyncPendingQueue()) }
                if restart { device = try reopen(device) }
                if order == "scope first" { resolve(device, trips: [], snapshot: snapshot) }
                device.driver.sync()
                XCTAssertEqual(device.local.record(for: trip.key)?.string("name"), "Renamed by them", name)
                XCTAssertEqual(device.text(of: words.id), "other Mac", name)
                XCTAssertTrue(keptWords(device).isEmpty, name)
                for _ in 0..<2 { resolve(device, trips: [], snapshot: snapshot); device.driver.sync() }
                XCTAssertEqual(device.text(of: words.id), "other Mac", name)
                expectNothingLeft(device, name)
            }
        }
    }

    /// Changed here too since the trip left: field by field from the last
    /// common version. Words that lose stay here as an earlier version.
    func testChangedOnBothSidesKeepsBoth() throws {
        for (theirs, winner, loser) in [(100.0, "mine", "other Mac"), (300, "other Mac", "mine")] {
            try eachMode { snapshot, mode in
                let name = "at \(theirs), \(mode)"
                let device = try unshared(snapshot: snapshot)
                device.edit(F.memory(words.id, media: photo.id, text: "mine", at: 200))
                device.edit(F.trip(trip.id, name: "Renamed here", at: 200))
                try elsewhere(words.key, at: theirs, ["text": .string("other Mac")])
                try elsewhere(photo.key, at: theirs, ["localDayKey": .string("2023-11-15")])
                try elsewhere(trip.key, at: theirs, ["notes": .string("their note")])
                device.driver.sync()
                XCTAssertEqual(device.text(of: words.id), winner, name)
                XCTAssertEqual(keptWords(device), [loser], name)
                XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey"), "2023-11-15", name)
                XCTAssertEqual(device.local.record(for: trip.key)?.string("name"), "Renamed here", name)
                resolve(device, trips: [], snapshot: snapshot)
                device.driver.sync()
                expectNothingLeft(device, name)
            }
        }
    }

    /// Only what changed is merged: the zone's unchanged copy read again
    /// leaves an edit made here alone.
    func testAnUnchangedCopyChangesNothingHere() throws {
        try eachMode { snapshot, mode in
            let device = try reopen(try unshared(snapshot: snapshot))
            device.local.write(F.memory(words.id, media: photo.id, text: "private", at: 200))
            let copy = try XCTUnwrap(zoneCopy(words.key))
            device.coordinator.fetched(copy.row, recordName: copy.name, systemFields: copy.tag)
            resolve(device, trips: [], snapshot: snapshot)
            device.driver.sync()
            XCTAssertEqual(device.text(of: words.id), "private", mode)
            XCTAssertTrue(keptWords(device).isEmpty, mode)
            expectNothingLeft(device, mode)
        }
    }

    /// The removal waits for the library. Quitting before the save reads the
    /// change again; quitting after it merges nothing twice.
    func testTheRemovalWaitsForTheLibrary() throws {
        for saved in [false, true] {
            try eachMode { snapshot, mode in
                let name = "saved \(saved), \(mode)"
                let first = try unshared(snapshot: snapshot)
                first.edit(F.memory(words.id, media: photo.id, text: "mine", at: 50))
                let before = rows(of: first)
                try elsewhere(words.key, at: 100, ["text": .string("other Mac")])
                first.driver.fetch()
                XCTAssertFalse(first.coordinator.outgoingBatch().contains { $0.change.key == words.key }, name)
                XCTAssertFalse(first.coordinator.pendingRecordNames().contains(.delete(recordName: try XCTUnwrap(zoneCopy(words.key)).name)), name)
                XCTAssertTrue(first.coordinator.outgoingBatch().contains { $0.change.key == photo.key }, name)
                if saved {
                    first.coordinator.librarySaved()
                    try first.coordinator.flush(force: true)
                }
                let device = try open(saved ? rows(of: first) : before, folder: first.folder)
                device.driver.sync()
                XCTAssertEqual(device.text(of: words.id), "other Mac", name)
                XCTAssertEqual(keptWords(device), ["mine"], name)
                expectNothingLeft(device, name)
            }
        }
    }

    /// Offline the removal stays queued, and every change that arrives before
    /// it goes through is merged. Also one that arrives with it on its way.
    func testAnotherChangeWhileOfflineOrOnItsWay() throws {
        for onItsWay in [false, true] {
            try eachMode { snapshot, mode in
                let name = "on its way \(onItsWay), \(mode)"
                let device = try unshared(snapshot: snapshot)
                try elsewhere(words.key, at: 100, ["text": .string("second")])
                device.driver.fetch()
                server.isReachable = false
                device.driver.send()
                server.isReachable = true
                XCTAssertEqual(device.coordinator.pending.pending(words.key)?.operation, .delete, name)
                let batch = onItsWay ? device.coordinator.outgoingBatch() : []
                try elsewhere(words.key, at: 200, ["text": .string("third")])
                device.driver.fetch()
                for case let .delete(type, recordName, change) in batch {
                    server.delete(type, recordName: recordName)
                    device.coordinator.didDelete(change)
                }
                device.driver.sync()
                XCTAssertEqual(device.text(of: words.id), "third", name)
                expectNothingLeft(device, name)
            }
        }
    }

    /// The library could not take the change: the zone keeps its copy until
    /// it can, also after a restart.
    func testARefusedChangeStaysInTheZone() throws {
        for refused in [SyncRecordType.memory, .memoryRevision] {
            for restart in [false, true] {
                let name = "\(refused), restart \(restart)"
                server = InMemorySyncServer()
                let first = try unshared(snapshot: false)
                first.edit(F.memory(words.id, media: photo.id, text: "mine", at: 50))
                try elsewhere(words.key, at: 100, ["text": .string("other Mac")])
                let store = RefusingStore(rows(of: first))
                store.refused = refused
                func start() throws -> InMemorySyncDriver {
                    let sync = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                                               state: try SyncStateStore(folder: first.folder), database: .privateDatabase, local: store)
                    return InMemorySyncDriver(coordinator: sync, server: server)
                }
                var driver = try start()
                driver.sync()
                driver.coordinator.updateSharedKeys([])
                driver.sync()
                try driver.coordinator.flush(force: true)
                XCTAssertTrue(inZone(words.key), name)
                XCTAssertEqual(store.record(for: words.key)?.string("text"), "mine", name)
                store.refused = nil
                if restart { driver = try start() }
                driver.coordinator.updateSharedKeys([])
                driver.sync()
                XCTAssertEqual(store.record(for: words.key)?.string("text"), "other Mac", name)
                XCTAssertFalse(inZone(words.key), name)
            }
        }
    }

    /// Shared again before the removal went out: both changes are in the zone.
    func testSharedAgainKeepsTheChange() throws {
        for restart in [false, true] {
            try eachMode { snapshot, mode in
                let name = "restart \(restart), \(mode)"
                var device = try unshared(snapshot: snapshot)
                device.edit(F.trip(trip.id, name: "Renamed here", at: 200))
                try elsewhere(words.key, at: 100, ["text": .string("other Mac")])
                device.driver.fetch()
                device.coordinator.librarySaved()
                try device.coordinator.flush(force: true)
                if restart { device = try reopen(device) }
                try share([trip.id], on: device)
                for _ in 0..<2 { resolve(device, trips: [trip.id], snapshot: snapshot); device.driver.sync() }
                XCTAssertEqual(zoneCopy(words.key)?.row.string("text"), "other Mac", name)
                XCTAssertEqual(zoneCopy(trip.key)?.row.string("name"), "Renamed here", name)
                XCTAssertTrue(inZone(photo.key), name)
                XCTAssertTrue(device.coordinator.pending.isEmpty, name)
            }
        }
    }

    /// Moved elsewhere into a trip that stays shared, however late: the photo
    /// is out of the share here and so are the words written since. The rest
    /// of the change is kept. So is a trip this Mac does not have yet, which
    /// may be shared. A move into another private trip is followed.
    func testAMoveElsewhereNeverBringsPrivateWordsBack() throws {
        for (target, movedHere) in [(next.id, false), (next.id, true), ("unknown", false), (secret.id, false)] {
            for restart in [false, true] {
                try eachMode { snapshot, mode in
                    let name = "to \(target), moved here \(movedHere), restart \(restart), \(mode)"
                    var device = try unshared([next, secret], keeping: [next.id], snapshot: snapshot)
                    if movedHere {
                        var row = photo
                        row["tripID"] = .reference(secret.id)
                        row["updatedAt"] = .date(F.at(150))
                        device.edit(row)
                    }
                    device.edit(F.memory(words.id, media: photo.id, text: "private", at: 200))
                    try elsewhere(photo.key, at: 300, ["tripID": .reference(target), "localDayKey": .string("2023-11-15")])
                    if restart { device = try reopen(device) }
                    device.driver.sync()
                    for _ in 0..<2 { resolve(device, trips: [next.id], snapshot: snapshot); device.driver.sync() }
                    XCTAssertEqual(tripID(device), target == secret.id || movedHere ? secret.id : trip.id, name)
                    XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey"), "2023-11-15", name)
                    XCTAssertTrue(inZone(next.key), name)
                    expectNothingLeft(device, name)
                }
            }
        }
    }

    /// The other Mac made a trip, shared it and moved the photo there. This
    /// Mac shares that trip too once it has it: the photo is not in it.
    func testAMoveIntoATripSharedElsewhereSinceIsNotFollowed() throws {
        for tripFirst in [false, true] {
            try eachMode { snapshot, mode in
                let name = "trip first \(tripFirst), \(mode)"
                let device = try unshared(snapshot: snapshot)
                device.edit(F.memory(words.id, media: photo.id, text: "private", at: 200))
                let new = F.trip("new", at: 290)
                _ = server.save(new, recordName: SyncRecordName.make(type: .trip, id: new.id), systemFields: nil)
                try elsewhere(photo.key, at: 300, ["tripID": .reference(new.id)])
                for key in tripFirst ? [new.key, photo.key] : [photo.key, new.key] {
                    let copy = try XCTUnwrap(zoneCopy(key))
                    device.coordinator.fetched(copy.row, recordName: copy.name, systemFields: copy.tag)
                }
                device.coordinator.librarySaved()
                try share([new.id], on: device)
                for _ in 0..<3 { resolve(device, trips: [new.id], snapshot: snapshot); device.driver.sync() }
                XCTAssertEqual(tripID(device), trip.id, name)
                XCTAssertTrue(inZone(new.key), name)
                expectNothingLeft(device, name)
            }
        }
    }

    /// The library refuses the photo while the zone has it in a trip that is
    /// still shared: the exit checks do not follow that move later either.
    func testARefusedMoveIsNotFollowedLater() throws {
        for restart in [false, true] {
            server = InMemorySyncServer()
            let first = try unshared([next], keeping: [next.id], snapshot: false)
            first.edit(F.memory(words.id, media: photo.id, text: "private", at: 200))
            try first.coordinator.flush(force: true)
            try elsewhere(photo.key, at: 300, ["tripID": .reference(next.id), "localDayKey": .string("2023-11-15")])
            let store = RefusingStore(rows(of: first))
            store.refused = .mediaItem
            func start() throws -> InMemorySyncDriver {
                let sync = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                                           state: try SyncStateStore(folder: first.folder), database: .privateDatabase, local: store)
                return InMemorySyncDriver(coordinator: sync, server: server)
            }
            var driver = try start()
            driver.fetch()
            try driver.coordinator.flush(force: true)
            store.refused = nil
            if restart { driver = try start() }
            for _ in 0..<3 {
                let rows = [trip, next, photo, words].compactMap { store.record(for: $0.key) }
                driver.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([next.id]), records: rows))
                driver.coordinator.reconcile(localRecords: rows)
                driver.sync()
                driver.coordinator.librarySaved()
            }
            XCTAssertEqual(store.record(for: photo.key)?.string("tripID"), trip.id, "restart \(restart)")
            XCTAssertEqual(store.record(for: photo.key)?.string("localDayKey"), "2023-11-15", "restart \(restart)")
            XCTAssertFalse(inZone(photo.key), "restart \(restart)")
            XCTAssertFalse(inZone(words.key), "restart \(restart)")
        }
    }

    /// A device that had older words put them back in the zone: they do not
    /// replace the later ones here on the way out.
    func testOlderWordsDoNotReplaceLaterOnes() throws {
        try eachMode { snapshot, mode in
            let device = try open([trip, photo, F.memory(words.id, media: photo.id, text: "later", at: 200)])
            try share([trip.id], on: device)
            resolve(device, trips: [trip.id], snapshot: snapshot)
            device.driver.sync()
            try share([], on: device)
            resolve(device, trips: [], snapshot: snapshot)
            try elsewhere(words.key, at: 0, ["text": .string("older")])
            device.driver.sync()
            XCTAssertEqual(device.text(of: words.id), "later", mode)
            XCTAssertEqual(keptWords(device), ["older"], mode)
            resolve(device, trips: [], snapshot: snapshot)
            device.driver.sync()
            expectNothingLeft(device, mode)
        }
    }

    /// Shared again and out again. Read in between, it is an ordinary
    /// removal, held until the library is saved. Not read, nobody answered
    /// the first save yet: the read stays due, and the record still leaves.
    func testSharedAgainAndOutAgainStillLeaves() throws {
        for read in [true, false] {
            server = InMemorySyncServer()
            let device = try open([F.media(photo.id, trip: nil), words])
            let sync = device.coordinator
            func answer() throws {
                for exit in sync.unresolvedExitReads() {
                    let copy = try XCTUnwrap(zoneCopy(words.key))
                    sync.verifiedExit(exit, record: copy.row, systemFields: copy.tag)
                }
                sync.librarySaved()
            }
            sync.updateSharedKeys([words.key], wholeLibrary: true)
            for case let .save(row, name, fields, _) in sync.outgoingBatch() { _ = server.save(row, recordName: name, systemFields: fields) }
            sync.updateSharedKeys([])
            if read { try answer() }
            sync.updateSharedKeys([words.key], wholeLibrary: true)
            sync.updateSharedKeys([])
            XCTAssertEqual(sync.pending.pending(words.key)?.operation, read ? .delete : nil)
            XCTAssertEqual(sync.unresolvedExitReads().map(\.key), read ? [] : [words.key])
            if !read { try answer() }
            try elsewhere(words.key, at: 0, ["text": .string("other device")])
            let copy = try XCTUnwrap(zoneCopy(words.key))
            sync.fetched(copy.row, recordName: copy.name, systemFields: copy.tag)
            XCTAssertTrue(sync.outgoingBatch(markInFlight: false).isEmpty)
            sync.librarySaved()
            XCTAssertEqual(device.text(of: words.id), "other device")
            XCTAssertEqual(sync.outgoingBatch(markInFlight: false).map(\.change.key), [words.key])
        }
    }

    /// Deleted here, not only taken out of the share: the deletion goes out
    /// as before and nothing comes back.
    func testWhatWasDeletedHereDoesNotComeBack() throws {
        try eachMode { snapshot, mode in
            let device = try unshared(snapshot: snapshot)
            device.delete(words.key)
            try elsewhere(words.key, at: 100, ["text": .string("other Mac")])
            device.driver.sync()
            XCTAssertNil(device.local.record(for: words.key), mode)
            expectNothingLeft(device, mode)
        }
    }

    /// Words sent just before the trip left meet other words in the zone:
    /// the answer is the first this Mac hears of them.
    func testAConflictAnsweredAfterTheTripLeftIsMerged() throws {
        try eachMode { snapshot, mode in
            let device = try open([trip, photo, words])
            resolve(device, trips: [trip.id], snapshot: snapshot)
            device.driver.sync()
            device.edit(F.memory(words.id, media: photo.id, text: "mine", at: 200))
            let batch = device.coordinator.outgoingBatch()
            try elsewhere(words.key, at: 100, ["text": .string("other Mac")])
            resolve(device, trips: [], snapshot: snapshot)
            for case let .save(row, name, fields, change) in batch {
                guard case let .conflict(current, tag)? = server.save(row, recordName: name, systemFields: fields)
                else { return XCTFail("The server should refuse the older version") }
                device.coordinator.saveConflicted(change, serverRecord: current, recordName: name, systemFields: tag)
            }
            XCTAssertFalse(device.coordinator.outgoingBatch().contains { $0.change.key == words.key }, mode)
            device.driver.sync()
            XCTAssertEqual(device.text(of: words.id), "mine", mode)
            XCTAssertEqual(keptWords(device), ["other Mac"], mode)
            expectNothingLeft(device, mode)
        }
    }
}
