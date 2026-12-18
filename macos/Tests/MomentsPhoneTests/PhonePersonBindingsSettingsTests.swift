import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Unit tests for S6-iOS: `PhoneDailyStore` circle projection and person-binding
/// CRUD + sync notifications, `PhoneRouter` Settings subpage routing, and
/// `PersonBindingSettingsView` display helpers. Synthetic in-memory stores only.
@MainActor
final class PhonePersonBindingsSettingsTests: XCTestCase {
    func testPhoneDailyStoreProjectsCirclesAndPersistsPersonBindingsWithSyncHooks() throws {
        var savedBatches: [Set<SyncRecordKey>] = []
        var deletedBatches: [Set<SyncRecordKey>] = []
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            onLocalSave: { saved, deleted in
                if !saved.isEmpty { savedBatches.append(saved) }
                if !deleted.isEmpty { deletedBatches.append(deleted) }
            },
            dailyCirclesEnabled: { true }
        )

        let context = session.container.mainContext
        context.insert(DailyCircle(
            id: SyncModelCoding.coupleCircleID,
            zoneName: "moments-shared",
            name: "Couple Internal",
            kind: .direct
        ))
        context.insert(DailyCircle(
            id: "c-friends",
            zoneName: "moments-circle-c-friends",
            name: "Friends",
            kind: .group
        ))
        context.insert(DailyCircle(
            id: "c-family",
            zoneName: "moments-circle-c-family",
            name: "Family",
            kind: .group
        ))
        try context.save()
        session.daily.refresh()

        // Couple marker is excluded; friend circles are projected alphabetically when lastSentAt is nil.
        XCTAssertEqual(session.daily.bindingCircles.map(\.id), ["c-family", "c-friends"])
        XCTAssertEqual(session.daily.circleName(for: "c-friends"), "Friends")

        // Binding `.me` must fail cleanly.
        XCTAssertThrowsError(
            try session.daily.setPersonBinding(
                for: "p-me",
                target: .partner,
                autoSend: true,
                relation: .kind(.me)
            )
        ) { error in
            XCTAssertEqual(error as? PersonBindingValidationError, .cannotBindSelf)
        }
        XCTAssertTrue(session.daily.personBindings.isEmpty)

        let bindingSyncKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        // Partner binding allows autoSend and schedules own-zone sync.
        try session.daily.setPersonBinding(
            for: "p-partner",
            target: .partner,
            autoSend: true,
            relation: .kind(.partner)
        )
        XCTAssertEqual(session.daily.binding(for: "p-partner")?.target, .partner)
        XCTAssertEqual(session.daily.binding(for: "p-partner")?.autoSend, true)
        XCTAssertEqual(savedBatches.last, [bindingSyncKey])

        // Toggle partner autoSend off.
        try session.daily.setPartnerAutoSend(false, for: "p-partner", relation: .kind(.partner))
        XCTAssertEqual(session.daily.binding(for: "p-partner")?.autoSend, false)

        // Non-partner binding forces autoSend false even if requested true.
        try session.daily.setPersonBinding(
            for: "p-friend",
            target: .circle("c-friends"),
            autoSend: true,
            relation: .kind(.friend)
        )
        XCTAssertEqual(session.daily.binding(for: "p-friend")?.target, .circle("c-friends"))
        XCTAssertEqual(session.daily.binding(for: "p-friend")?.autoSend, false)

        // Removing one binding while another remains notifies as a save (not full deletion).
        let savedCountBeforePartialDelete = savedBatches.count
        session.daily.removePersonBinding(for: "p-friend")
        XCTAssertNil(session.daily.binding(for: "p-friend"))
        XCTAssertEqual(savedBatches.count, savedCountBeforePartialDelete + 1)
        XCTAssertTrue(deletedBatches.isEmpty)

