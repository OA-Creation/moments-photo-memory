import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// S2 step 1 high-risk isolation tests for ``DailyCirclesFlag`` and
/// ``SharingController/routeAndAccept(_:metadata:dailyCirclesEnabled:acceptCloudShare:refreshAccountAfterAccept:rebuildAndSync:)``:
/// - `DailyCirclesFlag` defaults to on (`defaultEnabled == true`) and supports isolated overrides.
/// - `moments-shared` follows the existing two-person couple share path.
/// - `moments-circle-*` is refused with a gentle prompt when the flag is off,
///   and routed only to the no-op circle hook when the flag is on — never
///   overwriting or clearing an existing couple share.
/// - Forged prefixes, whitespace variants, own zones, and nested reserved names
///   are unconditionally refused regardless of flag state.
@MainActor
final class AcceptPrefixIsolationTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_767_225_600)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "AcceptPrefixIsolationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - DailyCirclesFlag

    func testDailyCirclesFlagDefaultsOnAndSupportsIsolatedOverrides() throws {
        let suiteName = "AcceptPrefixIsolationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(suiteName))

        XCTAssertTrue(DailyCirclesFlag.defaultEnabled, "dailyCircles must default on")
        XCTAssertTrue(DailyCirclesFlag.isEnabled, "dailyCircles must default on")
        XCTAssertTrue(DailyCirclesFlag.isEnabled(in: defaults), "unset key must default on")

        DailyCirclesFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(DailyCirclesFlag.isEnabled(in: defaults))

        DailyCirclesFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(DailyCirclesFlag.isEnabled(in: defaults))

        // Launch arguments arrive as string values ("NO"/"YES") in UserDefaults.
        defaults.set("NO", forKey: DailyCirclesFlag.defaultsKey)
        XCTAssertFalse(DailyCirclesFlag.isEnabled(in: defaults))
        defaults.set("YES", forKey: DailyCirclesFlag.defaultsKey)
        XCTAssertTrue(DailyCirclesFlag.isEnabled(in: defaults))

        DailyCirclesFlag.setEnabled(nil, in: defaults)
        XCTAssertTrue(DailyCirclesFlag.isEnabled(in: defaults))
    }

    // MARK: - Partner share acceptance (moments-shared)

    func testPartnerSharedInvitationAcceptedNormallyWhenFlagOffAndFlagOn() async throws {
        for flagEnabled in [false, true] {
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            containers.append(container)
            let storeFolder = folder.appending(path: "partner-accept-\(flagEnabled)", directoryHint: .isDirectory)
            let settingsStore = try SyncStateStore(folder: storeFolder)

            let controller = SharingController(phonePushOnly: false)
            controller.testConfigureAccountSwitchState(
                container: container,
                accountID: "acct-me",
                settingsStore: settingsStore,
                settings: SyncStateStore.Settings()
            )
            XCTAssertEqual(controller.phase, .notShared)

            var cloudAcceptCalls = 0
            var refreshCalls = 0
            var rebuildFolders: [URL] = []
            let invitation = SharingController.IncomingInvitation(
                zoneName: SyncStateStore.defaultZoneName,
                zoneOwnerName: "owner-zone-partner",
                ownerAccountID: "acct-partner",
                sharingSince: t0
            )

            let outcome = await controller.routeAndAccept(
                invitation,
                dailyCirclesEnabled: flagEnabled,
                acceptCloudShare: { cloudAcceptCalls += 1 },
                refreshAccountAfterAccept: { refreshCalls += 1 },
                rebuildAndSync: { rebuildFolders.append($0) }
            )

            XCTAssertEqual(outcome, .acceptedPartnerShare)
            XCTAssertEqual(cloudAcceptCalls, 1)
            XCTAssertEqual(refreshCalls, 1)
            XCTAssertEqual(rebuildFolders, [storeFolder])
            XCTAssertEqual(controller.phase, .shared(isOwner: false))
            XCTAssertNil(controller.joining)

            let snapshot = controller.testSettingsSnapshot
            XCTAssertEqual(snapshot.role, .participant)
            XCTAssertEqual(snapshot.zoneOwnerName, "owner-zone-partner")
            XCTAssertEqual(snapshot.partnerAccountID, "acct-partner")
            XCTAssertEqual(snapshot.sharingSince, t0)

            let persisted = settingsStore.loadSettings()
            XCTAssertEqual(persisted.role, .participant)
            XCTAssertEqual(persisted.zoneOwnerName, "owner-zone-partner")
            XCTAssertEqual(persisted.partnerAccountID, "acct-partner")
            XCTAssertEqual(persisted.sharingSince, t0)
        }
    }

    func testPartnerSharedInvitationFailureRecordsErrorWithoutMutatingSettings() async throws {
        struct StubAcceptError: LocalizedError {
            var errorDescription: String? { "iCloud unavailable" }
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let storeFolder = folder.appending(path: "partner-accept-failure", directoryHint: .isDirectory)
        let settingsStore = try SyncStateStore(folder: storeFolder)

        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "acct-me",
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings()
        )

        let invitation = SharingController.IncomingInvitation(
            zoneName: SyncStateStore.defaultZoneName,
            zoneOwnerName: "owner-zone-partner",
            ownerAccountID: "acct-partner",
            sharingSince: t0
        )

        let stubError = StubAcceptError()
        let outcome = await controller.routeAndAccept(
            invitation,
            dailyCirclesEnabled: false,
            acceptCloudShare: { throw stubError },
            refreshAccountAfterAccept: { XCTFail("refresh must not run after cloud.accept throws") },
            rebuildAndSync: { _ in XCTFail("rebuild must not run after cloud.accept throws") }
        )

        XCTAssertEqual(outcome, .failedPartnerShare)
        XCTAssertEqual(controller.phase, .notShared)
        XCTAssertEqual(controller.testSettingsSnapshot.role, .none)
        XCTAssertEqual(controller.joining, .failed(SharingController.joinFailureMessage(for: stubError)))
        XCTAssertEqual(controller.lastError, "iCloud unavailable")
    }

    /// The invitation is an ordinary link, so its owner can open it too: that
    /// must neither turn them into a participant of their own share nor use
    /// the link up.
    func testOwnerOpeningTheirOwnLinkChangesNothing() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let settingsStore = try SyncStateStore(folder: folder.appending(path: "own-link", directoryHint: .isDirectory))
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["trip-paris"]), role: .owner, zoneOwnerName: "acct-me")
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: "acct-me", settingsStore: settingsStore, settings: settings
        )
        let phase = controller.phase

        for (zoneOwner, ownerAccount) in [("zone", "acct-me"), (CKCurrentUserDefaultName, nil)] as [(String, String?)] {
            let outcome = await controller.routeAndAccept(
                SharingController.IncomingInvitation(
                    zoneName: SyncStateStore.defaultZoneName, zoneOwnerName: zoneOwner, ownerAccountID: ownerAccount
                ),
                acceptCloudShare: { XCTFail("the owner's own link must not be accepted") },
                refreshAccountAfterAccept: { XCTFail("nothing to refresh") },
                rebuildAndSync: { _ in XCTFail("nothing to rebuild") }
            )
            XCTAssertEqual(outcome, .ownInvitation)
        }

        XCTAssertEqual(controller.phase, phase)
        XCTAssertNil(controller.joining)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(controller.testSettingsSnapshot, settings)
    }

    /// Making a link waits for iCloud several times. If sharing ended or the
    /// account changed meanwhile, the invitation must not start it again.
    func testAnInvitationStopsWhenSharingChangedWhileItWaited() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let store = try SyncStateStore(folder: folder.appending(path: "invite-wait", directoryHint: .isDirectory))
        let owner = SyncStateStore.Settings(scope: .selectedTrips(["trip-paris"]), role: .owner, zoneOwnerName: "acct-me")
        let changes: [(accountID: String, settings: SyncStateStore.Settings)] = [
            ("acct-me", SyncStateStore.Settings()),
            ("acct-me", SyncStateStore.Settings(role: .participant, zoneOwnerName: "acct-her")),
            ("acct-other", owner),
        ]
        for change in changes {
            let controller = SharingController(phonePushOnly: false)
            controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: owner)
            let same = try await controller.whileSharingStaysAsItIs { "found" }
            XCTAssertEqual(same, "found")
            do {
                _ = try await controller.whileSharingStaysAsItIs {
                    controller.testConfigureAccountSwitchState(
                        container: container, accountID: change.accountID, settingsStore: store, settings: change.settings
                    )
                }
                XCTFail("went on with \(change)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
    }

    /// Two people may send each other a link. Joining the other share would make
    /// this account a participant and leave its own share readable to others
    /// with nobody able to end it. Joined or still waiting makes no difference.
    func testAnOwnerDoesNotJoinAnotherShare() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        for partner in ["acct-partner", nil] as [String?] {
            let name = "owner-refuses-\(partner ?? "waiting")"
            let store = try SyncStateStore(folder: folder.appending(path: name, directoryHint: .isDirectory))
            let settings = SyncStateStore.Settings(
                scope: .selectedTrips(["trip-paris"]), partnerAccountID: partner, role: .owner, zoneOwnerName: "acct-me", sharingSince: t0
            )
            try store.saveSettings(settings)
            let controller = SharingController(phonePushOnly: false)
            controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: settings)
            let phase = controller.phase

            await assertRefusedWhileOwner(controller)

            XCTAssertEqual(controller.phase, phase)
            XCTAssertEqual(controller.testSettingsSnapshot, settings)
            XCTAssertEqual(store.loadSettings(), settings)
        }
    }

    /// A device that has not heard of the share yet, for example one made a
    /// moment ago on another device of this account, asks iCloud first.
    func testADeviceWithoutARoleFindsItsOwnShareBeforeItJoinsAnother() async throws {
        for partnerJoined in [true, false] {
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            containers.append(container)
            let store = try SyncStateStore(folder: folder.appending(path: "second-device-\(partnerJoined)", directoryHint: .isDirectory))
            let controller = SharingController(phonePushOnly: false)
            controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store)
            controller.testOnRebuildEngines = { _ in }
            var people = [ShareRoleDiscovery.Participant(accountID: "acct-me", isOwner: true, isAccepted: true)]
            if partnerJoined { people.append(ShareRoleDiscovery.Participant(accountID: "acct-friend", isOwner: false, isAccepted: true)) }
            controller.testRoleDiscoverySnapshot = { [people, since = t0] accountID in
                ShareRoleDiscovery.Snapshot(
                    currentAccountID: accountID,
                    zoneName: SharingController.zoneName,
                    privateZones: [ShareRoleDiscovery.PrivateZone(
                        zoneName: SharingController.zoneName, hasShare: true, participants: people, shareCreatedAt: since, tripIDs: ["trip-paris"]
                    )],
                    sharedZones: []
                )
            }

            await assertRefusedWhileOwner(controller)

            // The page now shows this share, so it can be ended here.
            XCTAssertEqual(controller.phase, partnerJoined ? .shared(isOwner: true) : .invited)
            XCTAssertEqual(store.loadSettings().role, .owner)
        }
    }

    /// Without iCloud's answer it is not known whether this account shares.
    func testADeviceWithoutARoleDoesNotJoinWhenICloudCannotBeAsked() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let store = try SyncStateStore(folder: folder.appending(path: "cannot-ask", directoryHint: .isDirectory))
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store)
        let offline = CKError(.networkUnavailable)
        controller.testRoleDiscoverySnapshot = { _ in throw offline }

        let outcome = await controller.routeAndAccept(
            partnerInvitation,
            acceptCloudShare: { XCTFail("must not join") },
            refreshAccountAfterAccept: {},
            rebuildAndSync: { _ in XCTFail("nothing to rebuild") }
        )

        XCTAssertEqual(outcome, .failedPartnerShare)
        XCTAssertEqual(controller.joining, .failed(SharingController.joinFailureMessage(for: offline)))
        XCTAssertNil(controller.testSettingsSnapshot.role)
    }

    /// Withdrawn on another device, "send again" here must not share anew.
    func testSendingAgainDoesNotReviveAShareEndedElsewhere() async throws {
        let (controller, store) = try inviting(role: .owner, name: "ended-elsewhere")
        controller.testFetchOwnerShareOverride = { _ in nil }
        controller.testSavedShareOverride = { XCTFail("made a new share"); throw CKError(.internalError) }
        controller.testOnRebuildEngines = { _ in }

        let link = await controller.invitationLink(tripIDs: ["trip-paris"])

        XCTAssertNil(link)
        XCTAssertNil(controller.testSettingsSnapshot.role)
        XCTAssertNil(store.loadSettings().role)
        XCTAssertFalse(controller.isInviting)
    }

    /// The same through the real call, first invitation and "again".
    func testNoShareIsSetUpWhenSharingChangedWhileTheLinkWasMade() async throws {
        for role in [SyncStateStore.Role.owner, nil] as [SyncStateStore.Role?] {
            let (controller, store) = try inviting(role: role, name: "changed-\(role == nil ? "first" : "again")")
            let container = try XCTUnwrap(containers.last)
            let joined = SyncStateStore.Settings(role: .participant, zoneOwnerName: "acct-partner")
            let change: @MainActor () -> CKShare = {
                controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: joined)
                return CKShare(recordZoneID: CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName))
            }
            controller.testFetchOwnerShareOverride = { _ in change() }
            controller.testSavedShareOverride = { change() }
            controller.testOnRebuildEngines = { _ in XCTFail("sharing started again") }

            let link = await controller.invitationLink(tripIDs: ["trip-paris"])

            XCTAssertNil(link)
            XCTAssertEqual(controller.testSettingsSnapshot, joined)
        }
    }

    /// The partner's link opened while the own one is made: the invitation
    /// goes on, and the other share is not joined.
    func testOpeningALinkWhileInvitingLeavesTheInvitationAlone() async throws {
        let (controller, _) = try inviting(role: nil, name: "both-at-once")
        var questions = 0
        controller.testRoleDiscoverySnapshot = { accountID in
            questions += 1
            return ShareRoleDiscovery.Snapshot(currentAccountID: accountID)
        }
        controller.testOnRebuildEngines = { _ in }
        // Someone is in already, so no one-time link is made: see `guest`.
        controller.testPlanParticipantsOverride = { _ in
            [InvitationLinkPlan.Participant(id: "partner", isOwner: false, hasAccepted: true, isWaiting: false, hasOneTimeLink: false)]
        }
        controller.testSavedShareOverride = {
            await self.assertRefusedWhileOwner(controller)
            return self.ownShare()
        }

        _ = await controller.invitationLink(tripIDs: ["trip-paris"])

        XCTAssertEqual(questions, 0)
        XCTAssertEqual(controller.testSettingsSnapshot.role, .owner)
    }

    /// A refused link leaves nothing behind that blocks inviting or hides who
    /// sees a photo.
    func testARefusalEndsWithTheOwnShare() async throws {
        let (controller, _) = try inviting(role: .owner, name: "refusal-ends")
        await assertRefusedWhileOwner(controller)
        XCTAssertFalse(controller.mayJoinAnotherShare)
        await controller.shareEnded()
        XCTAssertNil(controller.joining)
        XCTAssertNil(controller.testSettingsSnapshot.role)
    }

    /// The own share ended on another device: this one may join at once.
    func testAnOwnerWhoseShareEndedElsewhereJoins() async throws {
        let (controller, _) = try inviting(role: .owner, name: "ended-then-join")
        controller.testFetchOwnerShareOverride = { _ in nil }
        controller.testOnRebuildEngines = { _ in }
        let outcome = await controller.routeAndAccept(
            partnerInvitation, acceptCloudShare: {}, refreshAccountAfterAccept: {}, rebuildAndSync: { _ in }
        )
        XCTAssertEqual(outcome, .acceptedPartnerShare)
        XCTAssertEqual(controller.testSettingsSnapshot.role, .participant)
        XCTAssertNil(controller.joining)
    }

    /// Left and shared anew on another device, or both at once since an older
    /// version: this one still says participant, but the account owns a share.
    func testAParticipantWhoseAccountOwnsAShareDoesNotJoin() async throws {
        let (controller, store) = try inviting(role: .participant, name: "participant-and-owner")
        let settings = controller.testSettingsSnapshot
        controller.testFetchOwnerShareOverride = { zoneID in CKShare(recordZoneID: zoneID) }

        await assertRefusedWhileOwner(controller)

        XCTAssertEqual(controller.testSettingsSnapshot, settings)
        XCTAssertEqual(store.loadSettings(), settings)
        controller.dismissJoinFailure()
        XCTAssertNil(controller.joining)
    }

    /// Whoever left could come back by the link they had used, without the
    /// owner: their place ends as soon as this device sees them gone.
    func testThePlaceOfSomeoneWhoLeftEnds() async throws {
        let (controller, store) = try inviting(role: .owner, name: "left-place")
        let share = ownShare()
        controller.testFetchOwnerShareOverride = { _ in share }
        guestReads(waiting: true, in: controller)
        var saves = 0
        controller.testSaveShareOverride = { (_: CKShare) -> CKShare in
            saves += 1
            throw CKError(.networkUnavailable)
        }

        // Nobody has joined: they may be joining right now.
        try await controller.testRefreshOwnerShare()
        XCTAssertEqual(saves, 0)

        var settings = controller.testSettingsSnapshot
        settings.joinedParticipantIDs = [guest]
        try store.saveSettings(settings)
        let container = try XCTUnwrap(containers.last)
        controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: settings)

        // Offline: the place stays known and is ended after the next fetch.
        try await controller.testRefreshOwnerShare()
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(store.loadSettings().joinedParticipantIDs, [guest])
        XCTAssertEqual(controller.phase, .invited)

        controller.testSaveShareOverride = { (share: CKShare) -> CKShare in
            saves += 1
            controller.testPlanParticipantsOverride = { _ in [] }
            return share
        }
        try await controller.testRefreshOwnerShare()
        XCTAssertEqual(saves, 2)

        // Gone from the share: nothing left to remember or to end.
        try await controller.testRefreshOwnerShare()
        XCTAssertEqual(saves, 2)
        XCTAssertEqual(store.loadSettings().joinedParticipantIDs, [])
    }

    /// The share comes down once. If reading it, or taking out who left,
    /// fails then, a later ordinary fetch does it, also after a restart.
    func testAPlaceIsEndedByALaterFetchAfterAFailure() async throws {
        let (first, store) = try inviting(role: .owner, name: "left-later")
        let container = try XCTUnwrap(containers.last)
        var settings = first.testSettingsSnapshot
        settings.partnerAccountID = "acct-partner"
        settings.joinedParticipantIDs = [guest]
        try store.saveSettings(settings)

        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: settings)
        controller.testFetchOwnerShareOverride = { _ in throw CKError(.networkUnavailable) }
        guestReads(waiting: true, in: controller)
        await controller.testFetchCompleted(broughtShare: true)
        XCTAssertEqual(controller.phase, .shared(isOwner: true))

        let share = ownShare()
        controller.testFetchOwnerShareOverride = { _ in share }
        var saves = 0
        controller.testSaveShareOverride = { (share: CKShare) -> CKShare in
            saves += 1
            return share
        }
        await controller.testFetchCompleted(broughtShare: false)
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(controller.phase, .invited)
    }

    /// Neither joined nor waiting: they may still be in, so nobody is put out.
    func testAnUnclearAnswerPutsNobodyOut() async throws {
        let (controller, store) = try inviting(role: .owner, name: "unclear")
        let share = ownShare()
        var settings = controller.testSettingsSnapshot
        settings.joinedParticipantIDs = [guest]
        try store.saveSettings(settings)
        let container = try XCTUnwrap(containers.last)
        controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: settings)
        controller.testFetchOwnerShareOverride = { _ in share }
        guestReads(waiting: false, in: controller)
        controller.testSaveShareOverride = { (share: CKShare) -> CKShare in
            XCTFail("put someone out")
            return share
        }
        try await controller.testRefreshOwnerShare()
        XCTAssertEqual(store.loadSettings().joinedParticipantIDs, [guest])
    }

    /// The account changed while the share was read: the answer is about the
    /// other account, and must not touch this one's settings.
    func testAnAnswerForAnotherAccountChangesNothing() async throws {
        let (controller, _) = try inviting(role: .owner, name: "account-a")
        let container = try XCTUnwrap(containers.last)
        let store = try SyncStateStore(folder: folder.appending(path: "account-b", directoryHint: .isDirectory))
        let settings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-rome"]), partnerAccountID: "acct-b-partner", role: .owner, zoneOwnerName: "acct-b",
            sharingSince: t0, joinedParticipantIDs: ["b-guest"]
        )
        try store.saveSettings(settings)
        let share = ownShare()
        controller.testFetchOwnerShareOverride = { _ in
            controller.testConfigureAccountSwitchState(container: container, accountID: "acct-b", settingsStore: store, settings: settings)
            return share
        }
        controller.testSaveShareOverride = { (share: CKShare) -> CKShare in
            XCTFail("saved another account's share")
            return share
        }
        try await controller.testRefreshOwnerShare()
        XCTAssertEqual(controller.testSettingsSnapshot, settings)
        XCTAssertEqual(store.loadSettings(), settings)
    }

    /// An owner's share whose guest joined and left, and what happened to it.
    private func leftByItsGuest(_ name: String) throws -> (SharingController, SyncStateStore, ModelContainer) {
        let (controller, store) = try inviting(role: .owner, name: name)
        var settings = controller.testSettingsSnapshot
        settings.joinedParticipantIDs = [guest]
        try store.saveSettings(settings)
        let container = try XCTUnwrap(containers.last)
        container.mainContext.insert(DailyMoment(id: "theirs", circleID: SyncModelCoding.coupleCircleID, authorAccountID: "acct-partner", createdAt: t0, remarkText: "SECRET"))
        try container.mainContext.save()
        controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: settings)
        controller.testOnRebuildEngines = { _ in }
        controller.testFetchOwnerShareOverride = { _ in self.ownShare() }
        controller.testHoldsTheWholeSharedZone = true
        guestReads(waiting: true, in: controller)
        return (controller, store, container)
    }

    /// The partner left, and the next link: a new zone with the same chapters.
    func testAfterThePartnerLeftTheNextLinkStartsANewZone() async throws {
        let (controller, store, container) = try leftByItsGuest("made-anew")
        var steps: [String] = []
        controller.testEndZoneOverride = {
            steps.append("end")
            XCTAssertTrue(try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: .owner)).isZonePendingDeletion)
        }
        controller.testSavedShareOverride = {
            steps.append("new")
            // `guest`: no one-time link can be made here.
            controller.testPlanParticipantsOverride = { _ in
                [InvitationLinkPlan.Participant(id: "next", isOwner: false, hasAccepted: true, isWaiting: false, hasOneTimeLink: false)]
            }
            return self.ownShare()
        }

        _ = await controller.invitationLink(tripIDs: ["trip-other"])

        XCTAssertEqual(steps, ["end", "new"])
        XCTAssertEqual(controller.testSettingsSnapshot.role, .owner)
        XCTAssertEqual(controller.testSettingsSnapshot.scope, .selectedTrips(["trip-paris"]))
        XCTAssertEqual(controller.sharedTripIDs, ["trip-paris"])
        XCTAssertNil(controller.testSettingsSnapshot.joinedParticipantIDs)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<DailyMoment>()).map(\.id), ["theirs"])
    }

    /// Somebody is in, was only invited, can't be told, or this library lacks something.
    func testTheZoneStaysWhileSomebodyMayBeInOrSomethingIsMissing() async throws {
        typealias Place = InvitationLinkPlan.Participant
        let places: [(String, Place, Bool)] = [
            ("in", Place(id: guest, isOwner: false, hasAccepted: true, isWaiting: false, hasOneTimeLink: true, wasTaken: true), true),
            ("open", Place(id: "invited", isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: true), true),
            ("lacks", Place(id: guest, isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: true, wasTaken: true), false)
        ]
        for (name, place, holds) in places {
            let (controller, store, _) = try leftByItsGuest("stays-\(name)")
            controller.testPlanParticipantsOverride = { _ in [place] }
            controller.testHoldsTheWholeSharedZone = holds
            controller.testEndZoneOverride = { XCTFail("\(name): ended the zone") }
            controller.testSavedShareOverride = { XCTFail("\(name): made a share"); throw CKError(.internalError) }
            _ = await controller.invitationLink(tripIDs: [])
            XCTAssertEqual(store.loadSettings().role, .owner, name)
            XCTAssertEqual(store.loadSettings().scope, .selectedTrips(["trip-paris"]), name)
        }
    }

    /// Offline before the end: the old share. After it: none, nothing is lost,
    /// and the same chapters are offered.
    func testAStopOnTheWayLeavesTheOldShareOrNone() async throws {
        let offline = CKError(.networkUnavailable)
        let (before, beforeStore, _) = try leftByItsGuest("offline-before")
        before.testEndZoneOverride = { throw offline }
        before.testSavedShareOverride = { XCTFail("made a share"); throw offline }
        let none = await before.invitationLink(tripIDs: [])
        XCTAssertNil(none)
        XCTAssertEqual(beforeStore.loadSettings().role, .owner)
        XCTAssertEqual(before.sharedTripIDs, ["trip-paris"])
        XCTAssertNotNil(before.lastError)

        let (after, afterStore, container) = try leftByItsGuest("offline-after")
        after.testEndZoneOverride = {}
        after.testSavedShareOverride = { throw offline }
        let neither = await after.invitationLink(tripIDs: [])
        XCTAssertNil(neither)
        XCTAssertNil(afterStore.loadSettings().role)
        XCTAssertEqual(after.phase, .notShared)
        XCTAssertEqual(after.preselectedTripIDs, ["trip-paris"])
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<DailyMoment>()).map(\.id), ["theirs"])
    }

    /// Another device of this person made the share anew: what this one knew
    /// of the old zone goes, or it would not send its part again.
    func testAShareMadeAnewElsewhereStartsThisDeviceOver() async throws {
        let (controller, store) = try inviting(role: .owner, name: "anew-elsewhere")
        controller.testOnRebuildEngines = { _ in }
        let folder = SyncStateStore.engineFolder(accountFolder: store.folder, role: .owner)
        let state = try SyncStateStore(folder: folder)
        state.setBase(SyncRecord(type: .trip, id: "trip-paris", fields: [:]), recordName: "trip-paris", systemFields: nil)
        try state.flushBases()
        controller.testFetchOwnerShareOverride = { _ in self.ownShare() }
        guestReads(waiting: false, in: controller)

        controller.testNoteSharingSince(t0)
        try await controller.testRefreshOwnerShare()
        XCTAssertFalse(try SyncStateStore(folder: folder).allBaseKeys().isEmpty, "the same share")

        controller.testNoteSharingSince(t0.addingTimeInterval(60))
        try await controller.testRefreshOwnerShare()
        XCTAssertTrue(try SyncStateStore(folder: folder).allBaseKeys().isEmpty)
    }

    /// Someone on the share who is not in. Not a real participant: CloudKit
    /// stops a test process that makes one, because it lacks the entitlement
    /// for one-time links. That they really leave the share is the sharing
    /// lab's to show (`invite-link`, step `left`).
    private let guest = "guest-place"

    private func guestReads(waiting: Bool, in controller: SharingController) {
        let place = InvitationLinkPlan.Participant(
            id: guest, isOwner: false, hasAccepted: false, isWaiting: waiting, hasOneTimeLink: true, wasTaken: true
        )
        controller.testPlanParticipantsOverride = { _ in [place] }
    }

    private func ownShare() -> CKShare {
        CKShare(recordZoneID: CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName))
    }

    private func inviting(role: SyncStateStore.Role?, name: String) throws -> (SharingController, SyncStateStore) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let store = try SyncStateStore(folder: folder.appending(path: name, directoryHint: .isDirectory))
        let settings = role == nil ? SyncStateStore.Settings()
            : SyncStateStore.Settings(scope: .selectedTrips(["trip-paris"]), role: role, zoneOwnerName: "acct-me", sharingSince: t0)
        try store.saveSettings(settings)
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: "acct-me", settingsStore: store, settings: settings)
        return (controller, store)
    }

    private var partnerInvitation: SharingController.IncomingInvitation {
        SharingController.IncomingInvitation(
            zoneName: SyncStateStore.defaultZoneName, zoneOwnerName: "zone-partner", ownerAccountID: "acct-partner", sharingSince: t0
        )
    }

    private func assertRefusedWhileOwner(_ controller: SharingController, file: StaticString = #filePath, line: UInt = #line) async {
        let outcome = await controller.routeAndAccept(
            partnerInvitation,
            acceptCloudShare: { XCTFail("an owner must not join", file: file, line: line) },
            refreshAccountAfterAccept: { XCTFail("nothing to refresh", file: file, line: line) },
            rebuildAndSync: { _ in XCTFail("nothing to rebuild", file: file, line: line) }
        )
        XCTAssertEqual(outcome, .refusedWhileOwner, file: file, line: line)
        XCTAssertEqual(controller.lastErrorCode, "Sharing/alreadyOwner", file: file, line: line)
        guard case .failed(let message?) = controller.joining else {
            return XCTFail("no reason shown", file: file, line: line)
        }
        XCTAssertFalse(message.isEmpty, file: file, line: line)
    }

    // MARK: - Circle invitation isolation (moments-circle-*)

    func testCircleInvitationRefusedWithGentleMessageWhenFlagOffAndLeavesOwnerShareUntouched() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)
        let existingTrip = Trip(id: "trip-paris", name: "Paris", startDate: t0, endDate: t0, updatedAt: t0)
        context.insert(existingTrip)
        try context.save()

        let storeFolder = folder.appending(path: "circle-refused-owner", directoryHint: .isDirectory)
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let originalSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-paris"]),
            partnerAccountID: "acct-partner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .owner,
            zoneOwnerName: "acct-me",
            sharingSince: t0
        )
        try settingsStore.saveSettings(originalSettings)

        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "acct-me",
            settingsStore: settingsStore,
            settings: originalSettings
        )
        XCTAssertEqual(controller.phase, .shared(isOwner: true))

        var cloudAcceptCalls = 0
        var refreshCalls = 0
        var rebuildCalls = 0

        let circleInvite = SharingController.IncomingInvitation(
            zoneName: "moments-circle-weekend-friends",
            zoneOwnerName: "acct-friend",
            ownerAccountID: "acct-friend",
            sharingSince: t0.addingTimeInterval(3600)
        )

        // Explicit flag-off override refuses circle invitations with zero side effects.
        let outcome = await controller.routeAndAccept(
            circleInvite,
            dailyCirclesEnabled: false,
            acceptCloudShare: { cloudAcceptCalls += 1 },
            refreshAccountAfterAccept: { refreshCalls += 1 },
            rebuildAndSync: { _ in rebuildCalls += 1 }
        )

        XCTAssertEqual(outcome, .refusedCircleFlagOff(circleID: "weekend-friends"))
        XCTAssertEqual(cloudAcceptCalls, 0, "must refuse before calling CKContainer.accept")
        XCTAssertEqual(refreshCalls, 0)
        XCTAssertEqual(rebuildCalls, 0)

        // Gentle user-visible refusal recorded.
        guard case .failed(let message) = controller.joining else {
            return XCTFail("expected joining to hold a gentle refusal message, got \(String(describing: controller.joining))")
        }
        let nonEmptyMessage = try XCTUnwrap(message)
        XCTAssertFalse(nonEmptyMessage.isEmpty)
        XCTAssertEqual(controller.lastError, nonEmptyMessage)
        XCTAssertEqual(controller.lastErrorCode, "Sharing/circleUnavailable")

        // Existing owner couple share is completely untouched in memory, on disk, and in SwiftData.
        XCTAssertEqual(controller.phase, .shared(isOwner: true))
        XCTAssertEqual(controller.testSettingsSnapshot, originalSettings)
        XCTAssertEqual(settingsStore.loadSettings(), originalSettings)
        let tripsAfter = try ModelContext(container).fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(tripsAfter.map(\.id), ["trip-paris"])
    }

    func testCircleInvitationRefusedWhenFlagOffLeavesParticipantShareAndReceivedMediaUntouched() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)
        let partnerTrip = Trip(id: "trip-partner", name: "Lisbon", startDate: t0, endDate: t0, updatedAt: t0)
        let partnerItem = MediaItem(
            id: "media-partner-1",
            captureDate: t0,
            kind: .photo,
            width: 800,
            height: 600,
            source: .file,
            tripID: partnerTrip.id,
            trip: partnerTrip,
            updatedAt: t0
        )
        partnerItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerItem.ownerAccountID = "acct-partner-owner"
        context.insert(partnerTrip)
        context.insert(partnerItem)
        try context.save()

        let storeFolder = folder.appending(path: "circle-refused-participant", directoryHint: .isDirectory)
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let originalSettings = SyncStateStore.Settings(
            scope: .selectedTrips([]),
            partnerAccountID: "acct-partner-owner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .participant,
            zoneOwnerName: "owner-zone-love",
            sharingSince: t0
        )
        try settingsStore.saveSettings(originalSettings)

        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "acct-me",
            settingsStore: settingsStore,
            settings: originalSettings
        )
        XCTAssertEqual(controller.phase, .shared(isOwner: false))

        var cloudAcceptCalls = 0
        let circleInvite = SharingController.IncomingInvitation(
            zoneName: "moments-circle-coffee-club",
            zoneOwnerName: "acct-friend",
            ownerAccountID: "acct-friend",
            sharingSince: t0.addingTimeInterval(600)
        )

        let outcome = await controller.routeAndAccept(
            circleInvite,
            dailyCirclesEnabled: false,
            acceptCloudShare: { cloudAcceptCalls += 1 },
            refreshAccountAfterAccept: { XCTFail("must not run account check for refused circle invite") },
            rebuildAndSync: { _ in XCTFail("must not rebuild engines for refused circle invite") }
        )

        XCTAssertEqual(outcome, .refusedCircleFlagOff(circleID: "coffee-club"))
        XCTAssertEqual(cloudAcceptCalls, 0)
        XCTAssertEqual(controller.phase, .shared(isOwner: false))
        XCTAssertEqual(controller.testSettingsSnapshot, originalSettings)
        XCTAssertEqual(settingsStore.loadSettings(), originalSettings)

        // Received partner records must never be cleared by a circle invitation.
        let verify = ModelContext(container)
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Trip>()).map(\.id), ["trip-partner"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["media-partner-1"])
    }

    func testCircleInvitationRoutesToNoOpHookWhenFlagOnWithoutTouchingPartnerShare() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let storeFolder = folder.appending(path: "circle-hook-flag-on", directoryHint: .isDirectory)
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let originalSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-shared"]),
            partnerAccountID: "acct-partner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .owner,
            zoneOwnerName: "acct-me",
            sharingSince: t0
        )
        try settingsStore.saveSettings(originalSettings)

        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "acct-me",
            settingsStore: settingsStore,
            settings: originalSettings
        )

        var cloudAcceptCalls = 0
        let circleInvite = SharingController.IncomingInvitation(
            zoneName: "moments-circle-friends-42",
            zoneOwnerName: "acct-friend",
            ownerAccountID: "acct-friend",
            sharingSince: t0.addingTimeInterval(1200)
        )

        let outcome = await controller.routeAndAccept(
            circleInvite,
            dailyCirclesEnabled: true,
            acceptCloudShare: { cloudAcceptCalls += 1 },
            refreshAccountAfterAccept: { XCTFail("couple share refresh must not run for circle invite") },
            rebuildAndSync: { _ in XCTFail("couple share rebuild must not run for circle invite") }
        )

        XCTAssertEqual(
            outcome,
            .routedToCircleHook(circleID: "friends-42", zoneName: "moments-circle-friends-42")
        )
        XCTAssertEqual(cloudAcceptCalls, 0, "step-1 circle hook is a no-op and must not call partner accept")
        XCTAssertEqual(controller.phase, .shared(isOwner: true))
        XCTAssertEqual(controller.testSettingsSnapshot, originalSettings)
        XCTAssertEqual(settingsStore.loadSettings(), originalSettings)
        XCTAssertNil(controller.joining, "no-op circle hook must not leave joining stuck in progress or failed")
        XCTAssertNil(controller.lastError)
    }

    // MARK: - Forged prefixes and nested reserved zone names

    private let friendZone = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"

    /// Only what is or may be a friend chapter leaves the routing by name.
    func testWhichLinksGoToThePageForFriends() {
        func goes(_ zone: String, _ owner: String, _ standing: FriendLinkMeaning.Standing) -> Bool {
            SharingController.isForFriends(
                FriendLinkMeaning(zoneName: zone, ownerName: owner, standing: standing, isOtherApp: false, account: "01")
            )
        }
        XCTAssertTrue(goes("", "", .none))
        XCTAssertTrue(goes(friendZone, "02", .pending))
        XCTAssertTrue(goes(friendZone.replacingOccurrences(of: "-v1-", with: "-v2-"), "02", .pending))
        for name in ["moments-shared", "moments-circle-friends-42", "moments-circle-" + friendZone, "other"] {
            for standing in [FriendLinkMeaning.Standing.none, .pending, .accepted] {
                XCTAssertFalse(goes(name, "02", standing), name)
            }
        }
        let controller = SharingController(phonePushOnly: false)
        XCTAssertNil(controller.openFriendLink, "No page opens them yet")
    }

    private func assertUnknownRefusal(_ name: String, on controller: SharingController, circles: Bool) async {
        let outcome = await controller.routeAndAccept(
            .init(zoneName: name, zoneOwnerName: "02", ownerAccountID: "02"),
            dailyCirclesEnabled: circles,
            acceptCloudShare: { XCTFail() },
            refreshAccountAfterAccept: { XCTFail() },
            rebuildAndSync: { _ in XCTFail() }
        )
        XCTAssertEqual(outcome, .refusedUnknownZone(zoneName: name))
        XCTAssertEqual(controller.lastErrorCode, "Sharing/unknownInvitationZone")
        XCTAssertFalse((controller.lastError ?? "").isEmpty)
        XCTAssertEqual(controller.joining, .failed(controller.lastError))
    }

    func testFriendRefusalMatchesUnknownAndPreservesPairOnRetryWithEitherFlag() async throws {
        let future = friendZone.replacingOccurrences(of: "-v1-", with: "-v2-")
        for enabled in [false, true] {
            try await FriendChapterFlag.$testOverride.withValue(enabled) {
                XCTAssertEqual(FriendChapterFlag.isEnabled, enabled)
                for circles in [false, true] {
                    let (controller, store) = try inviting(role: .participant, name: UUID().uuidString)
                    controller.testFetchOwnerShareOverride = { _ in XCTFail(); return nil }
                    let settings = controller.testSettingsSnapshot
                    await assertUnknownRefusal("00", on: controller, circles: circles)
                    let message = try XCTUnwrap(controller.lastError)
                    for name in [friendZone, friendZone, future, "moments-circle-" + friendZone] {
                        controller.dismissJoinFailure()
                        await assertUnknownRefusal(name, on: controller, circles: circles)
                        XCTAssertEqual(controller.lastError, message)
                        XCTAssertEqual(controller.phase, .shared(isOwner: false))
                        XCTAssertEqual(controller.testSettingsSnapshot, settings)
                        XCTAssertEqual(store.loadSettings(), settings)
                    }
                }
            }
        }
    }

    func testFriendRefusalDuringPartnerInvitationDoesNotInterruptPairing() async throws {
        let (controller, store) = try inviting(role: nil, name: UUID().uuidString)
        let settingsFile = store.folder.appendingPathComponent("settings.json")
        let original = try Data(contentsOf: settingsFile)
        defer { controller.testSavedShareOverride = nil }
        controller.testRoleDiscoverySnapshot = { _ in XCTFail(); throw CancellationError() }
        controller.testOnRebuildEngines = { _ in }
        controller.testPlanParticipantsOverride = { _ in
            [.init(id: "03", isOwner: false, hasAccepted: true, isWaiting: false, hasOneTimeLink: false)]
        }
        controller.testSavedShareOverride = {
            let before = controller.testSettingsSnapshot
            await self.assertUnknownRefusal(self.friendZone, on: controller, circles: true)
            XCTAssertEqual(controller.testSettingsSnapshot, before)
            XCTAssertEqual(try Data(contentsOf: settingsFile), original)
            return self.ownShare()
        }
        _ = await controller.invitationLink(tripIDs: ["01"])
        XCTAssertEqual(controller.testSettingsSnapshot.role, .owner)
        XCTAssertEqual(store.loadSettings().role, .owner)
    }

    func testFriendLinkDuringJoiningLeavesThatJoinRunning() async throws {
        let (controller, store) = try inviting(role: nil, name: UUID().uuidString)
        let outcome = await controller.routeAndAccept(
            partnerInvitation,
            acceptCloudShare: {
                XCTAssertEqual(controller.joining, .inProgress)
                let refused = await controller.routeAndAccept(
                    .init(zoneName: self.friendZone, zoneOwnerName: "02"),
                    acceptCloudShare: { XCTFail() }, refreshAccountAfterAccept: { XCTFail() }, rebuildAndSync: { _ in XCTFail() }
                )
                XCTAssertEqual(refused, .refusedUnknownZone(zoneName: self.friendZone))
                XCTAssertEqual(controller.joining, .inProgress)
            },
            refreshAccountAfterAccept: {},
            rebuildAndSync: { _ in }
        )
        XCTAssertEqual(outcome, .acceptedPartnerShare)
        XCTAssertNil(controller.joining)
        XCTAssertEqual(store.loadSettings().role, .participant)
    }

    func testCancelledFriendInvitationPreservesOfflineExitProblem() async throws {
        let (controller, store) = try inviting(role: .owner, name: UUID().uuidString)
        let settings = controller.testSettingsSnapshot
        controller.testConfigureExitProblem(.offline, lastError: "01", lastErrorCode: "02")
        controller.testFetchOwnerShareOverride = { _ in XCTFail(); throw CancellationError() }
        let invitation = SharingController.IncomingInvitation(zoneName: friendZone, zoneOwnerName: "03")
        let attempt = Task { @MainActor in
            XCTAssertTrue(Task.isCancelled)
            return await controller.routeAndAccept(
                invitation,
                acceptCloudShare: { XCTFail() },
                refreshAccountAfterAccept: { XCTFail() },
                rebuildAndSync: { _ in XCTFail() }
            )
        }
        attempt.cancel()
        let outcome = await attempt.value
        XCTAssertEqual(outcome, .refusedUnknownZone(zoneName: friendZone))
        XCTAssertEqual(controller.exitProblem, .offline)
        XCTAssertEqual(controller.lastError, "01")
        XCTAssertEqual(controller.lastErrorCode, "02")
        XCTAssertEqual(controller.testSettingsSnapshot, settings)
        XCTAssertEqual(store.loadSettings(), settings)
        guard case .failed(let message) = controller.joining else { return XCTFail() }
        XCTAssertFalse((message ?? "").isEmpty)
        XCTAssertNotEqual(message, controller.lastError)
    }

    func testFriendRefusalAfterAccountSwitchAndReloadKeepsBothPairs() async throws {
        let (controller, firstStore) = try inviting(role: .owner, name: UUID().uuidString)
        let first = controller.testSettingsSnapshot
        await assertUnknownRefusal(friendZone, on: controller, circles: false)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let secondFolder = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let second = SyncStateStore.Settings(
            scope: .selectedTrips(["05"]), partnerAccountID: "04", role: .participant,
            zoneOwnerName: "04", sharingSince: t0
        )
        try SyncStateStore(folder: secondFolder).saveSettings(second)
        for session in [controller, SharingController(phonePushOnly: false)] {
            let store = try SyncStateStore(folder: secondFolder)
            let restored = store.loadSettings()
            XCTAssertEqual(restored, second)
            session.testConfigureAccountSwitchState(
                container: container, accountID: "03", settingsStore: store, settings: restored
            )
            session.testFetchOwnerShareOverride = { _ in XCTFail(); throw CancellationError() }
            await assertUnknownRefusal(friendZone, on: session, circles: true)
            XCTAssertEqual(session.testSettingsSnapshot, second)
            XCTAssertEqual(store.loadSettings(), second)
            XCTAssertEqual(firstStore.loadSettings(), first)
        }
    }

    func testForgedPrefixesAndNestedReservedZoneNamesAreAlwaysRefusedRegardlessOfFlag() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let storeFolder = folder.appending(path: "forged-zones", directoryHint: .isDirectory)
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let originalSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["trip-keep"]),
            partnerAccountID: "acct-partner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .owner,
            zoneOwnerName: "acct-me",
            sharingSince: t0
        )
        try settingsStore.saveSettings(originalSettings)

        let rejectedZones: [String] = [
            // Own and system zones
            SyncStateStore.ownZoneName,
            SyncStateStore.ownPreviewsZoneName,
            "_defaultZone",
            "",
            "other-app-zone",
            // Forged couple-share prefixes / whitespace / casing
            "moments-shared-evil",
            "moments-shared ",
            " moments-shared",
            "MOMENTS-SHARED",
            "Moments-Shared",
            // Malformed or forged circle prefixes
            "moments-circle",
            "moments-circle-",
            "moments-circle-   ",
            "moments-circle-bad id",
            "moments-circle-bad\nid",
            "moments-circle- leading",
            "moments-circle-trailing ",
            "Moments-Circle-friends",
            // Nested reserved zone names inside circle prefix
            "moments-circle-moments-shared",
            "moments-circle-moments-own",
            "moments-circle-moments-own-previews",
            "moments-circle-moments-circle-nested"
        ]

        for flagEnabled in [false, true] {
            for zoneName in rejectedZones {
                let controller = SharingController(phonePushOnly: false)
                controller.testConfigureAccountSwitchState(
                    container: container,
                    accountID: "acct-me",
                    settingsStore: settingsStore,
                    settings: originalSettings
                )

                var cloudAcceptCalls = 0
                let invitation = SharingController.IncomingInvitation(
                    zoneName: zoneName,
                    zoneOwnerName: "acct-attacker",
                    ownerAccountID: "acct-attacker",
                    sharingSince: t0.addingTimeInterval(900)
                )

                let outcome = await controller.routeAndAccept(
                    invitation,
                    dailyCirclesEnabled: flagEnabled,
                    acceptCloudShare: { cloudAcceptCalls += 1 },
                    refreshAccountAfterAccept: { XCTFail("must not run account check for rejected zone \(zoneName)") },
                    rebuildAndSync: { _ in XCTFail("must not rebuild engines for rejected zone \(zoneName)") }
                )

                XCTAssertEqual(
                    outcome,
                    .refusedUnknownZone(zoneName: zoneName),
                    "zone \(zoneName.debugDescription) must be refused when flag=\(flagEnabled)"
                )
                XCTAssertEqual(cloudAcceptCalls, 0, "zone \(zoneName.debugDescription) must never call cloud.accept")
                XCTAssertEqual(controller.phase, .shared(isOwner: true))
                XCTAssertEqual(controller.testSettingsSnapshot, originalSettings)
                XCTAssertEqual(settingsStore.loadSettings(), originalSettings)
                XCTAssertEqual(controller.lastErrorCode, "Sharing/unknownInvitationZone")
                if case .failed(let message) = controller.joining {
                    XCTAssertFalse((message ?? "").isEmpty)
                } else {
                    XCTFail("expected .failed joining for rejected zone \(zoneName.debugDescription)")
                }
            }
        }
    }

    func testRefusingCircleOrUnknownInvitationPreservesExistingExitProblemAndPairedLastError() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let storeFolder = folder.appending(path: "preserve-exit-problem", directoryHint: .isDirectory)
        let settingsStore = try SyncStateStore(folder: storeFolder)
        let originalSettings = SyncStateStore.Settings(
            scope: .selectedTrips([]),
            partnerAccountID: "acct-partner-owner",
            zoneName: SyncStateStore.defaultZoneName,
            role: .participant,
            zoneOwnerName: "owner-zone-love",
            sharingSince: t0
        )
        try settingsStore.saveSettings(originalSettings)

        let cases: [(ShareExit.Reason, String, String?, String, SharingController.AcceptRouteOutcome)] = [
            (
                .unsent(3),
                "3 changes haven't been sent yet",
                nil,
                "moments-circle-weekend-friends",
                .refusedCircleFlagOff(circleID: "weekend-friends")
            ),
            (
                .offline,
                "You need to be online to leave the share",
                "CKErrorDomain/3",
                "moments-circle-moments-shared",
                .refusedUnknownZone(zoneName: "moments-circle-moments-shared")
            )
        ]

        for (problem, exitMessage, exitCode, incomingZone, expectedOutcome) in cases {
            let controller = SharingController(phonePushOnly: false)
            controller.testConfigureAccountSwitchState(
                container: container,
                accountID: "acct-me",
                settingsStore: settingsStore,
                settings: originalSettings
            )
            controller.testConfigureExitProblem(problem, lastError: exitMessage, lastErrorCode: exitCode)

            var cloudAcceptCalls = 0
            let invitation = SharingController.IncomingInvitation(
                zoneName: incomingZone,
                zoneOwnerName: "acct-other",
                ownerAccountID: "acct-other",
                sharingSince: t0.addingTimeInterval(600)
            )

            let outcome = await controller.routeAndAccept(
                invitation,
                dailyCirclesEnabled: false,
                acceptCloudShare: { cloudAcceptCalls += 1 },
                refreshAccountAfterAccept: { XCTFail("must not run account check for refused zone \(incomingZone)") },
                rebuildAndSync: { _ in XCTFail("must not rebuild engines for refused zone \(incomingZone)") }
            )

            XCTAssertEqual(outcome, expectedOutcome)
            XCTAssertEqual(cloudAcceptCalls, 0)
            XCTAssertEqual(controller.exitProblem, problem, "existing couple-share exitProblem must not be cleared")
            XCTAssertEqual(controller.lastError, exitMessage, "paired lastError for exitProblem must not be overwritten")
            XCTAssertEqual(controller.lastErrorCode, exitCode, "existing lastErrorCode must not be overwritten while exitProblem is active")
            XCTAssertEqual(controller.phase, .shared(isOwner: false))
            XCTAssertEqual(controller.testSettingsSnapshot, originalSettings)
            XCTAssertEqual(settingsStore.loadSettings(), originalSettings)

            guard case .failed(let refusalMessage) = controller.joining else {
                return XCTFail("joining must still report the gentle refusal message for \(incomingZone)")
            }
            XCTAssertFalse((refusalMessage ?? "").isEmpty)
            XCTAssertNotEqual(refusalMessage, exitMessage)
        }
    }
}
