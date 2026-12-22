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

    // MARK: Helpers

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

    private func moved(_ row: SyncRecord, to trip: String, at seconds: Double) -> SyncRecord {
        var row = row
        row["tripID"] = .reference(trip)
        row["updatedAt"] = .date(F.at(seconds))
        return row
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

    // MARK: What arrives is kept here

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

    // MARK: When the removal goes out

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

    /// Offline the removal stays queued; every change that arrives before it
    /// goes through is merged.
    func testOfflineThenAnotherChange() throws {
        try eachMode { snapshot, mode in
            let device = try unshared(snapshot: snapshot)
            try elsewhere(words.key, at: 100, ["text": .string("second")])
            device.driver.fetch()
            server.isReachable = false
            device.driver.send()
            XCTAssertEqual(device.coordinator.pending.pending(words.key)?.operation, .delete, mode)
            server.isReachable = true
            try elsewhere(words.key, at: 200, ["text": .string("third")])
            device.driver.sync()
            XCTAssertEqual(device.text(of: words.id), "third", mode)
            expectNothingLeft(device, mode)
        }
    }

    /// The removal is on its way when the change arrives.
    func testAChangeThatArrivesWhileTheRemovalIsOnItsWay() throws {
        try eachMode { snapshot, mode in
            let device = try unshared(snapshot: snapshot)
            let batch = device.coordinator.outgoingBatch()
            try elsewhere(words.key, at: 100, ["text": .string("other Mac")])
            device.driver.fetch()
            for case let .delete(type, name, change) in batch {
                server.delete(type, recordName: name)
                device.coordinator.didDelete(change)
            }
            device.driver.sync()
            XCTAssertEqual(device.text(of: words.id), "other Mac", mode)
            expectNothingLeft(device, mode)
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

    // MARK: Shared again, moved, deleted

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
    /// of the change is kept. A move into another private trip is followed.
    func testAMoveElsewhereNeverBringsPrivateWordsBack() throws {
        for (target, movedHere) in [(next.id, false), (next.id, true), ("unknown", false), (secret.id, false)] {
            for restart in [false, true] {
                try eachMode { snapshot, mode in
                    let name = "to \(target), moved here \(movedHere), restart \(restart), \(mode)"
                    var device = try unshared([next, secret], keeping: [next.id], snapshot: snapshot)
                    if movedHere { device.edit(moved(photo, to: secret.id, at: 150)) }
                    device.edit(F.memory(words.id, media: photo.id, text: "private", at: 200))
                    try elsewhere(photo.key, at: 300, ["tripID": .reference(target), "localDayKey": .string("2023-11-15")])
                    if restart { device = try reopen(device) }
                    device.driver.sync()
                    for _ in 0..<2 { resolve(device, trips: [next.id], snapshot: snapshot); device.driver.sync() }
                    XCTAssertEqual(tripID(device), target == next.id ? (movedHere ? secret.id : trip.id) : target, name)
                    XCTAssertEqual(device.local.record(for: photo.key)?.string("localDayKey"), "2023-11-15", name)
                    XCTAssertTrue(inZone(next.key), name)
                    expectNothingLeft(device, name)
                }
            }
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
