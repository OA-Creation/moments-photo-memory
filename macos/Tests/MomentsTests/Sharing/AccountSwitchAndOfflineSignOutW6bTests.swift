import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// W6b backend sync, account-switch isolation, offline delete-tombstone
/// survival, partner own-zone scope, and future-date sorting regression tests:
/// - SIM3-01 / SIM3-02: iOS single-account lock across `A -> signOut -> B` and
///   direct `A -> B`, draining in-flight sync and preventing engine resurrection;
/// - SIM3-05: preserving per-account `SyncPendingQueue` delete tombstones and
///   `bases/` across `.signOut`, and serializing sibling teardown ahead of
///   account checks;
/// - SIM3-06: excluding inviter shared trips (`othersTrips`) from partner
///   iPhone `phonePushOnly` `.own` sync;
/// - SIM2-11: demoting clock-corrupted future dates (`> now + 24h`) below
///   normal recent days in `RecentStage2Feed.groupByDay`.
@MainActor
final class AccountSwitchAndOfflineSignOutW6bTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_767_225_600)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "AccountSwitchAndOfflineSignOutW6bTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - SIM3-01: Two-step A -> signOut -> B switch isolation

    func testTwoStepAccountSwitchSignOutThenForeignAccountLocksControllerAndPreservesBoundAccount() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let syncRoot = folder.appending(path: "sim3-01-sync", directoryHint: .isDirectory)
        let accountAFolder = SyncStateStore.accountFolder(root: syncRoot, accountID: "account-A")
        let settingsStore = try SyncStateStore(folder: accountAFolder)

        let controller = SharingController(phonePushOnly: true)
        var detectedForeignAccounts: [String] = []
        controller.onForeignAccountDetected = { foreignID in
            detectedForeignAccounts.append(foreignID)
        }
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "account-A",
            settingsStore: settingsStore,
            ownZoneKey: Data(repeating: 0xAA, count: 32)
        )
        controller.notePhoneSave(saved: [SyncRecordKey(.memory, "mem-a-1")], deleted: [])
        XCTAssertEqual(controller.testBoundAccountID, "account-A")
        XCTAssertEqual(controller.testCurrentAccountID, "account-A")
        XCTAssertFalse(controller.lockedForAccountSwitch)

        // Step 1: User signs out of Apple Account A. `dropAccount()` clears
        // `accounts` and `settingsStore`, but MUST NEVER clear `boundAccountID`.
        await controller.testApplyAccountAnswer(.signedOut, root: syncRoot)
        XCTAssertEqual(controller.phase, .signedOut)
        XCTAssertNil(controller.testCurrentAccountID)
        XCTAssertFalse(controller.testHasSettingsStore)
        XCTAssertEqual(controller.testBoundAccountID, "account-A", "dropAccount must never clear boundAccountID")
        XCTAssertFalse(controller.lockedForAccountSwitch)
        XCTAssertTrue(detectedForeignAccounts.isEmpty)

        // Step 2: User signs into Apple Account B without relaunching.
        // Even though `accounts` was nil, `boundAccountID` catches B and locks.
        await controller.testApplyAccountAnswer(.signedIn("account-B"), root: syncRoot)
        XCTAssertTrue(controller.lockedForAccountSwitch)
        XCTAssertEqual(detectedForeignAccounts, ["account-B"])
        XCTAssertNil(controller.testCurrentAccountID, "foreign account B must never be loaded onto account A's open library")
        XCTAssertFalse(controller.testHasSettingsStore)
        XCTAssertFalse(controller.testHasOwnZoneKey)
        XCTAssertEqual(controller.testPendingPhoneSavedCount, 0)
        XCTAssertEqual(controller.testPendingPhoneDeletedCount, 0)
        XCTAssertFalse(controller.scheduleSync(after: 0))

        // Further saves while locked are ignored and never re-queue.
        controller.notePhoneSave(saved: [SyncRecordKey(.memory, "mem-after-lock")], deleted: [])
        XCTAssertEqual(controller.testPendingPhoneSavedCount, 0)
    }

    // MARK: - SIM3-02: Direct A -> B switch drains runningSync and permanently locks

    func testDirectAccountSwitchDropsAllStateDrainsRunningSyncAndBlocksResurrection() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let syncRoot = folder.appending(path: "sim3-02-sync", directoryHint: .isDirectory)
        let accountAFolder = SyncStateStore.accountFolder(root: syncRoot, accountID: "account-A")
        let settingsStore = try SyncStateStore(folder: accountAFolder)
        let keyA = Data(repeating: 0x11, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accountsA = SyncAccountMap(currentAccountID: "account-A", partnerAccountID: nil)
        let engineA = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: SyncStateStore.engineFolder(accountFolder: accountAFolder, space: .own),
                    phonePushOnly: true,
                    recordNameKey: keyA
                )
            ],
            accounts: accountsA,
            previews: SharedPreviewFiles(folder: folder.appending(path: "sim3-02-previews", directoryHint: .isDirectory))
        )

        let syncFinished = OSAllocatedUnfairLock(initialState: false)
        let inFlightSync = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(30))
            syncFinished.withLock { $0 = true }
        }

        let controller = SharingController(phonePushOnly: true)
        var detected: [String] = []
        controller.onForeignAccountDetected = { detected.append($0) }
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "account-A",
            settingsStore: settingsStore,
            ownZoneKey: keyA,
            privateEngine: engineA,
            runningSync: inFlightSync
        )
        controller.notePhoneSave(saved: [SyncRecordKey(.memory, "mem-unsent")], deleted: [SyncRecordKey(.comment, "cmt-del")])

        await controller.testApplyAccountAnswer(.signedIn("account-B"), root: syncRoot)

        XCTAssertTrue(inFlightSync.isCancelled, "direct account switch must cancel any in-flight sync task")
        XCTAssertTrue(syncFinished.withLock { $0 }, "direct account switch must await in-flight sync drain before finishing")
        XCTAssertTrue(controller.lockedForAccountSwitch)
        XCTAssertEqual(detected, ["account-B"])
        XCTAssertNil(controller.testCurrentAccountID, "accounts must be cleared on direct account switch")
        XCTAssertFalse(controller.testHasSettingsStore, "settingsStore must be cleared on direct account switch")
        XCTAssertFalse(controller.testHasOwnZoneKey, "ownZoneKey must be cleared on direct account switch")
        XCTAssertFalse(controller.testHasActiveEngines, "active engines must be cleared on direct account switch")
        XCTAssertEqual(controller.testPendingPhoneSavedCount, 0)
        XCTAssertEqual(controller.testPendingPhoneDeletedCount, 0)
        XCTAssertFalse(controller.scheduleSync(after: 0))

        // Even if account A later appears again, the controller remains locked until relaunch.
        await controller.testApplyAccountAnswer(.signedIn("account-A"), root: syncRoot)
        XCTAssertTrue(controller.lockedForAccountSwitch)
        XCTAssertNil(controller.testCurrentAccountID)
        XCTAssertFalse(controller.testHasActiveEngines)
    }

    func testSignOutThenSameAccountDoesNotTriggerForeignAccountLock() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let syncRoot = folder.appending(path: "same-acct-sync", directoryHint: .isDirectory)
        let accountAFolder = SyncStateStore.accountFolder(root: syncRoot, accountID: "account-A")
        let settingsStore = try SyncStateStore(folder: accountAFolder)

        let controller = SharingController(phonePushOnly: true)
        var detected: [String] = []
        controller.onForeignAccountDetected = { detected.append($0) }
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "account-A",
            settingsStore: settingsStore,
            ownZoneKey: Data(repeating: 0x22, count: 32)
        )

        await controller.testApplyAccountAnswer(.signedOut, root: syncRoot)
        XCTAssertEqual(controller.phase, .signedOut)
        XCTAssertFalse(controller.lockedForAccountSwitch)

        await controller.testApplyAccountAnswer(.signedIn("account-A"), root: syncRoot)
        XCTAssertFalse(controller.lockedForAccountSwitch, "signing back into the same account must not trigger foreign-account lock")
        XCTAssertTrue(detected.isEmpty)
        XCTAssertEqual(controller.testCurrentAccountID, "account-A")
    }

    // MARK: - SIM3-05: Offline delete tombstones survive .signOut & serialized sibling teardown

    func testSignOutPreservesPendingDeleteTombstonesAndBasesWhileClearingEngineState() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext

        let trip = Trip(id: "t-signout", name: "Offline Trip", updatedAt: t0)
        let photo = MediaItem(id: "m-signout", captureDate: t0, width: 100, height: 100, source: .file, tripID: trip.id, trip: trip, updatedAt: t0)
        photo.ownerAccountID = MomentsAccount.localID
        let memory = Memory(id: "mem-signout", text: "Original memory", author: .me, authorAccountID: MomentsAccount.localID, updatedAt: t0, updatedBy: MomentsAccount.localID, mediaItem: photo)
        let comment = Comment(id: "cmt-offline-del", memoryID: memory.id, text: "Delete me offline", authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0)
        ctx.insert(trip)
        ctx.insert(photo)
        ctx.insert(memory)
        ctx.insert(comment)
        try ctx.save()

        let key = Data(repeating: 0x55, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "owner-1")
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accountFolder = folder.appending(path: "sim3-05-account", directoryHint: .isDirectory)
        let sharedStateFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, role: .participant)
        let ownStateFolder = SyncStateStore.engineFolder(accountFolder: accountFolder, space: .own)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "sim3-05-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: "partner-1", partnerAccountID: "owner-1")

        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: sharedStateFolder,
                    phonePushOnly: true
                )
            ],
            accounts: accounts,
            previews: previews
        )
        let ownEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: ownStateFolder,
                    phonePushOnly: true,
                    isPartner: true,
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: previews
        )

        // Seed fetched bases (including `cmt-offline-del`) and fake CKSyncEngine state files in both folders.
        var wireComment = SyncRecord(type: .comment, id: comment.id)
        wireComment["memoryID"] = .string(memory.id)
        wireComment["text"] = .string(comment.text)
        wireComment["authorAccountID"] = .string("partner-1")
        wireComment["createdAt"] = .date(t0)
        wireComment["updatedAt"] = .date(t0)
        wireComment[SyncSchema.idField] = .string(comment.id)

        let sharedCommentCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: wireComment,
            space: .shared,
            recordName: SyncRecordName.make(type: .comment, id: comment.id),
            zoneID: sharedZoneID,
            systemFields: nil,
            assetFile: { _ in nil }
        ))
        let ownCommentCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: wireComment,
            space: .own,
            recordName: OwnZoneRecordName.make(type: .comment, wireID: comment.id, key: key),
            zoneID: ownZoneID,
            systemFields: nil,
            assetFile: { _ in nil }
        ))
        await sharedEngine.testApplyFetched(modifications: [sharedCommentCK])
        await ownEngine.testApplyFetched(modifications: [ownCommentCK])

        try SyncStateStore(folder: sharedStateFolder).saveEngineState(Data("opaque-shared-state".utf8), for: .sharedDatabase)
        try SyncStateStore(folder: ownStateFolder).saveEngineState(Data("opaque-own-state".utf8), for: .privateDatabase)

        // Delete the comment locally while offline and queue deletions in both zones.
        ctx.delete(comment)
        try ctx.save()
        let deleteKey = SyncRecordKey(.comment, "cmt-offline-del")
        await sharedEngine.phoneSyncPrepare(saved: [], deleted: [deleteKey])
        await ownEngine.phoneSyncPrepare(saved: [], deleted: [deleteKey])

        XCTAssertTrue(try SyncStateStore(folder: sharedStateFolder).loadPending().keys(for: .delete).contains(deleteKey))
        XCTAssertTrue(try SyncStateStore(folder: ownStateFolder).loadPending().keys(for: .delete).contains(deleteKey))

        // Simulate sign-out on `sharedEngine` + serialized sibling teardown on `ownEngine` via SharingController.
        let settingsStore = try SyncStateStore(folder: accountFolder)
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: "partner-1",
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(partnerAccountID: "owner-1", role: .participant, zoneOwnerName: "owner-1"),
            ownZoneKey: key,
            privateEngine: ownEngine,
            sharedEngine: sharedEngine
        )

        await sharedEngine.labPretendAccountSignedOut()
        await controller.testTriggerEngineAccountChanged(from: sharedEngine, forgotten: true)

        // Engine state files MUST be cleared so fresh CKSyncEngines re-sync cleanly,
        // while pending delete tombstones and bases MUST survive in both folders!
        let reloadedSharedStore = try SyncStateStore(folder: sharedStateFolder)
        let reloadedOwnStore = try SyncStateStore(folder: ownStateFolder)
        XCTAssertNil(reloadedSharedStore.engineState(for: .sharedDatabase))
        XCTAssertNil(reloadedOwnStore.engineState(for: .privateDatabase))
        XCTAssertTrue(reloadedSharedStore.loadPending().keys(for: .delete).contains(deleteKey), "shared offline delete tombstone must survive sign-out")
        XCTAssertTrue(reloadedOwnStore.loadPending().keys(for: .delete).contains(deleteKey), "own offline delete tombstone must survive sign-out")
        XCTAssertNotNil(reloadedSharedStore.baseEntry(for: deleteKey), "shared base entry must survive sign-out")
        XCTAssertNotNil(reloadedOwnStore.baseEntry(for: deleteKey), "own base entry must survive sign-out")

        // Signing back in with fresh engines on the same folders immediately emits the preserved delete tombstones.
        let resumedShared = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: sharedStateFolder,
                    phonePushOnly: true
                )
            ],
            accounts: accounts,
            previews: previews
        )
        let resumedOwn = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: ownStateFolder,
                    phonePushOnly: true,
                    isPartner: true,
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: previews
        )
        let sharedBatch = await resumedShared.testBuildOutgoingRecords(for: .shared, now: t0)
        let ownBatch = await resumedOwn.testBuildOutgoingRecords(for: .own, now: t0)
        XCTAssertEqual(sharedBatch.deletes.count, 1)
        XCTAssertEqual(ownBatch.deletes.count, 1)
    }

    // MARK: - SIM3-06: Partner iPhone phonePushOnly .own scope excludes othersTrips

    func testPartnerPhonePushOnlyOwnScopeExcludesCollectionMemoryOnInviterTrips() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let ctx = container.mainContext

        // Inviter's shared trip (detected via partner-owned photo AND via shared zone membership).
        let inviterTrip = Trip(id: "trip-inviter-shared", name: "Inviter Shared Trip", updatedAt: t0)
        let inviterPhoto = MediaItem(id: "photo-inviter-1", captureDate: t0, width: 100, height: 100, source: .file, tripID: inviterTrip.id, trip: inviterTrip, updatedAt: t0)
        inviterPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        inviterPhoto.ownerAccountID = "inviter-account"

        // Second inviter trip present only in shared zone membership (no photos yet).
        let inviterEmptyTrip = Trip(id: "trip-inviter-membership-only", name: "Inviter Empty Trip", updatedAt: t0)

        // Partner's own private trip.
        let partnerOwnTrip = Trip(id: "trip-partner-private", name: "Partner Private Trip", updatedAt: t0)
        let partnerOwnPhoto = MediaItem(id: "photo-partner-1", captureDate: t0, width: 100, height: 100, source: .file, tripID: partnerOwnTrip.id, trip: partnerOwnTrip, updatedAt: t0)
        partnerOwnPhoto.ownerAccountID = MomentsAccount.localID

        let cmOnInviterTrip = CollectionMemory(
            id: "cm-partner-on-inviter-trip",
            scope: .trip,
            scopeKey: inviterTrip.id,
            text: "Lovely shared chapter",
            authorAccountID: MomentsAccount.localID,
            createdAt: t0
        )
        let cmOnInviterEmptyTrip = CollectionMemory(
            id: "cm-partner-on-inviter-empty-trip",
            scope: .trip,
            scopeKey: inviterEmptyTrip.id,
            text: "Shared chapter from zone membership",
            authorAccountID: MomentsAccount.localID,
            createdAt: t0
        )
        let cmOnPartnerOwnTrip = CollectionMemory(
            id: "cm-partner-on-own-trip",
            scope: .trip,
            scopeKey: partnerOwnTrip.id,
            text: "My private chapter note",
            authorAccountID: MomentsAccount.localID,
            createdAt: t0
        )

        for model in [
            inviterTrip, inviterPhoto, inviterEmptyTrip, partnerOwnTrip, partnerOwnPhoto,
            cmOnInviterTrip, cmOnInviterEmptyTrip, cmOnPartnerOwnTrip
        ] as [any PersistentModel] {
            ctx.insert(model)
        }
        try ctx.save()

        let key = Data(repeating: 0x66, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "partner-account", partnerAccountID: "inviter-account")

        let partnerOwnEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "sim3-06-partner-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    isPartner: true,
                    othersTripsProvider: { ["trip-inviter-membership-only"] },
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "sim3-06-previews", directoryHint: .isDirectory))
        )

        await partnerOwnEngine.phoneSyncPrepare(
            saved: [
                SyncRecordKey(.collectionMemory, cmOnInviterTrip.id),
                SyncRecordKey(.collectionMemory, cmOnInviterEmptyTrip.id),
                SyncRecordKey(.collectionMemory, cmOnPartnerOwnTrip.id),
            ],
            deleted: []
        )

        let ownBatch = await partnerOwnEngine.testBuildOutgoingRecords(for: .own, now: t0)
        let queuedCollectionIDs = Set(ownBatch.saves.compactMap { ckRecord -> String? in
            guard ckRecord.recordType == "OwnCollectionMemory" else { return nil }
            return ckRecord.encryptedValues[SyncSchema.idField] as? String
        })
        XCTAssertFalse(queuedCollectionIDs.contains("cm-partner-on-inviter-trip"), "collection memory on inviter's trip must never leak into partner's moments-own")
        XCTAssertFalse(queuedCollectionIDs.contains("cm-partner-on-inviter-empty-trip"), "collection memory on shared-membership trip must never leak into partner's moments-own")
        XCTAssertTrue(queuedCollectionIDs.contains("cm-partner-on-own-trip"), "collection memory on partner's own private trip must still sync to moments-own")
    }

    // MARK: - SIM2-11: Future-date demotion in RecentStage2Feed

    func testRecentStage2GroupByDayDemotesAnomalousFutureDatesBelowNormalDays() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        func makeDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
            utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
        }

        let now = makeDate(2026, 12, 11, hour: 10)
        let photos: [RecentLocalPhoto] = [
            RecentLocalPhoto(id: "future-2038", date: makeDate(2038, 1, 18, hour: 15)),
            RecentLocalPhoto(id: "future-2040", date: makeDate(2040, 5, 1, hour: 9)),
            RecentLocalPhoto(id: "yesterday", date: makeDate(2026, 12, 10, hour: 16)),
            RecentLocalPhoto(id: "today", date: makeDate(2026, 12, 11, hour: 9)),
            RecentLocalPhoto(id: "within-24h-tomorrow", date: makeDate(2026, 12, 12, hour: 8)),
        ]

        let groups = RecentStage2Feed.groupByDay(photos: photos, calendar: utc, now: now)
        XCTAssertEqual(
            groups.map(\.dayKey),
            ["2026-12-12", "2026-12-11", "2026-12-10", "2040-05-01", "2038-01-18"],
            "normal days (including <=24h timezone tolerance) must appear before anomalous future dates"
        )

        // When capped by maxDays, anomalous future dates never displace normal recent days.
        let capped = RecentStage2Feed.groupByDay(photos: photos, calendar: utc, maxDays: 2, now: now)
        XCTAssertEqual(capped.map(\.dayKey), ["2026-12-12", "2026-12-11"])
    }
}
