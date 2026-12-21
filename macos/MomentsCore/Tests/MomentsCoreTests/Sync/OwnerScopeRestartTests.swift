import Foundation
import XCTest
@testable import MomentsCore

/// Owner share: what still reaches, or stays in, the shared zone when the
/// app quits before a landed first save was acknowledged, and when a photo
/// added directly pulls a place in. Checks inside ``stillFails(_:_:)``
/// describe the wanted result, and fail today.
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

    /// The Linux XCTest has no expected failures, so the check runs on a Mac.
    private func stillFails(_ reason: String, _ check: () -> Void) {
        #if canImport(Darwin)
        XCTExpectFailure(reason, strict: true, failingBlock: check)
        #endif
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

    /// Still leaks: with the pass first, nothing says the save may have
    /// landed, so its copy stays in the zone, after another launch too.
    func testRestartLeavesTheLandedCopyInTheZone() throws {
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
                    stillFails("The first save's copy stays in the zone") {
                        XCTAssertFalse(inZone(row.key), name)
                    }
                    try device.coordinator.flush(force: true)
                    let again = try open(Array(device.local.records.values), folder: device.folder)
                    let last = driver(for: again, token: fetches.token)
                    resolve(again, trips: [], snapshot: snapshot)
                    last.sync()
                    resolve(again, trips: [], snapshot: snapshot)
                    last.sync()
                    stillFails("Another launch does not take it out either") {
                        XCTAssertFalse(inZone(row.key), name)
                    }
                }
            }
        }
    }

    /// Still leaks for the rest of the session when the answer to the whole
    /// first upload was lost. The next launch then finds every copy.
    func testRestartLeavesAWholeLandedUploadUntilTheNextLaunch() throws {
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
            stillFails("The whole upload stays in the zone") {
                XCTAssertEqual(rows.filter { inZone($0.key) }.map(\.key), [], "snapshot \(snapshot)")
            }
            try device.coordinator.flush(force: true)
            let again = try open(rows, folder: folder)
            resolve(again, trips: [], snapshot: snapshot)
            driver(for: again, token: fetches.token).sync()
            XCTAssertEqual(rows.filter { inZone($0.key) }.map(\.key), [], "snapshot \(snapshot)")
        }
    }

    /// Still fails, and loses words: a send pass drops the excluded save, so
    /// the late copy counts as new and replaces what was written since.
    func testRestartLateCopyReplacesWordsWrittenAfterTheExit() throws {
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
                stillFails("The words written after the exit are gone, with no earlier version kept") {
                    XCTAssertTrue(kept, "snapshot \(snapshot), \(exit)")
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