        // Removing the last binding notifies deletion of the synced decision record.
        session.daily.removePersonBinding(for: "p-partner")
        XCTAssertTrue(session.daily.personBindings.isEmpty)
        XCTAssertEqual(deletedBatches.last, [bindingSyncKey])
    }

    func testDailyCirclesFlagOffBlocksBindingReadsWritesAndClearsState() throws {
        var flagEnabled = false
        var saveCount = 0
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            onLocalSave: { saved, deleted in
                if !saved.isEmpty || !deleted.isEmpty { saveCount += 1 }
            },
            dailyCirclesEnabled: { flagEnabled }
        )

        let context = session.container.mainContext
        context.insert(DailyCircle(
            id: "c-friends",
            zoneName: "moments-circle-c-friends",
            name: "Friends",
            kind: .group
        ))
        try context.save()

        // Flag OFF: refresh reads nothing, getters return nil, and mutations neither persist nor notify sync.
        session.daily.refresh()
        XCTAssertTrue(session.daily.bindingCircles.isEmpty)
        XCTAssertTrue(session.daily.personBindings.isEmpty)
        XCTAssertNil(session.daily.circleName(for: "c-friends"))
        XCTAssertNil(session.daily.binding(for: "p-partner"))

        let setResult = try session.daily.setPersonBinding(
            for: "p-partner",
            target: .partner,
            autoSend: true,
            relation: .kind(.partner)
        )
        XCTAssertTrue(setResult.isEmpty)
        XCTAssertEqual(saveCount, 0)
        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(session.container)).isEmpty)

        let toggleResult = try session.daily.setPartnerAutoSend(true, for: "p-partner", relation: .kind(.partner))
        XCTAssertTrue(toggleResult.isEmpty)
        XCTAssertEqual(saveCount, 0)

        let removeResult = session.daily.removePersonBinding(for: "p-partner")
        XCTAssertTrue(removeResult.isEmpty)
        XCTAssertEqual(saveCount, 0)

        // Flip flag ON -> populates circles & bindings -> flip OFF -> refresh clears them cleanly.
        flagEnabled = true
        session.daily.refresh()
        XCTAssertEqual(session.daily.bindingCircles.map(\.id), ["c-friends"])
        XCTAssertEqual(session.daily.circleName(for: "c-friends"), "Friends")
        try session.daily.setPersonBinding(for: "p-partner", target: .partner, autoSend: true, relation: .kind(.partner))
        XCTAssertNotNil(session.daily.binding(for: "p-partner"))
        let savedWhileOn = saveCount

        flagEnabled = false
        let revisionBeforeClear = session.daily.bindingsRevision
        session.daily.refresh()
        XCTAssertTrue(session.daily.bindingCircles.isEmpty)
        XCTAssertTrue(session.daily.personBindings.isEmpty)
        XCTAssertNil(session.daily.binding(for: "p-partner"))
        XCTAssertNil(session.daily.circleName(for: "c-friends"))
        XCTAssertGreaterThan(session.daily.bindingsRevision, revisionBeforeClear)

        // Mutations remain blocked after flipping OFF (persisted store stays untouched, no new sync notification).
        _ = session.daily.removePersonBinding(for: "p-partner")
        XCTAssertEqual(saveCount, savedWhileOn)
        XCTAssertNotNil(PersonBindingStore.bindings(in: ModelContext(session.container)).binding(for: "p-partner"))
    }

    func testPersonBindingsPersistInLocalDecisionAndDoNotLeakAcrossSessions() throws {
        let sessionA = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            dailyCirclesEnabled: { true }
        )
        try sessionA.daily.setPersonBinding(
            for: "p-partner",
            target: .partner,
            autoSend: true,
            relation: .kind(.partner)
        )

        // Synchronous LocalDecision persistence in session A's container (no async flush needed).
        let persistedInA = PersonBindingStore.bindings(in: ModelContext(sessionA.container))
        XCTAssertEqual(persistedInA.binding(for: "p-partner")?.target, .partner)
        XCTAssertEqual(persistedInA.binding(for: "p-partner")?.autoSend, true)

        // Opening a second session in the same process must never inherit session A's bindings.
        let sessionB = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            dailyCirclesEnabled: { true }
        )
        sessionB.daily.refresh()
        XCTAssertTrue(sessionB.daily.personBindings.isEmpty)
        XCTAssertNil(sessionB.daily.binding(for: "p-partner"))
        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(sessionB.container)).isEmpty)
    }

    func testLeaveSharingAndCirclePurgeClearMatchingBindingsAndNotifyStore() throws {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        context.insert(DailyCircle(id: "c-friends", zoneName: "moments-circle-c-friends", name: "Friends", kind: .group))
        context.insert(DailyCircle(id: "c-family", zoneName: "moments-circle-c-family", name: "Family", kind: .group))
        try context.save()
        session.daily.refresh()

        try session.daily.setPersonBinding(for: "p-partner", target: .partner, autoSend: true, relation: .kind(.partner))
        try session.daily.setPersonBinding(for: "p-friend", target: .circle("c-friends"), autoSend: false, relation: .kind(.friend))
        try session.daily.setPersonBinding(for: "p-mom", target: .circle("c-family"), autoSend: false, relation: .kind(.mother))

        // Leaving / dissolving a circle purges its bindings from LocalDecision and notifies PhoneDailyStore.
        _ = try CircleSharingManager.purgeLocalCircleData(circleID: "c-friends", in: session.container)
        XCTAssertNil(PersonBindingStore.bindings(in: ModelContext(session.container)).binding(for: "p-friend"))
        XCTAssertNil(session.daily.binding(for: "p-friend"))
        XCTAssertEqual(session.daily.binding(for: "p-partner")?.target, .partner)
        XCTAssertEqual(session.daily.binding(for: "p-mom")?.target, .circle("c-family"))

        // Leaving couple sharing (removeReceivedRecords) clears `.partner` bindings while keeping remaining circles.
        try SharingController.removeReceivedRecords(in: session.container, previews: nil, removeThumbnails: false)
        XCTAssertNil(PersonBindingStore.bindings(in: ModelContext(session.container)).binding(for: "p-partner"))
        XCTAssertNil(session.daily.binding(for: "p-partner"))
        XCTAssertEqual(session.daily.binding(for: "p-mom")?.target, .circle("c-family"))

        // Owner stopping sharing (`clearPartnerBindings`) also removes `.partner` bindings cleanly.
        try session.daily.setPersonBinding(for: "p-partner", target: .partner, autoSend: true, relation: .kind(.partner))
        let cleared = SharingController.clearPartnerBindings(in: session.container)
        XCTAssertTrue(cleared.changed)
        XCTAssertNil(cleared.updated.binding(for: "p-partner"))
        XCTAssertEqual(cleared.updated.binding(for: "p-mom")?.target, .circle("c-family"))
    }

    func testForeignAccountSwitchClearsAndBlocksPhoneDailyStoreBindings() throws {
        var saveCount = 0
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            onLocalSave: { saved, deleted in
                if !saved.isEmpty || !deleted.isEmpty { saveCount += 1 }
            },
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        context.insert(DailyCircle(id: "c-friends", zoneName: "moments-circle-c-friends", name: "Friends", kind: .group))
        try context.save()
        session.daily.refresh()
        try session.daily.setPersonBinding(for: "p-partner", target: .partner, autoSend: true, relation: .kind(.partner))
        XCTAssertTrue(session.daily.isBindingsAvailable)
        XCTAssertNotNil(session.daily.binding(for: "p-partner"))
        let savesBeforeLock = saveCount

        // Setting status.connection = .otherAccount immediately blocks reads/writes via PhoneSession's isAccountLocked bridge.
        session.status.connection = .otherAccount
        XCTAssertFalse(session.daily.isBindingsAvailable)
        XCTAssertNil(session.daily.binding(for: "p-partner"))
        let blockedByStatus = try session.daily.setPersonBinding(for: "p-status", target: .circle("c-friends"), autoSend: false, relation: .kind(.friend))
        XCTAssertTrue(blockedByStatus.isEmpty)
        XCTAssertEqual(saveCount, savesBeforeLock)
        session.status.connection = .connected

        // Mid-session foreign account switch locks and clears in-memory state immediately.
        session.daily.lockForForeignAccountSwitch()
        XCTAssertFalse(session.daily.isBindingsAvailable)
        XCTAssertTrue(session.daily.personBindings.isEmpty)
        XCTAssertTrue(session.daily.bindingCircles.isEmpty)
        XCTAssertNil(session.daily.binding(for: "p-partner"))
        XCTAssertNil(session.daily.circleName(for: "c-friends"))

        // Refresh and all mutations are blocked while locked.
        session.daily.refresh()
        XCTAssertTrue(session.daily.personBindings.isEmpty)
        XCTAssertTrue(session.daily.bindingCircles.isEmpty)
        let setRes = try session.daily.setPersonBinding(for: "p-new", target: .circle("c-friends"), autoSend: false, relation: .kind(.friend))
        XCTAssertTrue(setRes.isEmpty)
        _ = session.daily.removePersonBinding(for: "p-partner")
        XCTAssertEqual(saveCount, savesBeforeLock)
        XCTAssertNil(PersonBindingStore.bindings(in: ModelContext(session.container)).binding(for: "p-new"))
    }

    func testRemoteLibraryDecisionChangedReloadsPhoneDailyStoreBindings() throws {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            dailyCirclesEnabled: { true }
        )
        session.daily.refresh()
        XCTAssertTrue(session.daily.personBindings.isEmpty)

        // Unrelated decision key must not disturb bindingsRevision.
        let revisionBeforeNoise = session.daily.bindingsRevision
        NotificationCenter.default.post(name: .libraryDecisionChanged, object: "moments.unrelated.key")
        XCTAssertEqual(session.daily.bindingsRevision, revisionBeforeNoise)

        // Simulate CloudSyncEngine applying remote recipientBindings into LocalDecision and posting `.libraryDecisionChanged`.
        let remoteContext = ModelContext(session.container)
        let remoteBindings = try PersonRecipientBindings().setting(
            .circle("c-family"),
            autoSend: false,
            for: "p-remote",
            relation: .kind(.mother)
        )
        PersonBindingStore.write(remoteBindings, in: remoteContext)
        try remoteContext.save()

        NotificationCenter.default.post(name: .libraryDecisionChanged, object: PeopleDecisionKeys.recipientBindings)
        XCTAssertEqual(session.daily.binding(for: "p-remote")?.target, .circle("c-family"))
        XCTAssertGreaterThan(session.daily.bindingsRevision, revisionBeforeNoise)
    }

    func testCirclePurgeRefreshesBindingCirclesEvenWhenUnboundAndRejectsDeletedCircleWrites() throws {
        var saveCount = 0
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            onLocalSave: { saved, deleted in
                if !saved.isEmpty || !deleted.isEmpty { saveCount += 1 }
            },
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        context.insert(DailyCircle(id: "c-friends", zoneName: "moments-circle-c-friends", name: "Friends", kind: .group))
        context.insert(DailyCircle(id: "c-unbound", zoneName: "moments-circle-c-unbound", name: "Unbound Circle", kind: .group))
        context.insert(DailyCircle(id: SyncModelCoding.coupleCircleID, zoneName: "moments-shared", name: "Couple", kind: .direct))
        try context.save()
        session.daily.refresh()

        try session.daily.setPersonBinding(for: "p-friend", target: .circle("c-friends"), autoSend: false, relation: .kind(.friend))
        XCTAssertEqual(session.daily.bindingCircles.map(\.id), ["c-friends", "c-unbound"])
        XCTAssertEqual(session.daily.circleName(for: "c-unbound"), "Unbound Circle")

        // Purging an UNBOUND circle still notifies PhoneDailyStore to drop it from bindingCircles & circleName(for:).
        _ = try CircleSharingManager.purgeLocalCircleData(circleID: "c-unbound", in: session.container)
        XCTAssertEqual(session.daily.bindingCircles.map(\.id), ["c-friends"])
        XCTAssertNil(session.daily.circleName(for: "c-unbound"))

        // Purging a BOUND circle drops both its binding and its circle entry immediately without calling refresh().
        _ = try CircleSharingManager.purgeLocalCircleData(circleID: "c-friends", in: session.container)
        XCTAssertTrue(session.daily.bindingCircles.isEmpty)
        XCTAssertNil(session.daily.circleName(for: "c-friends"))
        XCTAssertNil(session.daily.binding(for: "p-friend"))

        // Writing new bindings targeting a deleted, missing, or internal couple circle must be refused cleanly.
        let savesBeforeInvalid = saveCount
        for badID in ["c-friends", "c-never-existed", SyncModelCoding.coupleCircleID] {
            let res = try session.daily.setPersonBinding(
                for: "p-new",
                target: .circle(badID),
                autoSend: false,
                relation: .kind(.friend)
            )
            XCTAssertTrue(res.isEmpty)
        }
        XCTAssertEqual(saveCount, savesBeforeInvalid)
        XCTAssertNil(session.daily.binding(for: "p-new"))
        XCTAssertTrue(PersonBindingStore.bindings(in: ModelContext(session.container)).isEmpty)
    }

    func testRemoteCircleMetaDeletionCleansOrphanedCircleBindings() throws {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        context.insert(DailyCircle(id: "c-remote", zoneName: "moments-circle-c-remote", name: "Remote", kind: .group))
        try context.save()
        session.daily.refresh()

        try session.daily.setPersonBinding(for: "p-partner", target: .partner, autoSend: true, relation: .kind(.partner))
        try session.daily.setPersonBinding(for: "p-friend", target: .circle("c-remote"), autoSend: false, relation: .kind(.friend))

        let applyContext = ModelContext(session.container)
        let applier = SyncModelApplier(
            context: applyContext,
            accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_partner"),
            orphans: SyncOrphanLinks(file: nil),
            defaultDailyCircleID: "c-remote",
            dailyCirclesEnabled: true
        )
        let deletedKeys = try applier.delete(SyncRecordKey(.circleMeta, "c-remote"))
        try applyContext.save()

        XCTAssertEqual(deletedKeys, [SyncRecordKey(.circleMeta, "c-remote")])
        let stored = PersonBindingStore.bindings(in: ModelContext(session.container))
        XCTAssertNil(stored.binding(for: "p-friend"), "remote .circleMeta deletion must purge orphaned circle binding")
        XCTAssertEqual(stored.binding(for: "p-partner")?.target, .partner)
    }

    func testPersistPersonBindingsClearsPendingDirtyKeyAndDoesNotDoubleBumpRevision() async throws {
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            dailyCirclesEnabled: { true }
        )
        let context = session.container.mainContext
        context.insert(DailyCircle(id: "c-stale", zoneName: "moments-circle-c-stale", name: "Stale", kind: .group))
        try context.save()
        session.daily.refresh()

        // Queue a stale unflushed dirty write on LibraryDecisions.shared right before PhoneDailyStore writes synchronously.
        let stale = try PersonRecipientBindings().setting(.circle("c-stale"), autoSend: false, for: "p-stale", relation: .kind(.friend))
        PersonBindingStore.save(stale, defaults: LibraryDecisions.shared)

        let revisionBeforeWrite = session.daily.bindingsRevision
        try session.daily.setPersonBinding(
            for: "p-partner",
            target: .partner,
            autoSend: true,
            relation: .kind(.partner)
        )
        XCTAssertEqual(
            session.daily.bindingsRevision,
            revisionBeforeWrite + 1,
            "synchronous binding write must not re-entrantly fire reloadPersonBindings and double-bump bindingsRevision"
        )

        // Flush the earlier queued DispatchQueue.main.async writeDirty(): it must NOT overwrite our synchronous write.
        await LibraryDecisions.shared.flush()
        let persistedInStore = PersonBindingStore.bindings(in: ModelContext(session.container))
        let cachedInShared = PersonBindingStore.bindings(LibraryDecisions.shared)
        XCTAssertEqual(persistedInStore.binding(for: "p-partner")?.target, .partner)
        XCTAssertNil(persistedInStore.binding(for: "p-stale"), "pending dirty key in LibraryDecisions.shared must not clobber synchronous binding write")
        XCTAssertEqual(cachedInShared, persistedInStore)
    }

    func testPhoneRouterConsumesPendingPersonBindingsSettingsRequestOnce() {
        let router = PhoneRouter()
        XCTAssertFalse(router.isShowingSettings)
        XCTAssertNil(router.consumePendingSettingsSubpageRequest())

        router.showPersonBindingsSettings()
        XCTAssertTrue(router.isShowingSettings)
        XCTAssertEqual(router.consumePendingSettingsSubpageRequest(), .personBindings)
        XCTAssertNil(router.consumePendingSettingsSubpageRequest())

        router.showSettings()
        XCTAssertNil(router.consumePendingSettingsSubpageRequest())
    }

    func testTargetDisplayNameUsesUsTwoAndCircleNameFallback() {
        XCTAssertEqual(
            PersonBindingSettingsView.targetDisplayName(.partner, circleName: nil),
            String(localized: "Us two", table: "Settings")
        )
        XCTAssertEqual(
            PersonBindingSettingsView.targetDisplayName(.circle("c-1"), circleName: "Friends"),
            "Friends"
        )
        XCTAssertEqual(
            PersonBindingSettingsView.targetDisplayName(.circle("c-missing"), circleName: nil),
            String(localized: "Circle", table: "Settings")
        )
    }
}
