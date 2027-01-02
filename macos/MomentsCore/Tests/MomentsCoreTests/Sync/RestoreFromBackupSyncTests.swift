import Foundation
import XCTest
@testable import MomentsCore

/// What a restore from a backup does to sharing's state, on the folders as
/// the Mac app lays them out: `Sync/account-<hash>/settings.json` beside the
/// engine's own `owner/` or `participant/` folder.
final class SyncStateRestoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = SyncFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// One account's settings and, for a role, its engine's state, a queued
    /// change, server versions and a hashed record name.
    @discardableResult
    private func account(_ accountID: String, role: SyncStateStore.Role?) throws -> (folder: URL, settings: SyncStateStore.Settings) {
        let folder: URL = SyncStateStore.accountFolder(root: root, accountID: accountID)
        let settings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]),
            partnerAccountID: SyncFixtures.partnerAccount,
            role: role,
            zoneOwnerName: role == .participant ? SyncFixtures.ownerAccount : nil
        )
        try SyncStateStore(folder: folder).saveSettings(settings)
        let engine = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: folder, role: role ?? .owner))
        try engine.saveEngineState(Data("engine".utf8), for: role == .participant ? .sharedDatabase : .privateDatabase)
        var queue = SyncPendingQueue()
        queue.enqueueSave(SyncRecordKey(.memory, "mem1"))
        try engine.savePending(queue)
        engine.setBase(SyncFixtures.trip("t1"), recordName: "t1", systemFields: Data("tag-1".utf8))
        let unsafe: SyncRecord = SyncFixtures.trip("Zürich trip")
        engine.setBase(unsafe, recordName: SyncRecordName.make(type: .trip, id: unsafe.id), systemFields: nil)
        try engine.flushBases()
        return (folder, settings)
    }

    private func contents(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    func testTheSettingsStayAndHowFarSyncingHadGotIsForgotten() throws {
        let (folder, settings) = try account(SyncFixtures.ownerAccount, role: .owner)
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: folder, role: .owner)
        XCTAssertEqual(try contents(engineFolder), ["bases", "engine-private.state", "names", "pending.json"])

        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600))

        XCTAssertEqual(try contents(folder), ["owner", "settings.json"])
        XCTAssertEqual(try contents(engineFolder), ["restored-from-backup.json"])
        XCTAssertEqual(try SyncStateStore(folder: folder).loadSettings(), settings)
        let engine = try SyncStateStore(folder: engineFolder)
        XCTAssertNil(engine.engineState(for: .privateDatabase))
        XCTAssertTrue(engine.loadPending().isEmpty, "the queue listed changes to the library that was replaced")
        XCTAssertEqual(engine.allBaseKeys(), [])
        XCTAssertNil(engine.key(type: .trip, hashedRecordName: SyncRecordName.make(type: .trip, id: "Zürich trip")))
        XCTAssertTrue(engine.isCatchingUpAfterRestore)
        // Code that runs before iCloud answers still leaves shared trips alone.
        XCTAssertEqual(SyncStateStore.sharingOnThisMac(root: root), SyncStateStore.SharingOnThisMac(ownerTripIDs: ["t1"]))
    }

    /// The zone's device list goes with the rest: the engine fetches the
    /// zone from its start again, which brings it back
    /// (``SyncDeviceRegistry``).
    func testTheDeviceListIsForgottenWithTheRest() throws {
        let (folder, _) = try account(SyncFixtures.ownerAccount, role: .owner)
        let engine = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: folder, role: .owner))
        let id = "00000000-0000-4000-8000-00000000000a"
        let formats = SyncDeviceRegistry(file: engine.deviceListFile, deviceID: id, appVersion: "test")
        formats.fetchFromStartCompleted()
        try formats.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: engine.deviceListFile.path))

        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600))

        XCTAssertFalse(FileManager.default.fileExists(atPath: engine.deviceListFile.path))
        let after = SyncDeviceRegistry(file: engine.deviceListFile, deviceID: id, appVersion: "test")
        XCTAssertTrue(after.needsDeviceList)
    }

    func testTheParticipantIsMarkedInItsOwnFolder() throws {
        let (folder, settings) = try account(SyncFixtures.partnerAccount, role: .participant)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600))

        XCTAssertEqual(try contents(folder), ["participant", "settings.json"])
        XCTAssertEqual(try SyncStateStore(folder: folder).loadSettings(), settings)
        let engine = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: folder, role: .participant))
        XCTAssertNil(engine.engineState(for: .sharedDatabase))
        XCTAssertTrue(engine.isCatchingUpAfterRestore)
        XCTAssertEqual(SyncStateStore.sharingOnThisMac(root: root), SyncStateStore.SharingOnThisMac(receivesShares: true))
    }

    func testAnAccountThatDoesNotShareIsEmptiedWithoutAMark() throws {
        let (stopped, _) = try account("_stopped0000000000000000000000003", role: nil)
        let unreadable: URL = SyncStateStore.accountFolder(root: root, accountID: "_unreadable000000000000000000004")
        try FileManager.default.createDirectory(at: unreadable.appendingPathComponent("owner/bases", isDirectory: true), withIntermediateDirectories: true)
        try Data("not settings".utf8).write(to: unreadable.appendingPathComponent("settings.json"))
        // Not an account folder: left alone.
        let other: URL = root.appendingPathComponent("previews", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data([1]).write(to: other.appendingPathComponent("p.jpg"))

        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600))

        XCTAssertEqual(try contents(stopped), ["settings.json"])
        XCTAssertEqual(try contents(unreadable), ["settings.json"])
        XCTAssertEqual(try contents(other), ["p.jpg"])
    }

    func testCatchingUpEndsOnceAndWithAReset() throws {
        let (folder, _) = try account(SyncFixtures.ownerAccount, role: .owner)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600))
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: folder, role: .owner)

        let engine = try SyncStateStore(folder: engineFolder)
        try engine.finishCatchingUpAfterRestore()
        XCTAssertFalse(engine.isCatchingUpAfterRestore)
        XCTAssertFalse(try SyncStateStore(folder: engineFolder).isCatchingUpAfterRestore)
        try engine.finishCatchingUpAfterRestore()

        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(7_200))
        let again = try SyncStateStore(folder: engineFolder)
        XCTAssertTrue(again.isCatchingUpAfterRestore)
        // Sharing stopped meanwhile: the mark goes with the rest.
        try again.reset()
        XCTAssertFalse(again.isCatchingUpAfterRestore)
    }

    /// On the partner's Mac the catch-up ends with the share still to be
    /// confirmed, and that lasts, through any number of launches, until
    /// the app hears that the share is there.
    func testThePartnersMacConfirmsTheShareAfterCatchingUp() throws {
        let (folder, _) = try account(SyncFixtures.partnerAccount, role: .participant)
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600))
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: folder, role: .participant)

        let engine = try SyncStateStore(folder: engineFolder)
        XCTAssertFalse(engine.isConfirmingShareAfterRestore)
        try engine.finishCatchingUpAfterRestore(confirmingShare: true)
        XCTAssertFalse(engine.isCatchingUpAfterRestore)
        XCTAssertTrue(engine.isConfirmingShareAfterRestore)
        let relaunched = try SyncStateStore(folder: engineFolder)
        XCTAssertFalse(relaunched.isCatchingUpAfterRestore)
        XCTAssertTrue(relaunched.isConfirmingShareAfterRestore, "asked again after a relaunch")

        try relaunched.finishConfirmingShareAfterRestore()
        XCTAssertFalse(relaunched.isConfirmingShareAfterRestore)
        let later = try SyncStateStore(folder: engineFolder)
        XCTAssertFalse(later.isCatchingUpAfterRestore)
        XCTAssertFalse(later.isConfirmingShareAfterRestore)
        XCTAssertEqual(try contents(engineFolder), ["bases"])
    }

    /// The engine's own store reads the sharing settings from the account
    /// folder above it, where the app keeps them; its own folder has none.
    func testTheEnginesStoreReadsTheAccountsSettings() throws {
        let (folder, settings) = try account(SyncFixtures.ownerAccount, role: .owner)
        let engine = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: folder, role: .owner))
        XCTAssertEqual(engine.loadAccountSettings(), settings)
        XCTAssertEqual(engine.loadSettings(), SyncStateStore.Settings(), "nothing of the settings is in the engine's folder")
        XCTAssertEqual(try SyncStateStore(folder: folder).loadAccountSettings(), settings)
        let notAnAccount = try SyncStateStore(folder: root.appendingPathComponent("owner", isDirectory: true))
        XCTAssertEqual(notAnAccount.loadAccountSettings(), SyncStateStore.Settings(), "a role folder outside an account reads its own")
    }

    /// A `Sync` folder that is there but cannot be listed stops the restore:
    /// the old progress must never stay beside the restored library.
    func testASyncFolderThatCannotBeReadStopsTheRestore() throws {
        let (folder, _) = try account(SyncFixtures.ownerAccount, role: .owner)
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: folder, role: .owner)
        let failing = FailingFileManager(cannotList: root)

        XCTAssertThrowsError(try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600), fileManager: failing))
        XCTAssertEqual(try contents(engineFolder), ["bases", "engine-private.state", "names", "pending.json"], "nothing was touched")
    }

    /// The mark goes in first and the engine's state goes first: a forget
    /// that stops partway leaves nothing the engine could start from, and
    /// opening the folder finishes the job before anything reads it.
    func testAForgetThatStopsPartwayIsFinishedWhenTheFolderOpens() throws {
        let (folder, settings) = try account(SyncFixtures.ownerAccount, role: .owner)
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: folder, role: .owner)
        let failing = FailingFileManager(cannotRemove: "pending.json")

        XCTAssertThrowsError(try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600), fileManager: failing))
        let left: [String] = try contents(engineFolder)
        XCTAssertFalse(left.contains("engine-private.state"), "the engine's state goes first")
        XCTAssertTrue(left.contains("pending.json"))
        XCTAssertTrue(left.contains("restored-from-backup.json"))

        let engine = try SyncStateStore(folder: engineFolder)
        XCTAssertEqual(try contents(engineFolder), ["bases", "restored-from-backup.json"])
        XCTAssertTrue(engine.loadPending().isEmpty)
        XCTAssertEqual(engine.allBaseKeys(), [])
        XCTAssertNil(engine.engineState(for: .privateDatabase))
        XCTAssertTrue(engine.isCatchingUpAfterRestore)
        XCTAssertEqual(try SyncStateStore(folder: folder).loadSettings(), settings)

        // Done once: what the catch-up fetches from now on is kept.
        engine.setBase(SyncFixtures.trip("t1"), recordName: "t1", systemFields: Data("tag-2".utf8))
        try engine.flushBases()
        try engine.saveEngineState(Data("fresh".utf8), for: .privateDatabase)
        let reopened = try SyncStateStore(folder: engineFolder)
        XCTAssertEqual(reopened.allBaseKeys(), [SyncRecordKey(.trip, "t1")])
        XCTAssertEqual(reopened.engineState(for: .privateDatabase), Data("fresh".utf8))
        XCTAssertTrue(reopened.isCatchingUpAfterRestore)
    }

    func testALibraryThatNeverSharedHasNothingToForget() throws {
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(3_600))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "nothing is created")
    }

    /// Legacy 1.0.2-format engine folders with single-file `names.json` are
    /// both migrated to `names/<00..ff>.json` (with `names.json` cleaned up)
    /// when opened under the default-on scale path and completely wiped by
    /// ``SyncStateStore/forgetProgressAfterRestore(root:restoredAt:fileManager:)``.
    func testLegacyNamesFileIsMigratedAndCleanedUpAndForgottenOnRestore() throws {
        let folder: URL = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        let settings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]),
            partnerAccountID: SyncFixtures.partnerAccount,
            role: .owner
        )
        try SyncStateStore(folder: folder, scaleEnabled: false).saveSettings(settings)
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: folder, role: .owner)
        let legacyEngine = try SyncStateStore(folder: engineFolder, scaleEnabled: false)
        try legacyEngine.saveEngineState(Data("engine".utf8), for: .privateDatabase)
        var queue = SyncPendingQueue()
        queue.enqueueSave(SyncRecordKey(.memory, "mem1"))
        try legacyEngine.savePending(queue)
        let unsafe: SyncRecord = SyncFixtures.trip("Zürich legacy trip")
        let hashedName = SyncRecordName.make(type: .trip, id: unsafe.id)
        legacyEngine.setBase(unsafe, recordName: hashedName, systemFields: Data("tag-legacy".utf8))
        try legacyEngine.flushBases()
        XCTAssertEqual(try contents(engineFolder), ["bases", "engine-private.state", "names.json", "pending.json"])

        // Opening with default-on SyncStateStore migrates names.json -> names/<xx>.json and removes names.json.
        let upgraded = try SyncStateStore(folder: engineFolder)
        XCTAssertEqual(upgraded.key(type: .trip, hashedRecordName: hashedName), unsafe.key)
        try upgraded.flushBases()
        XCTAssertEqual(try contents(engineFolder), ["bases", "engine-private.state", "names", "pending.json"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: engineFolder.appendingPathComponent("names.json").path))

        // Restore still forgets a legacy engine folder that still has an unmigrated names.json on disk.
        let legacyRoot = SyncFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: legacyRoot) }
        let legacyAccount = SyncStateStore.accountFolder(root: legacyRoot, accountID: SyncFixtures.ownerAccount)
        try SyncStateStore(folder: legacyAccount, scaleEnabled: false).saveSettings(settings)
        let unmigratedFolder = SyncStateStore.engineFolder(accountFolder: legacyAccount, role: .owner)
        let unmigrated = try SyncStateStore(folder: unmigratedFolder, scaleEnabled: false)
        try unmigrated.saveEngineState(Data("engine".utf8), for: .privateDatabase)
        try unmigrated.savePending(queue)
        unmigrated.setBase(unsafe, recordName: hashedName, systemFields: nil)
        try unmigrated.flushBases()
        XCTAssertEqual(try contents(unmigratedFolder), ["bases", "engine-private.state", "names.json", "pending.json"])

        try SyncStateStore.forgetProgressAfterRestore(root: legacyRoot, restoredAt: SyncFixtures.at(3_600))
        XCTAssertEqual(try contents(unmigratedFolder), ["restored-from-backup.json"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: unmigratedFolder.appendingPathComponent("names.json").path))
    }
}

/// One person restores their library from a backup while the two share:
/// sharing goes on by itself, the restored Mac goes over the whole zone
/// again, what reached the zone after the backup comes back, nothing is
/// taken away from the other person or given back to the zone that they
/// took out, and new words cross both ways.
final class RestoreFromBackupSyncTests: XCTestCase {
    private var server: InMemorySyncServer!
    private var roots: [URL] = []
    /// The trips the owner shares.
    private var ownerTrips: Set<String> = ["t1"]

