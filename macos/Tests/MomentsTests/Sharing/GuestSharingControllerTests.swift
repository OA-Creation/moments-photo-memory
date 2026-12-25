import CloudKit
import Foundation
import MomentsCore
import os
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
        var joined: [String: GuestZoneIndex.Host] = [:]
        func ownZones() async throws -> Set<String> {
            try ask()
            return Set(zones.keys)
        }
        func tripIDs(id: String) async throws -> Set<String> {
            try ask()
            return []
        }
        func joinedZones() async throws -> [String: GuestZoneIndex.Host] {
            try ask()
            return joined
        }
        func isGone(id: String, host: GuestZoneIndex.Host) async throws -> Bool {
            try ask()
            return joined[id] == nil
        }
        func leaveZone(id: String, host: GuestZoneIndex.Host) async throws {
            try ask()
            joined[id] = nil
        }
    }

    private final class VoiceSource: VoiceAudioCloudBackend {
        func fetchVoiceAudioRecord(with id: CKRecord.ID, desiredKeys: [CKRecord.FieldKey]) async throws -> CKRecord? { nil }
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
        _ settings: SyncStateStore.Settings, isPhone: Bool = false, sharedEngine: CloudSyncEngine? = nil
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
            settings: settings, ownZoneKey: ownKey, privateEngine: engine, sharedEngine: sharedEngine)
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

        XCTAssertTrue(people.isListRead)
        XCTAssertFalse(people.waitsForLedger)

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
        XCTAssertFalse(people.isListRead, "Who is in today's share is not known")
        try people.setTrip("oslo", shared: false, with: .guest(id))
        XCTAssertEqual(CrossDeviceSyncKeys.loadGuestLedger(id: id, from: container)?.sharedTripIDs, [])
    }

    // MARK: The iPhone

    /// Previews in iCloud: how often each was asked for.
    private final class Previews: OwnPreviewCloudBackend, @unchecked Sendable {
        private let asked = OSAllocatedUnfairLock(initialState: [String: Int]())
        var counts: [String: Int] { asked.withLock { $0 } }
        func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}
        func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> { [] }
        func modifyRecords(
            saving: [CKRecord], deleting: [CKRecord.ID]
        ) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) { ([], []) }
        func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
            asked.withLock { $0[id.recordName, default: 0] += 1 }
            throw CKError(.networkFailure)
        }
    }

    private func startAnew() throws {
        try? FileManager.default.removeItem(at: folder)
        container = try MomentsPersistence.makeContainer(inMemory: true)
        cloud.zones = [:]
        cloud.requests = 0
    }

    private func eventually(_ what: String, line: UInt = #line, _ isTrue: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await isTrue() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(what, line: line)
    }

    /// The iPhone syncs the zone itself, never as a Mac, which would take what
    /// is missing on it for deleted. The ledger still goes to the own zone.
    func testTheIPhoneSyncsTheZoneOfOneMorePerson() async throws {
        let (controller, engine) = try makeController(ownerSettings, isPhone: true)
        let link = try await controller.peopleSharing.makeLink(tripIDs: ["oslo"])
        guard case .guest(let id) = link.person else { return XCTFail("A zone of their own") }
        let zones = await engine.registeredZoneIDs
        XCTAssertTrue(zones.contains(LiveGuestZoneCloud.zoneID(id)))
        XCTAssertEqual(controller.testGuestRegistrations(folder: account).own, [LiveGuestZoneCloud.zoneID(id)])
        XCTAssertEqual(controller.testGuestRegistrationsForThePhone(folder: account), [true])

        let record: String = CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: GuestZone.decisionKey(for: id))
        let own = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        try await eventually("The other devices learn of it") {
            await engine.testPendingKeys(for: own).saves.contains(SyncRecordKey(.peopleGroup, record))
        }
        XCTAssertEqual(controller.testSettingsSnapshot, ownerSettings)
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    /// The voice store hears of a zone that running engines take up, made here
    /// or, when its ledger arrives, on another device.
    func testAZoneTakenUpWhileRunningIsNoted() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        _ = try await controller.peopleSharing.makeLink(tripIDs: ["oslo"])
        XCTAssertEqual(controller.testNewGuestZonesNoted, 1)

        _ = controller.testPrepareGuestBoard(folder: account)
        controller.testOnRebuildEngines = { _ in XCTFail("The engines stay") }
        let id = GuestZone.newID()
        cloud.zones[id] = GuestShare(participants: [])
        try StoredGuestLedgers(container: container).save(GuestLedger(ownerAccountID: "_synthetic-owner"), id: id)
        await controller.testSettleGuests()
        let zones = await engine.registeredZoneIDs
        XCTAssertTrue(zones.contains(LiveGuestZoneCloud.zoneID(id)))
        XCTAssertEqual(controller.testNewGuestZonesNoted, 2)
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    /// With the flag off and nobody else there, both apps run as before.
    func testWithNobodyElseNothingIsRegistered() async throws {
        for isPhone: Bool in [false, true] {
            try startAnew()
            let (controller, engine) = try makeController(ownerSettings, isPhone: isPhone)
            controller.testGuestSharingEnabled = false
            controller.testOnRebuildEngines = { _ in XCTFail("The engines stay") }
            let before = await engine.registeredZoneIDs
            await controller.testSettleGuests()
            XCTAssertNil(controller.testPrepareGuestBoard(folder: account))
            XCTAssertEqual(controller.testGuestRegistrationsForThePhone(folder: account), [])
            XCTAssertFalse(controller.ownZoneWasRead)
            let after = await engine.registeredZoneIDs
            XCTAssertEqual(after, before)
            XCTAssertEqual(cloud.requests, 0)
            XCTAssertTrue(controller.testPendingPhoneSavedKeys.isEmpty)
            await engine.stop()
        }
    }

    /// Both kinds come back after a restart, also with the flag off.
    func testARestartFindsBothKindsOfZones() async throws {
        for isPhone: Bool in [false, true] {
            try startAnew()
            let hostID = GuestZone.newID(), guestID = GuestZone.newID()
            try saveHost(hostID)
            var ledger = GuestLedger(ownerAccountID: "_synthetic-owner")
            ledger.join(accountID: "_synthetic-guest", at: t0)
            try StoredGuestLedgers(container: container).save(ledger, id: guestID)
            let (controller, engine) = try makeController(ownerSettings, isPhone: isPhone)
            controller.testGuestSharingEnabled = false
            let found = controller.testGuestRegistrations(folder: account)
            XCTAssertEqual(found.own, [LiveGuestZoneCloud.zoneID(guestID)])
            XCTAssertEqual(found.hosts, [CKRecordZone.ID(zoneName: GuestZone.zoneName(for: hostID), ownerName: "_synthetic-host")])
            XCTAssertEqual(controller.testGuestRegistrationsForThePhone(folder: account), [isPhone, isPhone])
            // A voice is asked for again where each zone lies.
            let own = VoiceSource(), shared = VoiceSource()
            let voices = controller.testGuestVoiceZones(own: own, shared: shared)
            XCTAssertEqual(voices.map(\.zoneID), found.own + found.hosts)
            XCTAssertEqual(voices.map { (zone: VoiceAudioStore.GuestVoiceZone) -> Bool in (zone.backend as? VoiceSource) === own }, [true, false])
            XCTAssertEqual(controller.testPrepareGuestBoard(folder: account)?.hosts, ["_synthetic-host"])
            await controller.testSettleGuests()
            XCTAssertEqual(Set(controller.peopleSharing.people.map(\.id)), [.first, .guest(guestID), .host(hostID)])
            await engine.stop()
        }
    }

    /// The own zone's answer: read, none there, or not known. Only a read one
    /// says that a chapter missing here was deleted.
    func testWhatIsKnownOfTheOwnZoneOnTheIPhone() async throws {
        let (controller, engine) = try makeController(ownerSettings, isPhone: true)
        let board = try XCTUnwrap(controller.testPrepareGuestBoard(folder: account))
        XCTAssertFalse(controller.knowsOwnZone)
        board.noteOwnZone(.doesNotExist)
        XCTAssertTrue(controller.knowsOwnZone)
        XCTAssertFalse(controller.ownZoneWasRead)
        board.noteOwnZone(.readToItsEnd)
        XCTAssertTrue(controller.knowsOwnZone)
        XCTAssertTrue(controller.ownZoneWasRead)
        await engine.stop()
    }

    /// Each engine asks the own zone for a picture whose original is not here.
    func testTheEnginesFetchPicturesFromTheOwnZone() async throws {
        for isPhone: Bool in [false, true] {
            try startAnew()
            let (controller, engine) = try makeController(ownerSettings, isPhone: isPhone)
            let previews = Previews()
            controller.testSetOwnPreviewTransport(OwnPreviewTransport(
                backend: previews, zoneID: CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName),
                nameKey: ownKey, previews: SharedPreviewFiles(folder: folder.appending(path: "previews"))))
            await controller.registerZones(of: [engine], on: nil)
            let work = await engine.guestPictures
            let fetch = try XCTUnwrap(work.fetchFromOwnZone)
            let picture = await fetch("photo-oslo")
            XCTAssertNil(picture, "iCloud does not answer")
            XCTAssertEqual(previews.counts, [OwnPreviewTransport.recordName(mediaID: "photo-oslo", key: ownKey): 1])
            await engine.stop()
        }
    }

    // MARK: Ending

    /// Also with the flag off, and offline first: then it syncs on.
    func testStoppingWithOnePersonLeavesTheOthers() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        let people = controller.peopleSharing
        let one = try await people.makeLink(tripIDs: ["oslo"]), other = try await people.makeLink(tripIDs: ["oslo"])
        guard case .guest(let id) = one.person, case .guest(let otherID) = other.person else { return XCTFail("A zone each") }
        controller.testGuestSharingEnabled = false
        cloud.problem = .offline
        await expect(.offline) { try await people.stop(with: one.person) }
        var zones = await engine.registeredZoneIDs
        XCTAssertTrue(zones.contains(LiveGuestZoneCloud.zoneID(id)))
        XCTAssertEqual(people.people.map(\.state), [.joined, .waiting, .waiting])

        cloud.problem = nil
        try await people.withdraw(one.person)
        zones = await engine.registeredZoneIDs
        XCTAssertFalse(zones.contains(LiveGuestZoneCloud.zoneID(id)))
        XCTAssertTrue(zones.contains(LiveGuestZoneCloud.zoneID(otherID)))
        XCTAssertEqual(Set(cloud.zones.keys), [otherID])
        XCTAssertEqual(Set(people.people.map(\.id)), [.first, other.person])
        XCTAssertEqual(controller.testSettingsSnapshot, ownerSettings)
        XCTAssertNotNil(CrossDeviceSyncKeys.loadGuestLedger(id: id, from: container)?.closedAt)
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    /// Without iCloud at hand today's share stays, and the page is told why.
    func testStoppingWithTheFirstPersonSaysWhatWentWrong() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        await expect(.refused) { try await controller.peopleSharing.stop(with: .first) }
        XCTAssertEqual(controller.testSettingsSnapshot.role, .owner)
        XCTAssertNil(controller.exitProblem, "Told once")
        XCTAssertNil(controller.lastError)
        await expect(.changed) { try await controller.peopleSharing.stop(with: .host("nobody")) }
        await expect(.changed) { try await controller.peopleSharing.withdraw(.first) }
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    /// They left today's share: nobody else is let into it.
    func testANewLinkAfterTheFirstPersonLeftIsAZoneOfItsOwn() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        let people = controller.peopleSharing
        await expect(.changed) { _ = try await people.newLink(for: .first) }
        controller.testConfigureLifecycleState(
            container: container, settingsStore: try SyncStateStore(folder: account),
            settings: ownerSettings, phase: .invited)
        XCTAssertEqual(people.people.first?.state, .left)
        await expect(.changed) { _ = try await people.linkAgain(for: .first) }
        XCTAssertThrowsError(try people.setTrip("oslo", shared: true, with: .first))
        let link = try await people.newLink(for: .first)
        guard case .guest = link.person else { return XCTFail("A zone of their own") }
        XCTAssertEqual(people.people.last?.tripIDs, ["kyoto"])
        XCTAssertEqual(controller.testSettingsSnapshot, ownerSettings)
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    /// Another device sent a new link into the share the first person left:
    /// it waits, although the settings still name them.
    func testALinkSentIntoTheShareTheyLeftWaits() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        let people = controller.peopleSharing
        let share = CKShare(recordZoneID: CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName))
        controller.testFetchOwnerShareOverride = { (_: CKRecordZone.ID) -> CKShare? in share }
        controller.testPlanParticipantsOverride = { _ in [] }
        try await controller.testRefreshOwnerShare()
        XCTAssertEqual(people.people.first?.state, .left)

        controller.testPlanParticipantsOverride = { _ in
            [InvitationLinkPlan.Participant(id: "place", isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: true)]
        }
        try await controller.testRefreshOwnerShare()
        let first = try XCTUnwrap(people.people.first)
        XCTAssertEqual(first.state, .waiting)
        XCTAssertNil(first.accountID, "Nobody opened it yet")
        XCTAssertNoThrow(try people.setTrip("oslo", shared: true, with: .first))
        await expect(.changed) { _ = try await people.newLink(for: .first) }
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    // MARK: Joining

    private var account: URL { folder.appending(path: "account") }
    private let host = GuestZoneIndex.Host(zoneOwnerName: "_synthetic-host", accountID: "_synthetic-host")

    private func open(_ id: String, from owner: String = "_synthetic-host", in controller: SharingController) async -> SharingController.AcceptRouteOutcome {
        let link = SharingController.IncomingInvitation(
            zoneName: GuestZone.zoneName(for: id), zoneOwnerName: owner, ownerAccountID: owner)
        return await controller.routeAndAccept(
            link, dailyCirclesEnabled: false,
            acceptCloudShare: { XCTFail("Nothing is joined before the person says so") },
            refreshAccountAfterAccept: { XCTFail("Not today's way in") },
            rebuildAndSync: { _ in XCTFail("Not today's way in") })
    }

    private func saveHost(_ id: String, endedAt: Date? = nil) throws {
        var index = GuestZoneIndex()
        var host = self.host
        host.endedAt = endedAt
        index.hosts = [id: host]
        try index.save(accountFolder: account)
    }

    /// Someone who shares their own chapters may join somebody else.
    func testAnOpenedLinkJoinsOnlyWhenThePersonSaysSo() async throws {
        for isPhone: Bool in [false, true] {
            try startAnew()
            try await joinWhenThePersonSaysSo(isPhone: isPhone)
        }
    }

    private func joinWhenThePersonSaysSo(isPhone: Bool) async throws {
        let (controller, engine) = try makeController(ownerSettings, isPhone: isPhone)
        let id = GuestZone.newID()
        var accepted = 0
        var rebuilt = 0
        controller.testAcceptGuestShare = { accepted += 1 }
        controller.testOnRebuildEngines = { _ in rebuilt += 1 }
        let people = controller.peopleSharing

        let outcome = await open(id, in: controller)
        XCTAssertEqual(outcome, .openedGuestInvitation(id: id))
        XCTAssertEqual(accepted, 0)
        XCTAssertNil(controller.joining)
        let first = try XCTUnwrap(people.invitation)
        XCTAssertEqual(first, OpenedInvitation(id: id, ownerAccountID: "_synthetic-host"))
        people.dismissInvitation()
        XCTAssertNil(people.invitation)
        await expect(.changed) { try await people.join(first) }

        _ = await open(id, in: controller)
        controller.testAcceptGuestShare = { throw CKError(.networkUnavailable) }
        await expect(.offline) { try await people.join(first) }
        XCTAssertEqual(people.invitation, first, "It can be tried again")
        XCTAssertEqual(people.people.map(\.id), [.first])

        controller.testAcceptGuestShare = { accepted += 1 }
        try await people.join(first)
        XCTAssertEqual(accepted, 1)
        XCTAssertGreaterThan(rebuilt, 0)
        XCTAssertNil(people.invitation)
        XCTAssertEqual(people.people.map(\.id), [.first, .host(id)])
        XCTAssertEqual(people.people.last?.isMine, false)
        XCTAssertEqual(controller.testGuestRegistrations(folder: account).hosts,
                       [CKRecordZone.ID(zoneName: GuestZone.zoneName(for: id), ownerName: "_synthetic-host")])
        XCTAssertEqual(controller.testGuestRegistrationsForThePhone(folder: account), [isPhone])
        XCTAssertEqual(controller.testSettingsSnapshot, ownerSettings, "Today's share never notices")
        XCTAssertEqual(controller.phase, .shared(isOwner: true))
        await engine.stop()
    }

    /// Today's share asks as well, once more people can be shared with.
    func testAFirstLinkJoinsOnlyWhenThePersonSaysSo() async throws {
        let (controller, engine) = try makeController(SyncStateStore.Settings())
        var accepted = 0
        controller.testAcceptGuestShare = { accepted += 1 }
        controller.testOnRebuildEngines = { _ in }
        let people = controller.peopleSharing
        let link = SharingController.IncomingInvitation(
            zoneName: SyncStateStore.defaultZoneName, zoneOwnerName: "_synthetic-host", ownerAccountID: "_synthetic-host", sharingSince: t0)

        let outcome = await controller.accept(link, metadata: nil, isConfirmed: false)
        XCTAssertEqual(outcome, .openedGuestInvitation(id: SyncStateStore.defaultZoneName))
        XCTAssertEqual(accepted, 0)
        XCTAssertNil(controller.testSettingsSnapshot.role)
        let first = try XCTUnwrap(people.invitation)
        XCTAssertTrue(first.isFirst)

        controller.testAcceptGuestShare = { throw CKError(.networkUnavailable) }
        await expect(.offline) { try await people.join(first) }
        XCTAssertEqual(people.invitation, first, "It can be tried again")
        XCTAssertNil(controller.joining, "Told once, by the page")

        controller.testAcceptGuestShare = { accepted += 1 }
        try await people.join(first)
        XCTAssertEqual(accepted, 1)
        XCTAssertNil(people.invitation)
        XCTAssertEqual(controller.testSettingsSnapshot.role, .participant)
        XCTAssertEqual(people.people.map(\.id), [.first])
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    /// The place is there and its link failed. The same try again is for that
    /// place; other chapters, or a share somebody changed since, are not.
    func testAFirstLinkThatFailedIsTriedAgainForTheSamePlace() async throws {
        let (controller, engine) = try makeController(SyncStateStore.Settings())
        controller.testOnRebuildEngines = { _ in }
        let share = CKShare(recordZoneID: CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName))
        controller.testSavedShareOverride = { share }
        controller.testFetchOwnerShareOverride = { (_: CKRecordZone.ID) -> CKShare? in share }
        controller.testPlanParticipantsOverride = { _ in [] }
        var places = 0
        controller.testAddPlaceOverride = { (_: CKShare) -> CKShare.Participant.ID in
            places += 1
            return "place"
        }
        controller.testSaveShareOverride = { (_: CKShare) -> CKShare in throw CKError(.networkUnavailable) }
        let people = controller.peopleSharing
        for _ in 0..<2 {
            await expect(.offline) { _ = try await people.makeLink(tripIDs: ["kyoto"]) }
            XCTAssertEqual(people.people.map(\.id), [.first])
            XCTAssertEqual(people.people.map(\.state), [.waiting])
        }
        XCTAssertEqual(places, 2, "Each try gets as far as the link")
        XCTAssertTrue(cloud.zones.isEmpty, "No zone for a second person")

        let other = try await people.makeLink(tripIDs: ["oslo"])
        XCTAssertNotEqual(other.person, .first)
        XCTAssertEqual(controller.sharedTripIDs, ["kyoto"])

        // Another device sent a link for that place: it is somebody else's now.
        controller.testPlanParticipantsOverride = { _ in
            [InvitationLinkPlan.Participant(id: "place", isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: true)]
        }
        let another = try await people.makeLink(tripIDs: ["kyoto"])
        XCTAssertNotEqual(another.person, .first)
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    /// CloudKit stops an app that makes a one-time link without being entitled
    /// to. Such a build says that sharing is not ready, and adds no place.
    func testABuildThatMayNotMakeOneTimeLinksSaysSo() async throws {
        XCTAssertTrue(SharingController.allowsOneTimeLinks(["InProcessOneTimeLinks"]))
        let others: [Any] = [["Other"], [String](), "InProcessOneTimeLinks", true]
        for value in others {
            XCTAssertFalse(SharingController.allowsOneTimeLinks(value), "\(value)")
        }
        try XCTSkipIf(SharingController.mayMakeOneTimeLinks, "Only an unsigned build lacks the entitlement")
        XCTAssertThrowsError(try SharingController.newOneTimePlace())
        let (controller, engine) = try makeController(SyncStateStore.Settings())
        controller.testOnRebuildEngines = { _ in }
        let share = CKShare(recordZoneID: CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName))
        controller.testSavedShareOverride = { share }
        controller.testPlanParticipantsOverride = { _ in [] }
        controller.testSaveShareOverride = { (share: CKShare) -> CKShare in
            XCTFail("saved a share without a place")
            return share
        }
        await expect(.notReady) { _ = try await controller.peopleSharing.makeLink(tripIDs: ["kyoto"]) }
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    /// Another device invited somebody and this one has not heard of it.
    func testAShareAnotherDeviceMadeIsNotGivenToSomebodyNew() async throws {
        let (controller, engine) = try makeController(SyncStateStore.Settings())
        controller.testOnRebuildEngines = { _ in }
        let share = CKShare(recordZoneID: CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName))
        controller.testSavedShareOverride = { share }
        for hasJoined: Bool in [false, true] {
            controller.testPlanParticipantsOverride = { _ in
                [InvitationLinkPlan.Participant(
                    id: "place", isOwner: false, hasAccepted: hasJoined, isWaiting: !hasJoined, hasOneTimeLink: true)]
            }
            let link = try await controller.peopleSharing.makeLink(tripIDs: ["oslo"])
            XCTAssertNotEqual(link.person, .first)
            XCTAssertNil(controller.testSettingsSnapshot.role, "Nothing of today's share was touched")
            XCTAssertEqual(controller.sharedTripIDs, [])
        }
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    func testAnOwnLinkAndTheFlagOffChangeNothing() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        let id = GuestZone.newID()
        let own = await open(id, from: "_synthetic-owner", in: controller)
        XCTAssertEqual(own, .ownInvitation)
        XCTAssertNil(controller.peopleSharing.invitation)
        controller.testGuestSharingEnabled = false
        let off = await open(id, in: controller)
        XCTAssertEqual(off, .refusedUnknownZone(zoneName: GuestZone.zoneName(for: id)))
        XCTAssertNil(controller.peopleSharing.invitation)
        XCTAssertEqual(cloud.requests, 0)
        await engine.stop()
    }

    // MARK: The two engines

    /// Without anybody else and with the flag off, there is no board, so
    /// `moments-shared` runs as it always did.
    func testTheBoardIsThereOnlyWithMorePeople() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        controller.testGuestSharingEnabled = false
        XCTAssertNil(controller.testPrepareGuestBoard(folder: account))
        controller.testGuestSharingEnabled = true
        XCTAssertEqual(controller.testPrepareGuestBoard(folder: account)?.othersTrips, [])

        // Once there was somebody, also with the flag off.
        controller.testGuestSharingEnabled = false
        let id = GuestZone.newID()
        try saveHost(id)
        let board = try XCTUnwrap(controller.testPrepareGuestBoard(folder: account))
        XCTAssertEqual(board.hosts, ["_synthetic-host"])
        XCTAssertNil(board.othersTrips, "Their zone has not told yet")

        // A zone that ended is not waited for; its chapters stay its owner's.
        let state = try SyncStateStore(folder: GuestZone.engineFolder(accountFolder: account, id: id, owned: false))
        state.setBase(SyncRecord(type: .trip, id: "theirs", fields: [:]), recordName: "Trip-theirs", systemFields: nil)
        try state.flushBases()
        try saveHost(id, endedAt: t0)
        let later = try XCTUnwrap(controller.testPrepareGuestBoard(folder: account))
        XCTAssertEqual(later.hosts, ["_synthetic-host"])
        XCTAssertEqual(later.othersTrips, ["theirs"])
        XCTAssertEqual(controller.testGuestRegistrations(folder: account).hosts, [])

        // What cannot be read is not taken for nobody.
        let index = GuestZoneIndex.fileURL(accountFolder: account)
        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true)
        XCTAssertNil(try XCTUnwrap(controller.testPrepareGuestBoard(folder: account)).othersTrips)
        await engine.stop()
    }

    /// Leaving `moments-shared` takes everything received out of the library.
    /// A guest zone that still knew it would delete it for the others.
    func testLeavingTodaysShareNeverDeletesInOtherZones() async throws {
        for isPhone: Bool in [false, true] {
            try startAnew()
            try await leaveTodaysShare(isPhone: isPhone)
        }
    }

    private func leaveTodaysShare(isPhone: Bool) async throws {
        var settings = ownerSettings
        settings.role = .participant
        let (controller, engine) = try makeController(settings, isPhone: isPhone)
        controller.testOnRebuildEngines = { _ in }
        var folders: [URL] = []
        for owned in [true, false] {
            let id = GuestZone.newID()
            // Whoever is a guest has the zone in the index as well.
            if !owned { try saveHost(id) }
            let state = GuestZone.engineFolder(accountFolder: account, id: id, owned: owned)
            let store = try SyncStateStore(folder: state)
            store.setBase(SyncRecord(type: .mediaItem, id: "received", fields: [:]), recordName: "MediaItem-received", systemFields: nil)
            try store.flushBases()
            folders.append(state)
        }
        var knownWhenRemoved: [Int] = []
        controller.testRemoveReceivedOverride = {
            for folder in folders { knownWhenRemoved.append(try SyncStateStore(folder: folder).allBaseKeys().count) }
        }
        await controller.testForgetSyncing(removingReceived: true)
        XCTAssertEqual(knownWhenRemoved, [0, 0])
        XCTAssertTrue(controller.testPendingPhoneDeletedKeys.isEmpty)
        await engine.stop()
    }

    /// One that can't be cleared would still take it for deletions.
    func testNothingIsRemovedWhileAZoneStillKnowsIt() async throws {
        for isPhone: Bool in [false, true] {
            try startAnew()
            try await leaveWithAZoneThatStaysKnown(isPhone: isPhone)
        }
    }

    private func leaveWithAZoneThatStaysKnown(isPhone: Bool) async throws {
        var settings = ownerSettings
        settings.role = .participant
        let (controller, engine) = try makeController(settings, isPhone: isPhone)
        controller.testOnRebuildEngines = { _ in }
        // A file where the zone's folder should be.
        let state = GuestZone.engineFolder(accountFolder: account, id: GuestZone.newID(), owned: true)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: state)
        controller.testRemoveReceivedOverride = { XCTFail("Nothing may leave the library") }
        await controller.testForgetSyncing(removingReceived: true)
        XCTAssertNil(controller.testSettingsSnapshot.role)
        await engine.stop()
    }

    /// The partner left and opened a new link before this Mac heard of it.
    func testSomeoneWhoLeftTodaysShareKeepsTheirNewZone() async throws {
        for isStillIn in [false, true] {
            let (controller, engine) = try makeController(ownerSettings)
            controller.testOnRebuildEngines = { _ in }
            controller.testIsFirstPerson = { _ in isStillIn }
            let link = try await controller.peopleSharing.makeLink(tripIDs: ["oslo"])
            guard case .guest(let id) = link.person else { return XCTFail("A zone of their own") }
            let accepted = InvitationLinkPlan.Participant(id: "place", isOwner: false, hasAccepted: true, isWaiting: false, hasOneTimeLink: true)
            cloud.zones[id] = GuestShare(participants: [accepted], joinedAccountIDs: ["_synthetic-partner"])
            await controller.testSettleGuests()
            let ledger = try XCTUnwrap(CrossDeviceSyncKeys.loadGuestLedger(id: id, from: container))
            XCTAssertEqual(ledger.closedAt != nil, isStillIn)
            XCTAssertEqual(ledger.guestAccountID, "_synthetic-partner")
            XCTAssertEqual(controller.sharedTripIDs.contains("oslo"), isStillIn)
            await controller.testWaitForPendingSync()
            await engine.stop()
        }
    }

    /// While the account changes or sharing ends, no engines are made in between.
    func testGuestZonesWaitForAnotherStep() async throws {
        let (controller, engine) = try makeController(ownerSettings)
        var rebuilt = 0
        var duringStep: Int?
        controller.testOnRebuildEngines = { _ in
            rebuilt += 1
            guard duringStep == nil else { return }
            // The last part of `forgetSyncing`, which still holds the engines.
            duringStep = 0
            Task { await controller.matchGuestZones() }
            try? await Task.sleep(for: .milliseconds(200))
            duringStep = rebuilt
        }
        await controller.testForgetSyncing(removingReceived: false)
        XCTAssertEqual(duringStep, 1, "Nothing is made in between")
        for _ in 0..<50 where rebuilt < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(rebuilt, 1, "What waited comes after")
        await engine.stop()
    }

    /// A zone that ended is never read again, so what its folder says about
    /// whose chapters are whose must outlast leaving today's share.
    func testAnEndedZonesChaptersStayItsOwnersAfterLeaving() async throws {
        var settings = ownerSettings
        settings.role = .participant
        let (controller, engine) = try makeController(settings)
        controller.testOnRebuildEngines = { _ in }
        controller.testRemoveReceivedOverride = {}
        let id = GuestZone.newID()
        try saveHost(id, endedAt: t0)
        let state = try SyncStateStore(folder: GuestZone.engineFolder(accountFolder: account, id: id, owned: false))
        state.setBase(SyncRecord(type: .trip, id: "theirs"), recordName: "Trip-theirs", systemFields: nil)
        try state.flushBases()
        await controller.testForgetSyncing(removingReceived: true)
        XCTAssertEqual(controller.testPrepareGuestBoard(folder: account)?.othersTrips, ["theirs"])
        await engine.stop()
    }

    // MARK: Leaving

    /// Also with the flag off, and offline first: then it syncs on.
    func testLeavingOneShareLeavesTheOthersAndMakesTheEnginesAnew() async throws {
        let id = GuestZone.newID(), other = GuestZone.newID()
        var index = GuestZoneIndex()
        index.hosts = [id: host, other: host]
        try index.save(accountFolder: account)
        cloud.joined = index.hosts
        func zone(_ id: String) -> CKRecordZone.ID { CKRecordZone.ID(zoneName: GuestZone.zoneName(for: id), ownerName: "_synthetic-host") }
        let shared = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [id, other].map { (id: String) -> CloudSyncEngine.ZoneRegistration in
                .init(kind: .guest(id: id), zoneID: zone(id),
                      stateFolder: GuestZone.engineFolder(accountFolder: account, id: id, owned: false))
            },
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), deviceID: "dev-people")
        let (controller, engine) = try makeController(ownerSettings, sharedEngine: shared)
        controller.testGuestSharingEnabled = false
        XCTAssertNotNil(controller.testPrepareGuestBoard(folder: account))
        var rebuilt = 0
        controller.testOnRebuildEngines = { _ in rebuilt += 1 }
        let people = controller.peopleSharing

        cloud.problem = .offline
        await expect(.offline) { try await people.leave(.host(id), sendingFirst: false) }
        var zones = await shared.registeredZoneIDs
        XCTAssertEqual(Set(zones), [zone(id), zone(other)])
        XCTAssertEqual(rebuilt, 0)

        // Their zone was never read here, so what waits is not known, and
        // sending first can't be promised.
        cloud.problem = nil
        let unsent = await people.unsentChanges(for: .host(id))
        XCTAssertNil(unsent)
        await expect(.notReady) { try await people.leave(.host(id), sendingFirst: true) }
        XCTAssertNotNil(cloud.joined[id])
        XCTAssertEqual(rebuilt, 0)

        try await people.leave(.host(id), sendingFirst: false)
        zones = await shared.registeredZoneIDs
        XCTAssertEqual(Set(zones), [zone(other)])
        XCTAssertEqual(Set(cloud.joined.keys), [other])
        XCTAssertGreaterThan(rebuilt, 0, "What it brought goes then")
        XCTAssertEqual(controller.testGuestRegistrations(folder: account).hosts, [zone(other)])
        XCTAssertFalse(people.people.contains { $0.id == .host(id) })
        XCTAssertTrue(people.people.contains { $0.id == .host(other) })
        XCTAssertEqual(controller.testSettingsSnapshot, ownerSettings, "Today's share never notices")
        await expect(.changed) { try await people.leave(.host(id), sendingFirst: false) }
        // One's own shares are stopped, not left.
        await expect(.changed) { try await people.leave(.first, sendingFirst: false) }
        await expect(.changed) { try await people.leave(.guest(other), sendingFirst: false) }
        await controller.testWaitForPendingSync()
        await shared.stop()
        await engine.stop()
    }

    /// Today's way out of today's share; without iCloud at hand they stay, and
    /// the page is told why, once.
    func testLeavingTodaysShareSaysWhatWentWrong() async throws {
        var settings = ownerSettings
        settings.role = .participant
        let (controller, engine) = try makeController(settings)
        await expect(.refused) { try await controller.peopleSharing.leave(.first, sendingFirst: false) }
        XCTAssertEqual(controller.testSettingsSnapshot, settings)
        XCTAssertNil(controller.exitProblem)
        XCTAssertNil(controller.lastError)
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    // MARK: What an ended share brought

    /// In the library and its files; which records go, and every restart, is
    /// in the package's `GuestClearingTests`.
    func testWhatAnEndedZoneBroughtGoesAndOwnWordsWaitForThePhoto() throws {
        let id = GuestZone.newID(), theirs = "_synthetic-host"
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews"))
        let voices: URL = folder.appending(path: "voices")
        func file(_ voice: String) -> URL {
            voices.appending(path: VoiceCachePolicy.StorageBucket.cache.folderName).appending(path: VoiceCachePolicy.fileName(for: voice))
        }
        try FileManager.default.createDirectory(at: file("v").deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file("v"))

        let context = ModelContext(container)
        let trip = Trip(id: "t", name: "Kyoto", startDate: t0, endDate: t0)
        func photo(_ id: String, source: String, owner: String?) throws -> MediaItem {
            let photo = MediaItem(id: id, captureDate: t0, width: 8, height: 8, source: .file, tripID: "t", trip: trip, localDayKey: "2026-02-02")
            photo.sourceRaw = source
            photo.ownerAccountID = owner
            context.insert(photo)
            try FileManager.default.createDirectory(at: previews.folder, withIntermediateDirectories: true)
            try Data([1]).write(to: previews.url(mediaID: id))
            return photo
        }
        let gone = try photo("gone", source: SyncModelCoding.sharedSourceRaw, owner: theirs)
        _ = try photo("both", source: MediaSource.file.rawValue, owner: theirs)
        let own = Memory(id: "own", text: "own words", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: gone)
        context.insert(own)
        context.insert(Memory(id: "theirs", text: "their words", author: .partner, authorAccountID: theirs, mediaItem: gone))
        context.insert(MemoryRevision(id: "earlier", text: "earlier", editedBy: MomentsAccount.localID, baseRevision: 0, memory: own))
        context.insert(Comment(id: "reply", memoryID: "theirs", text: "own reply", authorAccountID: MomentsAccount.localID))
        context.insert(Favorite(mediaID: "gone", accountID: MomentsAccount.localID, isFavorite: true, mediaItem: gone))
        context.insert(FaceScanRecord(id: "gone"))
        try context.save()

        let state = try SyncStateStore(folder: GuestZone.engineFolder(accountFolder: account, id: id, owned: false))
        let held: [(SyncRecordType, String)] = [
            (.trip, "t"), (.mediaItem, "gone"), (.mediaItem, "both"), (.memory, "own"), (.memory, "theirs"), (.voiceMemory, "v"),
        ]
        for (type, id) in held { state.setBase(SyncRecord(type: type, id: id), recordName: "\(type)-\(id)", systemFields: nil) }
        try state.flushBases()
        try saveHost(id, endedAt: t0)

        let sharing = GuestInvitations(account: { [unowned self] in
            GuestInvitations.Account(
                accountID: "_synthetic-owner", folder: account, cloud: cloud, ledgers: NoLedgers(), register: { _ in }, ledgerChanged: { _ in })
        })
        func remove(_ zone: EndedHostZone) throws -> Set<SyncRecordKey> {
            try zone.remove(from: container, previews: previews, voiceAudioRoot: voices, removeThumbnails: false)
        }
        // Ends after the library is saved and before anything was noted.
        XCTAssertFalse(sharing.clearEnded { (zone: EndedHostZone) throws -> Set<SyncRecordKey> in
            _ = try remove(zone)
            try Data([1]).write(to: previews.url(mediaID: "gone"))
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertTrue(sharing.clearEnded(remove: remove))

        let after = ModelContext(container)
        let photos = try after.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(photos.map(\.id), ["both"], "Imported here too")
        XCTAssertNil(photos.first?.ownerAccountID)
        XCTAssertEqual(try after.fetch(FetchDescriptor<Trip>()).map(\.id), ["t"], "It is in this chapter")
        let memories = try after.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(memories.map(\.text), ["own words"])
        XCTAssertEqual(memories.first?.mediaID, "gone", "On it again if it returns")
        XCTAssertNil(memories.first?.mediaItem)
        XCTAssertEqual(try after.fetch(FetchDescriptor<MemoryRevision>()).map(\.id), ["earlier"])
        XCTAssertEqual(try after.fetch(FetchDescriptor<Comment>()).map(\.id), ["reply"])
        XCTAssertEqual(try after.fetchCount(FetchDescriptor<Favorite>()), 0)
        XCTAssertEqual(try after.fetchCount(FetchDescriptor<FaceScanRecord>()), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previews.url(mediaID: "gone").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: previews.url(mediaID: "both").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("v").path))
    }

    private func write(_ photo: String, to files: SharedPreviewFiles) throws {
        try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
        try Data([1]).write(to: files.url(mediaID: photo))
    }

    private func isThere(_ photo: String, in files: SharedPreviewFiles) -> Bool {
        FileManager.default.fileExists(atPath: files.url(mediaID: photo).path)
    }

    /// The pictures of a zone that ended, or that this person left, go once
    /// nothing waits for another zone. The neighbour keeps the same photo's.
    func testThePicturesOfAZoneThatIsOverGoAndTheNeighboursStay() async throws {
        for isLeft: Bool in [false, true] {
            try startAnew()
            let id = GuestZone.newID(), other = GuestZone.newID()
            let common = SharedPreviewFiles(folder: folder.appending(path: "previews"))
            let ended = ZonePictures(zoneID: id, in: common), neighbour = ZonePictures(zoneID: other, in: common)
            let closedID = GuestZone.newID()
            let ownClosed = ZonePictures(zoneID: closedID, in: common)
            var closed = GuestLedger(ownerAccountID: "_synthetic-owner")
            XCTAssertTrue(closed.join(accountID: "_synthetic-host", at: t0))
            closed.close(at: t0)
            let ledgers = NoLedgers(rows: [closedID: closed])
            let waiting = SharedPreviewFiles(folder: common.madeFolder.appending(path: other))
            for files in [ended.shown, neighbour.shown, ownClosed.shown] { try write("photo", to: files) }
            try write("aside", to: ended.aside)
            try write("guest's", to: ownClosed.shown)
            for files in [common, waiting] { try write("mine", to: files) }

            let context = ModelContext(container)
            for (photo, owner) in [("photo", "_synthetic-host"), ("mine", MomentsAccount.localID)] {
                let item = MediaItem(id: photo, captureDate: t0, width: 8, height: 8, source: .file, localDayKey: "2026-02-02")
                if photo == "photo" { item.sourceRaw = SyncModelCoding.sharedSourceRaw }
                item.ownerAccountID = owner
                context.insert(item)
            }
            try context.save()
            let thumbnails = folder.appending(path: "thumbnails")
            try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
            func thumbnail(_ id: String) -> URL { thumbnails.appending(path: id + "-8x8.jpg") }
            let drawn: [URL] = ["photo", "aside", "forgotten"].map { thumbnail(ZonePictures.thumbnailID($0)) }
            for url in drawn + [thumbnail("mine")] { try Data([1]).write(to: url) }
            // After the photos are saved: a new row drops what was drawn before it.
            let cache = ThumbnailCache(directory: thumbnails, photos: nil)
            func state(_ id: String) throws -> SyncStateStore {
                try SyncStateStore(folder: GuestZone.engineFolder(accountFolder: account, id: id, owned: false))
            }
            for zone in [id, other] {
                let state = try state(zone)
                for photo in zone == other ? ["photo", "near"] : ["photo", "aside"] {
                    state.setBase(SyncRecord(type: .mediaItem, id: photo), recordName: "MediaItem-\(photo)", systemFields: nil)
                }
                if zone == other {
                    state.setBase(SyncRecord(type: .previewAsset, id: "preview:photo"), recordName: "PreviewAsset-photo", systemFields: nil)
                }
                try state.flushBases()
            }
            var index = GuestZoneIndex()
            index.hosts = [id: host, other: host]
            if !isLeft { index.hosts[id]?.endedAt = t0 }
            try index.save(accountFolder: account)
            cloud.joined = index.hosts
            let sharing = GuestInvitations(account: { [unowned self] in
                GuestInvitations.Account(
                    accountID: "_synthetic-owner", folder: account, cloud: cloud, ledgers: ledgers, register: { _ in }, ledgerChanged: { _ in })
            })
            func remove(_ zone: EndedHostZone) throws -> Set<SyncRecordKey> {
                XCTAssertEqual(zone.id, id)
                return try zone.remove(from: container, previews: common, voiceAudioRoot: nil, thumbnailCache: cache)
            }
            if isLeft {
                cloud.problem = .offline
                await expect(.offline) { try await sharing.leave(id: id) }
                sharing.clearEnded(remove: remove)
                XCTAssertTrue(isThere("photo", in: ended.shown), "Still a guest")
                cloud.problem = nil
                try await sharing.leave(id: id)
            }

            XCTAssertFalse(sharing.clearEnded(remove: remove), "The neighbour holds the photo")
            XCTAssertTrue(isThere("photo", in: ended.shown))
            XCTAssertFalse(isThere("aside", in: ended.aside), "Nobody else holds this one, so it does not wait")
            XCTAssertTrue(isThere("photo", in: ownClosed.shown))
            XCTAssertEqual(drawn.map { FileManager.default.fileExists(atPath: $0.path) }, [true, false, true])
            let beside = try state(other)
            beside.removeBase(SyncRecordKey(.mediaItem, "photo"))
            try beside.flushBases()
            // Ends after the files went and before that was noted.
            XCTAssertFalse(sharing.clearEnded { (zone: EndedHostZone) throws -> Set<SyncRecordKey> in
                _ = try remove(zone)
                try write("photo", to: ended.shown)
                throw CocoaError(.fileWriteOutOfSpace)
            })
            XCTAssertTrue(sharing.clearEnded(remove: remove))
            XCTAssertFalse(FileManager.default.fileExists(atPath: ended.shown.folder.path))
            XCTAssertTrue(isThere("photo", in: neighbour.shown), "That zone still has a picture of it, and would not bring it again")
            XCTAssertFalse(isThere("photo", in: ownClosed.shown), "The photo is gone, so nothing needs it")
            XCTAssertTrue(isThere("guest's", in: ownClosed.shown))
            XCTAssertEqual(drawn.map { FileManager.default.fileExists(atPath: $0.path) }, [false, false, false])
            XCTAssertTrue(FileManager.default.fileExists(atPath: thumbnail("mine").path))
            XCTAssertTrue(isThere("mine", in: common))
            XCTAssertTrue(isThere("mine", in: waiting))
        }
    }

    /// Pictures made for a zone go once it is closed. Those the guest brought
    /// stay with the guest's photos.
    func testThePicturesMadeForAZoneGoOnceItIsClosed() async throws {
        for isPhone: Bool in [false, true] {
            try startAnew()
            let (controller, engine) = try makeController(ownerSettings, isPhone: isPhone)
            let people = controller.peopleSharing
            let one = try await people.makeLink(tripIDs: ["oslo"]), other = try await people.makeLink(tripIDs: ["oslo"])
            guard case .guest(let id) = one.person, case .guest(let otherID) = other.person else { return XCTFail("A zone each") }
            let common = SharedPreviewFiles(folder: folder.appending(path: "previews"))
            let made = SharedPreviewFiles(folder: common.madeFolder.appending(path: id))
            let kept = [common, SharedPreviewFiles(folder: common.madeFolder.appending(path: otherID)), ZonePictures(zoneID: id, in: common).shown]
            for files in kept + [made] { try write("photo", to: files) }

            cloud.problem = .offline
            await expect(.offline) { try await people.withdraw(one.person) }
            controller.testClearEnded(previews: common, withHosts: !isPhone)
            XCTAssertTrue(isThere("photo", in: made), "The link goes on")
            cloud.problem = nil
            try await people.withdraw(one.person)
            controller.testClearEnded(previews: common, withHosts: !isPhone)
            XCTAssertFalse(FileManager.default.fileExists(atPath: made.folder.path))
            for files in kept { XCTAssertTrue(isThere("photo", in: files), files.folder.path) }
            await controller.testWaitForPendingSync()
            await engine.stop()
        }
    }

    private struct NoLedgers: GuestLedgerStore {
        var rows: [String: GuestLedger?] = [:]
        func all() throws -> [String: GuestLedger?] { rows }
        func save(_ ledger: GuestLedger, id: String) throws {}
    }

    func testWhatICloudSaysBecomesOneOfThePagesProblems() {
        XCTAssertEqual(PeopleSharingProblem(CKError(.networkFailure)), .offline)
        XCTAssertEqual(PeopleSharingProblem(CKError(.quotaExceeded)), .refused)
        XCTAssertEqual(PeopleSharingProblem(CancellationError()), .changed)
        XCTAssertEqual(PeopleSharingProblem(SharingError.notReady), .notReady)
    }
}
