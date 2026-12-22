import Foundation
import XCTest
@testable import MomentsCore

/// Owner share: what still reaches, or stays in, the shared zone when the
/// app quits before a landed first save was acknowledged, and when a photo
/// added directly pulls a place in.
final class OwnerScopeRestartTests: XCTestCase {
    private typealias F = SyncFixtures
    private let trip = F.trip("chosen")
    private let photo = F.media("photo", trip: "chosen")
    private let draft = F.memory("draft", media: "photo", text: "first")
    private let preview = SyncRecord(type: .previewAsset, id: "pv-photo", fields: [
        "mediaID": .reference("photo"),
        "preview": .asset(SyncAssetRef(sha256: "synthetic", byteCount: 10, pixelWidth: 1, pixelHeight: 1))
    ])

    /// When the owner takes the trip out of the share.
    private enum Exit: CaseIterable {
        /// Just before quitting: the app closes before a pass works it out.
        case beforeQuitting
        /// After opening again offline: a first pass still includes the trip.
        case offlineAfterReopening
    }

    private var server: InMemorySyncServer!
    /// Every version of the words that left this Mac.
    private var sentTexts: [String?] = []
    private var folders: [URL] = []

    override func setUp() {
        server = InMemorySyncServer()
        sentTexts = []
    }

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    private func open(_ rows: [SyncRecord], folder: URL) throws -> SimulatedDevice {
        try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                            database: .privateDatabase, records: rows, stateFolder: folder) { [weak self] row, _ in
            if row.type == .memory { self?.sentTexts.append(row.string("text")) }
            return row
        }
    }

    private func newFolder() -> URL {
        let folder = F.temporaryFolder()
        folders.append(folder)
        return folder
    }

    private func resolve(_ device: SimulatedDevice, trips: Set<String>, snapshot: Bool) {
        let rows = Array(device.local.records.values)
        let keys = SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: rows)
        if snapshot {
            device.coordinator.reconcileSharedSnapshot(rows, keys: keys, memoryChanges: nil)
        } else {
            device.coordinator.updateSharedKeys(keys)
            device.coordinator.reconcile(localRecords: rows)
        }
    }

    /// Shares the trip and its photo, then sends `row` for the first time:
    /// the server stores it, and the app quits before the answer comes.
    /// Returns the Mac opened again, with the token from before that save.
    private func reopenAfterLostAnswer(_ row: SyncRecord, snapshot: Bool) throws
        -> (device: SimulatedDevice, fetches: InMemorySyncDriver) {
        let folder = newFolder()
        let first = try open([trip, photo], folder: folder)
        resolve(first, trips: [trip.id], snapshot: snapshot)
        first.driver.sync()
        first.driver.fetch()
        first.edit(row)
        try first.coordinator.flush(force: true)
        let batch = first.coordinator.outgoingBatch()
        XCTAssertEqual(batch.map { $0.change.key }, [row.key])
        for case let .save(wire, name, fields, _) in batch {
            guard case .saved? = server.save(wire, recordName: name, systemFields: fields)
            else { XCTFail("The server should store the first save"); continue }
        }
        // Whatever the app writes once more on its way out.
        try first.coordinator.flush(force: true)
        let device = try open(Array(first.local.records.values), folder: folder)
        return (device, driver(for: device, token: first.driver.token))
    }

    private func driver(for device: SimulatedDevice, token: Int) -> InMemorySyncDriver {
        InMemorySyncDriver(coordinator: device.coordinator, server: server, token: token, transport: { [weak self] row, _ in
            if row.type == .memory { self?.sentTexts.append(row.string("text")) }
            return row
        })
    }

    private func stopSharing(_ device: SimulatedDevice, _ exit: Exit, snapshot: Bool) {
        if exit == .offlineAfterReopening { resolve(device, trips: [trip.id], snapshot: snapshot) }
        resolve(device, trips: [], snapshot: snapshot)
    }

    private func inZone(_ key: SyncRecordKey) -> Bool {
        server.records(of: key.type).contains { $0.id == key.id || $0.string(SyncSchema.idField) == key.id }
    }

    // MARK: Restart before the first resolved exit

    /// Closed: words written after the trip left the share never go out,
    /// whichever side of the late fetch they are written on.
    func testRestartNeverSendsWordsWrittenAfterTheExit() throws {
        for snapshot in [false, true] {
            for exit in Exit.allCases {
                for fetchFirst in [false, true] {
                    server = InMemorySyncServer()
                    sentTexts = []
                    let (device, fetches) = try reopenAfterLostAnswer(draft, snapshot: snapshot)
                    stopSharing(device, exit, snapshot: snapshot)
                    let name = "snapshot \(snapshot), \(exit), fetch first \(fetchFirst)"
                    if fetchFirst { fetches.fetch() }
                    device.edit(F.memory(draft.id, media: photo.id, text: "private", at: 100))
                    fetches.fetch()
                    XCTAssertTrue(device.coordinator.pendingRecordNames().allSatisfy {
                        if case .save = $0 { return false }
                        return true
                    }, name)
                    fetches.send()
                    resolve(device, trips: [], snapshot: snapshot)
                    fetches.sync()
                    XCTAssertEqual(sentTexts, [], name)
                    XCTAssertEqual(device.text(of: draft.id), "private", name)
                    XCTAssertFalse(server.records(of: .memory).contains { $0.string("text") == "private" }, name)
                }
            }
        }
    }

    /// Control: when the late copy comes before the first pass, that pass
    /// takes it out of the zone.
    func testRestartFetchBeforeTheFirstPassRemovesTheCopy() throws {
        for snapshot in [false, true] {
            for row in [draft, preview] {
                server = InMemorySyncServer()
                let (device, fetches) = try reopenAfterLostAnswer(row, snapshot: snapshot)
                fetches.fetch()
                resolve(device, trips: [], snapshot: snapshot)
                fetches.send()
                XCTAssertFalse(inZone(row.key), "\(row.key), snapshot \(snapshot)")
                XCTAssertNotNil(device.local.record(for: row.key))
            }
        }
    }

    /// The late copy comes before the first pass, changed by the other
    /// person or another of this person's devices, and this Mac changed the
    /// record later still. The fetched version is enough to take it out.
    func testRestartFetchOfARecordBothSidesEditedStillRemovesIt() throws {
        for snapshot in [false, true] {
            for byPartner in [true, false] {
                server = InMemorySyncServer()
                let name = "snapshot \(snapshot), by partner \(byPartner)"
                let rows = [trip, photo, draft]
                let folder = newFolder()
                let first = try open(rows, folder: folder)
                resolve(first, trips: [trip.id], snapshot: snapshot)
                try first.coordinator.flush(force: true)
                XCTAssertEqual(land(first).count, rows.count, name)
                try first.coordinator.flush(force: true)

                // The partner renames the trip; the own device edits the words.
                let key = byPartner ? trip.key : draft.key
                let field = byPartner ? "name" : "text"
                func edited(_ words: String, at seconds: TimeInterval) -> SyncRecord {
                    byPartner ? F.trip(trip.id, name: words, at: seconds)
                        : F.memory(draft.id, media: photo.id, text: words, at: seconds)
                }
                let other = try SimulatedDevice(
                    account: byPartner ? F.partnerAccount : F.ownerAccount,
                    partner: byPartner ? F.ownerAccount : F.partnerAccount, server: server,
                    database: byPartner ? .sharedDatabase : .privateDatabase, records: [], stateFolder: newFolder()
                )
                other.driver.fetch()
                if !byPartner { resolve(other, trips: [trip.id], snapshot: snapshot) }
                other.edit(edited("theirs", at: 100))
                other.driver.send()
                XCTAssertTrue(server.records(of: key.type).contains { $0.string(field) == "theirs" }, name)

                let device = try open(rows, folder: folder)
                device.edit(edited("mine later", at: 200))
                let fetches = driver(for: device, token: 0)
                fetches.fetch()
                resolve(device, trips: [], snapshot: snapshot)
                for _ in 0..<2 {
                    fetches.sync()
                    resolve(device, trips: [], snapshot: snapshot)
                }
                XCTAssertEqual(rows.filter { inZone($0.key) }.map(\.key), [], name)
                XCTAssertEqual(device.local.record(for: key)?.string(field), "mine later", name)
                try device.coordinator.flush(force: true)
                let again = try open(Array(device.local.records.values), folder: folder)
                resolve(again, trips: [], snapshot: snapshot)
                driver(for: again, token: fetches.token).sync()
                XCTAssertEqual(rows.filter { inZone($0.key) }.map(\.key), [], name)
            }
        }
    }

    /// The fetch before the first pass stops partway: the words are here,
    /// their photo is not yet. Both leave, in this session and after another
    /// launch.
    func testRestartFetchOfTheWordsBeforeTheirPhotoStillRemovesBoth() throws {
        for snapshot in [false, true] {
            for relaunch in [false, true] {
                server = InMemorySyncServer()
                let name = "snapshot \(snapshot), relaunch \(relaunch)"
                let rows = [trip, photo, draft]
                let folder = newFolder()
                let first = try open(rows, folder: folder)
                resolve(first, trips: [trip.id], snapshot: snapshot)
                try first.coordinator.flush(force: true)
                // Stored words first, so a fetch of one record brings them alone.
                for case let .save(wire, record, fields, _) in first.coordinator.outgoingBatch().reversed() {
                    guard case .saved? = server.save(wire, recordName: record, systemFields: fields)
                    else { return XCTFail("The server should store the first save, \(name)") }
                }
                try first.coordinator.flush(force: true)

                var device = try open(rows, folder: folder)
                var fetches = driver(for: device, token: 0)
                fetches.fetch(limit: 1)
                XCTAssertTrue(device.coordinator.isInZone(draft.key), name)
                XCTAssertFalse(device.coordinator.isInZone(photo.key), name)
                resolve(device, trips: [], snapshot: snapshot)
                for _ in 0..<2 {
                    fetches.sync()
                    resolve(device, trips: [], snapshot: snapshot)
                }
                if relaunch {
                    try device.coordinator.flush(force: true)
                    device = try open(Array(device.local.records.values), folder: folder)
                    fetches = driver(for: device, token: fetches.token)
                    resolve(device, trips: [], snapshot: snapshot)
                    fetches.sync()
                }
                XCTAssertEqual(rows.filter { inZone($0.key) }.map(\.key), [], name)
                XCTAssertEqual(device.text(of: draft.id), "first", name)
            }
        }
    }

    /// With the pass first, the record on disk says the save may have
    /// landed, so its copy leaves the zone.
    func testRestartTakesTheLandedCopyOutOfTheZone() throws {
        for snapshot in [false, true] {
            for exit in Exit.allCases {
                for row in [draft, preview] {
                    server = InMemorySyncServer()
                    let (device, fetches) = try reopenAfterLostAnswer(row, snapshot: snapshot)
                    stopSharing(device, exit, snapshot: snapshot)
                    let name = "\(row.key), snapshot \(snapshot), \(exit)"
                    fetches.sync()
                    resolve(device, trips: [], snapshot: snapshot)
                    fetches.sync()
                    XCTAssertFalse(inZone(trip.key), name)
                    XCTAssertFalse(inZone(photo.key), name)
                    XCTAssertFalse(inZone(row.key), name)
                    XCTAssertNotNil(device.local.record(for: row.key), name)
                    try device.coordinator.flush(force: true)
                    let again = try open(Array(device.local.records.values), folder: device.folder)
                    let last = driver(for: again, token: fetches.token)
                    resolve(again, trips: [], snapshot: snapshot)
                    last.sync()
                    resolve(again, trips: [], snapshot: snapshot)
                    last.sync()
                    XCTAssertFalse(inZone(row.key), name)
                }
            }
        }
    }

    /// When the answer to the whole first upload was lost, this session
    /// already takes every copy out.
    func testRestartTakesAWholeLandedUploadOutOfTheZone() throws {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            let rows = [trip, photo, draft, preview]
            let folder = newFolder()
            let first = try open(rows, folder: folder)
            resolve(first, trips: [trip.id], snapshot: snapshot)
            try first.coordinator.flush(force: true)
            for case let .save(wire, name, fields, _) in first.coordinator.outgoingBatch() {
                guard case .saved? = server.save(wire, recordName: name, systemFields: fields)
                else { return XCTFail("The server should store the first save") }
            }
            try first.coordinator.flush(force: true)
            XCTAssertTrue(rows.allSatisfy { inZone($0.key) })
            let device = try open(rows, folder: folder)
            let fetches = driver(for: device, token: 0)
            resolve(device, trips: [], snapshot: snapshot)
            for _ in 0..<2 {
                fetches.sync()
                resolve(device, trips: [], snapshot: snapshot)
            }
            XCTAssertEqual(rows.filter { inZone($0.key) }.map(\.key), [], "snapshot \(snapshot)")
            try device.coordinator.flush(force: true)
            let again = try open(rows, folder: folder)
            resolve(again, trips: [], snapshot: snapshot)
            driver(for: again, token: fetches.token).sync()
            XCTAssertEqual(rows.filter { inZone($0.key) }.map(\.key), [], "snapshot \(snapshot)")
        }
    }

    /// The late copy of an excluded first save never replaces what was
    /// written since.
    func testRestartLateCopyNeverReplacesWordsWrittenAfterTheExit() throws {
        for snapshot in [false, true] {
            for exit in Exit.allCases {
                server = InMemorySyncServer()
                let (device, fetches) = try reopenAfterLostAnswer(draft, snapshot: snapshot)
                stopSharing(device, exit, snapshot: snapshot)
                // The parents' deletions make the engine ask for a batch.
                fetches.send()
                device.edit(F.memory(draft.id, media: photo.id, text: "private", at: 100))
                resolve(device, trips: [], snapshot: snapshot)
                fetches.fetch()
                let kept = device.local.records.values.contains { $0.string("text") == "private" }
                XCTAssertTrue(kept, "snapshot \(snapshot), \(exit)")
            }
        }
    }

    // MARK: The record of first saves on disk

    private func evidence(_ folder: URL) -> URL { folder.appendingPathComponent("first-saves.json") }

    /// A Mac that shares the trip and photo, with `row` waiting to be sent.
    private func waiting(_ row: SyncRecord, snapshot: Bool = true) throws -> SimulatedDevice {
        let device = try open([trip, photo], folder: newFolder())
        resolve(device, trips: [trip.id], snapshot: snapshot)
        device.driver.sync()
        device.edit(row)
        try device.coordinator.flush(force: true)
        return device
    }

    private func land(_ device: SimulatedDevice) -> [(SyncPendingChange, SyncRecord, String, Data)] {
        device.coordinator.outgoingBatch().compactMap {
            guard case let .save(wire, name, fields, change) = $0,
                  case let .saved(stored, tag)? = server.save(wire, recordName: name, systemFields: fields)
            else { XCTFail("The server should store the first save"); return nil }
            return (change, stored, name, tag)
        }
    }

    func testTheRecordIsOnDiskBeforeABatchLeavesAndGoesWithTheAnswer() throws {
        let device = try waiting(draft)
        XCTAssertFalse(FileManager.default.fileExists(atPath: evidence(device.folder).path))
        let landed = land(device)
        let written = String(decoding: try Data(contentsOf: evidence(device.folder)), as: UTF8.self)
        XCTAssertTrue(written.contains(draft.id))
        XCTAssertFalse(written.contains("first"), "Keys, sequences and digests only")
        for (change, stored, name, tag) in landed {
            device.coordinator.didSave(change, serverRecord: stored, recordName: name, systemFields: tag)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: evidence(device.folder).path))
        try device.coordinator.flush(force: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: evidence(device.folder).path))
    }

    /// Quit after the answer but before anything was written down.
    func testQuitBetweenTheAnswerAndTheFlushStillRemovesTheCopy() throws {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            let device = try waiting(draft, snapshot: snapshot)
            let token = device.driver.token
            for (change, stored, name, tag) in land(device) {
                device.coordinator.didSave(change, serverRecord: stored, recordName: name, systemFields: tag)
            }
            let again = try open(Array(device.local.records.values), folder: device.folder)
            let fetches = driver(for: again, token: token)
            stopSharing(again, .offlineAfterReopening, snapshot: snapshot)
            fetches.sync()
            resolve(again, trips: [], snapshot: snapshot)
            fetches.sync()
            XCTAssertFalse(inZone(draft.key), "snapshot \(snapshot)")
            XCTAssertEqual(again.text(of: draft.id), "first")
        }
    }

    func testAFailedWriteSendsOnlyDeletesAndKeepsTheQueue() throws {
        let other = F.media("other", trip: trip.id)
        let device = try open([trip, photo, other], folder: newFolder())
        resolve(device, trips: [trip.id], snapshot: true)
        device.driver.sync()
        device.delete(other.key)
        device.edit(draft)
        try device.coordinator.flush(force: true)
        let queued = device.coordinator.pending
        // A folder in the file's place: the write fails.
        try FileManager.default.createDirectory(at: evidence(device.folder), withIntermediateDirectories: true)
        try Data().write(to: evidence(device.folder).appendingPathComponent("in-the-way"))
        // A delete needs no such note: what goes away still leaves the zone.
        XCTAssertEqual(device.coordinator.outgoingBatch().map { $0.change.key }, [other.key])
        XCTAssertEqual(device.coordinator.pending.pending(draft.key), queued.pending(draft.key))
        XCTAssertEqual(device.coordinator.pending.pending(other.key)?.operation, .delete)
        try FileManager.default.removeItem(at: evidence(device.folder))
        device.driver.sync()
        XCTAssertTrue(inZone(draft.key))
        XCTAssertFalse(inZone(other.key))
    }

    func testSharingAgainAfterTheRestartKeepsTheCopy() throws {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            let (device, fetches) = try reopenAfterLostAnswer(draft, snapshot: snapshot)
            resolve(device, trips: [], snapshot: snapshot)
            resolve(device, trips: [trip.id], snapshot: snapshot)
            for _ in 0..<2 {
                fetches.sync()
                resolve(device, trips: [trip.id], snapshot: snapshot)
            }
            XCTAssertTrue(inZone(draft.key), "snapshot \(snapshot)")
            XCTAssertEqual(device.text(of: draft.id), "first")
        }
    }

    /// Changed on another device while the answer was missing: the library
    /// takes that version in, and only then does it leave the zone, as when
    /// the fetch comes before the scope pass.
    func testAnotherDevicesVersionIsMergedHereThenRemoved() throws {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            let (device, fetches) = try reopenAfterLostAnswer(draft, snapshot: snapshot)
            // Another of this person's devices edits the landed copy.
            var edited = 0
            for case let .saved(row, name, fields) in server.changes(since: 0)?.changes ?? [] where row.type == .memory {
                var theirs = row
                theirs.fields["text"] = .string("from the other Mac")
                if case .saved? = server.save(theirs, recordName: name, systemFields: fields) { edited += 1 }
            }
            XCTAssertEqual(edited, 1)
            resolve(device, trips: [], snapshot: snapshot)
            for _ in 0..<2 {
                fetches.sync()
                resolve(device, trips: [], snapshot: snapshot)
            }
            XCTAssertFalse(inZone(draft.key), "snapshot \(snapshot)")
            XCTAssertEqual(device.text(of: draft.id), "from the other Mac", "snapshot \(snapshot)")
        }
    }

    /// Left over from before a downgrade: the server's answer is on record,
    /// so it says nothing.
    func testALeftoverEntryForAnAnsweredSaveDoesNothing() throws {
        let device = try waiting(draft)
        let landed = land(device)
        let leftover = try Data(contentsOf: evidence(device.folder))
        for (change, stored, name, tag) in landed {
            device.coordinator.didSave(change, serverRecord: stored, recordName: name, systemFields: tag)
        }
        try device.coordinator.flush(force: true)
        try leftover.write(to: evidence(device.folder))
        let again = try open(Array(device.local.records.values), folder: device.folder)
        resolve(again, trips: [trip.id], snapshot: true)
        driver(for: again, token: 0).sync()
        XCTAssertTrue(inZone(draft.key))
        try again.coordinator.flush(force: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: evidence(device.folder).path))
    }

    func testADamagedRecordIsNoEvidence() throws {
        let folder = newFolder()
        _ = try SyncStateStore(folder: folder)
        try Data("not json".utf8).write(to: evidence(folder))
        let device = try open([trip, photo], folder: folder)
        resolve(device, trips: [], snapshot: true)
        XCTAssertTrue(device.coordinator.unresolvedExitReads().isEmpty)
        XCTAssertTrue(device.coordinator.pending.isEmpty)
    }

    func testARestoreClearsTheRecord() throws {
        for rebuilding in [false, true] {
            let root = newFolder()
            let account = root.appendingPathComponent("account-synthetic", isDirectory: true)
            try SyncStateStore(folder: account).saveSettings(.init(role: .owner))
            let engine = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
            _ = try SyncStateStore(folder: engine)
            try Data("{}".utf8).write(to: evidence(engine))
            try SyncStateStore.forgetProgressAfterRestore(
                root: root, restoredAt: F.at(0), rebuildingEmptyLibrary: rebuilding
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: evidence(engine).path), "rebuilding \(rebuilding)")
        }
    }

    func testOnlyTheOwnersSharedSpaceKeepsARecord() throws {
        let partner = try SimulatedDevice(account: F.partnerAccount, partner: F.ownerAccount, server: server,
                                          database: .sharedDatabase, records: [trip, photo], stateFolder: newFolder())
        partner.edit(F.memory(draft.id, media: photo.id, text: "theirs"))
        _ = partner.coordinator.outgoingBatch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: evidence(partner.folder).path))
        for space in [SyncSpace.own, .circle] {
            let folder = newFolder()
            let local = InMemorySyncLocalStore([trip, photo])
            let coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                state: try SyncStateStore(folder: folder), database: .privateDatabase, space: space, local: local
            )
            coordinator.localRecordChanged(photo.key)
            _ = coordinator.outgoingBatch()
            try coordinator.flush(force: true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: evidence(folder).path), "\(space)")
        }
        let phone = try open([trip, photo], folder: newFolder())
        phone.coordinator.isPhoneMode = true
        phone.edit(draft)
        XCTAssertFalse(phone.coordinator.outgoingBatch().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: evidence(phone.folder).path))
    }

    // MARK: Deleted here, or sent again, around the restart

    /// Deleted after opening again, before the first pass. The app finds the
    /// deletion in its library; the sync layer may also be told of it. In
    /// both, the landed copy leaves the zone and does not come back, whether
    /// or not the trip is still shared.
    func testRestartDeletedBeforeTheFirstPassTakesTheLandedCopyOut() throws {
        for snapshot in [false, true] {
            for told in [false, true] {
                for fetchFirst in [false, true] {
                    for trips in [[], [trip.id]] as [Set<String>] {
                        server = InMemorySyncServer()
                        let name = "snapshot \(snapshot), told \(told), fetch first \(fetchFirst), \(trips)"
                        let (device, fetches) = try reopenAfterLostAnswer(draft, snapshot: snapshot)
                        if told { device.delete(draft.key) } else { device.local.remove(draft.key) }
                        if fetchFirst { fetches.fetch() }
                        resolve(device, trips: trips, snapshot: snapshot)
                        for _ in 0..<2 {
                            fetches.sync()
                            resolve(device, trips: trips, snapshot: snapshot)
                        }
                        XCTAssertFalse(inZone(draft.key), name)
                        XCTAssertNil(device.local.record(for: draft.key), name)
                        XCTAssertEqual(inZone(photo.key), !trips.isEmpty, name)
                        XCTAssertNotNil(device.local.record(for: photo.key), name)
                    }
                }
            }
        }
    }

    /// The deletion is written down: another launch still takes the copy out.
    func testADeletionBeforeTheFirstPassSurvivesAnotherRestart() throws {
        for snapshot in [false, true] {
            for fetchFirst in [false, true] {
                server = InMemorySyncServer()
                let name = "snapshot \(snapshot), fetch first \(fetchFirst)"
                let (device, fetches) = try reopenAfterLostAnswer(draft, snapshot: snapshot)
                device.delete(draft.key)
                if fetchFirst { fetches.fetch() }
                try device.coordinator.flush(force: true)
                let again = try open(Array(device.local.records.values), folder: device.folder)
                let last = driver(for: again, token: fetches.token)
                for _ in 0..<2 {
                    resolve(again, trips: [], snapshot: snapshot)
                    last.sync()
                }
                XCTAssertFalse(inZone(draft.key), name)
                XCTAssertNil(again.local.record(for: draft.key), name)
            }
        }
    }

    /// The same within one session, with the answer still missing.
    func testDeletedWhileTheAnswerIsMissingTakesTheLandedCopyOut() throws {
        for snapshot in [false, true] {
            for told in [false, true] {
                for fetchFirst in [false, true] {
                    server = InMemorySyncServer()
                    let name = "snapshot \(snapshot), told \(told), fetch first \(fetchFirst)"
                    let device = try waiting(draft, snapshot: snapshot)
                    XCTAssertEqual(land(device).count, 1, name)
                    if told { device.delete(draft.key) } else { device.local.remove(draft.key) }
                    if fetchFirst { device.driver.fetch() }
                    for _ in 0..<2 {
                        resolve(device, trips: [trip.id], snapshot: snapshot)
                        device.driver.sync()
                    }
                    XCTAssertFalse(inZone(draft.key), name)
                    XCTAssertNil(device.local.record(for: draft.key), name)
                }
            }
        }
    }

    /// Deleted and put back before the first pass: it is shared as before.
    func testADeletionUndoneBeforeTheFirstPassKeepsTheCopy() throws {
        for snapshot in [false, true] {
            for fetchFirst in [false, true] {
                server = InMemorySyncServer()
                let name = "snapshot \(snapshot), fetch first \(fetchFirst)"
                let (device, fetches) = try reopenAfterLostAnswer(draft, snapshot: snapshot)
                device.delete(draft.key)
                if fetchFirst { fetches.fetch() }
                device.edit(draft)
                for _ in 0..<2 {
                    resolve(device, trips: [trip.id], snapshot: snapshot)
                    fetches.sync()
                }
                XCTAssertTrue(inZone(draft.key), name)
                XCTAssertEqual(device.text(of: draft.id), "first", name)
            }
        }
    }

    /// Deleted here, but the zone holds words from another device: they are
    /// not what this Mac sent, so they stay.
    func testADeletionNeverRemovesAnotherDevicesVersion() throws {
        for snapshot in [false, true] {
            for fetchFirst in [false, true] {
                server = InMemorySyncServer()
                let (device, fetches) = try reopenAfterLostAnswer(draft, snapshot: snapshot)
                for case let .saved(row, name, fields) in server.changes(since: 0)?.changes ?? [] where row.type == .memory {
                    var theirs = row
                    theirs.fields["text"] = .string("from the other Mac")
                    guard case .saved? = server.save(theirs, recordName: name, systemFields: fields)
                    else { return XCTFail("The server should store the edit") }
                }
                device.delete(draft.key)
                if fetchFirst { fetches.fetch() }
                for _ in 0..<2 {
                    resolve(device, trips: [trip.id], snapshot: snapshot)
                    fetches.sync()
                }
                XCTAssertTrue(server.records(of: .memory).contains { $0.string("text") == "from the other Mac" },
                              "snapshot \(snapshot), fetch first \(fetchFirst)")
            }
        }
    }

    /// Sent, but the app quit before the library was saved: the zone holds
    /// the only copy, so it comes back, whether the fetch or the first pass
    /// comes first. Once back, it leaves the zone if its trip did.
    func testWordsTheLibraryNeverSavedComeBackFromTheZone() throws {
        for snapshot in [false, true] {
            for fetchFirst in [false, true] {
                for trips in [[], [trip.id]] as [Set<String>] {
                    server = InMemorySyncServer()
                    let name = "snapshot \(snapshot), fetch first \(fetchFirst), \(trips)"
                    let device = try open([trip, photo], folder: newFolder())
                    resolve(device, trips: [trip.id], snapshot: snapshot)
                    device.driver.sync()
                    try device.coordinator.flush(force: true)
                    device.edit(draft)
                    XCTAssertEqual(land(device).count, 1, name)
                    let again = try open([trip, photo], folder: device.folder)
                    let fetches = driver(for: again, token: device.driver.token)
                    if fetchFirst {
                        fetches.fetch()
                    } else {
                        // The pass, then the checks by name, then the fetch.
                        resolve(again, trips: trips, snapshot: snapshot)
                        fetches.send()
                    }
                    for _ in 0..<3 {
                        fetches.sync()
                        resolve(again, trips: trips, snapshot: snapshot)
                    }
                    XCTAssertEqual(again.text(of: draft.id), "first", name)
                    fetches.sync()
                    XCTAssertEqual(inZone(draft.key), !trips.isEmpty, name)
                }
            }
        }
    }

    /// A merge kept the other Mac's words as an earlier version and sent
    /// them, but the library save failed and the app quit.
    func testKeptWordsOfAMergeTheLibraryNeverSavedAreNotLost() throws {
        for snapshot in [false, true] {
            for passFirst in [false, true] {
                server = InMemorySyncServer()
                let name = "snapshot \(snapshot), pass first \(passFirst)"
                let theirWords = "from the other Mac"
                let device = try open([trip, photo, draft], folder: newFolder())
                resolve(device, trips: [trip.id], snapshot: snapshot)
                device.driver.sync()
                device.driver.fetch()
                try device.coordinator.flush(force: true)
                for case let .saved(row, record, fields) in server.changes(since: 0)?.changes ?? [] where row.type == .memory {
                    var theirs = row
                    theirs.fields["text"] = .string(theirWords)
                    theirs.fields["updatedAt"] = .date(F.at(100))
                    guard case .saved? = server.save(theirs, recordName: record, systemFields: fields)
                    else { return XCTFail("The server should store the edit, \(name)") }
                }
                device.edit(F.memory(draft.id, media: photo.id, text: "mine later", at: 200))
                try device.coordinator.flush(force: true)
                let onDisk = Array(device.local.records.values)
                let token = device.driver.token
                device.driver.fetch()
                XCTAssertFalse(land(device).isEmpty, name)
                XCTAssertTrue(server.records(of: .memoryRevision).contains { $0.string("text") == theirWords }, name)

                let again = try open(onDisk, folder: device.folder)
                let fetches = driver(for: again, token: token)
                if passFirst {
                    resolve(again, trips: [trip.id], snapshot: snapshot)
                    fetches.send()
                }
                for _ in 0..<2 {
                    fetches.sync()
                    resolve(again, trips: [trip.id], snapshot: snapshot)
                }
                XCTAssertTrue(again.local.records.values.contains { $0.string("text") == theirWords }, name)
            }
        }
    }

    /// The first version was answered and a second one landed, and the app
    /// quit before writing any of it down. The zone holds this Mac's own
    /// second version, so it leaves with the trip.
    func testRestartTakesOutASecondVersionSentBeforeTheAnswerWasWrittenDown() throws {
        for snapshot in [false, true] {
            for answered in [false, true] {
                server = InMemorySyncServer()
                let name = "snapshot \(snapshot), second answered \(answered)"
                let device = try waiting(draft, snapshot: snapshot)
                let token = device.driver.token
                device.driver.send()
                device.edit(F.memory(draft.id, media: photo.id, text: "second", at: 50))
                if answered { device.driver.send() } else { XCTAssertEqual(land(device).count, 1, name) }
                XCTAssertTrue(server.records(of: .memory).contains { $0.string("text") == "second" }, name)
                let again = try open(Array(device.local.records.values), folder: device.folder)
                let fetches = driver(for: again, token: token)
                for _ in 0..<2 {
                    resolve(again, trips: [], snapshot: snapshot)
                    fetches.sync()
                }
                XCTAssertFalse(inZone(draft.key), name)
                XCTAssertEqual(again.text(of: draft.id), "second", name)
            }
        }
    }

    // MARK: Own deletions whose answer was lost

    /// The trip left the share, its deletions reached the server, and the
    /// app quit before the answer. The zone's deletions are this Mac's own:
    /// its library keeps everything, also when the trip is shared again
    /// first, and then the zone gets it back.
    func testRestartOwnUnansweredDeletionsNeverEmptyTheLibrary() throws {
        for snapshot in [false, true] {
            for passFirst in [false, true] {
                for trips in [[], [trip.id]] as [Set<String>] {
                    for relaunch in [false, true] {
                        server = InMemorySyncServer()
                        let name = "snapshot \(snapshot), pass first \(passFirst), \(trips), relaunch \(relaunch)"
                        let rows = [trip, photo, draft]
                        let device = try open(rows, folder: newFolder())
                        resolve(device, trips: [trip.id], snapshot: snapshot)
                        device.driver.sync()
                        device.driver.fetch()
                        try device.coordinator.flush(force: true)
                        let token = device.driver.token
                        resolve(device, trips: [], snapshot: snapshot)
                        try device.coordinator.flush(force: true)
                        for case let .delete(type, record, _) in device.coordinator.outgoingBatch() {
                            XCTAssertTrue(server.delete(type, recordName: record), name)
                        }
                        XCTAssertEqual(rows.filter { inZone($0.key) }.map(\.key), [], name)

                        var again = try open(rows, folder: device.folder)
                        if passFirst { resolve(again, trips: trips, snapshot: snapshot) }
                        if relaunch {
                            try again.coordinator.flush(force: true)
                            again = try open(rows, folder: device.folder)
                        }
                        let fetches = driver(for: again, token: token)
                        for _ in 0..<3 {
                            fetches.sync()
                            resolve(again, trips: trips, snapshot: snapshot)
                        }
                        fetches.sync()
                        XCTAssertEqual(rows.filter { again.local.record(for: $0.key) == nil }.map(\.key), [], name)
                        XCTAssertEqual(rows.filter { inZone($0.key) }.count, trips.isEmpty ? 0 : rows.count, name)
                        XCTAssertTrue(again.coordinator.pending.isEmpty, name)
                    }
                }
            }
        }
    }

    /// Shared again after a restart, sending before fetching: the save finds
    /// the record gone, and the library keeps it.
    func testRestartSharedAgainAfterItsDeletionLandedSurvivesASendBeforeTheFetch() throws {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            let rows = [trip, photo, draft]
            let device = try open(rows, folder: newFolder())
            resolve(device, trips: [trip.id], snapshot: snapshot)
            device.driver.sync()
            device.driver.fetch()
            let token = device.driver.token
            resolve(device, trips: [], snapshot: snapshot)
            try device.coordinator.flush(force: true)
            for case let .delete(type, record, _) in device.coordinator.outgoingBatch() {
                XCTAssertTrue(server.delete(type, recordName: record))
            }
            let again = try open(rows, folder: device.folder)
            let fetches = driver(for: again, token: token)
            resolve(again, trips: [trip.id], snapshot: snapshot)
            fetches.send()
            for _ in 0..<2 {
                fetches.sync()
                resolve(again, trips: [trip.id], snapshot: snapshot)
            }
            XCTAssertEqual(rows.filter { again.local.record(for: $0.key) == nil }.map(\.key), [], "snapshot \(snapshot)")
            XCTAssertEqual(rows.filter { inZone($0.key) }.count, rows.count, "snapshot \(snapshot)")
        }
    }

    /// Once the zone has answered for a trip shared again, a deletion from
    /// this person's other device counts as usual.
    func testADeletionElsewhereAfterSharingAgainStillLeavesTheLibrary() throws {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            let rows = [trip, photo, draft]
            let device = try open(rows, folder: newFolder())
            resolve(device, trips: [trip.id], snapshot: snapshot)
            device.driver.sync()
            device.driver.fetch()
            let token = device.driver.token
            resolve(device, trips: [], snapshot: snapshot)
            try device.coordinator.flush(force: true)
            // The deletions never got there.
            let again = try open(rows, folder: device.folder)
            let fetches = driver(for: again, token: token)
            for _ in 0..<2 {
                resolve(again, trips: [trip.id], snapshot: snapshot)
                fetches.sync()
            }
            XCTAssertTrue(inZone(draft.key), "snapshot \(snapshot)")
            let name = try XCTUnwrap(again.coordinator.state.baseRecordName(for: draft.key))
            XCTAssertTrue(server.delete(.memory, recordName: name))
            fetches.sync()
            XCTAssertNil(again.local.record(for: draft.key), "snapshot \(snapshot)")
        }
    }

    /// Words really deleted on this person's other Mac while this one's own
    /// deletion is unanswered. The own zone tells first and its deletion is
    /// held back, before or after its fetch ends; the shared zone's then
    /// counts, unshared or shared again, and nothing goes back up.
    func testARealDeletionTheOwnZoneToldOfFirstLeavesTheLibrary() throws {
        for snapshot in [false, true] {
            for trips in [[], [trip.id]] as [Set<String>] {
                for settled in [false, true] {
                    for landed in [false, true] {
                        server = InMemorySyncServer()
                        let name = "snapshot \(snapshot), \(trips), settled \(settled), landed \(landed)"
                        let device = try open([trip, photo, draft], folder: newFolder())
                        let ownServer = InMemorySyncServer()
                        let own = SyncCoordinator(accounts: device.coordinator.accounts,
                                                  state: try SyncStateStore(folder: newFolder()),
                                                  database: .privateDatabase, space: .own, local: device.local)
                        let ownDriver = InMemorySyncDriver(coordinator: own, server: ownServer)
                        let shared = device.coordinator
                        shared.otherZonesHold = { [unowned own] in own.isInZone($0) }
                        own.otherZonesHold = { [unowned shared] in shared.isInZone($0) }
                        // Heard the moment it is dropped, as another engine does.
                        var told: Set<SyncRecordKey> = []
                        own.onDropped = { told.insert($0) }
                        shared.ownZoneDropped = { [unowned own] in own.hasDropped($0) }
                        own.reconcile(localRecords: [trip, photo, draft])
                        ownDriver.sync()
                        ownDriver.fetch()
                        resolve(device, trips: [trip.id], snapshot: snapshot)
                        device.driver.sync()
                        device.driver.fetch()
                        XCTAssertTrue(own.isInZone(draft.key) && shared.isInZone(draft.key), name)

                        let sharedName = try XCTUnwrap(shared.state.baseRecordName(for: draft.key))
                        let ownName = try XCTUnwrap(own.state.baseRecordName(for: draft.key))
                        resolve(device, trips: [], snapshot: snapshot)
                        for case let .delete(type, record, _) in shared.outgoingBatch() where landed {
                            server.delete(type, recordName: record)
                        }
                        if !trips.isEmpty { resolve(device, trips: trips, snapshot: snapshot) }
                        server.delete(.memory, recordName: sharedName)
                        XCTAssertTrue(ownServer.delete(.memory, recordName: ownName), name)

                        ownDriver.fetch()
                        XCTAssertEqual(told, [draft.key], name)
                        if settled { own.settleDroppedAfterFetch { _ in false } }
                        XCTAssertEqual(own.droppedKeys, [draft.key], name)
                        XCTAssertNotNil(device.local.record(for: draft.key), name)
                        device.driver.fetch()
                        XCTAssertNil(device.local.record(for: draft.key), name)
                        for _ in 0..<2 {
                            resolve(device, trips: trips, snapshot: snapshot)
                            device.driver.sync()
                        }
                        XCTAssertNil(device.local.record(for: draft.key), name)
                        XCTAssertFalse(inZone(draft.key), name)
                        XCTAssertNotNil(device.local.record(for: trip.key), name)
                        XCTAssertNotNil(device.local.record(for: photo.key), name)
                    }
                }
            }
        }
    }

    /// The library lost words it had sent, the person's own zone brought
    /// them back, and they were changed. The shared zone's old copy comes
    /// last and never replaces the newer words.
    func testAnOldCopyOfAFirstSaveNeverReplacesWordsChangedSince() throws {
        for snapshot in [false, true] {
            for passAfterEdit in [false, true] {
                for trips in [[], [trip.id]] as [Set<String>] {
                    server = InMemorySyncServer()
                    let name = "snapshot \(snapshot), pass after edit \(passAfterEdit), \(trips)"
                    let device = try open([trip, photo], folder: newFolder())
                    resolve(device, trips: [trip.id], snapshot: snapshot)
                    device.driver.sync()
                    try device.coordinator.flush(force: true)
                    device.edit(draft)
                    XCTAssertEqual(land(device).count, 1, name)
                    let again = try open([trip, photo], folder: device.folder)
                    let fetches = driver(for: again, token: device.driver.token)
                    resolve(again, trips: trips, snapshot: snapshot)
                    again.edit(F.memory(draft.id, media: photo.id, text: "newer", at: 500))
                    if passAfterEdit { resolve(again, trips: trips, snapshot: snapshot) }
                    for _ in 0..<3 {
                        fetches.sync()
                        resolve(again, trips: trips, snapshot: snapshot)
                    }
                    fetches.sync()
                    XCTAssertEqual(again.text(of: draft.id), "newer", name)
                    XCTAssertEqual(server.records(of: .memory).map { $0.string("text") }, trips.isEmpty ? [] : ["newer"], name)
                }
            }
        }
    }

    // MARK: A place pulled in by a directly added photo

    private enum Answer: CaseIterable { case saved, fetched, savedAfterThePass, fetchedAfterThePass }

    /// Closed: once its photo leaves the share, the place's new name never
    /// goes out, before the next pass or after it, and its copy leaves.
    func testPlacePulledInByADirectPhotoNeverSendsItsPrivateName() throws {
        for snapshot in [false, true] {
            for answer in Answer.allCases {
                server = InMemorySyncServer()
                let name = "snapshot \(snapshot), \(answer)"
                let city = F.place("city", name: "City")
                let spot = F.place("spot", name: "Spot", parent: city.id)
                let device = try open([trip, spot, city], folder: newFolder())
                let sync = device.coordinator
                resolve(device, trips: [trip.id], snapshot: snapshot)
                device.driver.sync()
                device.edit(F.media(photo.id, trip: trip.id, place: spot.id))
                var answers: [() -> Void] = []
                for case let .save(row, record, fields, change) in sync.outgoingBatch() {
                    guard case let .saved(stored, tag)? = server.save(row, recordName: record, systemFields: fields)
                    else { return XCTFail("Expected a first save, \(name)") }
                    answers.append {
                        if answer == .saved || answer == .savedAfterThePass {
                            sync.didSave(change, serverRecord: stored, recordName: record, systemFields: tag)
                        } else {
                            sync.fetched(stored, recordName: record, systemFields: tag)
                        }
                    }
                }
                XCTAssertEqual(answers.count, 3, name)
                let early = answer == .saved || answer == .fetched
                if early { answers.forEach { $0() } }
                device.local.write(F.media(photo.id, trip: "private", place: spot.id))
                var renamed = F.place(spot.id, name: "Private", parent: city.id)
                renamed["updatedAt"] = .date(F.at(100))
                device.edit(renamed)
                XCTAssertTrue(sync.pendingRecordNames().isEmpty, name)
                XCTAssertTrue(sync.outgoingBatch(markInFlight: false).isEmpty, name)
                resolve(device, trips: [trip.id], snapshot: snapshot)
                if !early { answers.forEach { $0() } }
                XCTAssertFalse(sync.outgoingBatch(markInFlight: false).contains { $0.change.operation == .save }, name)
                device.driver.sync()
                resolve(device, trips: [trip.id], snapshot: snapshot)
                device.driver.sync()
                XCTAssertTrue(server.records(of: .place).isEmpty, name)
                XCTAssertTrue(server.records(of: .mediaItem).isEmpty, name)
                XCTAssertEqual(device.local.record(for: spot.key)?.string("name"), "Private", name)
            }
        }
    }

    // MARK: A set from before the change, and none after reopening

    /// Closed in both ways a Mac works out the set. The key-only one is in
    /// ``OwnerScopeDecisionTests``.
    func testStaleSetAfterAMoveHoldsTheWordsInSnapshotMode() throws {
        let device = try open([trip, photo], folder: newFolder())
        resolve(device, trips: [trip.id], snapshot: true)
        device.driver.sync()
        device.edit(draft)
        device.edit(F.media(photo.id, trip: "private"))
        device.edit(F.memory(draft.id, media: photo.id, text: "private", at: 10))
        XCTAssertTrue(device.coordinator.pendingRecordNames().isEmpty)
        device.driver.send()
        resolve(device, trips: [trip.id], snapshot: true)
        device.driver.sync()
        XCTAssertEqual(sentTexts, [])
        XCTAssertTrue(server.records(of: .memory).isEmpty)
        XCTAssertEqual(device.text(of: draft.id), "private")
    }

    func testReopenedQueueHoldsTheWordsInSnapshotMode() throws {
        let folder = newFolder()
        let first = try open([trip, photo], folder: folder)
        resolve(first, trips: [trip.id], snapshot: true)
        first.driver.sync()
        first.edit(draft)
        try first.coordinator.flush(force: true)
        let device = try open(Array(first.local.records.values), folder: folder)
        XCTAssertNil(device.coordinator.sharedKeys)
        XCTAssertTrue(device.coordinator.pending.hasPendingSave(draft.key))
        device.edit(F.memory(draft.id, media: photo.id, text: "private", at: 10))
        XCTAssertTrue(device.coordinator.pendingRecordNames().isEmpty)
        device.driver.send()
        resolve(device, trips: [], snapshot: true)
        device.driver.sync()
        XCTAssertEqual(sentTexts, [])
        XCTAssertTrue(server.records(of: .memory).isEmpty)
        XCTAssertEqual(device.text(of: draft.id), "private")
    }
}
