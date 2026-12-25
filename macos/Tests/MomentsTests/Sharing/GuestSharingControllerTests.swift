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

    /// Sync now ends only when a picture it had made for a guest is sent too.
    func testSyncNowWaitsForAGuestsPicture() async throws {
        let (controller, engine) = try makeController(ownerSettings, isPhone: true)
        controller.testOnRebuildEngines = { _ in }
        let link = try await controller.peopleSharing.makeLink(tripIDs: ["oslo"])
        guard case .guest(let id) = link.person else { return XCTFail("A zone of their own") }
        let accepted = InvitationLinkPlan.Participant(id: "place", isOwner: false, hasAccepted: true, isWaiting: false, hasOneTimeLink: true)
        cloud.zones[id] = GuestShare(participants: [accepted], joinedAccountIDs: ["_synthetic-guest"])
        var ledger = try XCTUnwrap(CrossDeviceSyncKeys.loadGuestLedger(id: id, from: container))
        ledger.join(accountID: "_synthetic-guest", at: t0)
        try StoredGuestLedgers(container: container).save(ledger, id: id)
        await engine.refreshGuestSlots()

        let guestZone = LiveGuestZoneCloud.zoneID(id)
        let zones: [CKRecordZone.ID] = [SyncStateStore.defaultZoneName, SyncStateStore.ownZoneName].map { (name: String) -> CKRecordZone.ID in
            CKRecordZone.ID(zoneName: name, ownerName: CKCurrentUserDefaultName)
        }
        let fake = FakeCloudSyncBackend(initialZones: zones + [guestZone])
        await engine.testAttachFakeSyncBackend(fake)
        let clock = OSAllocatedUnfairLock(initialState: Date.now)
        await engine.testConfigureDirectRead(now: {
            clock.withLock { (now: inout Date) -> Date in
                now = now.addingTimeInterval(20)
                return now
            }
        }, handler: nil)
        await engine.setOwnPreviewFetch { (_: String) async -> Data? in
            try? await Task.sleep(for: .milliseconds(200))
            return Data("synthetic".utf8)
        }
        await engine.start()
        for _ in 0..<6 { await controller.labSyncNow(pressingSyncNow: false) }

        let trip = Trip(id: "oslo", name: "oslo", updatedAt: t0)
        container.mainContext.insert(trip)
        let photo = MediaItem(id: "photo-oslo", captureDate: t0, width: 100, height: 100, trip: trip, updatedAt: t0)
        photo.ownerAccountID = MomentsAccount.localID
        container.mainContext.insert(photo)
        try container.mainContext.save()
        controller.notePhoneSave(saved: [SyncRecordKey(.trip, "oslo"), SyncRecordKey(.mediaItem, "photo-oslo")], deleted: [])
        let sent = SyncRecordName.make(type: .mediaItem, id: "photo-oslo")
        let picture = SyncRecordName.make(type: .previewAsset, id: SharedPreview.recordID(mediaID: "photo-oslo"))
        var held = Set<String>()
        for _ in 0..<4 where !held.contains(sent) {
            await controller.labSyncNow(pressingSyncNow: false)
            held = Set(fake.records(in: guestZone).map(\.recordID.recordName))
        }
        XCTAssertTrue(held.contains(sent))
        XCTAssertTrue(held.contains(picture), "In the same Sync now")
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
        controller.testSaveShareOverride = { (_: CKShare) -> CKShare in throw CKError(.networkUnavailable) }
        let people = controller.peopleSharing
        for _ in 0..<2 {
            await expect(.offline) { _ = try await people.makeLink(tripIDs: ["kyoto"]) }
            XCTAssertEqual(people.people.map(\.id), [.first])
            XCTAssertEqual(people.people.map(\.state), [.waiting])
        }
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
            let state = GuestZone.engineFolder(accountFolder: account, id: GuestZone.newID(), owned: owned)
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

    func testWhatICloudSaysBecomesOneOfThePagesProblems() {
        XCTAssertEqual(PeopleSharingProblem(CKError(.networkFailure)), .offline)
        XCTAssertEqual(PeopleSharingProblem(CKError(.quotaExceeded)), .refused)
        XCTAssertEqual(PeopleSharingProblem(CancellationError()), .changed)
        XCTAssertEqual(PeopleSharingProblem(SharingError.notReady), .notReady)
    }
}
