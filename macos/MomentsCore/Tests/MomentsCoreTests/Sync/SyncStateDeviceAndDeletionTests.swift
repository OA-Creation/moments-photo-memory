import Foundation
import XCTest
@testable import MomentsCore

/// Device identity location in the sync root and the pending zone-deletion
/// marker in ``SyncStateStore``. All data is synthetic and lives in a
/// temporary directory.
final class SyncStateDeviceAndDeletionTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = SyncFixtures.temporaryFolder()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testDeviceIdentityFileSitsInSyncRootBesideAccountFolders() {
        let idFile: URL = SyncStateStore.deviceIdentityFile(root: root)
        let account: URL = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)

        XCTAssertEqual(idFile.lastPathComponent, "device-id")
        XCTAssertEqual(idFile.deletingLastPathComponent().standardizedFileURL, root.standardizedFileURL)
        XCTAssertEqual(
            idFile.deletingLastPathComponent().standardizedFileURL,
            account.deletingLastPathComponent().standardizedFileURL
        )
    }

    /// Settings saved by 1.2.0 have no list of who joined.
    func testSettingsWithoutTheJoinedListStillOpen() throws {
        let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount))
        var settings = SyncStateStore.Settings(
            scope: .selectedTrips(["synthetic-trip"]), partnerAccountID: SyncFixtures.partnerAccount, role: .owner
        )
        settings.joinedParticipantIDs = ["synthetic-participant"]
        try store.saveSettings(settings)
        XCTAssertEqual(store.loadSettings(), settings)

        let file = store.folder.appending(path: "settings.json")
        var saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertNotNil(saved.removeValue(forKey: "joinedParticipantIDs"))
        try JSONSerialization.data(withJSONObject: saved).write(to: file)

        settings.joinedParticipantIDs = nil
        XCTAssertEqual(store.loadSettings(), settings)
    }

    /// The removal still to be done outlives a relaunch, and settings from
    /// before it was kept have none.
    func testReceivedStaysIsKeptAndOlderSettingsHaveNone() throws {
        let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount))
        try store.saveSettings(SyncStateStore.Settings(receivedStays: true))
        XCTAssertEqual(store.loadSettings().receivedStays, true)
        try store.saveSettings(SyncStateStore.Settings())
        XCTAssertNil(store.loadSettings().receivedStays)
    }

    func testForgetProgressAfterRestoreLeavesDeviceIdentityUntouched() throws {
        let idFile: URL = SyncStateStore.deviceIdentityFile(root: root)
        let deviceID: String = try SyncDeviceIdentity.load(file: idFile)

        let account: URL = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
        let settings = SyncStateStore.Settings(
            scope: .selectedTrips(["synthetic-trip"]),
            partnerAccountID: SyncFixtures.partnerAccount,
            role: .owner
        )
        try SyncStateStore(folder: account).saveSettings(settings)
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let engineState = try SyncStateStore(folder: engineFolder)
        try engineState.saveEngineState(Data("synthetic-state".utf8), for: .privateDatabase)
        let registry = SyncDeviceRegistry(
            file: engineState.deviceListFile,
            deviceID: deviceID,
            platform: "macOS",
            appVersion: "0.11.0 (1)"
        )
        registry.fetchFromStartCompleted()
        try registry.flush()

        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(100))

        XCTAssertTrue(FileManager.default.fileExists(atPath: idFile.path))
        XCTAssertEqual(try SyncDeviceIdentity.load(file: idFile), deviceID)
        XCTAssertEqual(SyncStateStore.sharingOnThisMac(root: root).ownerTripIDs, ["synthetic-trip"])
        let reopened = try SyncStateStore(folder: engineFolder)
        XCTAssertNil(reopened.engineState(for: .privateDatabase))
        XCTAssertTrue(reopened.isCatchingUpAfterRestore)
    }

    func testZonePendingDeletionPersistsAcrossReopenAndClears() throws {
        let folder: URL = root.appendingPathComponent("owner", isDirectory: true)
        let store = try SyncStateStore(folder: folder)
        XCTAssertFalse(store.isZonePendingDeletion)

        try store.setZonePendingDeletion(true)
        XCTAssertTrue(store.isZonePendingDeletion)

        let reopened = try SyncStateStore(folder: folder)
        XCTAssertTrue(reopened.isZonePendingDeletion)

        try reopened.setZonePendingDeletion(false)
        XCTAssertFalse(reopened.isZonePendingDeletion)
        XCTAssertFalse(try SyncStateStore(folder: folder).isZonePendingDeletion)
    }

    func testResetClearsZonePendingDeletion() throws {
        let folder: URL = root.appendingPathComponent("owner", isDirectory: true)
        let store = try SyncStateStore(folder: folder)
        try store.setZonePendingDeletion(true)
        XCTAssertTrue(store.isZonePendingDeletion)

        try store.reset()
        XCTAssertFalse(store.isZonePendingDeletion)
    }
}
