import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Release S1 part 2b: device ID persistence and fault tolerance, excluding
/// the device ID from backups and preserving it on restore, not recreating a
/// deleted zone after a lost delete response, and the debug sharing-lab
/// newer-format command. Uses temporary folders and synthetic data only.
@MainActor
final class SyncReleaseFormatTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var container: ModelContainer?
    private let origin = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-sync-release-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suiteName = "moments-sync-release-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        container = nil
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Device ID

    func testDeviceIDIsCreatedOnceInSyncRootAndReused() throws {
        let root: URL = folder.appending(path: "Sync", directoryHint: .isDirectory)
        let first: String = SharingController.loadDeviceID(root: root)
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(SharingController.loadDeviceID(root: root), first)

        let file: URL = SyncStateStore.deviceIdentityFile(root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let values: URLResourceValues = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testCorruptDeviceIDFileIsRegeneratedAndLoggedWithoutFailing() throws {
        let root: URL = folder.appending(path: "Sync", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file: URL = SyncStateStore.deviceIdentityFile(root: root)
        try Data("not-a-valid-uuid".utf8).write(to: file)

        let regenerated: String = SharingController.loadDeviceID(root: root)
        XCTAssertNotNil(UUID(uuidString: regenerated))
        XCTAssertEqual(SharingController.loadDeviceID(root: root), regenerated, "the new ID is saved for later launches")
        XCTAssertTrue(
            MomentsLog.journal.recent.contains { $0.line.contains("device-id-regenerated") },
            "regenerating a corrupt device ID file should be logged"
        )
    }

    func testUnreadableDeviceIDFileGeneratesIDAndLogsWithoutFailing() throws {
        let root: URL = folder.appending(path: "Sync", directoryHint: .isDirectory)
        let file: URL = SyncStateStore.deviceIdentityFile(root: root)
        // A directory at the file's path cannot be read as a file on any user account.
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)

        let generated: String = SharingController.loadDeviceID(root: root)
        XCTAssertNotNil(UUID(uuidString: generated))
        XCTAssertTrue(
            MomentsLog.journal.recent.contains { $0.line.contains("device-id-unreadable") },
            "an unreadable device ID file should be logged"
        )
    }

    // MARK: Backup exclusion and restore preservation

    func testBackupExcludesDeviceIDAndRestorePreservesThisMacsDeviceID() throws {
        let location = LibraryLocation(
            storeURL: folder.appending(path: "Moments.store"),
            correctionLogURL: folder.appending(path: "trip-corrections.jsonl")
        )
        let storeContainer: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        storeContainer.mainContext.insert(MediaItem(id: "synthetic-device-backup-item"))
        try storeContainer.mainContext.save()

        let originalID: String = SharingController.loadDeviceID(root: location.syncStateFolder)
        let account: URL = SyncStateStore.accountFolder(root: location.syncStateFolder, accountID: "_synthetic-owner")
        try SyncStateStore(folder: account).saveSettings(
            SyncStateStore.Settings(scope: .selectedTrips(["synthetic-trip"]), partnerAccountID: "_synthetic-partner", role: .owner)
        )
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let state = try SyncStateStore(folder: engineFolder)
        try state.saveEngineState(Data("synthetic-engine-state".utf8), for: .privateDatabase)
        let registry = SyncDeviceRegistry(file: state.deviceListFile, deviceID: originalID, appVersion: "0.11.0 (1)")
        registry.fetchFromStartCompleted()
        try registry.flush()

        let backup: URL = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: origin)
        // Nothing in Sync/ (nor device-id anywhere) may enter the backup.
        var backupNames: [String] = []
        if let walker = FileManager.default.enumerator(at: backup, includingPropertiesForKeys: nil) {
            for case let entry as URL in walker {
                backupNames.append(entry.lastPathComponent)
            }
        }
        XCTAssertFalse(backupNames.contains("Sync"), "Sync folder must not enter backups")
        XCTAssertFalse(backupNames.contains("device-id"), "device-id must not enter backups")

        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let notice = try XCTUnwrap(
            LibraryBackup.performPendingRestore(location: location, defaults: defaults, now: origin.addingTimeInterval(3_600))
        )
        XCTAssertNil(notice.failure)
        XCTAssertEqual(
            SharingController.loadDeviceID(root: location.syncStateFolder),
            originalID,
            "restoring a backup must keep this Mac's own device ID"
        )

        // Restoring the same backup onto another Mac never gives it this Mac's ID.
        let otherFolder: URL = folder.appending(path: "other-mac", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let otherLocation = LibraryLocation(
            storeURL: otherFolder.appending(path: "Moments.store"),
            correctionLogURL: otherFolder.appending(path: "trip-corrections.jsonl")
        )
        try LibraryBackup.scheduleRestore(from: backup, location: otherLocation)
        let otherNotice = try XCTUnwrap(
            LibraryBackup.performPendingRestore(location: otherLocation, defaults: defaults, now: origin.addingTimeInterval(7_200))
        )
        XCTAssertNil(otherNotice.failure)
        let otherID: String = SharingController.loadDeviceID(root: otherLocation.syncStateFolder)
        XCTAssertNotEqual(otherID, originalID, "another Mac restored from the backup gets its own device ID")
    }

    // MARK: Zone deletion pending (lost delete response)

    func testStopSharingWithLostDeleteResponseDoesNotRecreateZoneOnReopen() throws {
        let root: URL = folder.appending(path: "Sync", directoryHint: .isDirectory)
        let account: URL = SyncStateStore.accountFolder(root: root, accountID: "_synthetic-owner")
        let engineFolder: URL = SyncStateStore.engineFolder(accountFolder: account, role: .owner)
        let state = try SyncStateStore(folder: engineFolder)

        // Fresh share before any saved engine state: start() queues saveZone.
        XCTAssertTrue(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .privateDatabase,
                hasSavedEngineState: state.engineState(for: .privateDatabase) != nil,
                zonePendingDeletion: state.isZonePendingDeletion
            )
        )

        // Once engine state has been saved, start() does not queue saveZone.
        try state.saveEngineState(Data("saved-engine-state".utf8), for: .privateDatabase)
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .privateDatabase,
                hasSavedEngineState: state.engineState(for: .privateDatabase) != nil,
                zonePendingDeletion: state.isZonePendingDeletion
            )
        )

        // Stop sharing marks the zone pending deletion; delete response is lost
        // (mark stays on disk) and the app reopens.
        try state.setZonePendingDeletion(true)
        let reopened = try SyncStateStore(folder: engineFolder)
        XCTAssertTrue(reopened.isZonePendingDeletion)
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .privateDatabase,
                hasSavedEngineState: reopened.engineState(for: .privateDatabase) != nil,
                zonePendingDeletion: reopened.isZonePendingDeletion
            ),
            "reopening with saved engine state and a pending delete must not queue saveZone"
        )

        // Even if the engine had never saved its state before stopSharing ran,
        // the pending deletion mark still stops start() from recreating the zone.
        try reopened.clearEngineState(for: .privateDatabase)
        let reopenedWithoutState = try SyncStateStore(folder: engineFolder)
        XCTAssertNil(reopenedWithoutState.engineState(for: .privateDatabase))
        XCTAssertTrue(reopenedWithoutState.isZonePendingDeletion)
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .privateDatabase,
                hasSavedEngineState: false,
                zonePendingDeletion: reopenedWithoutState.isZonePendingDeletion
            ),
            "pending deletion must stop start() from queueing saveZone even without saved engine state"
        )

        // After delete succeeds and clears the mark, a brand-new share can queue saveZone again.
        try reopenedWithoutState.setZonePendingDeletion(false)
        let afterClear = try SyncStateStore(folder: engineFolder)
        XCTAssertFalse(afterClear.isZonePendingDeletion)
        XCTAssertTrue(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .privateDatabase,
                hasSavedEngineState: false,
                zonePendingDeletion: afterClear.isZonePendingDeletion
            )
        )

        // Partner (shared database) never queues saveZone.
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(
                scope: .sharedDatabase,
                hasSavedEngineState: false,
                zonePendingDeletion: false
            )
        )
    }

    // MARK: Sharing lab newer-format hook

    #if DEBUG
    func testPretendNewerFormatRequiresDevelopmentEnvironmentAndSyncingMac() async throws {
        let modelContainer: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = modelContainer

        func makeRemote(environment: String) -> SharingLabRemote {
            SharingLabRemote(
                mailbox: SharingLabMailbox(folder: folder.appending(path: "mailbox-\(environment)")),
                sharing: SharingController(),
                container: modelContainer,
                originals: folder.appending(path: "originals-\(environment)"),
                previews: SharedPreviewFiles(folder: folder.appending(path: "previews-\(environment)")),
                environment: { () -> String in environment }
            )
        }

        for environment in ["none", "production"] {
            let remote: SharingLabRemote = makeRemote(environment: environment)
            do {
                _ = try await remote.perform(SharingLabCommand(id: "1", op: "pretendNewerFormat", args: [:]))
                XCTFail("pretendNewerFormat should be refused in \(environment)")
            } catch let error as SharingLabError {
                guard case .refused(let why) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(why.contains(environment), why)
            }
        }

        let devRemote: SharingLabRemote = makeRemote(environment: "development")
        let status: [String: SharingLabValue] = try await devRemote.perform(SharingLabCommand(id: "2", op: "ping", args: [:]))
        guard case .object(let sync)? = status["sync"] else { return XCTFail("no sync object in \(status)") }
        XCTAssertEqual(sync["needsUpdate"], .bool(false))

        let cases: [(args: [String: String], expected: String)] = [
            ([:], "not syncing"),
            (["format": "2"], "not syncing"),
            (["format": "0"], "integer"),
            (["format": "abc"], "integer"),
        ]
        for item in cases {
            do {
                _ = try await devRemote.perform(SharingLabCommand(id: "3", op: "pretendNewerFormat", args: item.args))
                XCTFail("pretendNewerFormat \(item.args) should be refused")
            } catch let error as SharingLabError {
                guard case .refused(let why) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(why.contains(item.expected), why)
            }
        }
    }

    func testUnknownFieldCommandsRequireDevelopmentValidFieldAndSyncingMac() async throws {
        let modelContainer: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = modelContainer

        func makeRemote(environment: String) -> SharingLabRemote {
            SharingLabRemote(
                mailbox: SharingLabMailbox(folder: folder.appending(path: "mailbox-uf-\(environment)")),
                sharing: SharingController(),
                container: modelContainer,
                originals: folder.appending(path: "originals-uf-\(environment)"),
                previews: SharedPreviewFiles(folder: folder.appending(path: "previews-uf-\(environment)")),
                environment: { () -> String in environment }
            )
        }

        for environment in ["none", "production"] {
            let remote: SharingLabRemote = makeRemote(environment: environment)
            for (op, args) in [
                ("stampUnknownField", ["trip": "lab-trip-1", "field": "labUnknownField", "value": "v1"]),
                ("readUnknownField", ["trip": "lab-trip-1", "field": "labUnknownField"]),
            ] {
                do {
                    _ = try await remote.perform(SharingLabCommand(id: "1", op: op, args: args))
                    XCTFail("\(op) should be refused in \(environment)")
                } catch let error as SharingLabError {
                    guard case .refused(let why) = error else { return XCTFail("\(op): \(error)") }
                    XCTAssertTrue(why.contains(environment), why)
                }
            }
        }

        let devRemote: SharingLabRemote = makeRemote(environment: "development")
        let refusedCases: [(op: String, args: [String: String], expected: String)] = [
            ("stampUnknownField", ["trip": "lab-trip-1", "field": "", "value": "v1"], "CloudKit identifier"),
            ("stampUnknownField", ["trip": "lab-trip-1", "field": "___etag", "value": "v1"], "CloudKit identifier"),
            ("stampUnknownField", ["trip": "lab-trip-1", "field": "1bad", "value": "v1"], "CloudKit identifier"),
            ("stampUnknownField", ["trip": "lab-trip-1", "field": "overrideName", "value": "v1"], "already part of Trip"),
            ("stampUnknownField", ["trip": "lab-trip-1", "field": "mid", "value": "v1"], "already part of Trip"),
            ("stampUnknownField", ["trip": "lab-trip-1", "field": "fmt", "value": "v1"], "already part of Trip"),
            ("stampUnknownField", ["trip": "lab-trip-1", "value": "v1"], "not syncing"),
            ("readUnknownField", ["trip": "lab-trip-1", "field": "name"], "already part of Trip"),
            ("readUnknownField", ["trip": "lab-trip-1"], "not syncing"),
        ]
        for item in refusedCases {
            do {
                _ = try await devRemote.perform(SharingLabCommand(id: "2", op: item.op, args: item.args))
                XCTFail("\(item.op) \(item.args) should be refused")
            } catch let error as SharingLabError {
                guard case .refused(let why) = error else { return XCTFail("\(item.op): \(error)") }
                XCTAssertTrue(why.contains(item.expected), why)
            }
        }
    }
    #endif
}
