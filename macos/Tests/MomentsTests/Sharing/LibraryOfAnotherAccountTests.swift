import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The Mac keeps its library when another Apple Account signs in, and that
/// account gets nothing of it by itself.
@MainActor
final class LibraryOfAnotherAccountTests: XCTestCase {
    private var root: URL!
    private var container: ModelContainer!
    /// The accounts whose syncing was started.
    private var started: [String] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "LibraryOfAnotherAccountTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        container = try MomentsPersistence.makeContainer(inMemory: true)
        // As the app does with every new library.
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        LibraryDecisions().configure(container: container, importingFrom: defaults)
    }

    override func tearDown() {
        container = nil
        started = []
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func write() throws {
        container.mainContext.insert(Memory(text: "Mine", mediaID: "photo"))
        try container.mainContext.save()
    }

    /// A start of the app, with `_first` signed in and its library open.
    private func launch(zones: [String] = ["_defaultZone"]) async throws -> SharingController {
        let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: "_first"))
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: "_first", settingsStore: store)
        controller.testOnRebuildEngines = { [weak self] (folder: URL) in self?.started.append(folder.lastPathComponent) }
        controller.testRoleDiscoverySnapshot = { (account: String) in ShareRoleDiscovery.Snapshot(currentAccountID: account) }
        controller.testCircleZoneSnapshot = { (account: String) in
            ShareRoleDiscovery.Snapshot(
                currentAccountID: account, privateZones: zones.map { ShareRoleDiscovery.PrivateZone(zoneName: $0, hasShare: false) }, sharedZones: []
            )
        }
        await controller.testApplyAccountAnswer(.signedOut, root: root)
        await controller.testApplyAccountAnswer(.signedIn("_first"), root: root)
        XCTAssertEqual(controller.testCurrentAccountID, "_first")
        XCTAssertNil(controller.libraryOfAnother)
        started = []
        return controller
    }

    private func folder(_ account: String) -> URL { SyncStateStore.accountFolder(root: root, accountID: account) }

    func testAnotherAccountGetsNothingAndTheEarlierOneGoesOn() async throws {
        try write()
        let controller = try await launch()
        for signsOutFirst in [true, false] {
            if signsOutFirst { await controller.testApplyAccountAnswer(.signedOut, root: root) }
            for _ in 0..<2 {
                await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
                XCTAssertEqual(controller.phase, .signedOut)
                XCTAssertEqual(controller.libraryOfAnother, .init(signedIn: "_second", mayMove: true))
                XCTAssertNil(controller.testCurrentAccountID)
                XCTAssertFalse(controller.testHasSettingsStore)
                XCTAssertFalse(controller.testHasActiveEngines)
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder("_second").path))
            }
            XCTAssertEqual(started, [])
            await controller.testApplyAccountAnswer(.couldNotTell(.offline), root: root)
            XCTAssertNil(controller.testCurrentAccountID)

            await controller.testApplyAccountAnswer(.signedIn("_first"), root: root)
            XCTAssertNil(controller.libraryOfAnother)
            XCTAssertEqual(controller.testCurrentAccountID, "_first")
            XCTAssertEqual(Set(started), [folder("_first").lastPathComponent])
            started = []
        }
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<Memory>()).map(\.text), ["Mine"])
    }

    /// The account changed while iCloud can't say to whom: nothing of the
    /// earlier account starts again before it does.
    func testAChangeWithoutAnAnswerLetsGoOfTheEarlierAccount() async throws {
        try write()
        let controller = try await launch()
        await controller.testLetGoOfAccount()
        await controller.testApplyAccountAnswer(.couldNotTell(.offline), root: root)
        XCTAssertEqual(controller.phase, .checking)
        XCTAssertEqual(controller.accountProblem, .offline)
        XCTAssertNil(controller.testCurrentAccountID)
        XCTAssertFalse(controller.testHasSettingsStore)
        XCTAssertEqual(started, [])
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        XCTAssertEqual(controller.libraryOfAnother?.signedIn, "_second")
        XCTAssertEqual(started, [])
        await controller.testApplyAccountAnswer(.signedIn("_first"), root: root)
        XCTAssertEqual(Set(started), [folder("_first").lastPathComponent])
    }

    /// Only a message that something changed: everything under way stops, and
    /// nothing runs until iCloud says who is signed in.
    func testNothingRunsWhileItIsOpenWhoIsSignedIn() async throws {
        try write()
        let store = try SyncStateStore(folder: folder("_first"))
        let accounts = SyncAccountMap(currentAccountID: "_first", partnerAccountID: nil)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(
                space: .own, zoneID: CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName),
                stateFolder: SyncStateStore.engineFolder(accountFolder: store.folder, space: .own),
                phonePushOnly: false, recordNameKey: Data(repeating: 1, count: 32)
            )],
            accounts: accounts, previews: SharedPreviewFiles(folder: root.appending(path: "previews", directoryHint: .isDirectory))
        )
        let controller = SharingController(phonePushOnly: false)
        let pass = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        controller.testConfigureAccountSwitchState(
            container: container, accountID: "_first", settingsStore: store, ownZoneKey: Data(repeating: 1, count: 32),
            privateEngine: engine, runningSync: pass
        )
        controller.testOnRebuildEngines = { [weak self] (folder: URL) in self?.started.append(folder.lastPathComponent) }
        controller.testRoleDiscoverySnapshot = { (account: String) in ShareRoleDiscovery.Snapshot(currentAccountID: account) }
        let typing = Memory(text: "Still being written", mediaID: "other")
        container.mainContext.insert(typing)
        await controller.testLetGoOfAccount(waiting: false)
        XCTAssertFalse(controller.testHasActiveEngines, "at once, not when the engines have stopped")
        XCTAssertNil(controller.testCurrentAccountID)
        XCTAssertFalse(controller.testHasSettingsStore)
        XCTAssertFalse(controller.testHasOwnZoneKey)
        await controller.testLetGoOfAccount()
        XCTAssertEqual(typing.text, "Still being written")
        XCTAssertTrue(pass.isCancelled)
        XCTAssertFalse(controller.testHasActiveEngines)
        XCTAssertFalse(controller.scheduleSync(after: 0, readZone: true))
        await controller.testApplyAccountAnswer(.couldNotTell(.offline), root: root)
        XCTAssertFalse(controller.scheduleSync(after: 0, readZone: true))
        XCTAssertEqual(started, [])
        await controller.testApplyAccountAnswer(.signedIn("_first"), root: root)
        XCTAssertEqual(started, [folder("_first").lastPathComponent], "what had to wait goes on")
        XCTAssertEqual(controller.testCurrentAccountID, "_first")
        XCTAssertEqual(Set(try container.mainContext.fetch(FetchDescriptor<Memory>()).map(\.text)), ["Mine", "Still being written"])
    }

    /// iCloud answers about the share when the account was let go of and
    /// loaded again meanwhile: the answer is for nobody any more.
    func testALateAnswerChangesNothingOfWhatWasLoadedSince() async throws {
        try write()
        let store = try SyncStateStore(folder: folder("_first"))
        let sharing = SyncStateStore.Settings(partnerAccountID: "_partner", role: .owner)
        try store.saveSettings(sharing)
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: "_first", settingsStore: store, settings: sharing)
        controller.testOnRebuildEngines = { _ in }
        let root: URL = self.root
        var asked = 0
        controller.testFetchOwnerShareOverride = { _ in
            asked += 1
            guard asked == 1 else { throw CKError(.networkFailure) }
            await controller.testLetGoOfAccount()
            await controller.testApplyAccountAnswer(.signedIn("_first"), root: root)
            return nil
        }
        await controller.testFetchCompleted(broughtShare: true)
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(controller.testCurrentAccountID, "_first")
        XCTAssertEqual(controller.testSettingsSnapshot.role, .owner)
        XCTAssertEqual(store.loadSettings().role, .owner)
    }

    /// Small pictures too: a pass under way ends, and the one waiting behind
    /// it never starts.
    func testNoPictureGoesOnceTheAccountWasLetGo() async throws {
        let cloud = WaitingPreviewCloud()
        let previews = SharedPreviewFiles(folder: root.appending(path: "previews", directoryHint: .isDirectory))
        _ = try previews.write(Data([1, 2, 3]), mediaID: "photo")
        let transport = OwnPreviewTransport(
            backend: cloud, zoneID: CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName),
            nameKey: Data(repeating: 1, count: 32), previews: previews
        )
        let first = Task<Void, Never> { await transport.syncPreviews(desiredMediaIDs: ["photo"], sources: []) }
        await cloud.waitUntilAsked()
        await transport.syncPreviews(desiredMediaIDs: ["photo"], sources: [])
        await transport.stop()
        await cloud.answer()
        await first.value
        await transport.syncPreviews(desiredMediaIDs: ["photo"], sources: [])
        _ = await transport.uploadOwnPhonePreviews(mediaIDs: ["photo"])
        let calls: [String] = await cloud.calls
        XCTAssertEqual(calls, ["list"])
    }

    func testThePersonGoesOnWithTheNewAccount() async throws {
        try write()
        let controller = try await launch()
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        await controller.testUseLibraryWithThisAccount(root: root)
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        XCTAssertNil(controller.libraryOfAnother)
        XCTAssertEqual(controller.testCurrentAccountID, "_second")
        XCTAssertEqual(Set(started), [folder("_second").lastPathComponent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder("_first").path), "the earlier account's state stays")
        await controller.testApplyAccountAnswer(.signedIn("_first"), root: root)
        XCTAssertEqual(controller.libraryOfAnother?.signedIn, "_first")
    }

    /// Two libraries must not mix, also when the other one came after the
    /// button was shown.
    func testAnAccountWithALibraryOfItsOwnIsNotOffered() async throws {
        try write()
        let controller = try await launch()
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        XCTAssertEqual(controller.libraryOfAnother?.mayMove, true)
        controller.testCircleZoneSnapshot = { (account: String) in
            ShareRoleDiscovery.Snapshot(
                currentAccountID: account, privateZones: [.init(zoneName: SyncStateStore.ownZoneName, hasShare: false)], sharedZones: []
            )
        }
        await controller.testUseLibraryWithThisAccount(root: root)
        XCTAssertEqual(controller.libraryOfAnother, .init(signedIn: "_second", mayMove: false))
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        XCTAssertEqual(controller.libraryOfAnother, .init(signedIn: "_second", mayMove: false))
        controller.testCircleZoneSnapshot = { _ in throw CKError(.networkFailure) }
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        XCTAssertEqual(controller.libraryOfAnother?.mayMove, false)
    }

    func testASmallGroupOrAShareOfTheEarlierAccountIsNotLeftBehind() async throws {
        try write()
        let controller = try await launch()
        let store = try SyncStateStore(folder: folder("_first"))
        try store.saveSettings(.init(partnerAccountID: "_partner", role: .owner))
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        XCTAssertEqual(controller.libraryOfAnother?.mayMove, false)
        try store.saveSettings(.init())
        container.mainContext.insert(DailyCircle(
            id: "group", zoneName: SyncStateStore.circleZoneName(for: "group"), zoneOwnerName: CKCurrentUserDefaultName, name: "Group"
        ))
        try container.mainContext.save()
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        XCTAssertEqual(controller.libraryOfAnother?.mayMove, false)
    }

    func testAnEmptyLibraryGoesWithWhoeverSignsIn() async throws {
        let controller = try await launch()
        await controller.testApplyAccountAnswer(.signedIn("_second"), root: root)
        XCTAssertNil(controller.libraryOfAnother)
        XCTAssertEqual(controller.testCurrentAccountID, "_second")
    }
}

/// Keeps its list of pictures back until told to answer.
private actor WaitingPreviewCloud: OwnPreviewCloudBackend {
    private(set) var calls: [String] = []
    private var waiting: CheckedContinuation<Void, Never>?
    private var asked: CheckedContinuation<Void, Never>?

    func waitUntilAsked() async {
        guard waiting == nil else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in asked = continuation }
    }

    func answer() {
        waiting?.resume()
        waiting = nil
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws { calls.append("zone") }

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        calls.append("list")
        guard calls.count == 1 else { return [] }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiting = continuation
            asked?.resume()
            asked = nil
        }
        return []
    }

    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        calls.append("write")
        return ([], [])
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? { nil }
}
