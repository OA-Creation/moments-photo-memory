import CloudKit
import Foundation
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneSharingManageTests: XCTestCase {
    private var wasReplicaEnabled = false
    private var tempFolders: [URL] = []

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        tempFolders.removeAll()
    }

    private func makeTempDir(_ label: String) -> URL {
        let base = FileManager.default.temporaryDirectory.standardizedFileURL
        let url = base.appending(path: "PhoneSharingManageTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        precondition(url.standardizedFileURL.path.hasPrefix(base.path), "Test folder must stay inside temporaryDirectory")
        tempFolders.append(url)
        return url
    }
    func testPhoneStatusFixedSharingStateAndActionCallbacks() async {
        let joinedDate = Date(timeIntervalSince1970: 1_778_000_000)
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true, unsent: 2),
            ownZoneActive: true
        )
        XCTAssertEqual(status.sharingRole, .partner)
        XCTAssertFalse(status.isShareOwner)
        XCTAssertFalse(status.canOfferSharing)

        status.updateFixedSharing(
            role: .owner,
            partnerJoinedAt: .some(joinedDate),
            sharedTripIDs: ["t1", "t2"]
        )
        XCTAssertEqual(status.sharingRole, .owner)
        XCTAssertTrue(status.isShareOwner)
        XCTAssertTrue(status.canOfferSharing)
        XCTAssertEqual(status.partnerJoinedAt, joinedDate)
        XCTAssertEqual(status.sharedTripIDs, ["t1", "t2"])

        var toggled: (String, Bool)?
        var stopped = false
        var leftSendingFirst: Bool?
        var invitedIDs: Set<String>?
        status.onUnsentChanges = { 5 }
        status.onSetTripShared = { id, shared in toggled = (id, shared) }
        status.onStopSharing = { stopped = true }
        status.onLeave = { sendingFirst in leftSendingFirst = sendingFirst }
        status.onPrepareShareInvitation = { ids in invitedIDs = ids }

        let unsent = await status.unsentChanges()
        XCTAssertEqual(unsent, 5)
        status.setTrip("t1", shared: false)
        XCTAssertEqual(toggled?.0, "t1")
        XCTAssertEqual(toggled?.1, false)
        await status.stopSharing()
        XCTAssertTrue(stopped)
        await status.leave(sendingFirst: true)
        XCTAssertEqual(leftSendingFirst, true)
        await status.prepareShareInvitation(tripIDs: ["t2"])
        XCTAssertEqual(invitedIDs, ["t2"])
    }

    func testPhoneSessionConfigureSharingDemoHandlesOwnerInvitedAndOfflinePartner() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let chapterIDs = try XCTUnwrap(session.demo?.chapterIDs)
        XCTAssertEqual(chapterIDs.count, 3)

        // Owner sharing: unshare one chapter, then stop sharing.
        PhoneSession.configureSharingDemo(mode: "ownerSharing", session: session, chapterIDs: chapterIDs)
        XCTAssertEqual(session.status.sharingRole, .owner)
        XCTAssertEqual(session.status.sharedTripIDs, Set(chapterIDs))
        XCTAssertNotNil(session.status.partnerJoinedAt)

        session.status.setTrip(chapterIDs[0], shared: false)
        XCTAssertFalse(session.status.sharedTripIDs.contains(chapterIDs[0]))
        XCTAssertEqual(session.status.sharedTripIDs.count, 2)

        await session.status.stopSharing()
        XCTAssertEqual(session.status.facts.sharing, .none)
        XCTAssertEqual(session.status.sharingRole, .none)
        XCTAssertTrue(session.status.sharedTripIDs.isEmpty)

        // Invited waiting: 2 chapters selected, withdraw returns to notShared.
        PhoneSession.configureSharingDemo(mode: "invitedWaiting", session: session, chapterIDs: chapterIDs)
        XCTAssertEqual(session.status.facts.sharing, .invited)
        XCTAssertEqual(session.status.sharingRole, .owner)
        XCTAssertEqual(session.status.sharedTripIDs.count, 2)
        await session.status.stopSharing()
        XCTAssertEqual(session.status.facts.sharing, .none)

        // Partner offline with 3 unsent changes: leave refuses offline and preserves chapters.
        PhoneSession.configureSharingDemo(mode: "partnerOfflineUnsent", session: session, chapterIDs: chapterIDs)
        XCTAssertEqual(session.status.sharingRole, .partner)
        XCTAssertFalse(session.status.facts.isOnline)
        let unsent = await session.status.unsentChanges()
        XCTAssertEqual(unsent, 3)

        await session.status.leave(sendingFirst: true)
        XCTAssertEqual(session.status.exitProblem, .offline)
        XCTAssertNotNil(session.status.lastSharingError)
        XCTAssertEqual(session.status.facts.sharing, .joined)
        XCTAssertEqual(session.status.sharedTripIDs, Set(chapterIDs))
    }

    func testPhoneSharingManageViewHostsCleanlyAcrossModesAndAccessibilitySize() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let shelf = ChapterShelf(store: store, decisions: LibraryDecisions.shared)
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: 3),
            ownZoneActive: true
        )
        status.updateFixedSharing(role: .partner, exitProblem: .some(.offline))

        let host = UIHostingController(
            rootView: NavigationStack {
                PhoneSharingManageView()
            }
            .environment(status)
            .environment(shelf)
            .environment(\.dynamicTypeSize, .accessibility2)
        )
        host.loadViewIfNeeded()
        XCTAssertNotNil(host.view)
    }

    func testExitActionsGuardAgainstConcurrentDoubleTapAndDisableDuringFlight() async {
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true, unsent: 2),
            ownZoneActive: true
        )
        status.updateFixedSharing(role: .owner, sharedTripIDs: ["t1", "t2"])

        var stopCalls = 0
        var leaveCalls = 0
        var leaveArgs: [Bool] = []
        var setTripCalls = 0
        var stopResume: CheckedContinuation<Void, Never>?
        var leaveResume: CheckedContinuation<Void, Never>?

        status.onStopSharing = {
            stopCalls += 1
            await withCheckedContinuation { continuation in stopResume = continuation }
        }
        status.onLeave = { sendingFirst in
            leaveCalls += 1
            leaveArgs.append(sendingFirst)
            await withCheckedContinuation { continuation in leaveResume = continuation }
        }
        status.onSetTripShared = { _, _ in setTripCalls += 1 }

        // 1. Concurrent double call to stopSharing (also backs Withdraw invitation): runs once and blocks sibling actions.
        let firstStop = Task { await status.stopSharing() }
        while stopResume == nil { await Task.yield() }
        XCTAssertTrue(status.isExiting, "isExiting must be true while stopSharing is in flight")

        let secondStop = Task { await status.stopSharing() }
        let blockedLeave = Task { await status.leave(sendingFirst: true) }
        status.setTrip("t1", shared: false)
        await secondStop.value
        await blockedLeave.value
        XCTAssertEqual(stopCalls, 1, "Concurrent double-tap on stopSharing must invoke engine exactly once")
        XCTAssertEqual(leaveCalls, 0, "leave must be ignored while stopSharing is in flight")
        XCTAssertEqual(setTripCalls, 0, "per-chapter unshare must be ignored while stopSharing is in flight")

        stopResume?.resume()
        await firstStop.value
        XCTAssertFalse(status.isExiting, "isExiting must reset to false after stopSharing completes")

        // 2. Concurrent double call to leave(sendingFirst:): runs once and blocks concurrent stopSharing/leave.
        let firstLeave = Task { await status.leave(sendingFirst: true) }
        while leaveResume == nil { await Task.yield() }
        XCTAssertTrue(status.isExiting, "isExiting must be true while leave is in flight")

        let secondLeave = Task { await status.leave(sendingFirst: false) }
        let blockedStop = Task { await status.stopSharing() }
        await secondLeave.value
        await blockedStop.value
        XCTAssertEqual(leaveCalls, 1, "Concurrent double-tap on leave must invoke engine exactly once")
        XCTAssertEqual(leaveArgs, [true])
        XCTAssertEqual(stopCalls, 1, "stopSharing must be ignored while leave is in flight")

        leaveResume?.resume()
        await firstLeave.value
        XCTAssertFalse(status.isExiting, "isExiting must reset to false after leave completes")
    }

    func testPerChapterUnshareGuardsAgainstDoubleInvocationAndReenablesAfterReshare() async throws {
        // Case A: Mock callback that does not synchronously remove tripID keeps trip marked unsharing until re-shared.
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            ownZoneActive: true
        )
        status.updateFixedSharing(role: .owner, sharedTripIDs: ["t1", "t2"])

        var calls: [(String, Bool)] = []
        status.onSetTripShared = { id, shared in calls.append((id, shared)) }

        status.setTrip("t1", shared: false)
        XCTAssertTrue(status.isUnsharingTrip("t1"), "Unsharing trip must mark button disabled while pending")
        status.setTrip("t1", shared: false)
        XCTAssertEqual(calls.count, 1, "Rapid double unshare on the same chapter must invoke callback exactly once")

        status.setTrip("t1", shared: true)
        XCTAssertFalse(status.isUnsharingTrip("t1"), "Re-sharing must clear unsharing lock")
        status.setTrip("t1", shared: false)
        XCTAssertEqual(calls.count, 3)

        // Case B: Interactive ownerSharing demo drops chapter on first call and ignores duplicate unshare.
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let chapterIDs = try XCTUnwrap(session.demo?.chapterIDs)
        PhoneSession.configureSharingDemo(mode: "ownerSharing", session: session, chapterIDs: chapterIDs)

        let originalHandler = session.status.onSetTripShared
        var demoUnshareCalls = 0
        session.status.onSetTripShared = { id, shared in
            demoUnshareCalls += 1
            originalHandler?(id, shared)
        }
        session.status.setTrip(chapterIDs[0], shared: false)
        session.status.setTrip(chapterIDs[0], shared: false)
        XCTAssertEqual(demoUnshareCalls, 1, "Duplicate per-chapter unshare must be ignored once chapter is unshared")
        XCTAssertFalse(session.status.sharedTripIDs.contains(chapterIDs[0]))
    }

    private func waitForShelf(_ shelf: ChapterShelf, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await shelf.refresh(), shelf.isBuilt { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return shelf.isBuilt
    }

    func testUnsharingLastChapterInOwnerAndInvitedDoesNotResurrectShelfChapters() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built = await waitForShelf(session.shelf)
        XCTAssertTrue(built, "threeChapters shelf did not build")
        let chapterIDs = try XCTUnwrap(session.demo?.chapterIDs)
        XCTAssertEqual(chapterIDs.count, 3)

        // Owner mode: unshare every chapter including the last one.
        PhoneSession.configureSharingDemo(mode: "ownerSharing", session: session, chapterIDs: chapterIDs)
        let staleAllSharedCards = session.shelf.cards
        XCTAssertEqual(staleAllSharedCards.count, 3)
        XCTAssertTrue(staleAllSharedCards.allSatisfy(\.isShared))

        for id in chapterIDs {
            session.status.setTrip(id, shared: false)
        }
        XCTAssertTrue(session.status.sharedTripIDs.isEmpty)
        XCTAssertTrue(session.status.hasExplicitSharedTripIDs)
        XCTAssertEqual(session.shelf.sharedChapterIDs, [])
        XCTAssertTrue(
            PhoneSharingManageView.resolvedDisplayTripIDs(status: session.status, shelfCards: staleAllSharedCards).isEmpty,
            "Unsharing the last chapter in owner mode must NOT fall back to shelf.cards and resurrect chapters"
        )

        // Invited mode: unshare both chapters including the last one.
        PhoneSession.configureSharingDemo(mode: "invitedWaiting", session: session, chapterIDs: chapterIDs)
        for id in Array(chapterIDs.prefix(2)) {
            session.status.setTrip(id, shared: false)
        }
        XCTAssertTrue(session.status.sharedTripIDs.isEmpty)
        XCTAssertTrue(session.status.hasExplicitSharedTripIDs)
        XCTAssertTrue(
            PhoneSharingManageView.resolvedDisplayTripIDs(status: session.status, shelfCards: staleAllSharedCards).isEmpty,
            "Unsharing the last chapter in invited mode must NOT resurrect chapters from shelf"
        )

        // Unconfigured legacy demo (no explicit sharedTripIDs set) keeps shelf fallback.
        let legacyStatus = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            ownZoneActive: false
        )
        XCTAssertFalse(legacyStatus.hasExplicitSharedTripIDs)
        XCTAssertEqual(
            PhoneSharingManageView.resolvedDisplayTripIDs(status: legacyStatus, shelfCards: staleAllSharedCards),
            Set(staleAllSharedCards.map(\.id))
        )
    }

    func testLiveOwnerSharedTripIDsUsesOwnerIntentSetAndDropsUnsharedChapterAtOnce() async throws {
        // Pure phase-resolution rule check.
        XCTAssertEqual(
            PhoneStatus.resolvedSharedTripIDs(phase: .shared(isOwner: true), ownerIntentIDs: ["t2"], effectiveIDs: ["t1", "t2"]),
            ["t2"]
        )
        XCTAssertEqual(
            PhoneStatus.resolvedSharedTripIDs(phase: .invited, ownerIntentIDs: [], effectiveIDs: ["t1"]),
            []
        )
        XCTAssertEqual(
            PhoneStatus.resolvedSharedTripIDs(phase: .shared(isOwner: false), ownerIntentIDs: [], effectiveIDs: ["t1", "t2"]),
            ["t1", "t2"]
        )
        XCTAssertEqual(
            PhoneStatus.resolvedSharedTripIDs(phase: .notShared, ownerIntentIDs: ["t1"], effectiveIDs: ["t1"]),
            []
        )

        // Real SharingController + PhoneStatus: syncedSharedTripIDs still contains t1 after unshare,
        // yet PhoneStatus.sharedTripIDs must drop t1 at once and not resurrect when last chapter is unshared.
        let t0 = Date(timeIntervalSince1970: 1_720_000_000)
        let ownerAccount = "_synthetic-owner"
        let partnerAccount = "_synthetic-partner"
        let ownKey = Data(repeating: 0x2B, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        for (id, name) in [("t1", "Trip One"), ("t2", "Trip Two")] {
            let trip = Trip(id: id, name: name, startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
            let photo = MediaItem(id: "m-\(id)", captureDate: t0, kind: .photo, source: .file, tripID: id, updatedAt: t0, updatedBy: MomentsAccount.localID)
            photo.ownerAccountID = MomentsAccount.localID
            photo.trip = trip
            ctx.insert(trip); ctx.insert(photo)
        }
        try ctx.save()

        let settingsStore = try SyncStateStore(folder: makeTempDir("live-settings"))
        let initialSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1", "t2"]),
            partnerAccountID: partnerAccount,
            role: .owner,
            zoneOwnerName: ownerAccount,
            sharingSince: t0
        )
        try settingsStore.saveSettings(initialSettings)

        let controller = SharingController(phonePushOnly: false)
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: makeTempDir("live-shared")),
                .init(space: .own, zoneID: ownZoneID, stateFolder: makeTempDir("live-own"), recordNameKey: ownKey),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: makeTempDir("live-previews"))
        )
        await engine.reconcile(sharingScope: .selectedTrips(["t1", "t2"]))
        _ = await engine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: engine
        )
        await controller.testWireConfiguredEngines()
        for _ in 0..<40 where !controller.syncedSharedTripIDs.isSuperset(of: ["t1", "t2"]) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(controller.syncedSharedTripIDs.isSuperset(of: ["t1", "t2"]), "Test precondition: syncedSharedTripIDs should include t1 and t2")

        let status = PhoneStatus(sharing: controller, network: NetworkWatch())
        XCTAssertTrue(status.hasExplicitSharedTripIDs)
        XCTAssertEqual(status.sharedTripIDs, ["t1", "t2"])

        // Unshare t1: controller.syncedSharedTripIDs / effectiveSharedTripIDs still keeps t1 until CloudKit deletes it,
        // but PhoneStatus.sharedTripIDs must drop t1 immediately.
        status.setTrip("t1", shared: false)
        XCTAssertTrue(controller.effectiveSharedTripIDs.contains("t1"), "Test precondition: syncedSharedTripIDs still holds t1 before remote delete")
        XCTAssertEqual(status.sharedTripIDs, ["t2"], "Owner status.sharedTripIDs must drop t1 immediately without unioning syncedSharedTripIDs")

        // Unshare t2 (the last chapter): status.sharedTripIDs becomes empty and view resolver does NOT fall back to shelf cards.
        status.setTrip("t2", shared: false)
        XCTAssertTrue(status.sharedTripIDs.isEmpty)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let shelf = ChapterShelf(store: store, decisions: LibraryDecisions.shared)
        let shelfBuilt = await waitForShelf(shelf)
        XCTAssertTrue(shelfBuilt, "live test shelf did not build")
        XCTAssertFalse(shelf.cards.isEmpty)
        XCTAssertTrue(shelf.cards.allSatisfy(\.isShared), "Unconfigured shelf cards default to isShared == true")
        XCTAssertTrue(
            PhoneSharingManageView.resolvedDisplayTripIDs(status: status, shelfCards: shelf.cards).isEmpty,
            "Live owner with 0 shared chapters must not resurrect shelf cards via isEmpty fallback"
        )
        await controller.testWaitForPendingSync()
        await engine.stop()
    }

    func testPhoneCloudShareSheetFactoryAndRouterSharingRequest() async throws {
        let link = try XCTUnwrap(URL(string: "https://example.invalid/share"))
        let controller = PhoneCloudShareSheet.makeActivityViewController(link: link)
        XCTAssertNotNil(controller)

        let router = PhoneRouter()
        router.showSharingSettings(preselectedTripID: "journeyB")
        XCTAssertTrue(router.isShowingSettings)
        XCTAssertEqual(router.consumePendingSettingsSubpageRequest(), .sharingManage(preselectedTripID: "journeyB"))
        XCTAssertNil(router.consumePendingSettingsSubpageRequest())

        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let chapterIDs = try XCTUnwrap(session.demo?.chapterIDs)
        PhoneSession.configureSharingDemo(mode: "notSharedOwnChapters", session: session, chapterIDs: chapterIDs)
        XCTAssertEqual(session.status.facts.sharing, .none)
        XCTAssertTrue(session.status.canOfferSharing)

        let picked: Set<String> = [chapterIDs[0], chapterIDs[1]]
        let payload = await session.status.prepareShareInvitationPayload(tripIDs: picked)
        XCTAssertEqual(payload?.isSimulatedForTesting, true)
        XCTAssertEqual(payload?.tripIDs, picked)
        XCTAssertEqual(session.status.facts.sharing, .invited)
        XCTAssertEqual(session.status.sharedTripIDs, picked)

        // The demo stub reports what it was handed; in production `SharingController.makeShare`
        // keeps the owner's scope when the share already exists.
        let resendPayload = await session.status.prepareShareInvitationPayload(tripIDs: picked)
        XCTAssertEqual(resendPayload?.tripIDs, picked)
        XCTAssertEqual(session.status.sharedTripIDs, picked, "resending must not reset the shared chapters")

        let built = await waitForShelf(session.shelf)
        XCTAssertTrue(built, "threeChapters shelf did not build")
        let card = try XCTUnwrap(session.shelf.cards.first)
        XCTAssertFalse(PhoneShareChapterOwnership.isOwnChapter(card, shelf: session.shelf, actions: nil), "without PhoneActions the sharing filter must fail closed")
    }

    func testCanStartSharingOnlyInASettledNotSharedState() {
        let notShared = SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: true)
        func live(
            facts: SyncStatusFacts = notShared, role: PhoneSharingManageModel.Role = .none, phase: SharingController.Phase = .notShared,
            joining: SharingController.Joining? = nil, connection: PhoneStatus.Connection = .connected,
            invitation: PhoneStatus.InvitationState = .idle, preparing: Bool = false
        ) -> Bool {
            PhoneStatus.canStartSharing(facts: facts, role: role, livePhase: phase, liveJoining: joining, connection: connection, invitationState: invitation, isPreparingInvitation: preparing)
        }
        XCTAssertTrue(live())
        XCTAssertFalse(live(invitation: .pending), "a pending invitation link must block starting a share")
        XCTAssertFalse(live(invitation: .inProgress), "accepting an invitation must block starting a share")
        XCTAssertFalse(live(invitation: .failed(nil)), "a failed join can still be retried, so it blocks too")
        XCTAssertFalse(live(joining: .inProgress), "the engine joining must block starting a share")
        XCTAssertFalse(live(phase: .checking), "the launch check must block starting a share")
        XCTAssertFalse(live(connection: .unknown), "an unknown connection must block starting a share")
        XCTAssertFalse(live(facts: SyncStatusFacts(account: .signedIn, sharing: .joining, isOnline: true)))
        XCTAssertFalse(live(role: .owner), "an owner resends rather than starts")
        XCTAssertFalse(live(preparing: true), "a second share must not start while one is being prepared")

        let joining = PhoneStatus(fixed: SyncStatusFacts(account: .signedIn, sharing: .joining, isOnline: true), invitationState: .inProgress)
        joining.updateFixedSharing(role: PhoneSharingManageModel.Role.none, sharedTripIDs: [])
        XCTAssertTrue(joining.canOfferSharing, "the joining phone has no role yet")
        XCTAssertFalse(joining.canStartSharing)
    }

    /// Refused because this account shares itself: the notice and the block on
    /// inviting go when the own share ends, also with the notice still open.
    func testARefusedLinkStopsBlockingOnceTheOwnShareEnds() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = try SyncStateStore(folder: makeTempDir("refused-link"))
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["t1"]), role: .owner, zoneOwnerName: "acct-me")
        let sharing = SharingController(phonePushOnly: true)
        sharing.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: settings)
        sharing.testOnRebuildEngines = { _ in }
        let status = PhoneStatus(sharing: sharing, network: NetworkWatch())
        status.connection = .connected

        let route = await sharing.routeAndAccept(
            SharingController.IncomingInvitation(zoneName: SyncStateStore.defaultZoneName, zoneOwnerName: "zone-partner", ownerAccountID: "acct-partner"),
            acceptCloudShare: { XCTFail("an owner must not join") },
            refreshAccountAfterAccept: {},
            rebuildAndSync: { _ in }
        )
        XCTAssertEqual(route, .refusedWhileOwner)
        // What the session does with each outcome.
        if case .failed(let reason) = PhoneSession.outcome(of: route, sharing: sharing) { status.invitationState = .failed(reason) }
        XCTAssertTrue(status.isJoinFailed)
        XCTAssertNotNil(status.joinFailure)

        await sharing.shareEnded()

        XCTAssertFalse(status.isJoinFailed)
        XCTAssertTrue(status.canStartSharing)
    }

    /// A friend chapter's link can't be opened yet: the phone must say so, not
    /// go on to wait for the first chapters as after a link that worked.
    func testAFriendChapterLinkIsNotReportedAsAccepted() async throws {
        let zone = try XCTUnwrap(FriendChapterZone(zoneOwnerName: "zone-friend"))
        for role in [nil, SyncStateStore.Role.participant] {
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let store = try SyncStateStore(folder: makeTempDir("friend-link"))
            let settings = SyncStateStore.Settings(role: role, zoneOwnerName: role == nil ? nil : "zone-partner")
            try store.saveSettings(settings)
            let sharing = SharingController(phonePushOnly: true)
            sharing.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: settings)
            let route = await sharing.routeAndAccept(
                SharingController.IncomingInvitation(zoneName: zone.zoneName, zoneOwnerName: zone.zoneOwnerName),
                acceptCloudShare: { XCTFail("a friend link must not join") },
                refreshAccountAfterAccept: { XCTFail("nothing to look up") },
                rebuildAndSync: { _ in XCTFail("nothing to sync") }
            )
            guard case .failed(let reason) = PhoneSession.outcome(of: route, sharing: sharing) else {
                return XCTFail("a refused friend link was reported as accepted")
            }
            XCTAssertEqual(reason, "This invitation link can't be opened by Moments.")
            XCTAssertEqual(store.loadSettings(), settings)
        }
    }

    func testJoiningPhoneNeverPreparesAnInvitation() async {
        let status = PhoneStatus(fixed: SyncStatusFacts(account: .signedIn, sharing: .joining, isOnline: true), invitationState: .inProgress)
        status.updateFixedSharing(role: PhoneSharingManageModel.Role.none, sharedTripIDs: [])
        var calls = 0
        status.onPrepareShareInvitationItem = { _ in calls += 1; return nil }
        let payload = await status.prepareShareInvitationPayload(tripIDs: ["t1"])
        XCTAssertNil(payload)
        XCTAssertEqual(calls, 0, "a joining phone must never create a share of its own")
    }

    func testInvitationGuardAgainstConcurrentTapsLivesOnStatusAndKeepsThePayload() async throws {
        let status = PhoneStatus(fixed: SyncStatusFacts(account: .signedIn, sharing: .invited, isOnline: true))
        status.updateFixedSharing(role: .owner, sharedTripIDs: ["t1", "t2"])
        var calls = 0
        var resume: CheckedContinuation<Void, Never>?
        status.onPrepareShareInvitationItem = { tripIDs in
            calls += 1
            await withCheckedContinuation { resume = $0 }
            return PhoneShareInvitationPayload(link: URL(string: "https://www.icloud.com/share/madeUp-1"), tripIDs: tripIDs)
        }

        let first = Task { await status.startShareInvitation(tripIDs: ["t1", "t2"]) }
        while resume == nil { await Task.yield() }
        XCTAssertTrue(status.isPreparingInvitation, "the in-flight flag must live on PhoneStatus, not the page")
        await status.startShareInvitation(tripIDs: ["t1", "t2"])
        XCTAssertEqual(calls, 1, "a second tap (or a re-entered page) must not start a concurrent share")

        resume?.resume()
        await first.value
        XCTAssertFalse(status.isPreparingInvitation)
        XCTAssertEqual(status.pendingInvitation?.tripIDs, ["t1", "t2"], "the prepared invitation waits on PhoneStatus for the page to present it")
        XCTAssertEqual(status.pendingInvitation?.link?.absoluteString, "https://www.icloud.com/share/madeUp-1")
        let card: CGImage = try XCTUnwrap(status.pendingInvitation?.card)
        XCTAssertEqual(InvitationCard.read(card), "https://oa-creation.github.io/moments-photo-memory/#madeUp-1", "the card carries the very invitation that was made")
        let sheet = PhoneCloudShareSheet.makeActivityViewController(link: try XCTUnwrap(status.pendingInvitation?.link), card: card)
        XCTAssertEqual(sheet.excludedActivityTypes?.contains(.saveToCameraRoll), true, "the sender's Photos must not keep the link")
        XCTAssertEqual(sheet.excludedActivityTypes?.contains(PhoneCloudShareSheet.saveToFiles), true)
        XCTAssertNotNil(status.offeredInvitation)
        status.updateFixedSharing(facts: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true))
        XCTAssertNil(status.offeredInvitation, "someone joined: the link is used up")
        status.dropEndedInvitation()
        status.updateFixedSharing(facts: SyncStatusFacts(account: .signedIn, sharing: .invited, isOnline: true))
        XCTAssertNil(status.offeredInvitation, "an old card must not come back with a new invitation")
    }

    func testTheVeryFirstInvitationIsOfferedOnceTheStateSaysInvited() async throws {
        let status = PhoneStatus(fixed: SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: true))
        let link: URL = try XCTUnwrap(URL(string: "https://www.icloud.com/share/madeUp-1"))
        status.onPrepareShareInvitationItem = { (tripIDs: Set<String>) in PhoneShareInvitationPayload(link: link, tripIDs: tripIDs) }
        await status.startShareInvitation(tripIDs: ["t1"])
        XCTAssertNil(status.offeredInvitation, "the state still says not shared")
        XCTAssertNotNil(status.pendingInvitation?.card, "the made invitation waits for the state")
        status.updateFixedSharing(facts: SyncStatusFacts(account: .signedIn, sharing: .invited, isOnline: true), role: .owner)
        status.dropEndedInvitation() // what the page does on every change of state
        XCTAssertEqual(status.offeredInvitation?.link, link)
    }

    func testInvitationCardIsTheSameInDarkMode() throws {
        let link: URL = try XCTUnwrap(URL(string: "https://www.icloud.com/share/madeUp-1"))
        let pages: [URL?] = [nil, InvitationPage.address]
        for card in InvitationCardStyle.allCases {
            for page in pages {
                var pictures: [Data] = []
                for style in [UIUserInterfaceStyle.light, .dark] {
                    var picture: CGImage?
                    UITraitCollection(userInterfaceStyle: style).performAsCurrent { picture = InvitationCard.picture(for: link, style: card, page: page) }
                    let bytes: CFData = try XCTUnwrap(picture?.dataProvider?.data, card.rawValue)
                    pictures.append(bytes as Data)
                }
                XCTAssertEqual(pictures[0], pictures[1], "\(card.rawValue): the card is a picture, the same for every reader")
            }
        }
    }

    func testNotSharedChecklistCollapsesButKeepsChosenChaptersVisible() {
        struct Item: Identifiable { let id: String }
        let own = (0..<10).map { Item(id: "c\($0)") }
        let collapsed = PhoneSharingManageModel.evaluate(.init(ownChapterIDs: own.map(\.id)))
        let visible = PhoneSharingManageView.notSharedVisibleChapters(own, selected: ["c8"], state: collapsed)
        XCTAssertEqual(visible.map(\.id), ["c0", "c1", "c2", "c3", "c4", "c5", "c8"], "the list must collapse so Invite stays in reach, keeping a chosen chapter")
        XCTAssertTrue(collapsed.showsExpandToggle(total: own.count))
        let expanded = PhoneSharingManageModel.evaluate(.init(ownChapterIDs: own.map(\.id), isChapterListExpanded: true))
        XCTAssertEqual(PhoneSharingManageView.notSharedVisibleChapters(own, selected: [], state: expanded).count, 10)
    }
}
