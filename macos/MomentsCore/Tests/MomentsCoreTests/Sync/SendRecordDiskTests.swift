import Foundation
import XCTest
@testable import MomentsCore

/// Owner share: before a record goes out for the first time, this Mac notes
/// that on its disk. What happens while the disk refuses that note.
final class SendRecordDiskTests: XCTestCase {
    private typealias F = SyncFixtures
    private let trip = F.trip("chosen")
    private let photo = F.media("photo", trip: "chosen")
    private let draft = F.memory("draft", media: "photo", text: "first")
    private var server = InMemorySyncServer()
    private var folders: [URL] = []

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

    /// `everything`: the disk is full. Otherwise only the note fails.
    private func breakDisk(_ device: SimulatedDevice, everything: Bool = false) {
        device.coordinator.state.beforeWriteFile = { (url: URL) throws -> Void in
            if everything || url.lastPathComponent == "first-saves.json" { throw CocoaError(.fileWriteOutOfSpace) }
        }
    }

    private func repairDisk(_ device: SimulatedDevice) { device.coordinator.state.beforeWriteFile = nil }

    private func inZone(_ key: SyncRecordKey) -> Bool {
        server.records(of: key.type).contains { $0.id == key.id || $0.string(SyncSchema.idField) == key.id }
    }

    private func eachMode(_ body: (Bool) throws -> Void) rethrows {
        for snapshot in [false, true] {
            server = InMemorySyncServer()
            try body(snapshot)
        }
    }

    func testAFailedNoteIsReportedKeepsEverythingAndEndsOnceItIsWritten() throws {
        try eachMode { snapshot in
            let device = try open([trip, photo, draft])
            resolve(device, trips: [trip.id], snapshot: snapshot)
            let waiting = device.coordinator.pending
            breakDisk(device)
            for _ in 0..<3 { device.driver.sync() }
            XCTAssertEqual((device.coordinator.sendBlockedByDisk as? CocoaError)?.code, .fileWriteOutOfSpace)
            XCTAssertTrue(server.records(of: .trip).isEmpty)
            XCTAssertEqual(device.coordinator.pending, waiting)
            // Only asking what waits says nothing about the disk.
            _ = device.coordinator.outgoingBatch(markInFlight: false)
            _ = device.coordinator.outgoingBatch(deletesOnly: true)
            XCTAssertNotNil(device.coordinator.sendBlockedByDisk)

            repairDisk(device)
            device.driver.sync()
            XCTAssertNil(device.coordinator.sendBlockedByDisk)
            XCTAssertTrue(device.coordinator.pending.isEmpty)
            for key in [trip.key, photo.key, draft.key] { XCTAssertTrue(inZone(key), "\(key)") }
        }
    }

    func testWhatLeftTheShareStillLeavesTheZoneWhileTheNoteFails() throws {
        try eachMode { snapshot in
            let other = F.trip("other")
            let device = try open([trip, photo, draft, other])
            resolve(device, trips: [trip.id], snapshot: snapshot)
            device.driver.sync()
            XCTAssertTrue(inZone(draft.key))
            breakDisk(device)
            // One trip leaves the share while another, new one joins it.
            resolve(device, trips: [other.id], snapshot: snapshot)
            device.driver.sync()
            for key in [trip.key, photo.key, draft.key, other.key] { XCTAssertFalse(inZone(key), "\(key)") }
            XCTAssertEqual(device.text(of: draft.id), "first")
            XCTAssertNotNil(device.coordinator.sendBlockedByDisk)
            XCTAssertTrue(device.coordinator.pending.hasPendingSave(other.key))
            repairDisk(device)
            device.driver.sync()
            XCTAssertTrue(inZone(other.key))
            XCTAssertNil(device.coordinator.sendBlockedByDisk)
        }
    }

    /// Deletes behind more waiting saves than one batch holds.
    func testDeletesBehindAFullBatchOfSavesStillGo() throws {
        let device = try open([trip, photo])
        resolve(device, trips: [trip.id], snapshot: true)
        device.driver.sync()
        breakDisk(device)
        for index in 0..<20 { device.edit(F.memory("new-\(index)", media: photo.id, text: "words")) }
        device.delete(photo.key)
        let batch = device.coordinator.outgoingBatch(limit: 5)
        XCTAssertEqual(batch.map { $0.change.key }, [photo.key])
    }

    /// Never sent, so never counted as sent: words shared for a moment while
    /// the disk was full stay here, also after opening again.
    func testUnsharingBeforeTheNoteWasWrittenSendsNothing() throws {
        try eachMode { snapshot in
            for everything in [false, true] {
                for restart in [false, true] {
                    var device = try open([trip, photo, draft])
                    resolve(device, trips: [trip.id], snapshot: snapshot)
                    breakDisk(device, everything: everything)
                    device.driver.sync()
                    try? device.coordinator.flush(force: true)
                    if restart { device = try open([trip, photo, draft], folder: device.folder) }
                    resolve(device, trips: [], snapshot: snapshot)
                    device.driver.sync()
                    repairDisk(device)
                    resolve(device, trips: [], snapshot: snapshot)
                    device.driver.sync()
                    let name = "snapshot \(snapshot), everything \(everything), restart \(restart)"
                    XCTAssertTrue(server.records(of: .memory).isEmpty, name)
                    XCTAssertTrue(server.records(of: .mediaItem).isEmpty, name)
                    XCTAssertEqual(device.text(of: draft.id), "first", name)
                    XCTAssertTrue(device.coordinator.pending.isEmpty, name)
                    XCTAssertNil(device.coordinator.sendBlockedByDisk, name)
                }
            }
        }
    }