    override func setUp() {
        server = InMemorySyncServer()
    }

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
    }

    private let shared: [SyncRecord] = [
        SyncFixtures.trip("t1", name: "Shared trip"),
        SyncFixtures.media("m1", trip: "t1"),
        SyncFixtures.media("m2", trip: "t1"),
        SyncFixtures.memory("his-first", media: "m1", text: "his first words"),
        SyncFixtures.memory("his-gone", media: "m2", text: "words he deletes after the backup")
    ]

    /// A Mac with its own `Sync` folder, laid out as the app keeps it.
    private func mac(account: String, partner: String, role: SyncStateStore.Role, records: [SyncRecord] = []) throws -> (device: SimulatedDevice, root: URL) {
        let root: URL = SyncFixtures.temporaryFolder()
        roots.append(root)
        let folder: URL = SyncStateStore.accountFolder(root: root, accountID: account)
        try SyncStateStore(folder: folder).saveSettings(SyncStateStore.Settings(
            scope: .selectedTrips(role == .owner ? ownerTrips : []),
            partnerAccountID: partner,
            role: role,
            zoneOwnerName: role == .participant ? SyncFixtures.ownerAccount : nil
        ))
        let device = try SimulatedDevice(
            account: account, partner: partner, server: server,
            database: role == .owner ? .privateDatabase : .sharedDatabase,
            records: records,
            stateFolder: SyncStateStore.engineFolder(accountFolder: folder, role: role)
        )
        return (device, root)
    }

    /// The same Mac after the restore: the backup's records, and the sync
    /// state the restore left in its folder.
    private func restored(_ device: SimulatedDevice, root: URL, backup: [SyncRecordKey: SyncRecord], role: SyncStateStore.Role, rebuilding: Bool = false) throws -> SimulatedDevice {
        // As the app keeps it on disk at the moment of the restore.
        try device.coordinator.state.saveEngineState(Data("engine".utf8), for: device.coordinator.database)
        try device.coordinator.flush()
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(1_000), rebuildingEmptyLibrary: rebuilding)
        let account: String = device.coordinator.accounts.currentAccountID
        let folder: URL = SyncStateStore.accountFolder(root: root, accountID: account)
        XCTAssertEqual(try SyncStateStore(folder: folder).loadSettings().role, role, "sharing goes on")
        let again: SimulatedDevice = try relaunched(device, records: Array(backup.values))
        XCTAssertTrue(again.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertTrue(again.coordinator.pending.isEmpty)
        XCTAssertNil(again.coordinator.state.engineState(for: again.coordinator.database))
        return again
    }

    /// The app started again on the same Mac, with this library and the
    /// sync state its folder holds.
    private func relaunched(_ device: SimulatedDevice, records: [SyncRecord]) throws -> SimulatedDevice {
        try SimulatedDevice(
            account: device.coordinator.accounts.currentAccountID,
            partner: device.coordinator.accounts.partnerAccountID,
            server: server,
            database: device.coordinator.database,
            records: records,
            stateFolder: device.folder
        )
    }

    /// The app's pass a moment after a fetch or a save: after a restore,
    /// once the whole zone is here, the catch-up ends first; then the scope
    /// and a reconcile of the whole library. The owner's scope comes from
    /// the trips he shares, the partner's from what arrived in the zone.
    private func reconciles(_ device: SimulatedDevice) throws {
        var records: [SyncRecord] = Array(device.local.records.values)
        var keys: Set<SyncRecordKey> = scope(of: device, records)
        if try device.coordinator.finishCatchingUpAfterRestore(localRecords: records, sharedKeys: keys) {
            records = Array(device.local.records.values)
            keys = scope(of: device, records)
        }
        device.coordinator.updateSharedKeys(keys)
        device.coordinator.reconcile(localRecords: records)
    }

    private func scope(of device: SimulatedDevice, _ records: [SyncRecord]) -> Set<SyncRecordKey> {
        guard device.coordinator.database == .sharedDatabase else {
            return SharingScopeResolver.includedKeys(scope: .selectedTrips(ownerTrips), records: records)
        }
        let trips: Set<String> = Set(records.filter { (record: SyncRecord) -> Bool in
            record.type == .trip && device.coordinator.isInZone(record.key)
        }.map(\.id))
        return SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: records)
    }

    /// What the owner's Mac does after a fetch or a save.
    private func ownerSyncs(_ device: SimulatedDevice, fetchFirst: Bool = true) throws {
        if fetchFirst { device.driver.fetch() }
        try reconciles(device)
        device.driver.send()
        if !fetchFirst { device.driver.fetch() }
    }

    private func partnerSyncs(_ device: SimulatedDevice) throws {
        device.driver.fetch()
        try reconciles(device)
        device.driver.send()
    }

    private func write(_ device: SimulatedDevice, _ id: String, on photo: String, _ text: String, at seconds: Double) {
        device.edit(SyncFixtures.memory(id, media: photo, text: text, at: seconds))
    }

    private func isMine(_ device: SimulatedDevice, _ id: String) -> Bool {
        let author: String? = device.local.record(for: SyncRecordKey(.memory, id))?["authorAccountID"]?.stringValue
        return device.coordinator.accounts.role(of: author) == .me
    }

    private func photo(_ device: SimulatedDevice, _ id: String) -> SyncRecord? {
        device.local.record(for: SyncRecordKey(.mediaItem, id))
    }

    private func zoneHas(_ type: SyncRecordType, _ id: String) -> Bool {
        server.record(type: type, recordName: SyncRecordName.make(type: type, id: id)) != nil
    }

    private func revisions(_ device: SimulatedDevice) -> [SyncRecord] {
        device.local.records.values.filter { (record: SyncRecord) -> Bool in record.type == .memoryRevision }
    }

    /// Moves a photo to another trip on this Mac, as a person does.
    private func move(_ device: SimulatedDevice, _ id: String, to trip: String, at seconds: Double) throws {
        var moved: SyncRecord = try XCTUnwrap(photo(device, id))
        moved["tripID"] = .reference(trip)
        moved["updatedAt"] = .date(SyncFixtures.at(seconds))
        device.local.write(moved)
    }

    /// Both share t1; she wrote on it before the backup. Returns the two
    /// Macs, with the owner's backup taken after her first words arrived.
    private func shareThenBackUp(ownerRecords: [SyncRecord] = []) throws -> (owner: (device: SimulatedDevice, root: URL), partner: (device: SimulatedDevice, root: URL)) {
        let owner = try mac(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, role: .owner, records: shared + ownerRecords)
        let partner = try mac(account: SyncFixtures.partnerAccount, partner: SyncFixtures.ownerAccount, role: .participant)
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        write(partner.device, "her-before", on: "m1", "her words before the backup", at: 10)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        XCTAssertEqual(owner.device.text(of: "her-before"), "her words before the backup")
        return (owner, partner)
    }

    private func ownerRestores(fetchFirst: Bool) throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records

        // After the backup: words from both that reach the zone, an edit and
        // a delete of his, and one memory that never leaves his Mac.
        write(owner.device, "his-after", on: "m2", "his words after the backup", at: 20)
        var edited: SyncRecord = try XCTUnwrap(owner.device.local.record(for: SyncRecordKey(.memory, "his-first")))
        edited["text"] = .string("his first words, edited after the backup")
        edited["updatedAt"] = .date(SyncFixtures.at(30))
        owner.device.edit(edited)
        owner.device.delete(SyncRecordKey(.memory, "his-gone"))
        try ownerSyncs(owner.device)
        write(partner.device, "her-after", on: "m2", "her words after the backup", at: 40)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        server.isReachable = false
        write(owner.device, "his-unsent", on: "m1", "his words that never left his Mac", at: 50)
        try ownerSyncs(owner.device)
        server.isReachable = true
        XCTAssertFalse(owner.device.coordinator.pending.isEmpty)
        XCTAssertEqual(partner.device.text(of: "his-after"), "his words after the backup")
        XCTAssertNil(partner.device.text(of: "his-gone"))

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        XCTAssertNil(mac.text(of: "his-after"))
        XCTAssertEqual(mac.text(of: "his-first"), "his first words")
        // The engine fetches the whole zone and the library is reconciled,
        // in either order, then once more as the app does after each fetch.
        try ownerSyncs(mac, fetchFirst: fetchFirst)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertFalse(mac.coordinator.state.isConfirmingShareAfterRestore, "his zone is his own")

        // What reached the zone after the backup is back, his as his.
        XCTAssertEqual(mac.text(of: "his-after"), "his words after the backup")
        XCTAssertTrue(isMine(mac, "his-after"))
        XCTAssertEqual(mac.text(of: "her-after"), "her words after the backup")
        XCTAssertFalse(isMine(mac, "her-after"))
        XCTAssertEqual(mac.text(of: "her-before"), "her words before the backup")
        // The newer edit wins over the backup's older words, which are not
        // kept as an earlier version: the edit was made from them.
        XCTAssertEqual(mac.text(of: "his-first"), "his first words, edited after the backup")
        XCTAssertEqual(revisions(mac), [])
        // Only the replaced library had it (the app keeps that library as
        // the "before restore" backup).
        XCTAssertNil(mac.text(of: "his-unsent"))
        // A restore deletes nothing: his memory deleted after the backup is
        // in the backup, so it is in the zone again.
        XCTAssertEqual(mac.text(of: "his-gone"), "words he deletes after the backup")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)

        // Nothing she has is taken away or turned back.
        try partnerSyncs(partner.device)
        XCTAssertEqual(partner.device.text(of: "his-first"), "his first words, edited after the backup")
        XCTAssertEqual(partner.device.text(of: "his-after"), "his words after the backup")
        XCTAssertEqual(partner.device.text(of: "her-before"), "her words before the backup")
        XCTAssertEqual(partner.device.text(of: "her-after"), "her words after the backup")
        XCTAssertNil(partner.device.text(of: "his-unsent"))
        XCTAssertEqual(partner.device.text(of: "his-gone"), "words he deletes after the backup")
        XCTAssertEqual(revisions(partner.device), [])

        // Each writes once more, and the other gets it.
        write(partner.device, "her-new", on: "m2", "her words after the restore", at: 2_000)
        try partnerSyncs(partner.device)
        write(mac, "his-new", on: "m1", "his words after the restore", at: 2_010)
        try ownerSyncs(mac)
        try partnerSyncs(partner.device)
        XCTAssertEqual(mac.text(of: "her-new"), "her words after the restore")
        XCTAssertFalse(isMine(mac, "her-new"))
        XCTAssertEqual(partner.device.text(of: "his-new"), "his words after the restore")
        XCTAssertFalse(isMine(partner.device, "his-new"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        XCTAssertTrue(partner.device.coordinator.pending.isEmpty)
    }

    func testTheOwnerRestoresAndTheEngineFetchesFirst() throws {
        try ownerRestores(fetchFirst: true)
    }

    func testTheOwnerRestoresAndHisMacSendsFirst() throws {
        try ownerRestores(fetchFirst: false)
    }

    /// iCloud could not be reached from before the backup until the
    /// restore: an edit still waiting to be sent is in the backup only.
    /// Whether the engine fetches first or the reconcile runs first, the
    /// newer words win over the zone's older copy and reach her.
    private func editWaitingInTheBackupSurvives(fetchFirst: Bool) throws {
        let (owner, partner) = try shareThenBackUp()
        server.isReachable = false
        var edited: SyncRecord = try XCTUnwrap(owner.device.local.record(for: SyncRecordKey(.memory, "his-first")))
        edited["text"] = .string("his first words, edited while offline")
        edited["updatedAt"] = .date(SyncFixtures.at(30))
        owner.device.edit(edited)
        try ownerSyncs(owner.device)
        XCTAssertFalse(owner.device.coordinator.pending.isEmpty)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        server.isReachable = true
        try ownerSyncs(mac, fetchFirst: fetchFirst)
        try ownerSyncs(mac)
        XCTAssertEqual(mac.text(of: "his-first"), "his first words, edited while offline")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        try partnerSyncs(partner.device)
        XCTAssertEqual(partner.device.text(of: "his-first"), "his first words, edited while offline")
    }

    func testAnEditWaitingInTheBackupSurvivesWhenTheEngineFetchesFirst() throws {
        try editWaitingInTheBackupSurvives(fetchFirst: true)
    }

    func testAnEditWaitingInTheBackupSurvivesWhenHisMacSendsFirst() throws {
        try editWaitingInTheBackupSurvives(fetchFirst: false)
    }

    /// A damaged store that still opens reads all of iCloud first, as an
    /// empty library does, but is not one: what iCloud doesn't have yet is
    /// sent once the whole zone is here, and nothing leaves this Mac.
    private func aLibraryThatStillOpensKeepsAndSendsWhatIsItsOwn(role: SyncStateStore.Role, fetchFirst: Bool) throws {
        let (owner, partner) = try shareThenBackUp()
        let mine: (device: SimulatedDevice, root: URL) = role == .owner ? owner : partner
        let other: SimulatedDevice = role == .owner ? partner.device : owner.device
        server.isReachable = false
        write(mine.device, "unsent", on: "m1", "words written offline", at: 30)
        var unsentPhoto: SyncRecord = SyncFixtures.media("unsent-photo", trip: "t1")
        unsentPhoto["ownerAccountID"] = .string(SyncAccountMap.localAlias)
        mine.device.edit(unsentPhoto)
        write(mine.device, "unsent-on-it", on: "unsent-photo", "words on a photo nobody else has", at: 31)
        let first: String = role == .owner ? "his-first" : "her-before"
        var edited: SyncRecord = try XCTUnwrap(mine.device.local.record(for: SyncRecordKey(.memory, first)))
        edited["text"] = .string("edited offline")
        edited["updatedAt"] = .date(SyncFixtures.at(32))
        mine.device.edit(edited)
        let library: [SyncRecordKey: SyncRecord] = mine.device.local.records

        let mac: SimulatedDevice = try restored(mine.device, root: mine.root, backup: library, role: role, rebuilding: true)
        XCTAssertTrue(mac.coordinator.state.isRebuildingEmptyLibrary)
        server.isReachable = true
        try reconciles(mac)
        mac.driver.send()
        XCTAssertFalse(zoneHas(.memory, "unsent"), "nothing goes out before the whole zone was read")
        for _ in 0..<2 {
            if role == .owner { try ownerSyncs(mac, fetchFirst: fetchFirst) } else { try partnerSyncs(mac) }
        }
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertTrue(Set(library.keys).isSubset(of: Set(mac.local.records.keys)), "nothing is taken away here")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)

        if role == .owner { try partnerSyncs(other) } else { try ownerSyncs(other) }
        for device in [mac, other] {
            XCTAssertEqual(device.text(of: "unsent"), "words written offline")
            XCTAssertEqual(device.text(of: "unsent-on-it"), "words on a photo nobody else has")
            XCTAssertEqual(device.text(of: first), "edited offline")
            XCTAssertNotNil(photo(device, "unsent-photo"))
        }
    }

    func testTheOwnersLibraryThatStillOpensKeepsAndSendsWhatIsItsOwn() throws {
        try aLibraryThatStillOpensKeepsAndSendsWhatIsItsOwn(role: .owner, fetchFirst: true)
        server = InMemorySyncServer()
        try aLibraryThatStillOpensKeepsAndSendsWhatIsItsOwn(role: .owner, fetchFirst: false)
    }

    func testThePartnersLibraryThatStillOpensKeepsAndSendsWhatIsItsOwn() throws {
        try aLibraryThatStillOpensKeepsAndSendsWhatIsItsOwn(role: .participant, fetchFirst: true)
    }

    func testThePartnerRestores() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records

        write(partner.device, "her-after", on: "m2", "her words after the backup", at: 40)
        try partnerSyncs(partner.device)
        write(owner.device, "his-after", on: "m2", "his words after the backup", at: 45)
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        server.isReachable = false
        write(partner.device, "her-unsent", on: "m1", "her words that never left her Mac", at: 50)
        try partnerSyncs(partner.device)
        server.isReachable = true
        XCTAssertFalse(partner.device.coordinator.pending.isEmpty)

        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        XCTAssertNil(mac.text(of: "her-after"))
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        // Her Mac started from nothing, so it still asks whether the share
        // is there (the app does, after each fetch, until it hears).
        XCTAssertTrue(mac.coordinator.state.isConfirmingShareAfterRestore)

        XCTAssertEqual(mac.text(of: "her-after"), "her words after the backup")
        XCTAssertTrue(isMine(mac, "her-after"))
        XCTAssertEqual(mac.text(of: "his-after"), "his words after the backup")
        XCTAssertEqual(mac.text(of: "her-before"), "her words before the backup")
        XCTAssertNil(mac.text(of: "her-unsent"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)

        try ownerSyncs(owner.device)
        XCTAssertEqual(owner.device.text(of: "her-after"), "her words after the backup")
        XCTAssertEqual(owner.device.text(of: "her-before"), "her words before the backup")
        XCTAssertNil(owner.device.text(of: "her-unsent"))

        write(mac, "her-new", on: "m2", "her words after the restore", at: 2_000)
        try partnerSyncs(mac)
        write(owner.device, "his-new", on: "m1", "his words after the restore", at: 2_010)
        try ownerSyncs(owner.device)
        try partnerSyncs(mac)
        XCTAssertEqual(owner.device.text(of: "her-new"), "her words after the restore")
        XCTAssertEqual(mac.text(of: "his-new"), "his words after the restore")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        XCTAssertTrue(owner.device.coordinator.pending.isEmpty)
    }

    /// While catching up, only edits of what the zone has shown this Mac go
    /// out, and nothing leaves the zone: the earlier version a merge keeps
    /// and a photo deleted meanwhile wait until the whole zone is here.
    func testWhileCatchingUpOnlyEditsOfWhatTheZoneShowedGoOut() throws {
        let (owner, _) = try shareThenBackUp()
        server.isReachable = false
        var edited: SyncRecord = try XCTUnwrap(owner.device.local.record(for: SyncRecordKey(.memory, "his-first")))
        edited["text"] = .string("his first words, edited while offline")
        edited["updatedAt"] = .date(SyncFixtures.at(30))
        owner.device.edit(edited)
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        server.isReachable = true

        // The fetch has brought the trip, its photos and his first memory.
        mac.driver.fetch(limit: 4)
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        XCTAssertTrue(mac.coordinator.isInZone(SyncRecordKey(.memory, "his-first")))
        XCTAssertFalse(mac.coordinator.isInZone(SyncRecordKey(.memory, "his-gone")))
        mac.local.remove(SyncRecordKey(.mediaItem, "m2"))
        try reconciles(mac)
        mac.driver.send()
        XCTAssertEqual(server.record(type: .memory, recordName: SyncRecordName.make(type: .memory, id: "his-first"))?["text"], .string("his first words, edited while offline"))
        XCTAssertEqual(server.records(of: .memoryRevision), [], "the earlier version waits")
        XCTAssertTrue(zoneHas(.mediaItem, "m2"), "nothing leaves the zone yet")
        XCTAssertTrue(mac.coordinator.state.isCatchingUpAfterRestore)

        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        let kept: [SyncValue?] = server.records(of: .memoryRevision).map { (record: SyncRecord) -> SyncValue? in record["text"] }
        XCTAssertEqual(kept, [.string("his first words")])
        XCTAssertFalse(zoneHas(.mediaItem, "m2"), "the photo deleted meanwhile goes now")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    // MARK: What the other person took out after the backup

    /// After his backup she deletes one of her photos in his trip for good
    /// and moves another back into a trip of her own. His restored library
    /// still has both in the shared trip: neither goes back into the zone,
    /// and both leave his Mac, with what was on them.
    func testTheOwnerRestoresAfterSheTookHerPhotosOut() throws {
        let (owner, partner) = try shareThenBackUp(ownerRecords: [SyncFixtures.tag("tg", name: "Synthetic tag")])
        partner.device.local.write(SyncFixtures.trip("her-trip", name: "Her own trip"))
        partner.device.edit(SyncFixtures.media("h0", trip: "t1"))
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        partner.device.edit(SyncFixtures.media("h2", trip: "t1"))
        write(partner.device, "her-on-h1", on: "h1", "her words on a photo she deletes", at: 60)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        write(owner.device, "his-on-h1", on: "h1", "his words on her photo", at: 70)
        owner.device.edit(SyncFixtures.mediaTag(media: "h1", tag: "tg"))
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        XCTAssertNotNil(photo(owner.device, "h2"))
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records

        // Deleted for good: the app removes what was on it with it, and the
        // next reconcile sends what she may delete.
        for key in [SyncRecordKey(.memory, "her-on-h1"), SyncRecordKey(.memory, "his-on-h1"), SyncRecordKey(.mediaItem, "h1")] {
            partner.device.local.remove(key)
        }
        try move(partner.device, "h2", to: "her-trip", at: 80)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        XCTAssertFalse(zoneHas(.mediaItem, "h1"))
        XCTAssertFalse(zoneHas(.mediaItem, "h2"))
        XCTAssertNil(photo(owner.device, "h1"))
        XCTAssertFalse(zoneHas(.mediaTag, "h1:tg"), "her Mac takes his tag out with her photo")

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        XCTAssertNotNil(photo(mac, "h1"))
        try ownerSyncs(mac, fetchFirst: false)
        XCTAssertFalse(zoneHas(.mediaItem, "h1"), "nothing is sent while catching up")
        XCTAssertFalse(zoneHas(.mediaItem, "h2"))
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        XCTAssertFalse(zoneHas(.mediaItem, "h1"), "her deleted photo is not brought back")
        XCTAssertFalse(zoneHas(.mediaItem, "h2"), "her photo moved out stays out")
        XCTAssertFalse(zoneHas(.memory, "her-on-h1"))
        XCTAssertNil(photo(mac, "h1"))
        XCTAssertNil(photo(mac, "h2"))
        XCTAssertNil(mac.text(of: "her-on-h1"), "what she wrote on it goes with it")
        XCTAssertNil(mac.local.record(for: SyncRecordKey(.mediaTag, "h1:tg")), "so does his tag on it")
        XCTAssertFalse(zoneHas(.mediaTag, "h1:tg"), "which is not given back to the zone")
        // His own words on it are never let go here: the app deletes a
        // photo that came from her with what is on it, and keeps one that is
        // also his own file, with his words.
        XCTAssertEqual(mac.text(of: "his-on-h1"), "his words on her photo")
        XCTAssertNotNil(photo(mac, "h0"), "her photo still shared stays")
        XCTAssertTrue(zoneHas(.mediaItem, "h0"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        // His own things are as they were.
        XCTAssertEqual(mac.text(of: "his-first"), "his first words")
        XCTAssertEqual(mac.text(of: "her-before"), "her words before the backup")

        try partnerSyncs(partner.device)
        XCTAssertNil(photo(partner.device, "h1"))
        XCTAssertEqual(photo(partner.device, "h2")?["tripID"], .reference("her-trip"), "her photo stays where she put it")
        XCTAssertEqual(photo(partner.device, "h0")?["tripID"], .reference("t1"))
        XCTAssertTrue(partner.device.coordinator.pending.isEmpty)
    }

    /// Her photo's deletion reached the zone and the tag on it was left
    /// there. After his restore the photo leaves his Mac with the tag; the
    /// zone keeps the tag, as when she takes a photo out.
    func testWhatTheZoneStillHasOnHerDeletedPhotoLeavesHisMacToo() throws {
        let (owner, partner) = try shareThenBackUp(ownerRecords: [SyncFixtures.tag("tg", name: "Synthetic tag")])
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        owner.device.edit(SyncFixtures.mediaTag(media: "h1", tag: "tg"))
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        XCTAssertTrue(server.delete(.mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "h1")))

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        XCTAssertNil(photo(mac, "h1"))
        XCTAssertNil(mac.local.record(for: SyncRecordKey(.mediaTag, "h1:tg")))
        XCTAssertFalse(mac.coordinator.isInZone(SyncRecordKey(.mediaTag, "h1:tg")), "forgotten here")
        XCTAssertTrue(zoneHas(.mediaTag, "h1:tg"), "left in the zone")
        XCTAssertFalse(zoneHas(.mediaItem, "h1"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// Her photos stay on his Mac when a share stops, and a new share may
    /// never hold them or what she wrote then: they sit outside the trips
    /// he shares now, or are words his Mac can't send. His restore leaves
    /// them alone, also once his Mac knows the share now in place was made
    /// after she wrote them.
    func testWhatSheLeftFromAnEarlierShareStaysAfterHisRestore() throws {
        var earlier: SyncRecord = SyncFixtures.media("from-before", trip: "his-private")
        earlier["ownerAccountID"] = .string(SyncFixtures.partnerAccount)
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.trip("his-private", name: "Not shared"),
            earlier,
            SyncFixtures.memory("her-from-before", media: "from-before", text: "her words from an earlier share", author: SyncFixtures.partnerAccount),
            SyncFixtures.memory("her-old-on-m1", media: "m1", text: "her words on his photo from an earlier share", author: SyncFixtures.partnerAccount)
        ])
        try shareMade(at: 5, root: owner.root)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        XCTAssertNotNil(photo(mac, "from-before"))
        XCTAssertEqual(mac.text(of: "her-from-before"), "her words from an earlier share")
        XCTAssertEqual(mac.text(of: "her-old-on-m1"), "her words on his photo from an earlier share")
        XCTAssertFalse(zoneHas(.mediaItem, "from-before"))
        XCTAssertFalse(zoneHas(.memory, "her-old-on-m1"), "his Mac never sends her words")
        try partnerSyncs(partner.device)
        XCTAssertNil(partner.device.text(of: "her-old-on-m1"))
    }

    /// After her backup he moves one of his photos into a trip he does not
    /// share and stops sharing another trip, which held a photo of hers.
    /// Her restored library still has all of it: nothing of his goes back
    /// into the zone, his photo and trip leave her Mac with what was on the
    /// photo, and her own photo stays with her.
    func testThePartnerRestoresAfterHeTookPhotosAndATripOut() throws {
        ownerTrips = ["t1", "t2"]
        let owner = try mac(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, role: .owner, records: shared + [
            SyncFixtures.trip("t2", name: "Second shared trip"),
            SyncFixtures.media("m3", trip: "t2"),
            SyncFixtures.trip("his-private", name: "Not shared")
        ])
        let partner = try mac(account: SyncFixtures.partnerAccount, partner: SyncFixtures.ownerAccount, role: .participant)
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        partner.device.edit(SyncFixtures.media("h3", trip: "t2"))
        write(partner.device, "her-on-m2", on: "m2", "her words on a photo he hides later", at: 15)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        XCTAssertTrue(zoneHas(.mediaItem, "h3"))
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records

        try move(owner.device, "m2", to: "his-private", at: 90)
        ownerTrips = ["t1"]
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        for (type, id) in [(SyncRecordType.mediaItem, "m2"), (.trip, "t2"), (.mediaItem, "m3"), (.mediaItem, "h3")] {
            XCTAssertFalse(zoneHas(type, id), id)
        }
        XCTAssertTrue(zoneHas(.memory, "her-on-m2"), "her words wait there for his photo")

        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        for (type, id) in [(SyncRecordType.mediaItem, "m2"), (.trip, "t2"), (.mediaItem, "m3"), (.mediaItem, "h3")] {
            XCTAssertFalse(zoneHas(type, id), "\(id) is not given back to the zone")
        }
        XCTAssertNil(photo(mac, "m2"), "his photo now private leaves her Mac")
        // Her own words on it stay, here and in the zone.
        XCTAssertEqual(mac.text(of: "her-on-m2"), "her words on a photo he hides later")
        XCTAssertNil(mac.local.record(for: SyncRecordKey(.trip, "t2")), "so does the trip he stopped sharing")
        XCTAssertNil(photo(mac, "m3"))
        XCTAssertNotNil(photo(mac, "h3"), "her own photo stays on her Mac")
        XCTAssertNotNil(photo(mac, "m1"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)

        try ownerSyncs(owner.device)
        XCTAssertEqual(photo(owner.device, "m2")?["tripID"], .reference("his-private"), "his photo stays private")
        XCTAssertEqual(owner.device.text(of: "her-on-m2"), "her words on a photo he hides later", "with what she wrote on it")
    }

    /// After his backup she takes his tag off one of his photos and one of
    /// his photos out of his chapter, and he takes his own tag off the other
    /// photo. Either of them may change those, and the zone's copy is the
    /// newer one: his restored library still has all three, and none goes
    /// back into the zone; they leave his Mac instead. A photo of his that
    /// he deleted after the backup comes back as it was, with its tag and
    /// its place in the chapter: his photos go back to the backup.
    func testTagsAndChapterRowsTakenOffAfterHisBackupStayOff() throws {
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg"),
            SyncFixtures.mediaTag(media: "m2", tag: "tg"),
            SyncFixtures.group("g1", name: "Synthetic chapter"),
            SyncFixtures.groupItem(group: "g1", media: "m1"),
            SyncFixtures.groupItem(group: "g1", media: "m2"),
            SyncFixtures.media("m5", trip: "t1"),
            SyncFixtures.mediaTag(media: "m5", tag: "tg"),
            SyncFixtures.groupItem(group: "g1", media: "m5")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let takenOff: [SyncRecordKey] = [SyncRecordKey(.mediaTag, "m1:tg"), SyncRecordKey(.mediaTag, "m2:tg"), SyncRecordKey(.userGroupItem, "g1:m2")]
        let deletedWithHisPhoto: [SyncRecordKey] = [SyncRecordKey(.mediaItem, "m5"), SyncRecordKey(.mediaTag, "m5:tg"), SyncRecordKey(.userGroupItem, "g1:m5")]
        for key in takenOff + deletedWithHisPhoto { XCTAssertTrue(zoneHas(key.type, key.id), key.id) }

        partner.device.local.remove(SyncRecordKey(.mediaTag, "m1:tg"))
        partner.device.local.remove(SyncRecordKey(.userGroupItem, "g1:m2"))
        try partnerSyncs(partner.device)
        owner.device.local.remove(SyncRecordKey(.mediaTag, "m2:tg"))
        for key in deletedWithHisPhoto { owner.device.local.remove(key) }
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        for key in takenOff + deletedWithHisPhoto { XCTAssertFalse(zoneHas(key.type, key.id), key.id) }

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        for key in takenOff { XCTAssertNotNil(mac.local.record(for: key), key.id) }
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        for key in takenOff {
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) is not given back to the zone")
            XCTAssertNil(mac.local.record(for: key), "\(key.id) leaves his Mac")
        }
        for key in deletedWithHisPhoto {
            XCTAssertNotNil(mac.local.record(for: key), "\(key.id) is back on his Mac")
            XCTAssertTrue(zoneHas(key.type, key.id), "\(key.id) is shared again")
        }
        XCTAssertTrue(zoneHas(.tag, "tg"), "the tag is on a shared photo again")
        XCTAssertNotNil(mac.local.record(for: SyncRecordKey(.userGroupItem, "g1:m1")), "the row nobody took out stays")
        XCTAssertTrue(zoneHas(.userGroup, "g1"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        try partnerSyncs(partner.device)
        for key in takenOff { XCTAssertNil(partner.device.local.record(for: key), "\(key.id) does not come back to her") }
        for key in deletedWithHisPhoto { XCTAssertNotNil(partner.device.local.record(for: key), "\(key.id) comes back to her") }
        XCTAssertNotNil(partner.device.local.record(for: SyncRecordKey(.userGroupItem, "g1:m1")))
        XCTAssertTrue(partner.device.coordinator.pending.isEmpty)
    }

    /// The same after her backup: he takes the tag off her photo and his
    /// photo out of the chapter, and she takes her own tag off his photo.
    func testTagsAndChapterRowsTakenOffAfterHerBackupStayOff() throws {
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.group("g1", name: "Synthetic chapter"),
            SyncFixtures.groupItem(group: "g1", media: "m1")
        ])
        partner.device.edit(SyncFixtures.media("h0", trip: "t1"))
        partner.device.edit(SyncFixtures.mediaTag(media: "h0", tag: "tg"))
        partner.device.edit(SyncFixtures.mediaTag(media: "m2", tag: "tg"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records
        let takenOff: [SyncRecordKey] = [SyncRecordKey(.mediaTag, "h0:tg"), SyncRecordKey(.mediaTag, "m2:tg"), SyncRecordKey(.userGroupItem, "g1:m1")]
        for key in takenOff { XCTAssertNotNil(backup[key], key.id) }

        owner.device.local.remove(SyncRecordKey(.mediaTag, "h0:tg"))
        owner.device.local.remove(SyncRecordKey(.userGroupItem, "g1:m1"))
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        partner.device.local.remove(SyncRecordKey(.mediaTag, "m2:tg"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        for key in takenOff { XCTAssertFalse(zoneHas(key.type, key.id), key.id) }

        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        for key in takenOff {
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) is not given back to the zone")
            XCTAssertNil(mac.local.record(for: key), "\(key.id) leaves her Mac")
        }
        XCTAssertNotNil(photo(mac, "h0"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        try ownerSyncs(owner.device)
        for key in takenOff { XCTAssertNil(owner.device.local.record(for: key), "\(key.id) does not come back to him") }
        XCTAssertTrue(owner.device.coordinator.pending.isEmpty)
    }

    /// After his backup she deletes her words on her own photo, and her
    /// words on his. Her Mac would have sent them again had she kept them:
    /// the first leaves his Mac after his restore. His Mac does not know
    /// when the share was made (it has not read the share since that was
    /// kept), so what she wrote on his photo may be all that is left of an
    /// earlier share (her Mac lost it when that share ended): his Mac keeps
    /// it, and never sends it.
    func testWordsSheDeletedAfterHisBackupLeaveHisMac() throws {
        let (owner, partner) = try shareThenBackUp()
        partner.device.edit(SyncFixtures.media("h0", trip: "t1"))
        write(partner.device, "her-on-h0", on: "h0", "her words on her own photo", at: 20)
        partner.device.edit(SyncFixtures.comment("her-reply", memory: "his-first", text: "her reply to his words", at: 25))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        XCTAssertEqual(owner.device.text(of: "her-on-h0"), "her words on her own photo")
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records

        let deleted: [SyncRecordKey] = [SyncRecordKey(.memory, "her-on-h0"), SyncRecordKey(.memory, "her-before"), SyncRecordKey(.comment, "her-reply")]
        for key in deleted { partner.device.local.remove(key) }
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        for key in deleted { XCTAssertFalse(zoneHas(key.type, key.id), key.id) }

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        XCTAssertNil(mac.text(of: "her-on-h0"), "her words on her photo leave his Mac")
        XCTAssertEqual(mac.text(of: "her-before"), "her words before the backup", "her words on his photo stay")
        XCTAssertNotNil(mac.local.record(for: SyncRecordKey(.comment, "her-reply")), "so does her reply to his words on his photo")
        for key in deleted { XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) is not given back to the zone") }
        XCTAssertNotNil(photo(mac, "h0"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// After her backup he deletes his words on his photo, on hers, and a
    /// reply to her: on her Mac everything of his comes only through the
    /// zone, and his Mac would have sent it again had he kept it. All of it
    /// leaves her Mac after her restore.
    func testWordsHeDeletedAfterHerBackupLeaveHerMac() throws {
        let (owner, partner) = try shareThenBackUp()
        partner.device.edit(SyncFixtures.media("h0", trip: "t1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        write(owner.device, "his-on-h0", on: "h0", "his words on her photo", at: 20)
        owner.device.edit(SyncFixtures.comment("his-reply", memory: "her-before", text: "his reply to her words", at: 25))
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        XCTAssertEqual(partner.device.text(of: "his-on-h0"), "his words on her photo")
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records

        let deleted: [SyncRecordKey] = [SyncRecordKey(.memory, "his-first"), SyncRecordKey(.memory, "his-on-h0"), SyncRecordKey(.comment, "his-reply")]
        for key in deleted { owner.device.local.remove(key) }
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        for key in deleted { XCTAssertFalse(zoneHas(key.type, key.id), key.id) }

        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        for key in deleted {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) leaves her Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) is not given back to the zone")
        }
        XCTAssertEqual(mac.text(of: "her-before"), "her words before the backup", "her own words stay")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// The same, once his Mac knows when the share now in place was made
    /// (it reads that from the share): her words on his photo and her reply
    /// to his words were written since, so her Mac sent them to this
    /// share's zone, and they leave his Mac too.
    func testWordsSheDeletedOnHisPhotosLeaveHisMacOnceTheShareStartIsKnown() throws {
        let (owner, partner) = try shareThenBackUp()
        try shareMade(at: 5, root: owner.root)
        partner.device.edit(SyncFixtures.comment("her-reply", memory: "his-first", text: "her reply to his words", at: 25))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let deleted: [SyncRecordKey] = [SyncRecordKey(.memory, "her-before"), SyncRecordKey(.comment, "her-reply")]
        for key in deleted { XCTAssertNotNil(backup[key], key.id) }

        for key in deleted { partner.device.local.remove(key) }
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        for key in deleted { XCTAssertFalse(zoneHas(key.type, key.id), key.id) }

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        for key in deleted {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) leaves his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) is not given back to the zone")
        }
        XCTAssertEqual(mac.text(of: "his-first"), "his first words")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// He takes a photo out of the share and puts it back: what she wrote on
    /// it is only on his Mac now. Restoring a backup, twice, keeps it, whether
    /// it was made before or after.
    func testARestoreKeepsHerWordsThatStayedWhenThePhotoLeft() throws {
        for backUpFirst in [true, false] {
            let (owner, partner) = try shareThenBackUp()
            partner.device.local.deletesAlongAsTheAppDoes = true
            try shareMade(at: 5, root: owner.root)
            write(partner.device, "her-late", on: "m1", "her words", at: 25)
            try partnerSyncs(partner.device)
            try ownerSyncs(owner.device)
            var backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
            owner.device.local.write(SyncFixtures.trip("t2", name: "A trip of his"))
            for (trip, time) in [("t2", 60.0), ("t1", 90.0)] {
                try move(owner.device, "m1", to: trip, at: time)
                for _ in 0..<2 { try ownerSyncs(owner.device); try partnerSyncs(partner.device) }
            }
            XCTAssertNil(partner.device.text(of: "her-late"), "her Mac no longer has it")
            XCTAssertFalse(zoneHas(.memory, "her-late"))
            XCTAssertEqual(owner.device.text(of: "her-late"), "her words")
            if !backUpFirst { backup = owner.device.local.records }
            var mac = owner.device
            for _ in 0..<2 {
                mac = try restored(mac, root: owner.root, backup: backup, role: .owner)
                try ownerSyncs(mac)
                try ownerSyncs(mac)
                XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
                XCTAssertEqual(mac.text(of: "her-late"), "her words")
            }
        }
    }

    /// After his backup she deletes a chapter of hers and two tags, with
    /// what held them on shared photos, and his chapter too; she takes a
    /// third tag off its photo but keeps the tag, and his Mac does not sync
    /// again before he restores. After his restore her chapter and the first
    /// tag leave his Mac, as their deletions did: nothing here uses them any
    /// more. The rest stays, as it would have: the second tag, which his
    /// photo outside the share still has; his chapter (the app keeps a
    /// chapter its person made when its deletion arrives); the third tag,
    /// which the zone still has; a chapter of hers that he renamed while his
    /// Mac was catching up; and a tag of his that was never shared.
    func testWhatSheDeletedAfterHisBackupLeavesHisMacUnlessHeStillHasAUseForIt() throws {
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.trip("his-private", name: "Not shared"),
            SyncFixtures.media("p1", trip: "his-private"),
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg"),
            SyncFixtures.tag("tg2", name: "Second synthetic tag"),
            SyncFixtures.mediaTag(media: "m2", tag: "tg2"),
            SyncFixtures.mediaTag(media: "p1", tag: "tg2"),
            SyncFixtures.tag("tg3", name: "Third synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg3"),
            SyncFixtures.tag("his-own", name: "Never shared"),
            SyncFixtures.group("g1", name: "His synthetic chapter"),
            SyncFixtures.groupItem(group: "g1", media: "m1")
        ])
        for record in [
            SyncFixtures.group("gh", name: "Her synthetic chapter"),
            SyncFixtures.groupItem(group: "gh", media: "m2"),
            SyncFixtures.group("gh2", name: "Her second synthetic chapter"),
            SyncFixtures.groupItem(group: "gh2", media: "m1")
        ] { partner.device.edit(record) }
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        XCTAssertNotNil(backup[SyncRecordKey(.userGroup, "gh")])

        let leaving: [SyncRecordKey] = [
            SyncRecordKey(.tag, "tg"), SyncRecordKey(.mediaTag, "m1:tg"),
            SyncRecordKey(.userGroup, "gh"), SyncRecordKey(.userGroupItem, "gh:m2"),
            SyncRecordKey(.mediaTag, "m2:tg2"), SyncRecordKey(.mediaTag, "m1:tg3"),
            SyncRecordKey(.userGroupItem, "g1:m1"), SyncRecordKey(.userGroupItem, "gh2:m1")
        ]
        let deletedByHer: [SyncRecordKey] = leaving + [SyncRecordKey(.tag, "tg2"), SyncRecordKey(.userGroup, "g1"), SyncRecordKey(.userGroup, "gh2")]
        for key in deletedByHer { partner.device.local.remove(key) }
        try partnerSyncs(partner.device)
        for key in deletedByHer { XCTAssertFalse(zoneHas(key.type, key.id), key.id) }
        XCTAssertTrue(zoneHas(.tag, "tg3"), "she keeps the tag she took off")

        server.isReachable = false
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        var renamed: SyncRecord = try XCTUnwrap(mac.local.record(for: SyncRecordKey(.userGroup, "gh2")))
        renamed["name"] = .string("Her second chapter, renamed by him after the restore")
        renamed["updatedAt"] = .date(SyncFixtures.at(1_100))
        mac.edit(renamed)
        server.isReachable = true
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        for key in leaving {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) leaves his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) is not given back to the zone")
        }
        let staying: [SyncRecordKey] = [
            SyncRecordKey(.tag, "tg2"), SyncRecordKey(.mediaTag, "p1:tg2"), SyncRecordKey(.tag, "tg3"),
            SyncRecordKey(.tag, "his-own"), SyncRecordKey(.userGroup, "g1"), SyncRecordKey(.userGroup, "gh2")
        ]
        for key in staying { XCTAssertNotNil(mac.local.record(for: key), "\(key.id) stays on his Mac") }
        XCTAssertEqual(mac.local.record(for: SyncRecordKey(.userGroup, "gh2"))?["name"], .string("Her second chapter, renamed by him after the restore"))
        for key in staying { XCTAssertFalse(zoneHas(key.type, key.id), "no shared photo has \(key.id)") }
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        try partnerSyncs(partner.device)
        for key in deletedByHer { XCTAssertNil(partner.device.local.record(for: key), "\(key.id) does not come back to her") }
    }

    /// The same after her backup: he deletes his chapter, with its rows.
    /// After her restore it leaves her Mac.
    func testAChapterHeDeletedAfterHerBackupLeavesHerMac() throws {
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.group("g1", name: "Synthetic chapter"),
            SyncFixtures.groupItem(group: "g1", media: "m1"),
            SyncFixtures.groupItem(group: "g1", media: "m2")
        ])
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records
        let deleted: [SyncRecordKey] = [SyncRecordKey(.userGroup, "g1"), SyncRecordKey(.userGroupItem, "g1:m1"), SyncRecordKey(.userGroupItem, "g1:m2")]
        for key in deleted { XCTAssertNotNil(backup[key], key.id) }
        for key in deleted { owner.device.local.remove(key) }
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        for key in deleted { XCTAssertFalse(zoneHas(key.type, key.id), key.id) }

        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)

        for key in deleted {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) leaves her Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) is not given back to the zone")
        }
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        try ownerSyncs(owner.device)
        for key in deleted { XCTAssertNil(owner.device.local.record(for: key), "\(key.id) does not come back to him") }
    }

    /// When the share now in place was made, as his Mac saves it once it
    /// has read the share.
    private func shareMade(at seconds: Double, root: URL) throws {
        let store: SyncStateStore = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount))
        var settings: SyncStateStore.Settings = store.loadSettings()
        settings.sharingSince = SyncFixtures.at(seconds)
        try store.saveSettings(settings)
    }

    /// The library could not be saved after the catch-up let things go: the
    /// catch-up is not marked done, and the next pass does it again.
    func testACatchUpThatCannotSaveTheLibraryIsDoneAgain() throws {
        let (owner, partner) = try shareThenBackUp()
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        partner.device.local.remove(SyncRecordKey(.mediaItem, "h1"))
        try partnerSyncs(partner.device)

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        mac.driver.fetch()
        XCTAssertTrue(mac.coordinator.zoneIsComplete)
        let records: [SyncRecord] = Array(mac.local.records.values)
        let keys: Set<SyncRecordKey> = scope(of: mac, records)
        // What the library owed (nothing) saves; the catch-up's own changes do not.
        var saves = 0
        let failing: () throws -> Void = {
            saves += 1
            if saves > 1 { throw CocoaError(.fileWriteOutOfSpace) }
        }
        XCTAssertThrowsError(try mac.coordinator.finishCatchingUpAfterRestore(localRecords: records, sharedKeys: keys, saveLibrary: failing))
        XCTAssertEqual(saves, 2)
        XCTAssertTrue(mac.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertTrue(try SyncStateStore(folder: mac.folder).isCatchingUpAfterRestore, "not marked done on disk either")

        // The app's library still has the photo it could not save without.
        let again: SimulatedDevice = try relaunched(mac, records: Array(backup.values))
        again.driver.fetch()
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertNil(photo(again, "h1"))
        XCTAssertFalse(zoneHas(.mediaItem, "h1"))
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    /// The fetch that brought the whole zone could not be saved (the app's
    /// library save failed), and neither could the catch-up's end. Nothing
    /// of the sync state goes ahead of the library: after a relaunch on the
    /// library as it is on disk, what the other person changed since the
    /// backup still comes, on his Mac and in the zone.
    func testACatchUpWhoseFetchCouldNotBeSavedPutsNothingAheadOfTheLibrary() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        write(partner.device, "her-after", on: "m2", "her words after the backup", at: 40)
        try rename(partner.device, "t1", to: "Her new name", at: 45)
        try partnerSyncs(partner.device)

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        mac.driver.fetch()
        XCTAssertTrue(mac.coordinator.zoneIsComplete)
        XCTAssertEqual(mac.text(of: "her-after"), "her words after the backup")
        // The app's save after the fetch failed: nothing was saved. Then the
        // pass that ends the catch-up, whose saves fail too.
        let records: [SyncRecord] = Array(mac.local.records.values)
        let keys: Set<SyncRecordKey> = scope(of: mac, records)
        let failing: () throws -> Void = { throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try mac.coordinator.finishCatchingUpAfterRestore(localRecords: records, sharedKeys: keys, saveLibrary: failing))
        XCTAssertEqual(try SyncStateStore(folder: mac.folder).allBaseKeys(), [], "no server version on disk")

        let again: SimulatedDevice = try relaunched(mac, records: Array(backup.values))
        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertEqual(again.text(of: "her-after"), "her words after the backup", "her words reach his Mac")
        let tripName = SyncRecordKey(.trip, "t1")
        XCTAssertEqual(again.local.record(for: tripName)?["name"], .string("Her new name"), "his Mac has her name for the trip")
        XCTAssertEqual(server.record(type: .trip, recordName: SyncRecordName.make(type: .trip, id: "t1"))?["name"], .string("Her new name"), "the zone keeps it")
        XCTAssertEqual(partner.device.local.record(for: tripName)?["name"], .string("Her new name"), "and so does her Mac")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    // MARK: Copies with the same change time

    /// Taking a day out of a chapter, or putting it back, keeps the row's
    /// time (when it was added). After his backup she turns three rows of
    /// two chapters the other way and he turns the fourth: after his
    /// restore every row is as the zone has it, on both Macs, however the
    /// two copies' contents happen to sort.
    func testChapterRowsTurnedAfterHisBackupStayAsTheZoneHasThem() throws {
        func row(_ group: String, _ media: String, excluded: Bool) -> SyncRecord {
            var record: SyncRecord = SyncFixtures.groupItem(group: group, media: media)
            record["excluded"] = .bool(excluded)
            return record
        }
        let rows: [SyncRecord] = [
            row("g1", "m1", excluded: true), row("g1", "m2", excluded: false),
            row("g2", "m1", excluded: false), row("g2", "m2", excluded: true)
        ]
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.group("g1", name: "Synthetic chapter one"),
            SyncFixtures.group("g2", name: "Synthetic chapter two")
        ] + rows)
        try partnerSyncs(partner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records

        var turned: [SyncRecordKey: Bool] = [:]
        for (index, original) in rows.enumerated() {
            let device: SimulatedDevice = index == 3 ? owner.device : partner.device
            var record: SyncRecord = try XCTUnwrap(device.local.record(for: original.key))
            let excluded: Bool = record["excluded"] != .bool(true)
            record["excluded"] = .bool(excluded)
            device.edit(record)
            turned[original.key] = excluded
        }
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        try partnerSyncs(partner.device)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        for (key, excluded) in turned {
            let zone: SyncRecord? = server.record(type: .userGroupItem, recordName: SyncRecordName.make(type: .userGroupItem, id: key.id))
            XCTAssertEqual(zone?["excluded"], .bool(excluded), "\(key.id) is not turned back in the zone")
            XCTAssertEqual(partner.device.local.record(for: key)?["excluded"], .bool(excluded), "\(key.id) on her Mac")
            XCTAssertEqual(mac.local.record(for: key)?["excluded"], .bool(excluded), "\(key.id) on his Mac")
        }
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    // MARK: Her photo's trip

    /// She moved her photo to his other shared trip while his Mac was
    /// offline; his edit of the photo, made later offline, was still waiting
    /// when he backed up. After his restore his edit goes out, and her photo
    /// stays where she put it, even when his Mac sends before its first
    /// reconcile (as the engine may).
    func testHisWaitingEditDoesNotMoveHerPhotoBack() throws {
        ownerTrips = ["t1", "t3"]
        let (owner, partner) = try shareThenBackUp(ownerRecords: [SyncFixtures.trip("t3", name: "Second shared trip")])
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        try move(partner.device, "h1", to: "t3", at: 20)
        try partnerSyncs(partner.device)
        server.isReachable = false
        try editLocation(owner.device, "h1", at: 30)
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        server.isReachable = true
        mac.driver.fetch()
        mac.driver.send()
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        try partnerSyncs(partner.device)
        try assertHerPhotoStaysInT3WithHisEdit(on: mac, partner.device)
    }

    /// The same, when his Mac sends while the zone is still coming down,
    /// with her photo here and the trip she moved it to not yet: he had
    /// deleted that trip offline before his backup (the delete never left
    /// his Mac), and she renamed it since, so it comes down after her photo.
    /// Her photo keeps the trip she chose, which comes back to his Mac with
    /// her name.
    func testHerPhotoKeepsItsTripWhenThatTripArrivesAfterIt() throws {
        ownerTrips = ["t1", "t3"]
        let (owner, partner) = try shareThenBackUp(ownerRecords: [SyncFixtures.trip("t3", name: "Second shared trip")])
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        try move(partner.device, "h1", to: "t3", at: 20)
        try partnerSyncs(partner.device)
        var renamed: SyncRecord = try XCTUnwrap(partner.device.local.record(for: SyncRecordKey(.trip, "t3")))
        renamed["name"] = .string("Second trip, renamed by her")
        renamed["updatedAt"] = .date(SyncFixtures.at(25))
        partner.device.edit(renamed)
        try partnerSyncs(partner.device)
        server.isReachable = false
        owner.device.delete(SyncRecordKey(.trip, "t3"))
        try editLocation(owner.device, "h1", at: 30)
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        XCTAssertNil(backup[SyncRecordKey(.trip, "t3")])

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        server.isReachable = true
        let changes: [InMemorySyncServer.Change] = try XCTUnwrap(server.changes(since: 0)).changes
        let herPhoto: Int = try XCTUnwrap(changes.firstIndex { (change: InMemorySyncServer.Change) -> Bool in saves(change, SyncRecordKey(.mediaItem, "h1")) })
        let herTrip: Int = try XCTUnwrap(changes.firstIndex { (change: InMemorySyncServer.Change) -> Bool in saves(change, SyncRecordKey(.trip, "t3")) })
        XCTAssertLessThan(herPhoto, herTrip)
        mac.driver.fetch(limit: herPhoto + 1)
        XCTAssertNil(mac.local.record(for: SyncRecordKey(.trip, "t3")), "her trip has not come down yet")
        mac.driver.send()
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        try partnerSyncs(partner.device)
        try assertHerPhotoStaysInT3WithHisEdit(on: mac, partner.device)
        XCTAssertEqual(mac.local.record(for: SyncRecordKey(.trip, "t3"))?["name"], .string("Second trip, renamed by her"))
        XCTAssertTrue(zoneHas(.trip, "t3"))
    }

    /// His Mac moved her photo by hand just before quitting, and her edit
    /// of it arrives first after the relaunch, before any scope is worked
    /// out. The trips his settings share (in the account's folder, above
    /// the engine's) stand in for the scope: her photo's trip is still
    /// shared, so the move is undone and never sent.
    func testAHandMoveJustBeforeQuittingIsUndoneAtRelaunch() throws {
        ownerTrips = ["t1", "t3"]
        let (owner, partner) = try shareThenBackUp(ownerRecords: [SyncFixtures.trip("t3", name: "Second shared trip")])
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        try owner.device.coordinator.flush()
        try move(owner.device, "h1", to: "t3", at: 40)
        var edited: SyncRecord = try XCTUnwrap(photo(partner.device, "h1"))
        edited["timeZoneIdentifier"] = .string("Etc/GMT-1")
        edited["updatedAt"] = .date(SyncFixtures.at(50))
        partner.device.edit(edited)
        try partnerSyncs(partner.device)

        let again: SimulatedDevice = try relaunched(owner.device, records: Array(owner.device.local.records.values))
        again.driver.fetch()
        again.driver.send()
        XCTAssertEqual(photo(again, "h1")?["tripID"], .reference("t1"), "t1 is still here and shared")
        XCTAssertEqual(photo(again, "h1")?["timeZoneIdentifier"], .string("Etc/GMT-1"), "her edit arrived")
        let zone: SyncRecord? = server.record(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "h1"))
        XCTAssertEqual(zone?["tripID"], .reference("t1"))
    }

    private func saves(_ change: InMemorySyncServer.Change, _ key: SyncRecordKey) -> Bool {
        guard case .saved(let record, _, _) = change else { return false }
        return record.key == key
    }

    /// His edit of a photo's place while offline.
    private func editLocation(_ device: SimulatedDevice, _ id: String, at seconds: Double) throws {
        var edited: SyncRecord = try XCTUnwrap(photo(device, id))
        edited["latitude"] = .double(48.5)
        edited["updatedAt"] = .date(SyncFixtures.at(seconds))
        device.edit(edited)
    }

    private func assertHerPhotoStaysInT3WithHisEdit(on mac: SimulatedDevice, _ partner: SimulatedDevice, line: UInt = #line) throws {
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore, line: line)
        let zone: SyncRecord = try XCTUnwrap(server.record(type: .mediaItem, recordName: SyncRecordName.make(type: .mediaItem, id: "h1")), line: line)
        XCTAssertEqual(zone["tripID"], .reference("t3"), "the zone keeps her move", line: line)
        XCTAssertEqual(zone["latitude"], .double(48.5), "his edit went out", line: line)
        XCTAssertEqual(photo(partner, "h1")?["tripID"], .reference("t3"), "her Mac keeps her move", line: line)
        XCTAssertEqual(photo(partner, "h1")?["latitude"], .double(48.5), line: line)
        XCTAssertEqual(photo(mac, "h1")?["tripID"], .reference("t3"), line: line)
        XCTAssertTrue(mac.coordinator.pending.isEmpty, line: line)
    }

    // MARK: Made or changed while catching up

    /// After his restore, while his Mac is offline and still catching up,
    /// he makes a tag and a chapter and puts shared photos in them. Once the
    /// zone is here they stay and go out to her: they were made after the
    /// restore, not taken off since the backup.
    func testTagsAndChapterRowsMadeWhileCatchingUpStay() throws {
        let (owner, partner) = try shareThenBackUp(ownerRecords: [SyncFixtures.group("g1", name: "Synthetic chapter")])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        server.isReachable = false
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        let made: [SyncRecord] = [
            stamped(SyncFixtures.tag("tg-new", name: "Synthetic tag made after the restore"), at: 1_100),
            stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg-new"), at: 1_100),
            stamped(SyncFixtures.group("g2", name: "Synthetic chapter made after the restore"), at: 1_100),
            stamped(SyncFixtures.groupItem(group: "g2", media: "m1"), at: 1_100),
            stamped(SyncFixtures.groupItem(group: "g1", media: "m2"), at: 1_100)
        ]
        for record in made { mac.edit(record) }
        try ownerSyncs(mac)
        XCTAssertTrue(mac.coordinator.state.isCatchingUpAfterRestore)

        server.isReachable = true
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)
        for record in made {
            XCTAssertNotNil(mac.local.record(for: record.key), "\(record.id) stays on his Mac")
            XCTAssertTrue(zoneHas(record.type, record.id), "\(record.id) goes out")
            XCTAssertNotNil(partner.device.local.record(for: record.key), "\(record.id) reaches her")
        }
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// The same on her Mac: while her first fetch after her restore is still
    /// coming down, she tags one of his photos.
    func testHerTagMadeWhileCatchingUpStays() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records
        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        mac.driver.fetch(limit: 2)
        let made: [SyncRecord] = [
            stamped(SyncFixtures.tag("tg-hers", name: "Synthetic tag of hers"), at: 1_100),
            stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg-hers"), at: 1_100)
        ]
        for record in made { mac.edit(record) }
        try reconciles(mac)
        mac.driver.send()
        XCTAssertTrue(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try ownerSyncs(owner.device)
        for record in made {
            XCTAssertNotNil(mac.local.record(for: record.key), "\(record.id) stays on her Mac")
            XCTAssertTrue(zoneHas(record.type, record.id), "\(record.id) goes out")
            XCTAssertNotNil(owner.device.local.record(for: record.key), "\(record.id) reaches him")
        }
    }

    /// After his backup she renames the shared trip. After his restore,
    /// before the trip has come down again, he changes when it starts. Once
    /// it has, his date and her name both stay, for both of them: only what
    /// he changed goes over the zone's copy.
    func testHisChangeWhileCatchingUpKeepsWhatSheChangedSinceHisBackup() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        try rename(partner.device, "t1", to: "Synthetic trip, renamed by her", at: 20)
        try partnerSyncs(partner.device)

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        mac.driver.fetch(limit: try position(of: SyncRecordKey(.trip, "t1")))
        XCTAssertNil(mac.coordinator.state.baseEntry(for: SyncRecordKey(.trip, "t1")), "the trip has not come down yet")
        try reconciles(mac)
        try changeDate(mac, "t1", "startDate", at: 1_100)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)
        try assertTrip("t1", name: "Synthetic trip, renamed by her", "startDate", on: [mac, partner.device])
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// The same on her Mac: after her backup he renames the trip; after her
    /// restore, before anything has come down, she changes when it ends.
    func testHerChangeWhileCatchingUpKeepsWhatHeChangedSinceHerBackup() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records
        try rename(owner.device, "t1", to: "Synthetic trip, renamed by him", at: 20)
        try ownerSyncs(owner.device)

        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        try reconciles(mac)
        try changeDate(mac, "t1", "endDate", at: 1_100)
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try ownerSyncs(owner.device)
        try assertTrip("t1", name: "Synthetic trip, renamed by him", "endDate", on: [mac, owner.device])
    }

    /// His Mac quits after his change, before the trip has come down: the
    /// restored copy was kept on disk, so after the relaunch only what he
    /// changed still goes over her name.
    func testAChangeWhileCatchingUpIsMergedTheSameAfterARelaunch() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        try rename(partner.device, "t1", to: "Synthetic trip, renamed by her", at: 20)
        try partnerSyncs(partner.device)

        server.isReachable = false
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        try changeDate(mac, "t1", "startDate", at: 1_100)
        try ownerSyncs(mac)
        try mac.coordinator.flush()
        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        server.isReachable = true
        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)
        try assertTrip("t1", name: "Synthetic trip, renamed by her", "startDate", on: [again, partner.device])
        XCTAssertEqual(try contents(of: again.folder).filter { $0.hasPrefix("restored") }, [], "nothing of the restore is left")
    }

    // MARK: Words edited while catching up

    private enum Zone { case ofTheOwner, ofThePartner, own }

    /// One person's two devices in a zone. The first is restored (at 1,000),
    /// makes `edit` before the zone has come down, and the other device
    /// changes the same words at 2,000. Returns both once they have synced.
    private func editMeetsALaterOne(
        in zone: Zone, wordsInBackupAt backupTime: Double = 5, editAt: Double?, passFirst: Bool = false, quits: Bool = false
    ) throws -> [SimulatedDevice] {
        server = InMemorySyncServer()
        let role: SyncStateStore.Role = zone == .ofThePartner ? .participant : .owner
        let me: String = zone == .ofThePartner ? SyncFixtures.partnerAccount : SyncFixtures.ownerAccount
        let partner: String = zone == .ofThePartner ? SyncFixtures.ownerAccount : SyncFixtures.partnerAccount
        let words = SyncRecordKey(.memory, "words")
        func device(_ root: URL, _ records: [SyncRecord] = []) throws -> SimulatedDevice {
            guard zone == .own else {
                let folder: URL = SyncStateStore.accountFolder(root: root, accountID: me)
                return try SimulatedDevice(
                    account: me, partner: partner, server: server, database: role == .owner ? .privateDatabase : .sharedDatabase,
                    records: records, stateFolder: SyncStateStore.engineFolder(accountFolder: folder, role: role)
                )
            }
            let folder: URL = SyncStateStore.accountFolder(root: root, accountID: me)
            return try SimulatedDevice(
                account: me, partner: partner, server: server, database: .privateDatabase, records: records,
                stateFolder: SyncStateStore.engineFolder(accountFolder: folder, space: .own), space: .own
            )
        }
        func change(_ device: SimulatedDevice, _ text: String, at seconds: Double) throws {
            var row: SyncRecord = try XCTUnwrap(device.local.record(for: words))
            row["text"] = .string(text)
            row["updatedAt"] = .date(SyncFixtures.at(seconds))
            // As the app writes: the next pass finds it.
            device.local.write(row)
        }
        func syncs(_ device: SimulatedDevice) throws {
            device.driver.fetch()
            try reconciles(device)
            device.driver.send()
        }
        if zone == .ofThePartner {
            try ownerSyncs(try mac(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, role: .owner, records: shared).device)
        }
        let first = try mac(account: me, partner: partner, role: role)
        let second = try mac(account: me, partner: partner, role: role)
        var restoring: SimulatedDevice = try device(first.root, zone == .ofThePartner ? [] : shared)
        let other: SimulatedDevice = try device(second.root)
        try syncs(restoring)
        restoring.edit(SyncFixtures.memory("words", media: "m1", text: "words in the backup", at: backupTime))
        try syncs(restoring)
        try syncs(other)
        XCTAssertEqual(other.text(of: "words"), "words in the backup")
        let backup: [SyncRecord] = Array(restoring.local.records.values)

        try restoring.coordinator.flush()
        try SyncStateStore.forgetProgressAfterRestore(root: first.root, restoredAt: SyncFixtures.at(1_000))
        restoring = try device(first.root, backup)
        XCTAssertTrue(restoring.coordinator.state.isCatchingUpAfterRestore)
        if passFirst { try reconciles(restoring) }
        if let editAt { try change(restoring, "earlier edit", at: editAt) }
        if quits {
            try reconciles(restoring)
            try restoring.coordinator.flush(force: true)
            restoring = try device(first.root, Array(restoring.local.records.values))
        }
        try change(other, "later edit", at: 2_000)
        try syncs(other)
        for _ in 0..<3 {
            try syncs(restoring)
            try syncs(other)
        }
        XCTAssertFalse(restoring.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertTrue(restoring.coordinator.pending.isEmpty)
        return [restoring, other]
    }

    private func assertWords(on devices: [SimulatedDevice], earlier: [String], _ message: String, line: UInt = #line) {
        for device in devices {
            XCTAssertEqual(device.text(of: "words"), "later edit", message, line: line)
            XCTAssertEqual(revisions(device).map { $0["text"]?.stringValue ?? "" }, earlier, message, line: line)
        }
    }

    /// The later edit stays and the one made after the restore is kept as an
    /// earlier version, on both devices, whether it was made before the
    /// first pass, after one, or just before the app quit.
    func testWordsEditedAfterARestoreAreKeptWhenALaterEditWins() throws {
        for zone in [Zone.ofTheOwner, .ofThePartner, .own] {
            for (passFirst, quits) in [(false, false), (true, false), (true, true)] {
                let devices = try editMeetsALaterOne(in: zone, editAt: 1_100, passFirst: passFirst, quits: quits)
                assertWords(on: devices, earlier: ["earlier edit"], "\(zone), pass first \(passFirst), quits \(quits)")
            }
        }
    }

    /// Words as the backup held them are no edit: nothing is kept of them.
    func testWordsOnlyInTheBackupLeaveNoEarlierVersion() throws {
        for zone in [Zone.ofTheOwner, .ofThePartner, .own] {
            assertWords(on: try editMeetsALaterOne(in: zone, editAt: nil), earlier: [], "\(zone)")
        }
    }

    /// The Mac's clock was a little fast at the restore and was set right
    /// before the edit, which then seems older than the restore.
    func testWordsEditedAfterTheClockWasSetBackALittleAreKept() throws {
        for zone in [Zone.ofTheOwner, .ofThePartner, .own] {
            assertWords(on: try editMeetsALaterOne(in: zone, editAt: 880), earlier: ["earlier edit"], "\(zone)")
        }
    }

    /// The clock was fast when the backup's words were written, so they seem
    /// newer than the restore: the later edit still wins, with one earlier
    /// version too many.
    func testWordsTheBackupHeldFromAFastClockDoNotWin() throws {
        assertWords(on: try editMeetsALaterOne(in: .ofTheOwner, wordsInBackupAt: 1_060, editAt: nil), earlier: ["words in the backup"], "fast clock")
    }

    // MARK: Deleted while catching up

    /// After his restore, while his Mac is offline and still catching up,
    /// he deletes one of his memories and takes his tag off a shared photo
    /// (the second as the app does it: only the next pass finds it gone).
    /// Once the zone is here neither comes back from it: both leave the
    /// zone, and her Mac.
    func testWhatHeDeletesWhileCatchingUpStaysDeleted() throws {
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg"),
            SyncFixtures.mediaTag(media: "m2", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        server.isReachable = false
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        let deleted: [SyncRecordKey] = [SyncRecordKey(.memory, "his-first"), SyncRecordKey(.mediaTag, "m1:tg")]
        mac.delete(deleted[0])
        mac.local.remove(deleted[1])
        try ownerSyncs(mac)
        server.isReachable = true
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        for key in deleted {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) stays deleted on his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) leaves the zone")
            XCTAssertNil(partner.device.local.record(for: key), "\(key.id) leaves her Mac")
        }
        XCTAssertNotNil(mac.local.record(for: SyncRecordKey(.mediaTag, "m2:tg")), "his tag stays on the other photo")
        XCTAssertNotNil(partner.device.local.record(for: SyncRecordKey(.mediaTag, "m2:tg")))
        XCTAssertEqual(mac.text(of: "her-before"), "her words before the backup")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// The same on her Mac: while it catches up after her restore, she
    /// deletes her words on his photo, and only the next pass finds them
    /// gone. They do not come back from the zone, and leave it.
    func testWhatSheDeletesWhileCatchingUpStaysDeleted() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records
        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        try reconciles(mac)
        mac.local.remove(SyncRecordKey(.memory, "her-before"))
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try ownerSyncs(owner.device)

        XCTAssertNil(mac.text(of: "her-before"))
        XCTAssertFalse(zoneHas(.memory, "her-before"))
        XCTAssertNil(owner.device.text(of: "her-before"))
        XCTAssertEqual(mac.text(of: "his-first"), "his first words")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// He deletes his words while his Mac is catching up, and the app quits
    /// before its next pass. Started again, still catching up, it keeps them
    /// out all the same: which records the restored library held is kept
    /// on disk until the catch-up is done.
    func testADeleteJustBeforeQuittingWhileCatchingUpStaysDeleted() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        server.isReachable = false
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try ownerSyncs(mac)
        try mac.coordinator.flush()
        XCTAssertTrue(try contents(of: mac.folder).contains("restored-keys.json"))
        mac.local.remove(SyncRecordKey(.memory, "his-first"))
        server.isReachable = true

        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        XCTAssertTrue(again.coordinator.state.isCatchingUpAfterRestore)
        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(again.text(of: "his-first"))
        XCTAssertFalse(zoneHas(.memory, "his-first"))
        XCTAssertNil(partner.device.text(of: "his-first"))
        XCTAssertEqual(again.text(of: "her-before"), "her words before the backup")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
        XCTAssertEqual(try contents(of: again.folder).filter { $0.hasPrefix("restored") }, [], "nothing of the restore is left")
    }

    /// After his backup he made a tag and put it on a shared photo. While
    /// his Mac catches up after his restore, the zone shows it both, and he
    /// deletes them; she renames the tag before his Mac has the rest of the
    /// zone. Her rename does not bring it back, and once the zone is all
    /// here his delete goes out.
    func testADeleteWhileCatchingUpWinsOverALaterChangeFromHer() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        owner.device.edit(SyncFixtures.tag("tg", name: "Synthetic tag"))
        owner.device.edit(SyncFixtures.mediaTag(media: "m1", tag: "tg"))
        try ownerSyncs(owner.device)
        write(partner.device, "her-later", on: "m2", "her words after his tag", at: 30)
        try partnerSyncs(partner.device)
        let deleted: [SyncRecordKey] = [SyncRecordKey(.tag, "tg"), SyncRecordKey(.mediaTag, "m1:tg")]

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: SyncRecordKey(.mediaTag, "m1:tg")) + 1)
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        for key in deleted { XCTAssertTrue(mac.coordinator.isInZone(key), key.id) }
        for key in deleted { mac.local.remove(key) }
        try reconciles(mac)
        mac.driver.send()
        XCTAssertTrue(zoneHas(.tag, "tg"), "nothing leaves the zone yet")

        var renamed: SyncRecord = try XCTUnwrap(partner.device.local.record(for: SyncRecordKey(.tag, "tg")))
        renamed["displayName"] = .string("Synthetic tag, renamed by her")
        renamed["updatedAt"] = .date(SyncFixtures.at(1_200))
        partner.device.edit(renamed)
        try partnerSyncs(partner.device)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        for key in deleted {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) stays deleted on his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) leaves the zone")
            XCTAssertNil(partner.device.local.record(for: key), "\(key.id) leaves her Mac")
        }
        XCTAssertEqual(mac.text(of: "her-later"), "her words after his tag")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
        XCTAssertTrue(partner.device.coordinator.pending.isEmpty)
    }

    // MARK: Taken out and put back while catching up

    /// While his Mac catches up after his restore, she takes his tag off a
    /// shared photo and puts it back: his Mac has the zone's copy, then its
    /// deletion, then the new copy. That is not a delete of his: the tag
    /// stays on both Macs and in the zone.
    func testATagSheTakesOffAndPutsBackWhileHeCatchesUpStays() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(key))

        partner.device.local.remove(key)
        try partnerSyncs(partner.device)
        XCTAssertFalse(zoneHas(.mediaTag, "m1:tg"))
        write(partner.device, "her-later", on: "m2", "her words after she took the tag off", at: 1_150)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.local.record(for: key) == nil })
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        try reconciles(mac)
        mac.driver.send()

        partner.device.edit(stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg"), at: 1_200))
        try partnerSyncs(partner.device)
        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"))
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"), "the tag she put back stays in the zone")
        XCTAssertNotNil(mac.local.record(for: key), "and comes to his Mac")
        XCTAssertNotNil(partner.device.local.record(for: key), "and stays on hers")
        XCTAssertEqual(mac.text(of: "her-later"), "her words after she took the tag off")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// The same on her Mac, with the app started again between his taking
    /// the tag off and putting it back: what the zone took out is kept on
    /// disk until the catch-up is done.
    func testATagHeTakesOffAndPutsBackWhileSheCatchesUpStays() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records
        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(key))

        owner.device.local.remove(key)
        try ownerSyncs(owner.device)
        XCTAssertFalse(zoneHas(.mediaTag, "m1:tg"))
        write(owner.device, "his-later", on: "m2", "his words after he took the tag off", at: 1_150)
        try ownerSyncs(owner.device)
        fetch(mac, until: { mac.local.record(for: key) == nil })
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        try reconciles(mac)
        try mac.coordinator.flush()
        XCTAssertTrue(try contents(of: mac.folder).contains("taken-out.json"))
        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        XCTAssertTrue(again.coordinator.state.isCatchingUpAfterRestore)

        owner.device.edit(stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg"), at: 1_200))
        try ownerSyncs(owner.device)
        try partnerSyncs(again)
        try partnerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try ownerSyncs(owner.device)

        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"), "the tag he put back stays in the zone")
        XCTAssertNotNil(again.local.record(for: key), "and comes to her Mac")
        XCTAssertNotNil(owner.device.local.record(for: key), "and stays on his")
        XCTAssertEqual(again.text(of: "his-later"), "his words after he took the tag off")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
        try again.coordinator.flush()
        XCTAssertFalse(try contents(of: again.folder).contains("taken-out.json"), "nothing of the restore is left")
    }

    /// While his Mac catches up after his restore, she takes her photo out
    /// of the share (moves it to a trip of her own) and puts it back. His
    /// Mac has the photo and the words on it, then the photo's deletion (the
    /// app deletes the memories on it with it), then the photo again. It
    /// comes back with her words, which her Mac sends again, and with his,
    /// which never left the zone: neither leaves the zone, or her Mac.
    func testHerPhotoTakenOutAndPutBackWhileHeCatchesUpComesBack() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let photoKey = SyncRecordKey(.mediaItem, "h1")
        let words: [SyncRecordKey] = herPhotosWords

        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)

        try move(partner.device, "h1", to: "t1", at: 1_200)
        try partnerSyncs(partner.device)
        XCTAssertTrue(zoneHas(.mediaItem, "h1"))
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertEqual(photo(mac, "h1")?["tripID"], .reference("t1"), "her photo is back on his Mac")
        XCTAssertEqual(mac.text(of: "her-on-h1"), "her words on her photo")
        XCTAssertEqual(mac.text(of: "his-on-h1"), "his words on her photo")
        XCTAssertNotNil(mac.local.record(for: words[2]), "with its earlier version")
        for key in [photoKey] + words {
            XCTAssertTrue(zoneHas(key.type, key.id), "\(key.id) stays in the zone")
            XCTAssertNotNil(partner.device.local.record(for: key), "\(key.id) stays on her Mac")
        }
        XCTAssertEqual(mac.text(of: "her-after"), "her words after his backup")
        XCTAssertEqual(mac.text(of: "her-later"), "her words after she took her photo out")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// As above, but the library cannot be saved when the catch-up ends, so
    /// it is done again at the next launch: what went with her photo is put
    /// back then too.
    func testACatchUpDoneAgainStillPutsBackWhatWentWithHerPhoto() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)
        try move(partner.device, "h1", to: "t1", at: 1_200)
        try partnerSyncs(partner.device)
        mac.driver.fetch()
        XCTAssertTrue(mac.coordinator.zoneIsComplete)
        let onDisk: [SyncRecord] = Array(mac.local.records.values)
        // The fetch was saved; the catch-up's own changes are not.
        var saves = 0
        let failing: () throws -> Void = {
            saves += 1
            if saves > 1 { throw CocoaError(.fileWriteOutOfSpace) }
        }
        XCTAssertThrowsError(try mac.coordinator.finishCatchingUpAfterRestore(localRecords: onDisk, sharedKeys: scope(of: mac, onDisk), saveLibrary: failing))
        XCTAssertEqual(saves, 2)
        XCTAssertTrue(mac.coordinator.state.isCatchingUpAfterRestore)

        let again: SimulatedDevice = try relaunched(mac, records: onDisk)
        XCTAssertEqual(again.text(of: "his-on-h1"), "his words on her photo", "his own words never left")
        again.driver.fetch()
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertEqual(again.text(of: "his-on-h1"), "his words on her photo")
        XCTAssertTrue(zoneHas(.memory, "his-on-h1"))
        XCTAssertEqual(partner.device.text(of: "his-on-h1"), "his words on her photo")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    /// The same, but she leaves her photo out. On his Mac it is gone, with
    /// her words on it, which her Mac took out of the zone. His stay on his
    /// Mac without the photo, in the zone for its return, and on her Mac.
    func testHerPhotoTakenOutWhileHeCatchesUpLeavesHisWordsOnItInTheZone() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let words: [SyncRecordKey] = herPhotosWords
        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(photo(mac, "h1"))
        XCTAssertNil(mac.local.record(for: words[0]), "her words are not on his Mac")
        for key in words.dropFirst() { XCTAssertNotNil(mac.local.record(for: key), "\(key.id) is his") }
        XCTAssertFalse(zoneHas(.memory, "her-on-h1"))
        for key in words.dropFirst() {
            XCTAssertTrue(zoneHas(key.type, key.id), "\(key.id) stays in the zone")
            XCTAssertNotNil(partner.device.local.record(for: key), "\(key.id) stays on her Mac")
        }
        XCTAssertEqual(mac.text(of: "her-later"), "her words after she took her photo out")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// While his Mac catches up after his restore, he renames her chapter
    /// just as she deletes it: his rename finds it gone from the zone, and
    /// it leaves his Mac. She then puts it back (an undo keeps its ID). It
    /// comes back to his Mac and stays in the zone.
    func testAChapterSheDeletesAsHeRenamesItAndPutsBackStays() throws {
        let chapter = SyncRecordKey(.userGroup, "gh")
        let (owner, partner) = try shareThenBackUp()
        partner.device.edit(SyncFixtures.group("gh", name: "Her chapter"))
        partner.device.edit(SyncFixtures.groupItem(group: "gh", media: "m1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        XCTAssertNotNil(backup[chapter])
        write(partner.device, "her-after", on: "m2", "her words after his backup", at: 80)
        try partnerSyncs(partner.device)

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: chapter) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(chapter))
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        var renamed: SyncRecord = try XCTUnwrap(mac.local.record(for: chapter))
        renamed["name"] = .string("Her chapter, renamed by him")
        renamed["updatedAt"] = .date(SyncFixtures.at(1_100))
        mac.local.write(renamed)
        try reconciles(mac)

        partner.device.local.remove(SyncRecordKey(.userGroupItem, "gh:m1"))
        partner.device.local.remove(chapter)
        try partnerSyncs(partner.device)
        XCTAssertFalse(zoneHas(.userGroup, "gh"))
        mac.driver.send()
        XCTAssertNil(mac.local.record(for: chapter), "his rename found it gone")

        partner.device.edit(stamped(SyncFixtures.group("gh", name: "Her chapter"), at: 1_200))
        partner.device.edit(stamped(SyncFixtures.groupItem(group: "gh", media: "m1"), at: 1_200))
        try partnerSyncs(partner.device)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertTrue(zoneHas(.userGroup, "gh"), "the chapter she put back stays in the zone")
        XCTAssertEqual(mac.local.record(for: chapter)?["name"], .string("Her chapter"), "and comes to his Mac")
        XCTAssertNotNil(partner.device.local.record(for: chapter), "and stays on hers")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// She takes his tag off and puts it back while his Mac catches up, and
    /// it comes back to his Mac; then, still catching up, he takes it off
    /// himself. That is his delete, made after the zone's copy came back: it
    /// stays off, on both Macs and in the zone.
    func testATagHeTakesOffAfterSheTookItOffAndPutItBackStaysOff() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(key))
        try tagGoesAndComesBack(key, on: mac, partner: partner.device)

        // He takes the tag off, as the app does it: the next pass finds it gone.
        mac.local.remove(key)
        try reconciles(mac)
        mac.driver.send()
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(mac.local.record(for: key), "the tag he took off stays off his Mac")
        XCTAssertFalse(zoneHas(.mediaTag, "m1:tg"), "and leaves the zone")
        XCTAssertNil(partner.device.local.record(for: key), "and her Mac")
        XCTAssertEqual(mac.text(of: "her-latest"), "her words after she put the tag back")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// While his Mac catches up, she takes her photo out of the share and
    /// puts it back, and it comes back to his Mac with his tag on it. Then
    /// he takes the tag off, and the app is started again before the catch-up
    /// is done: what came back from the zone is kept on disk, so the tag
    /// stays off.
    func testHisTagTakenOffHerPhotoAfterItCameBackStaysOff() throws {
        let (owner, partner) = try shareThenBackUp()
        partner.device.local.write(SyncFixtures.trip("her-trip", name: "A trip of hers"))
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        owner.device.edit(SyncFixtures.tag("tg", name: "Synthetic tag"))
        owner.device.edit(SyncFixtures.mediaTag(media: "h1", tag: "tg"))
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        let photoKey = SyncRecordKey(.mediaItem, "h1")
        let tagKey = SyncRecordKey(.mediaTag, "h1:tg")
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        write(partner.device, "her-after", on: "m2", "her words after his backup", at: 80)
        try partnerSyncs(partner.device)

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: max(try position(of: tagKey), try position(of: photoKey)) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(tagKey))
        XCTAssertFalse(mac.coordinator.zoneIsComplete)

        try move(partner.device, "h1", to: "her-trip", at: 1_100)
        try partnerSyncs(partner.device)
        XCTAssertFalse(zoneHas(.mediaTag, "h1:tg"), "her Mac takes the tag on her photo out with it")
        write(partner.device, "her-later", on: "m2", "her words after she took her photo out", at: 1_150)
        try partnerSyncs(partner.device)
        fetch(mac, until: { photo(mac, "h1") == nil && mac.local.record(for: tagKey) == nil })
        try reconciles(mac)
        mac.driver.send()

        try move(partner.device, "h1", to: "t1", at: 1_200)
        try partnerSyncs(partner.device)
        XCTAssertTrue(zoneHas(.mediaTag, "h1:tg"))
        write(partner.device, "her-latest", on: "m2", "her words after she put her photo back", at: 1_250)
        try partnerSyncs(partner.device)
        fetch(mac, until: { photo(mac, "h1") != nil && mac.local.record(for: tagKey) != nil })
        XCTAssertFalse(mac.coordinator.zoneIsComplete, "still catching up")
        try mac.coordinator.flush()
        XCTAssertFalse(mac.coordinator.state.loadTakenOutSinceRestore().contains(tagKey), "that it is back is on disk")

        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        again.local.remove(tagKey)
        try reconciles(again)
        again.driver.send()
        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNotNil(photo(again, "h1"))
        XCTAssertNil(again.local.record(for: tagKey), "the tag he took off stays off his Mac")
        XCTAssertFalse(zoneHas(.mediaTag, "h1:tg"), "and leaves the zone")
        XCTAssertNil(partner.device.local.record(for: tagKey), "and her Mac")
        try again.coordinator.flush()
        let left: [String] = try contents(of: again.folder)
        XCTAssertFalse(left.contains("taken-out.json") || left.contains("deleted-here.json"), "nothing of the restore is left")
    }

    /// For comparison: nothing is taken out, and he takes his tag off her
    /// photo while his Mac catches up, after the zone's copy came.
    func testHisTagTakenOffHerPhotoWhileHeCatchesUpStaysOff() throws {
        let (owner, partner) = try shareThenBackUp()
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        owner.device.edit(SyncFixtures.tag("tg", name: "Synthetic tag"))
        owner.device.edit(SyncFixtures.mediaTag(media: "h1", tag: "tg"))
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        let tagKey = SyncRecordKey(.mediaTag, "h1:tg")
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        write(partner.device, "her-after", on: "m2", "her words after his backup", at: 80)
        try partnerSyncs(partner.device)
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: tagKey) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(tagKey))
        XCTAssertFalse(mac.coordinator.zoneIsComplete)

        mac.local.remove(tagKey)
        try reconciles(mac)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(mac.local.record(for: tagKey))
        XCTAssertFalse(zoneHas(.mediaTag, "h1:tg"))
        XCTAssertNil(partner.device.local.record(for: tagKey))
        XCTAssertEqual(mac.text(of: "her-after"), "her words after his backup")
    }

    /// Her photo leaves the share and comes back twice while his Mac catches
    /// up. In between he changes his words on it on his other Mac, so they
    /// come to this Mac again; she then takes the photo out once more. They
    /// stay here all the while, in the zone and on her Mac.
    func testHisWordsComeBackWhenHerPhotoLeavesAndReturnsTwice() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let hisWords = SyncRecordKey(.memory, "his-on-h1")
        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)
        try move(partner.device, "h1", to: "t1", at: 1_200)
        try partnerSyncs(partner.device)
        fetch(mac, until: { photo(mac, "h1") != nil })
        try hisWordsChangeOnHisOtherMac(mac, partner: partner.device)
        XCTAssertNotNil(mac.local.record(for: hisWords))

        try move(partner.device, "h1", to: "her-trip", at: 1_300)
        try partnerSyncs(partner.device)
        write(partner.device, "her-latest", on: "m2", "her words after she took her photo out again", at: 1_350)
        try partnerSyncs(partner.device)
        fetch(mac, until: { photo(mac, "h1") == nil })
        XCTAssertFalse(mac.coordinator.zoneIsComplete, "still catching up")
        XCTAssertNotNil(mac.local.record(for: hisWords), "his words stay without her photo")
        try reconciles(mac)
        mac.driver.send()

        try move(partner.device, "h1", to: "t1", at: 1_400)
        try partnerSyncs(partner.device)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNotNil(photo(mac, "h1"))
        XCTAssertEqual(mac.text(of: "his-on-h1"), "his words on her photo, changed on his other Mac", "his words came back with her photo")
        XCTAssertNotNil(mac.local.record(for: herPhotosWords[2]), "with their earlier version")
        XCTAssertEqual(mac.text(of: "her-on-h1"), "her words on her photo")
        XCTAssertTrue(zoneHas(.memory, "his-on-h1"), "his words stay in the zone")
        XCTAssertTrue(zoneHas(.memoryRevision, "his-on-h1-v1"))
        XCTAssertEqual(partner.device.text(of: "his-on-h1"), "his words on her photo, changed on his other Mac")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// His words on her photo come back to his Mac while it catches up
    /// (her photo left the share and came back, and he changed them on his
    /// other Mac), and he deletes them. They leave the zone and her Mac, and
    /// so does their earlier version, which the app deletes with them.
    func testHisWordsHeDeletesAfterTheyCameBackLeaveWithTheirEarlierVersion() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let hisWords = SyncRecordKey(.memory, "his-on-h1")
        let earlier = SyncRecordKey(.memoryRevision, "his-on-h1-v1")
        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)
        try move(partner.device, "h1", to: "t1", at: 1_200)
        try partnerSyncs(partner.device)
        fetch(mac, until: { photo(mac, "h1") != nil })
        try hisWordsChangeOnHisOtherMac(mac, partner: partner.device)
        XCTAssertNotNil(mac.local.record(for: earlier))

        mac.local.applyDeletion(hisWords)
        try reconciles(mac)
        mac.driver.send()
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNotNil(photo(mac, "h1"))
        for key in [hisWords, earlier] {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) stays off his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) leaves the zone")
            XCTAssertNil(partner.device.local.record(for: key), "\(key.id) leaves her Mac")
        }
        XCTAssertEqual(mac.text(of: "her-on-h1"), "her words on her photo")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// His comment on her words on her photo: when she takes the photo out,
    /// her words go with it, his comment stays in the zone, and on his Mac
    /// (the app deletes nothing with words that are commented on). He
    /// deletes it while the photo is out; she puts the photo back. His
    /// comment stays deleted.
    func testHisCommentHeDeletesWhileHerPhotoIsOutStaysDeleted() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore(withHisComment: true)
        let comment = SyncRecordKey(.comment, "his-c")
        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)
        XCTAssertTrue(zoneHas(.comment, "his-c"), "her Mac leaves his comment in the zone")
        XCTAssertNotNil(mac.local.record(for: comment))

        mac.local.remove(comment)
        try reconciles(mac)
        mac.driver.send()
        try move(partner.device, "h1", to: "t1", at: 1_200)
        try partnerSyncs(partner.device)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertEqual(mac.text(of: "her-on-h1"), "her words on her photo")
        XCTAssertNil(mac.local.record(for: comment), "his comment stays off his Mac")
        XCTAssertFalse(zoneHas(.comment, "his-c"), "and leaves the zone")
        XCTAssertNil(partner.device.local.record(for: comment), "and her Mac")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    // MARK: Deleted here before the zone took out what it hangs off

    /// While his Mac catches up, after the zone's copy of his words on her
    /// photo came, he deletes them (the app deletes their earlier version
    /// with them). Then she takes her photo out of the share and puts it
    /// back. His words were deleted here while her photo was here: they stay
    /// deleted, and leave the zone and her Mac.
    func testHisWordsDeletedBeforeHerPhotoLeftAndCameBackStayDeleted() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let deleted: [SyncRecordKey] = Array(herPhotosWords.dropFirst())
        for key in deleted { mac.local.remove(key) }
        try reconciles(mac)
        mac.driver.send()
        XCTAssertTrue(zoneHas(.memory, "his-on-h1"), "nothing leaves the zone while catching up")

        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)
        try move(partner.device, "h1", to: "t1", at: 1_200)
        try partnerSyncs(partner.device)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNotNil(photo(mac, "h1"), "her photo is back")
        XCTAssertEqual(mac.text(of: "her-on-h1"), "her words on her photo", "with her words")
        for key in deleted {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) he deleted stays off his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) leaves the zone")
            XCTAssertNil(partner.device.local.record(for: key), "\(key.id) leaves her Mac")
        }
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// The same, but she leaves her photo out: his words still leave the
    /// zone and her Mac, as when his Mac sends his delete while her photo
    /// is shared.
    func testHisWordsDeletedBeforeHerPhotoLeftLeaveTheZoneWhenItStaysOut() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let deleted: [SyncRecordKey] = Array(herPhotosWords.dropFirst())
        for key in deleted { mac.local.remove(key) }
        try reconciles(mac)
        mac.driver.send()

        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(photo(mac, "h1"))
        for key in deleted {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) he deleted stays off his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) leaves the zone")
            XCTAssertNil(partner.device.local.record(for: key), "\(key.id) leaves her Mac")
        }
        XCTAssertNotNil(photo(partner.device, "h1"), "her photo stays on her Mac")
        XCTAssertEqual(partner.device.text(of: "her-on-h1"), "her words on her photo")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// His comment on her words: he deletes it while her photo is here,
    /// then she takes the photo out, her words with it, and leaves it out.
    /// His comment leaves the zone and her Mac, as when his Mac sends his
    /// delete while her photo is shared.
    func testHisCommentDeletedBeforeHerPhotoLeftLeavesTheZone() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore(withHisComment: true)
        let comment = SyncRecordKey(.comment, "his-c")
        mac.local.remove(comment)
        try reconciles(mac)
        mac.driver.send()
        XCTAssertTrue(zoneHas(.comment, "his-c"), "nothing leaves the zone while catching up")

        try herPhotoLeavesHisMacWhileItCatchesUp(mac, partner: partner.device)
        XCTAssertNotNil(partner.device.local.record(for: comment), "her Mac leaves his comment in the zone")
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(mac.local.record(for: comment), "his comment stays off his Mac")
        XCTAssertFalse(zoneHas(.comment, "his-c"), "and leaves the zone")
        XCTAssertNil(partner.device.local.record(for: comment), "and her Mac")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// Her photo is also his own import (the same file): when it leaves the
    /// share while his Mac catches up, the app keeps it, his again, with the
    /// words on it, so nothing left with it. He then deletes his words on
    /// it: they stay deleted, and leave the zone and her Mac.
    func testHisWordsHeDeletesOnHerPhotoTheAppKeptStayDeleted() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let deleted: [SyncRecordKey] = Array(herPhotosWords.dropFirst())
        let photoKey = SyncRecordKey(.mediaItem, "h1")
        mac.local.ownImports = ["h1"]
        try move(partner.device, "h1", to: "her-trip", at: 1_100)
        try partnerSyncs(partner.device)
        write(partner.device, "her-later", on: "m2", "her words after she took her photo out", at: 1_150)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.coordinator.state.baseEntry(for: photoKey) == nil })
        XCTAssertFalse(mac.coordinator.zoneIsComplete, "still catching up")
        XCTAssertNotNil(photo(mac, "h1"), "the app keeps his own photo")
        for key in deleted { XCTAssertNotNil(mac.local.record(for: key), "\(key.id) stays with it") }
        try mac.coordinator.saveWhatTheZoneTookOut()
        let takenOut: Set<SyncRecordKey> = mac.coordinator.state.loadTakenOutSinceRestore()
        XCTAssertTrue(takenOut.contains(SyncRecordKey(.memory, "her-on-h1")), "her words left with her Mac's delete")
        for key in [photoKey] + deleted { XCTAssertFalse(takenOut.contains(key), "\(key.id) did not leave") }

        for key in deleted { mac.local.remove(key) }
        try reconciles(mac)
        mac.driver.send()
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNotNil(photo(mac, "h1"))
        for key in deleted {
            XCTAssertNil(mac.local.record(for: key), "\(key.id) he deleted stays off his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) leaves the zone")
            XCTAssertNil(partner.device.local.record(for: key), "\(key.id) leaves her Mac")
        }
    }

    /// He deletes his words on her photo while his Mac catches up, and the
    /// app is started again before she takes the photo out. What was
    /// deleted here is kept on disk until the catch-up is done: the delete
    /// still goes out.
    func testHisWordsDeletedBeforeARelaunchLeaveTheZoneWhenHerPhotoLeavesAfter() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let deleted: [SyncRecordKey] = Array(herPhotosWords.dropFirst())
        for key in deleted { mac.local.remove(key) }
        try reconciles(mac)
        try mac.coordinator.flush()
        XCTAssertEqual(mac.coordinator.state.loadDeletedHereSinceRestore(), Set(deleted))

        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        again.local.deletesAlongAsTheAppDoes = true
        again.local.keepsOwnMemoriesWithoutPhoto = true
        XCTAssertTrue(again.coordinator.state.isCatchingUpAfterRestore)
        try herPhotoLeavesHisMacWhileItCatchesUp(again, partner: partner.device)
        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        for key in deleted {
            XCTAssertNil(again.local.record(for: key), "\(key.id) he deleted stays off his Mac")
            XCTAssertFalse(zoneHas(key.type, key.id), "\(key.id) leaves the zone")
            XCTAssertNil(partner.device.local.record(for: key), "\(key.id) leaves her Mac")
        }
        XCTAssertTrue(again.coordinator.pending.isEmpty)
        // The app saves the sync state after every pass.
        try again.coordinator.flush()
        let left: [String] = try contents(of: again.folder)
        XCTAssertFalse(left.contains("deleted-here.json") || left.contains("taken-out.json"), "nothing of the restore is left")
    }

    /// The same on her Mac: while it catches up after her restore, she
    /// deletes her words on his photo; he takes the photo out of the share
    /// and puts it back. Her words stay deleted, and leave the zone; his
    /// words on the photo, which left her Mac with it, come back.
    func testHerWordsDeletedBeforeHisPhotoLeftAndCameBackStayDeleted() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records
        write(owner.device, "his-after", on: "m2", "his words after her backup", at: 20)
        try ownerSyncs(owner.device)
        let herWords = SyncRecordKey(.memory, "her-before")
        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        mac.local.deletesAlongAsTheAppDoes = true
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: herWords) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(herWords))
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        mac.local.remove(herWords)
        try reconciles(mac)
        mac.driver.send()
        XCTAssertTrue(zoneHas(.memory, "her-before"), "nothing leaves the zone while catching up")

        // He moves his photo to a trip he does not share, and back.
        owner.device.local.write(SyncFixtures.trip("t2", name: "A trip of his"))
        try move(owner.device, "m1", to: "t2", at: 1_100)
        try ownerSyncs(owner.device)
        XCTAssertFalse(zoneHas(.mediaItem, "m1"))
        XCTAssertTrue(zoneHas(.memory, "her-before"), "her words wait in the zone for his photo")
        write(owner.device, "his-later", on: "m2", "his words after he took his photo out", at: 1_150)
        try ownerSyncs(owner.device)
        fetch(mac, until: { photo(mac, "m1") == nil })
        XCTAssertNil(mac.text(of: "his-first"), "his words left her Mac with his photo")
        XCTAssertFalse(mac.coordinator.zoneIsComplete, "still catching up")
        try reconciles(mac)
        mac.driver.send()

        try move(owner.device, "m1", to: "t1", at: 1_200)
        try ownerSyncs(owner.device)
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try ownerSyncs(owner.device)

        XCTAssertNotNil(photo(mac, "m1"), "his photo is back on her Mac")
        XCTAssertEqual(mac.text(of: "his-first"), "his first words", "with his words")
        XCTAssertNil(mac.text(of: "her-before"), "her words she deleted stay off her Mac")
        XCTAssertFalse(zoneHas(.memory, "her-before"), "and leave the zone")
        // Her deletion came after his photo was out and back in: his Mac cannot
        // tell it from her Mac clearing up after the photo, and keeps them.
        XCTAssertNotNil(owner.device.text(of: "her-before"))
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// He deletes his words on her photo after the zone brought them but
    /// before it brought the photo (she changed it after his backup, so it
    /// comes later): the photo is here from the backup, so the delete
    /// counts as made while it was here. She then takes the photo out of
    /// the share and leaves it out: his words still leave the zone and her
    /// Mac.
    func testHisWordsDeletedBeforeHerPhotoCameLeaveTheZoneWhenSheTakesItOut() throws {
        let (owner, partner) = try shareThenBackUp()
        partner.device.local.write(SyncFixtures.trip("her-trip", name: "A trip of hers"))
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        write(partner.device, "her-on-h1", on: "h1", "her words on her photo", at: 60)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        write(owner.device, "his-on-h1", on: "h1", "his words on her photo", at: 70)
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        var touched: SyncRecord = try XCTUnwrap(photo(partner.device, "h1"))
        touched["updatedAt"] = .date(SyncFixtures.at(75))
        touched["localDayKey"] = .string("2023-11-15")
        partner.device.edit(touched)
        try partnerSyncs(partner.device)

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        mac.local.deletesAlongAsTheAppDoes = true
        mac.local.keepsOwnMemoriesWithoutPhoto = true
        try reconciles(mac)
        let hisWords = SyncRecordKey(.memory, "his-on-h1")
        mac.driver.fetch(limit: try position(of: hisWords) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(hisWords))
        XCTAssertFalse(mac.coordinator.isInZone(SyncRecordKey(.mediaItem, "h1")), "the zone has not shown her photo yet")
        XCTAssertNotNil(photo(mac, "h1"), "it is here from the backup")
        mac.local.remove(hisWords)
        try reconciles(mac)
        mac.driver.send()
        try mac.coordinator.flush()
        XCTAssertEqual(mac.coordinator.state.loadDeletedHereSinceRestore(), [hisWords])

        try move(partner.device, "h1", to: "her-trip", at: 1_100)
        try partnerSyncs(partner.device)
        XCTAssertTrue(zoneHas(.memory, "his-on-h1"), "his words wait in the zone")
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(photo(mac, "h1"), "her photo leaves his Mac")
        XCTAssertNil(mac.text(of: "his-on-h1"), "his words stay off it")
        XCTAssertFalse(zoneHas(.memory, "his-on-h1"), "and leave the zone")
        XCTAssertNil(partner.device.text(of: "his-on-h1"), "and her Mac")
        XCTAssertEqual(partner.device.text(of: "her-on-h1"), "her words on her photo", "her words stay with her photo")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// While catching up he deletes her photo on his Mac, which only lets it
    /// go here (the app deletes the memories on it with it), as when he
    /// deletes it while sharing. Nothing of it leaves the zone: her photo,
    /// her words and his on it stay there and on her Mac.
    func testHerPhotoHeDeletesWhileCatchingUpOnlyLeavesHisMac() throws {
        let (_, partner, mac) = try herPhotoWithWordsThenHisRestore()
        let gone: [SyncRecordKey] = [SyncRecordKey(.mediaItem, "h1")] + herPhotosWords
        for key in gone { mac.local.remove(key) }
        try reconciles(mac)
        mac.driver.send()
        try ownerSyncs(mac)
        try ownerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(photo(mac, "h1"), "her photo stays off his Mac")
        XCTAssertNil(mac.text(of: "his-on-h1"))
        for key in gone {
            XCTAssertTrue(zoneHas(key.type, key.id), "\(key.id) stays in the zone")
            XCTAssertNotNil(partner.device.local.record(for: key), "\(key.id) stays on her Mac")
        }
        XCTAssertEqual(partner.device.text(of: "his-on-h1"), "his words on her photo")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// He takes a tag off while catching up, puts it back, and his Mac quits
    /// before its next pass. At the next launch the whole zone comes before
    /// the first pass, which ends the catch-up: the tag is here again, so it
    /// stays, in the zone and on her Mac.
    func testATagHeTakesOffAndPutsBackJustBeforeHisMacQuitsStays() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        mac.local.remove(key)
        try reconciles(mac)
        try mac.coordinator.flush()
        XCTAssertEqual(mac.coordinator.state.loadDeletedHereSinceRestore(), [key])

        mac.local.write(stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg"), at: 1_100))
        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try ownerSyncs(again)
        try partnerSyncs(partner.device)

        XCTAssertNotNil(again.local.record(for: key), "the tag he put back stays on his Mac")
        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"), "and in the zone")
        XCTAssertNotNil(partner.device.local.record(for: key), "and on her Mac")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    /// On her Mac, while it catches up after her restore, his trip goes (she
    /// merges it away). His trips stay in the zone her Mac syncs: it is not
    /// deleted there, and it comes back to her Mac.
    func testHisTripSheDeletesWhileCatchingUpStaysInTheZone() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = partner.device.local.records
        write(owner.device, "his-after", on: "m2", "his words after her backup", at: 20)
        try ownerSyncs(owner.device)
        let trip = SyncRecordKey(.trip, "t1")
        let mac: SimulatedDevice = try restored(partner.device, root: partner.root, backup: backup, role: .participant)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: trip) + 1)
        XCTAssertTrue(mac.coordinator.isInZone(trip))
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        mac.local.remove(trip)
        try reconciles(mac)
        mac.driver.send()
        try partnerSyncs(mac)
        try partnerSyncs(mac)
        XCTAssertFalse(mac.coordinator.state.isCatchingUpAfterRestore)
        try ownerSyncs(owner.device)

        XCTAssertTrue(zoneHas(.trip, "t1"), "his trip stays in the zone")
        XCTAssertNotNil(owner.device.local.record(for: trip), "and on his Mac")
        XCTAssertNotNil(mac.local.record(for: trip), "and comes back to her Mac")
        XCTAssertEqual(mac.text(of: "his-after"), "his words after her backup")
        XCTAssertTrue(mac.coordinator.pending.isEmpty)
    }

    /// What came back from the zone is saved once the library holds it. His
    /// Mac quits after the tag she put back came, before the library was
    /// saved: it comes again, and stays.
    func testATagSheTakesOffAndPutsBackStaysWhenHisMacQuitsBeforeTheLibraryIsSaved() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        try mac.coordinator.saveWhatTheZoneTookOut()
        try mac.coordinator.flush()

        partner.device.local.remove(key)
        try partnerSyncs(partner.device)
        write(partner.device, "her-later", on: "m2", "her words after she took the tag off", at: 1_150)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.local.record(for: key) == nil })
        try mac.coordinator.saveWhatTheZoneTookOut()
        let library: [SyncRecord] = Array(mac.local.records.values)
        try mac.coordinator.flush()

        partner.device.edit(stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg"), at: 1_200))
        try partnerSyncs(partner.device)
        write(partner.device, "her-latest", on: "m2", "her words after she put the tag back", at: 1_250)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.local.record(for: key) != nil })
        try mac.coordinator.saveWhatTheZoneTookOut()
        let again: SimulatedDevice = try relaunched(mac, records: library)
        XCTAssertNil(again.local.record(for: key))

        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"), "the tag she put back stays in the zone")
        XCTAssertNotNil(again.local.record(for: key), "and comes to his Mac")
        XCTAssertNotNil(partner.device.local.record(for: key), "and stays on hers")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    /// The same when the fetch that brings the tag back also takes out
    /// another (she took it off m2): what the zone took out is saved before
    /// the library, and still holds the tag that came back until the
    /// library does.
    func testATagSheTakesOffAndPutsBackStaysWhenHisMacQuitsAsAnotherLeaves() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let other = SyncRecordKey(.mediaTag, "m2:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg"),
            SyncFixtures.mediaTag(media: "m2", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: max(try position(of: key), try position(of: other)) + 1)
        try mac.coordinator.saveWhatTheZoneTookOut()
        try mac.coordinator.flush()

        partner.device.local.remove(key)
        try partnerSyncs(partner.device)
        write(partner.device, "her-later", on: "m2", "her words after she took the tag off", at: 1_150)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.local.record(for: key) == nil })
        try mac.coordinator.saveWhatTheZoneTookOut()
        let library: [SyncRecord] = Array(mac.local.records.values)
        try mac.coordinator.flush()

        partner.device.edit(stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg"), at: 1_200))
        partner.device.local.remove(other)
        try partnerSyncs(partner.device)
        XCTAssertFalse(zoneHas(.mediaTag, "m2:tg"))
        write(partner.device, "her-latest", on: "m2", "her words after she moved the tag", at: 1_250)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.local.record(for: key) != nil && mac.local.record(for: other) == nil })
        XCTAssertFalse(mac.coordinator.zoneIsComplete, "still catching up")
        try mac.coordinator.saveWhatTheZoneTookOut()
        let again: SimulatedDevice = try relaunched(mac, records: library)
        XCTAssertNil(again.local.record(for: key))

        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"), "the tag she put back stays in the zone")
        XCTAssertNotNil(again.local.record(for: key), "and comes to his Mac")
        XCTAssertNotNil(partner.device.local.record(for: key), "and stays on hers")
        XCTAssertNil(again.local.record(for: other), "the one she took off stays off his Mac")
        XCTAssertFalse(zoneHas(.mediaTag, "m2:tg"))
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    /// His Mac quits after the tag she put back came and the library was
    /// saved, before the rest of the sync state. At the next launch the zone
    /// shows the tag again while it is here, so it counts as back: he takes
    /// it off, and it stays off.
    func testATagHeTakesOffAfterItCameBackStaysOffWhenHisMacQuitBeforeTheRestWasSaved() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        try tagGoesAndComesBack(key, on: mac, partner: partner.device)
        try mac.coordinator.saveWhatTheZoneTookOut()
        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        XCTAssertTrue(again.coordinator.state.loadTakenOutSinceRestore().contains(key), "that it came back was not saved")
        fetch(again, until: { again.coordinator.isInZone(key) })
        XCTAssertFalse(again.coordinator.zoneIsComplete, "still catching up")

        again.local.remove(key)
        try reconciles(again)
        again.driver.send()
        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertNil(again.local.record(for: key), "the tag he took off stays off his Mac")
        XCTAssertFalse(zoneHas(.mediaTag, "m1:tg"), "and leaves the zone")
        XCTAssertNil(partner.device.local.record(for: key), "and her Mac")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    /// After a fetch the app saves what the zone took out, then the library,
    /// then the rest of the sync state. His Mac quits after the library: it
    /// still knows the tag was taken off by the zone, not by him, and once
    /// she puts it back it stays.
    func testATagSheTakesOffAndPutsBackStaysWhenHisMacQuitsBeforeTheRestIsSaved() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        try mac.coordinator.saveWhatTheZoneTookOut()
        try mac.coordinator.flush()

        partner.device.local.remove(key)
        try partnerSyncs(partner.device)
        write(partner.device, "her-later", on: "m2", "her words after she took the tag off", at: 1_150)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.local.record(for: key) == nil })
        try mac.coordinator.saveWhatTheZoneTookOut()
        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        XCTAssertNotNil(again.coordinator.state.baseEntry(for: key), "the server versions were not saved")

        partner.device.edit(stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg"), at: 1_200))
        try partnerSyncs(partner.device)
        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"), "the tag she put back stays in the zone")
        XCTAssertNotNil(again.local.record(for: key), "and comes to his Mac")
        XCTAssertNotNil(partner.device.local.record(for: key), "and stays on hers")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    /// The same when she takes the tag off and puts it back twice, and his
    /// Mac quits just after it went the second time: that it is not back any
    /// more is saved before the library too.
    func testATagSheTakesOffAndPutsBackTwiceStaysWhenHisMacQuitsInBetween() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        try tagGoesAndComesBack(key, on: mac, partner: partner.device)
        try mac.coordinator.saveWhatTheZoneTookOut()
        try mac.coordinator.flush()

        partner.device.local.remove(key)
        try partnerSyncs(partner.device)
        write(partner.device, "her-third", on: "m2", "her words after she took the tag off again", at: 1_350)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.local.record(for: key) == nil })
        try mac.coordinator.saveWhatTheZoneTookOut()
        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))

        partner.device.edit(stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg"), at: 1_400))
        try partnerSyncs(partner.device)
        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        try partnerSyncs(partner.device)

        XCTAssertTrue(zoneHas(.mediaTag, "m1:tg"), "the tag she put back stays in the zone")
        XCTAssertNotNil(again.local.record(for: key), "and comes to his Mac")
        XCTAssertNotNil(partner.device.local.record(for: key), "and stays on hers")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
    }

    /// What the zone took out is saved before the server versions that no
    /// longer hold it: when it cannot be saved, neither are they.
    func testWhatTheZoneTookOutIsSavedBeforeTheServerVersions() throws {
        let key = SyncRecordKey(.mediaTag, "m1:tg")
        let (owner, partner) = try shareThenBackUp(ownerRecords: [
            SyncFixtures.tag("tg", name: "Synthetic tag"),
            SyncFixtures.mediaTag(media: "m1", tag: "tg")
        ])
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        try reconciles(mac)
        mac.driver.fetch(limit: try position(of: key) + 1)
        try mac.coordinator.flush()

        partner.device.local.remove(key)
        try partnerSyncs(partner.device)
        write(partner.device, "her-later", on: "m2", "her words after she took the tag off", at: 1_150)
        try partnerSyncs(partner.device)
        fetch(mac, until: { mac.local.record(for: key) == nil })
        // A folder where the file goes: it cannot be written.
        let blocked: URL = mac.folder.appendingPathComponent("taken-out.json").appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        XCTAssertThrowsError(try mac.coordinator.flush())

        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        XCTAssertNotNil(again.coordinator.state.baseEntry(for: key), "the tag's server version is still on disk")
    }

    /// He changes his words on her photo on his other Mac, and she writes
    /// once more after that; this Mac fetches until his words are here,
    /// still catching up.
    private func hisWordsChangeOnHisOtherMac(_ mac: SimulatedDevice, partner: SimulatedDevice) throws {
        let hisWords = SyncRecordKey(.memory, "his-on-h1")
        let otherMac = try SimulatedDevice(account: SyncFixtures.ownerAccount, partner: SyncFixtures.partnerAccount, server: server, database: .privateDatabase)
        try ownerSyncs(otherMac)
        var edited: SyncRecord = try XCTUnwrap(otherMac.local.record(for: hisWords))
        edited["text"] = .string("his words on her photo, changed on his other Mac")
        edited["updatedAt"] = .date(SyncFixtures.at(1_250))
        otherMac.edit(edited)
        try ownerSyncs(otherMac)
        write(partner, "her-meanwhile", on: "m2", "her words while his words changed", at: 1_260)
        try partnerSyncs(partner)
        fetch(mac, until: { mac.text(of: "his-on-h1") == "his words on her photo, changed on his other Mac" })
        XCTAssertFalse(mac.coordinator.zoneIsComplete, "still catching up")
    }

    /// She takes the tag off and puts it back; his Mac fetches until it has
    /// it again, still catching up. After the first fetch it saves as the
    /// app does after each one.
    private func tagGoesAndComesBack(_ key: SyncRecordKey, on mac: SimulatedDevice, partner: SimulatedDevice) throws {
        partner.local.remove(key)
        try partnerSyncs(partner)
        XCTAssertFalse(zoneHas(key.type, key.id))
        write(partner, "her-later", on: "m2", "her words after she took the tag off", at: 1_150)
        try partnerSyncs(partner)
        fetch(mac, until: { mac.local.record(for: key) == nil })
        try mac.coordinator.saveWhatTheZoneTookOut()
        try mac.coordinator.flush()
        try reconciles(mac)
        mac.driver.send()

        partner.edit(stamped(SyncFixtures.mediaTag(media: "m1", tag: "tg"), at: 1_200))
        try partnerSyncs(partner)
        XCTAssertTrue(zoneHas(key.type, key.id))
        write(partner, "her-latest", on: "m2", "her words after she put the tag back", at: 1_250)
        try partnerSyncs(partner)
        fetch(mac, until: { mac.local.record(for: key) != nil })
        XCTAssertFalse(mac.coordinator.zoneIsComplete, "still catching up")
    }

    /// Her photo h1 in the shared trip, her words and his on it (his with an
    /// earlier version, and with `withHisComment` his comment on hers), all
    /// in his backup; she writes once more after it. Then his restore, and
    /// his Mac fetches as far as the words on h1. His Mac deletes a photo's
    /// memories (and their earlier versions) with it, as the app does.
    private func herPhotoWithWordsThenHisRestore(withHisComment: Bool = false) throws -> (owner: (device: SimulatedDevice, root: URL), partner: (device: SimulatedDevice, root: URL), mac: SimulatedDevice) {
        let (owner, partner) = try shareThenBackUp()
        partner.device.local.write(SyncFixtures.trip("her-trip", name: "A trip of hers"))
        partner.device.edit(SyncFixtures.media("h1", trip: "t1"))
        try partnerSyncs(partner.device)
        write(partner.device, "her-on-h1", on: "h1", "her words on her photo", at: 60)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        write(owner.device, "his-on-h1", on: "h1", "his words on her photo", at: 70)
        owner.device.edit(SyncRecord(type: .memoryRevision, id: "his-on-h1-v1", fields: [
            "memoryID": .reference("his-on-h1"),
            "text": .string("his first try at words on her photo"),
            "editedBy": .string(SyncAccountMap.localAlias),
            "editedAt": .date(SyncFixtures.at(70)),
            "baseRevision": .int(1)
        ]))
        var words: [SyncRecordKey] = herPhotosWords
        if withHisComment {
            owner.device.edit(SyncFixtures.comment("his-c", memory: "her-on-h1", text: "his comment on her words", at: 72))
            words.append(SyncRecordKey(.comment, "his-c"))
        }
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        write(partner.device, "her-after", on: "m2", "her words after his backup", at: 80)
        try partnerSyncs(partner.device)

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        mac.local.deletesAlongAsTheAppDoes = true
        mac.local.keepsOwnMemoriesWithoutPhoto = true
        try reconciles(mac)
        mac.driver.fetch(limit: try words.map { try position(of: $0) }.max()! + 1)
        for key in [SyncRecordKey(.mediaItem, "h1")] + words { XCTAssertTrue(mac.coordinator.isInZone(key), key.id) }
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        return (owner, partner, mac)
    }

    private let herPhotosWords: [SyncRecordKey] = [
        SyncRecordKey(.memory, "her-on-h1"), SyncRecordKey(.memory, "his-on-h1"), SyncRecordKey(.memoryRevision, "his-on-h1-v1")
    ]

    /// She moves h1 to a trip of her own and writes elsewhere; his Mac,
    /// still catching up, fetches until h1 has left it, and the app deletes
    /// her memories on it with it. His own stay, without the photo.
    private func herPhotoLeavesHisMacWhileItCatchesUp(_ mac: SimulatedDevice, partner: SimulatedDevice) throws {
        let his: [SyncRecordKey] = herPhotosWords.dropFirst().filter { mac.local.record(for: $0) != nil }
        try move(partner, "h1", to: "her-trip", at: 1_100)
        try partnerSyncs(partner)
        XCTAssertFalse(zoneHas(.mediaItem, "h1"))
        XCTAssertFalse(zoneHas(.memory, "her-on-h1"))
        XCTAssertTrue(zoneHas(.memory, "his-on-h1"), "his words wait in the zone for the photo")
        write(partner, "her-later", on: "m2", "her words after she took her photo out", at: 1_150)
        try partnerSyncs(partner)
        fetch(mac, until: { photo(mac, "h1") == nil })
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        XCTAssertNil(mac.local.record(for: herPhotosWords[0]), "her words left with the photo")
        for key in his { XCTAssertNotNil(mac.local.record(for: key), "\(key.id) is his") }
        try reconciles(mac)
        mac.driver.send()
    }

    /// Fetches one change at a time, until `done` or the zone is all here.
    private func fetch(_ device: SimulatedDevice, until done: () -> Bool) {
        for _ in 0..<50 where !done() && !device.coordinator.zoneIsComplete {
            device.driver.fetch(limit: 1)
        }
        XCTAssertTrue(done())
    }

    /// `record` made or changed at `seconds` (after the restore past 1,000).
    private func stamped(_ record: SyncRecord, at seconds: Double) -> SyncRecord {
        var copy: SyncRecord = record
        copy.fields[record.type.spec.stampField] = .date(SyncFixtures.at(seconds))
        return copy
    }

    private func rename(_ device: SimulatedDevice, _ trip: String, to name: String, at seconds: Double) throws {
        var renamed: SyncRecord = try XCTUnwrap(device.local.record(for: SyncRecordKey(.trip, trip)))
        renamed["name"] = .string(name)
        renamed["updatedAt"] = .date(SyncFixtures.at(seconds))
        device.edit(renamed)
    }

    /// Sets a trip's start or end to 500 s, at `seconds`.
    private func changeDate(_ device: SimulatedDevice, _ trip: String, _ field: String, at seconds: Double) throws {
        var changed: SyncRecord = try XCTUnwrap(device.local.record(for: SyncRecordKey(.trip, trip)))
        changed[field] = .date(SyncFixtures.at(500))
        changed["updatedAt"] = .date(SyncFixtures.at(seconds))
        device.edit(changed)
    }

    private func assertTrip(_ id: String, name: String, _ dateField: String, on devices: [SimulatedDevice], line: UInt = #line) throws {
        let zone: SyncRecord = try XCTUnwrap(server.record(type: .trip, recordName: SyncRecordName.make(type: .trip, id: id)), line: line)
        XCTAssertEqual(zone["name"], .string(name), "the zone keeps the other person's name", line: line)
        XCTAssertEqual(zone[dateField], .date(SyncFixtures.at(500)), "the change went out", line: line)
        for device in devices {
            let trip: SyncRecord? = device.local.record(for: SyncRecordKey(.trip, id))
            XCTAssertEqual(trip?["name"], .string(name), line: line)
            XCTAssertEqual(trip?[dateField], .date(SyncFixtures.at(500)), line: line)
        }
    }

    /// How many changes the zone sends before this record's latest one.
    private func position(of key: SyncRecordKey) throws -> Int {
        let changes: [InMemorySyncServer.Change] = try XCTUnwrap(server.changes(since: 0)).changes
        return try XCTUnwrap(changes.firstIndex { (change: InMemorySyncServer.Change) -> Bool in saves(change, key) })
    }

    private func contents(of folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    // MARK: Stopping partway

    /// His Mac quits while it is still fetching the zone after his restore:
    /// a photo of a trip he shared after the backup has come down, with the
    /// words on it, the trip itself has not. Started again, his Mac takes
    /// nothing out of the zone, and once the whole zone is here everything
    /// is in place on both Macs.
    func testTheOwnerQuitsHalfwayThroughCatchingUp() throws {
        let (owner, partner) = try shareThenBackUp()
        let backup: [SyncRecordKey: SyncRecord] = owner.device.local.records
        owner.device.local.write(SyncFixtures.trip("t9", name: "Shared after the backup"))
        owner.device.local.write(SyncFixtures.media("m9", trip: "t9"))
        ownerTrips = ["t1", "t9"]
        try ownerSyncs(owner.device)
        write(owner.device, "his-on-m9", on: "m9", "his words on a photo added after the backup", at: 100)
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        write(partner.device, "her-on-m9", on: "m9", "her words on it", at: 110)
        try partnerSyncs(partner.device)
        try ownerSyncs(owner.device)
        // The trip changes last, so a fetch can stop before it.
        var renamed: SyncRecord = try XCTUnwrap(owner.device.local.record(for: SyncRecordKey(.trip, "t9")))
        renamed["name"] = .string("Renamed after the backup")
        renamed["updatedAt"] = .date(SyncFixtures.at(120))
        owner.device.edit(renamed)
        try ownerSyncs(owner.device)
        try partnerSyncs(partner.device)
        XCTAssertEqual(partner.device.text(of: "his-on-m9"), "his words on a photo added after the backup")

        let mac: SimulatedDevice = try restored(owner.device, root: owner.root, backup: backup, role: .owner)
        let all: Int = try XCTUnwrap(server.changes(since: 0)).changes.count
        mac.driver.fetch(limit: all - 1)
        XCTAssertFalse(mac.coordinator.zoneIsComplete)
        XCTAssertNotNil(photo(mac, "m9"))
        XCTAssertNil(mac.local.record(for: SyncRecordKey(.trip, "t9")))
        try mac.coordinator.flush()

        // Started again: the launch pass runs before the fetch is done, and
        // the photo is outside every shared trip here for now.
        let again: SimulatedDevice = try relaunched(mac, records: Array(mac.local.records.values))
        XCTAssertTrue(again.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertFalse(again.coordinator.zoneIsComplete)
        try reconciles(again)
        let deletes: [SyncPendingChange] = again.coordinator.pending.nextBatch().filter { (change: SyncPendingChange) -> Bool in
            change.operation == .delete
        }
        XCTAssertEqual(deletes, [], "nothing leaves the zone while catching up")
        again.driver.send()
        XCTAssertTrue(zoneHas(.mediaItem, "m9"))
        XCTAssertTrue(zoneHas(.memory, "his-on-m9"))
        XCTAssertTrue(zoneHas(.memory, "her-on-m9"))

        try ownerSyncs(again)
        try ownerSyncs(again)
        XCTAssertFalse(again.coordinator.state.isCatchingUpAfterRestore)
        XCTAssertEqual(again.local.record(for: SyncRecordKey(.trip, "t9"))?["name"], .string("Renamed after the backup"))
        XCTAssertEqual(again.text(of: "her-on-m9"), "her words on it")
        XCTAssertTrue(again.coordinator.pending.isEmpty)
        try partnerSyncs(partner.device)
        XCTAssertNotNil(photo(partner.device, "m9"))
        XCTAssertEqual(partner.device.text(of: "his-on-m9"), "his words on a photo added after the backup")
        XCTAssertEqual(partner.device.text(of: "her-on-m9"), "her words on it")
    }
}

/// A file manager that cannot list one folder, or cannot remove files with
/// one name, as a disk that refuses partway.
private final class FailingFileManager: FileManager, @unchecked Sendable {
    private let unlistable: URL?
    private let unremovable: String?

    init(cannotList folder: URL? = nil, cannotRemove name: String? = nil) {
        unlistable = folder?.standardizedFileURL
        unremovable = name
        super.init()
    }

    override func contentsOfDirectory(atPath path: String) throws -> [String] {
        if URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL == unlistable { throw CocoaError(.fileReadNoPermission) }
        return try super.contentsOfDirectory(atPath: path)
    }

    override func removeItem(at url: URL) throws {
        if url.lastPathComponent == unremovable { throw CocoaError(.fileWriteNoPermission) }
        try super.removeItem(at: url)
    }
}
