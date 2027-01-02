import Foundation
import XCTest
@testable import MomentsCore

/// A list of waiting changes that is there and cannot be read is not an empty
/// one. All records are synthetic.
final class UnreadQueueTests: XCTestCase {
    private var zone: InMemorySyncServer!
    private var local: InMemorySyncLocalStore!
    private var folder: URL!
    private var coordinator: SyncCoordinator!
    private var driver: InMemorySyncDriver!
    private var writer: PhoneSyncWriter!
    private let mem = SyncRecordKey(.memory, "mem")
    private let other = SyncRecordKey(.memory, "other")
    private var queue: URL { folder.appendingPathComponent("pending.json") }
    private var damaged: URL { folder.appendingPathComponent("pending.damaged.json") }

    override func setUpWithError() throws {
        zone = InMemorySyncServer()
        folder = SyncFixtures.temporaryFolder()
        local = InMemorySyncLocalStore([
            SyncFixtures.trip("t"), SyncFixtures.media("m", trip: "t"),
            SyncFixtures.memory("mem", media: "m", text: "first"), SyncFixtures.memory("other", media: "m", text: "other")
        ])
        try launch(phone: false)
        macPass()
        XCTAssertNotNil(inZone(mem))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// The app starts with what is on disk.
    private func launch(phone: Bool) throws {
        let token = driver?.token ?? 0
        coordinator = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: SyncFixtures.partnerAccount),
            state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local
        )
        writer = phone ? PhoneSyncWriter(coordinator: coordinator, zone: .shared) : nil
        driver = InMemorySyncDriver(coordinator: coordinator, server: zone, token: token)
    }

    private func inZone(_ key: SyncRecordKey) -> SyncRecord? {
        zone.record(type: key.type, recordName: SyncRecordName.make(type: key.type, id: key.id))
    }

    private func reconcile() {
        let records = Array(local.records.values)
        coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t"]), records: records))
        coordinator.reconcile(localRecords: records)
    }

    private func macPass() {
        driver.fetch()
        reconcile()
        XCTAssertNoThrow(try coordinator.flush(force: true))
        driver.send()
        XCTAssertNoThrow(try coordinator.flush(force: true))
    }

    private func phonePass() {
        driver.fetch()
        writer.catchUp(localRecords: Array(local.records.values))
        XCTAssertNoThrow(try coordinator.flush(force: true))
        driver.send()
        XCTAssertNoThrow(try coordinator.flush(force: true))
    }

    /// Deletes and edits by hand on the iPhone; the app ends before sending,
    /// and the list of what waits is damaged.
    private func phoneLosesItsQueue() throws {
        try launch(phone: true)
        local.remove(mem)
        local.write(SyncFixtures.memory("other", media: "m", text: "edited", at: 60))
        writer.saved([other], deleted: [mem])
        try coordinator.flush(force: true)
        try Data("{".utf8).write(to: queue)
        try launch(phone: true)
    }

    // MARK: On the iPhone

    func testADeletionLostWithTheQueueComesBackInsteadOfBeingForgotten() throws {
        try phoneLosesItsQueue()
        phonePass()
        XCTAssertNotNil(local.record(for: mem), "still in the zone, so the person sees it here too")
        XCTAssertEqual(inZone(other)?["text"]?.stringValue, "edited", "an edit that waited still goes out")

        local.remove(mem)
        writer.saved([], deleted: [mem])
        phonePass()
        XCTAssertNil(inZone(mem), "deleted once more, it leaves the zone")
    }

    func testNothingIsSentBeforeTheZoneWasListedAlsoAfterAnotherLaunch() throws {
        try phoneLosesItsQueue()
        for _ in 0..<2 {
            writer.catchUp(localRecords: Array(local.records.values))
            local.write(SyncFixtures.comment("c", memory: "other", text: "new", at: 90))
            writer.saved([SyncRecordKey(.comment, "c")], deleted: [])
            XCTAssertFalse(coordinator.pending.isEmpty)
            XCTAssertTrue(coordinator.outgoingBatch().isEmpty)
            XCTAssertTrue(coordinator.pendingRecordNames().isEmpty)
            try coordinator.flush(force: true)
            try launch(phone: true)
        }
        phonePass()
        XCTAssertNotNil(local.record(for: mem))
        XCTAssertNotNil(inZone(SyncRecordKey(.comment, "c")))
        try launch(phone: true)
        XCTAssertFalse(coordinator.state.isQueueUnread, "made up for once")
    }

    func testAReadThatStopsPartwayStartsAgain() throws {
        try phoneLosesItsQueue()
        coordinator.forgetWhatIsGoneFromHere()
        try coordinator.flush(force: true)
        try launch(phone: true)
        XCTAssertTrue(coordinator.state.isQueueUnread)
        phonePass()
        XCTAssertNotNil(local.record(for: mem))
    }

    func testADeletionMadeWhileWaitingIsKept() throws {
        try phoneLosesItsQueue()
        local.remove(other)
        writer.saved([], deleted: [other])
        phonePass()
        XCTAssertNil(inZone(other))
        XCTAssertNil(local.record(for: other))
        XCTAssertNotNil(local.record(for: mem))
    }

    // MARK: On the Mac

    func testAMacFindsItsDeletionAgain() throws {
        local.remove(mem)
        reconcile()
        try coordinator.flush(force: true)
        try Data("{".utf8).write(to: queue)
        try launch(phone: false)
        reconcile()
        XCTAssertTrue(coordinator.outgoingBatch().isEmpty)
        macPass()
        XCTAssertNil(inZone(mem))
        XCTAssertNil(local.record(for: mem))
    }

    // MARK: The file

    func testAMissingQueueIsAnEmptyOne() throws {
        try FileManager.default.removeItem(at: queue)
        try launch(phone: true)
        XCTAssertFalse(coordinator.state.isQueueUnread)
    }

    func testTheDamagedFileIsKeptAside() throws {
        try Data("{".utf8).write(to: queue)
        try launch(phone: true)
        XCTAssertEqual(try Data(contentsOf: damaged), Data("{".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.path))
    }

    func testAQueueIsNotWrittenOverADamagedOneWithoutTheMark() throws {
        struct Refused: Error {}
        try Data("{".utf8).write(to: queue)
        let state = try SyncStateStore(folder: folder)
        state.beforeWriteFile = { _ in throw Refused() }
        XCTAssertEqual(state.loadPending(), SyncPendingQueue())
        XCTAssertTrue(state.isQueueUnread)
        XCTAssertThrowsError(try state.savePending(SyncPendingQueue()))
        XCTAssertEqual(try Data(contentsOf: queue), Data("{".utf8))
        state.beforeWriteFile = nil
        try state.savePending(SyncPendingQueue())
        XCTAssertEqual(try Data(contentsOf: damaged), Data("{".utf8))
        XCTAssertTrue(try SyncStateStore(folder: folder).isQueueUnread)
    }

    func testStartingAnewForgetsTheMark() throws {
        try Data("{".utf8).write(to: queue)
        try launch(phone: true)
        try coordinator.state.startReadingWholeZone()
        XCTAssertFalse(coordinator.state.isQueueUnread)
        XCTAssertFalse(FileManager.default.fileExists(atPath: damaged.path))
        XCTAssertFalse(try SyncStateStore(folder: folder).isQueueUnread)
    }

    /// What left with something the zone took out is not deleted from it.
    func testAfterARestoreADamagedListReadsTheZoneFromItsStart() throws {
        let root = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let own = SyncStateStore.engineFolder(accountFolder: SyncStateStore.accountFolder(root: root, accountID: "a"), space: .own)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: Date())
        let list = own.appendingPathComponent("taken-out.json")
        var state = try SyncStateStore(folder: own)
        state.setBase(SyncFixtures.memory("mem", media: "m", text: "first"), recordName: "r", systemFields: nil)
        try state.flushBases()
        try state.saveTakenOutSinceRestore([mem])
        state = try SyncStateStore(folder: own)
        XCTAssertFalse(state.isRebuildingEmptyLibrary)
        XCTAssertTrue(state.hasBase(for: mem))
        try Data("{".utf8).write(to: list)
        state = try SyncStateStore(folder: own)
        XCTAssertTrue(state.isRebuildingEmptyLibrary)
        XCTAssertFalse(state.hasBase(for: mem))
    }
}