    /// Quit with a full disk, also offline: everything goes out next time.
    func testNothingIsLostWhenTheAppQuitsWithAFullDisk() throws {
        try eachMode { snapshot in
            let device = try open([trip, photo, draft])
            resolve(device, trips: [trip.id], snapshot: snapshot)
            breakDisk(device, everything: true)
            server.isReachable = false
            device.driver.sync()
            XCTAssertThrowsError(try device.coordinator.flush(force: true))
            server.isReachable = true
            device.driver.sync()
            XCTAssertTrue(server.records(of: .memory).isEmpty)

            let again = try open([trip, photo, draft], folder: device.folder)
            resolve(again, trips: [trip.id], snapshot: snapshot)
            again.driver.sync()
            for key in [trip.key, photo.key, draft.key] { XCTAssertTrue(inZone(key), "\(key)") }
        }
    }

    /// A first save landed and its answer was lost. A later edit that cannot
    /// be noted takes nothing away from what is known of that save.
    func testAFailedNoteKeepsWhatIsKnownOfAnEarlierSave() throws {
        try eachMode { snapshot in
            let device = try open([trip, photo])
            resolve(device, trips: [trip.id], snapshot: snapshot)
            device.driver.sync()
            device.edit(draft)
            for case let .save(wire, name, fields, _) in device.coordinator.outgoingBatch() {
                guard case .saved? = server.save(wire, recordName: name, systemFields: fields) else { return XCTFail() }
            }
            XCTAssertTrue(inZone(draft.key))
            breakDisk(device)
            device.edit(F.memory(draft.id, media: photo.id, text: "later", at: 100))
            XCTAssertTrue(device.coordinator.outgoingBatch().isEmpty)
            XCTAssertNotNil(device.coordinator.sendBlockedByDisk)
            resolve(device, trips: [], snapshot: snapshot)
            repairDisk(device)
            for _ in 0..<3 {
                device.driver.sync()
                resolve(device, trips: [], snapshot: snapshot)
            }
            XCTAssertFalse(inZone(draft.key))
            XCTAssertEqual(device.text(of: draft.id), "later")
        }
    }

    /// An edit makes the scope out of date: saves are held until the next
    /// pass, no write is tried, so the message stays.
    func testAnOutdatedScopeDoesNotEndTheMessage() throws {
        let device = try open([trip, photo, draft])
        resolve(device, trips: [trip.id], snapshot: true)
        breakDisk(device)
        XCTAssertTrue(device.coordinator.outgoingBatch().isEmpty)
        device.coordinator.ownerScopeIsCurrent = { false }
        XCTAssertTrue(device.coordinator.outgoingBatch().isEmpty)
        XCTAssertNotNil(device.coordinator.sendBlockedByDisk)
        device.coordinator.ownerScopeIsCurrent = { true }
        repairDisk(device)
        XCTAssertEqual(device.coordinator.outgoingBatch().count, 3)
        XCTAssertNil(device.coordinator.sendBlockedByDisk)
    }

    /// The disk takes nothing at all while a trip leaves the share, then the
    /// app quits. A delete that left without the queue on disk would come
    /// back with the next fetch as deleted elsewhere, and take the words
    /// here with it.
    func testUnsharingWithAFullDiskKeepsTheWordsHereAfterARestart() throws {
        for newWaits in [true, false] {
            for answered in [true, false] {
                try eachMode { snapshot in
                    let name = "new \(newWaits), answered \(answered), snapshot \(snapshot)"
                    let other = F.trip("other")
                    var rows = [trip, photo, draft, other]
                    let device = try open(rows)
                    resolve(device, trips: [trip.id, other.id], snapshot: snapshot)
                    device.driver.sync()
                    try device.coordinator.flush(force: true)
                    let token = server.latestToken
                    breakDisk(device, everything: true)
                    if newWaits {
                        rows.append(F.media("new", trip: other.id))
                        device.edit(rows[4])
                    }
                    resolve(device, trips: [other.id], snapshot: snapshot)
                    if answered { device.driver.send() } else {
                        for case let .delete(type, record, _) in device.coordinator.outgoingBatch() {
                            server.delete(type, recordName: record)
                        }
                    }
                    XCTAssertNotNil(device.coordinator.sendBlockedByDisk, name)
                    try? device.coordinator.flush(force: true)

                    let again = try open(rows, folder: device.folder)
                    InMemorySyncDriver(coordinator: again.coordinator, server: server, token: token).fetch()
                    resolve(again, trips: [other.id], snapshot: snapshot)
                    again.driver.sync()
                    XCTAssertEqual(again.text(of: draft.id), "first", name)
                    XCTAssertFalse(inZone(draft.key), name)
                    XCTAssertEqual(inZone(SyncRecordKey(.mediaItem, "new")), newWaits, name)
                }
            }
        }
    }
}
