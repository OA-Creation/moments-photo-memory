import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// A zone for one more person, made through the controller: the engine takes
/// it up, and today's share never notices. The steps themselves, offline and
/// with restarts, are in the package's `GuestInvitationsTests`.
@MainActor
final class GuestSharingControllerTests: XCTestCase {
    private final class Cloud: GuestZoneCloud {
        var zones: [String: GuestShare?] = [:]
        var requests = 0
        var problem: PeopleSharingProblem?

        private func ask() throws {
            requests += 1
            if let problem { throw problem }
        }
        func makeZone(id: String) async throws {
            try ask()
            zones.updateValue(nil, forKey: id)
        }
        func makeShare(id: String) async throws {
            try ask()
            zones[id] = GuestShare(participants: [])
        }
        func addGuestPlace(id: String) async throws -> GuestShare {
            try ask()
            let place = InvitationLinkPlan.Participant(id: "place", isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: true)
            let url: URL = try XCTUnwrap(URL(string: "https://example.com/\(id)"))
            let share = GuestShare(participants: [place], links: ["place": url])
            zones[id] = share
            return share
        }
        func share(id: String) async throws -> GuestShare? {
            try ask()
            return zones[id] ?? nil
        }
        func deleteZone(id: String) async throws {
            try ask()
            zones.removeValue(forKey: id)
        }
    }

    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)
    private let ownKey = Data(repeating: 0x55, count: 32)
    private let cloud = Cloud()
    private var folder: URL!
    private var container: ModelContainer!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "GuestSharingControllerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        container = try MomentsPersistence.makeContainer(inMemory: true)
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private var ownerSettings: SyncStateStore.Settings {
        SyncStateStore.Settings(
            scope: .selectedTrips(["kyoto"]), partnerAccountID: "_synthetic-partner",
            zoneName: SyncStateStore.defaultZoneName, role: .owner, zoneOwnerName: "_synthetic-owner", sharingSince: t0)
    }

    private func makeController(
        _ settings: SyncStateStore.Settings, isPhone: Bool = false
    ) throws -> (controller: SharingController, engine: CloudSyncEngine) {
        let shared = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let own = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        var zones: [CloudSyncEngine.ZoneRegistration] = [
            .init(kind: .own, zoneID: own, stateFolder: folder.appending(path: "own"), phonePushOnly: isPhone, recordNameKey: ownKey)
        ]
        if settings.role == .owner {
            zones.append(.init(kind: .partnerShared, zoneID: shared, stateFolder: folder.appending(path: "shared"), phonePushOnly: isPhone))
        }
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase, zones: zones,
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: settings.partnerAccountID),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), deviceID: "dev-people")
        let controller = SharingController(phonePushOnly: isPhone)
        controller.testGuestCloud = cloud
        controller.testGuestSharingEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container, accountID: "_synthetic-owner",
            settingsStore: try SyncStateStore(folder: folder.appending(path: "account")),
            settings: settings, ownZoneKey: ownKey, privateEngine: engine)
        return (controller, engine)
    }

    private func expect(_ expected: PeopleSharingProblem, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Must throw \(expected)", line: line)
        } catch { XCTAssertEqual(error as? PeopleSharingProblem, expected, line: line) }
    }

    func testOneMorePersonLeavesTodaysShareAlone() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        let people = controller.peopleSharing
        let link = try await people.makeLink(tripIDs: ["oslo"])
        guard case .guest(let id) = link.person else { return XCTFail("A zone of their own") }

        let zones = await engine.registeredZoneIDs
        XCTAssertTrue(zones.contains(LiveGuestZoneCloud.zoneID(id)))
        XCTAssertEqual(controller.testSettingsSnapshot, ownerSettings)
        XCTAssertEqual(controller.phase, .shared(isOwner: true))
        XCTAssertEqual(controller.sharedTripIDs, ["kyoto"])
        XCTAssertFalse(controller.isInviting)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(people.people.map(\.id), [.first, .guest(id)])
        XCTAssertEqual(people.people.map(\.state), [.joined, .waiting])
        XCTAssertEqual(people.people.map(\.tripIDs), [["kyoto"], ["oslo"]])

        // Each keeps their own chapters.
        try people.setTrip("lisbon", shared: true, with: link.person)
        XCTAssertEqual(controller.sharedTripIDs, ["kyoto"])
        XCTAssertEqual(CrossDeviceSyncKeys.loadGuestLedger(id: id, from: container)?.sharedTripIDs, ["oslo", "lisbon"])
        try people.setTrip("bergen", shared: true, with: .first)
        XCTAssertEqual(controller.sharedTripIDs, ["kyoto", "bergen"])
        XCTAssertEqual(CrossDeviceSyncKeys.loadGuestLedger(id: id, from: container)?.sharedTripIDs, ["oslo", "lisbon"])
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    func testTheFlagHidesOnlyInviting() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        let people = controller.peopleSharing
        let link = try await people.makeLink(tripIDs: ["oslo"])
        controller.testGuestSharingEnabled = false
        cloud.requests = 0
        XCTAssertFalse(people.canInvite)
        await expect(.unavailable) { _ = try await people.makeLink(tripIDs: ["oslo"]) }
        XCTAssertEqual(cloud.requests, 0)
        XCTAssertEqual(people.people.map(\.id), [.first, link.person])
        try people.setTrip("oslo", shared: false, with: link.person)
        XCTAssertEqual(people.people.last?.tripIDs, [])
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    func testTheFirstPersonGetsTodaysShare() async throws {
        let (controller, engine) = try makeController(SyncStateStore.Settings())
        controller.testSavedShareOverride = { throw CKError(.networkUnavailable) }
        await expect(.offline) { _ = try await controller.peopleSharing.makeLink(tripIDs: ["kyoto"]) }
        XCTAssertEqual(cloud.requests, 0, "No zone of their own")
        XCTAssertNil(controller.testSettingsSnapshot.role)
        XCTAssertFalse(controller.isInviting)
        XCTAssertTrue(controller.peopleSharing.people.isEmpty)
        await engine.stop()
    }

    func testOfflineNothingIsRegistered() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        cloud.problem = .offline
        let before = await engine.registeredZoneIDs
        await expect(.offline) { _ = try await controller.peopleSharing.makeLink(tripIDs: ["oslo"]) }
        let after = await engine.registeredZoneIDs
        XCTAssertEqual(after, before)
        XCTAssertEqual(controller.peopleSharing.people.map(\.id), [.first])
        XCTAssertTrue(CrossDeviceSyncKeys.allGuestLedgers(from: container).isEmpty)
        await engine.stop()
    }

    /// Nobody is in `moments-shared` any more, so iCloud is asked for the role
    /// at each start. Without an answer, who has access still shows.
    func testAnOfflineStartWithoutARoleStillListsPeople() async throws {
        let id = GuestZone.newID()
        var ledger = GuestLedger(ownerAccountID: "_synthetic-owner")
        ledger.scope.record(tripID: "oslo", shared: true, at: t0)
        ledger.join(accountID: "_synthetic-guest", at: t0)
        try StoredGuestLedgers(container: container).save(ledger, id: id)

        let root = folder.appending(path: "root")
        let controller = SharingController(phonePushOnly: false)
        controller.testGuestCloud = cloud
        controller.testRoleDiscoverySnapshot = { _ in throw CKError(.networkUnavailable) }
        controller.testConfigureLifecycleState(
            container: container, settingsStore: try SyncStateStore(folder: root.appending(path: "before")),
            settings: SyncStateStore.Settings(), phase: .checking)
        await controller.testApplyAccountAnswer(.signedIn("_synthetic-owner"), root: root)

        XCTAssertNil(controller.testCurrentAccountID)
        let people = controller.peopleSharing
        XCTAssertEqual(people.people.map(\.id), [.guest(id)])
        try people.setTrip("oslo", shared: false, with: .guest(id))
        XCTAssertEqual(CrossDeviceSyncKeys.loadGuestLedger(id: id, from: container)?.sharedTripIDs, [])
    }

    /// It has no writer for these zones yet: the ledger goes to the own zone,
    /// and a Mac does the rest.
    func testTheIPhoneSendsOnlyTheLedger() async throws {
        let (controller, engine) = try makeController(ownerSettings, isPhone: true)
        let link = try await controller.peopleSharing.makeLink(tripIDs: ["oslo"])
        guard case .guest(let id) = link.person else { return XCTFail("A zone of their own") }
        let zones = await engine.registeredZoneIDs
        XCTAssertFalse(zones.contains(LiveGuestZoneCloud.zoneID(id)))
        let record: String = CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: GuestZone.decisionKey(for: id))
        XCTAssertTrue(controller.testPendingPhoneSavedKeys.contains(SyncRecordKey(.peopleGroup, record)))
        await engine.stop()
    }

    func testWhatICloudSaysBecomesOneOfThePagesProblems() {
        XCTAssertEqual(PeopleSharingProblem(CKError(.networkFailure)), .offline)
        XCTAssertEqual(PeopleSharingProblem(CKError(.quotaExceeded)), .refused)
        XCTAssertEqual(PeopleSharingProblem(CancellationError()), .changed)
        XCTAssertEqual(PeopleSharingProblem(SharingError.notReady), .notReady)
    }
}
