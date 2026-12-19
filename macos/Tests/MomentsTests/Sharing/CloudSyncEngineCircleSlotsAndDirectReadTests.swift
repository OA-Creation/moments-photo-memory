import CloudKit
import CoreGraphics
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// S2 step 4 tests: dynamic `.circle(id:)` slot registration/unregistration on
/// `CloudSyncEngine` and multi-zone batched/throttled `ZoneDirectRead`, all
/// gated behind `DailyCirclesFlag`.
final class CloudSyncEngineCircleSlotsAndDirectReadTests: XCTestCase {
    private var folder: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let ownKey = Data(repeating: 0x4A, count: 32)
    private let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner")
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownPreviewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "CloudSyncEngineCircleSlotsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaultsSuiteName = "com.moments.tests.s2-4.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuiteName))
    }

    override func tearDown() {
        containers.removeAll()
        if let defaultsSuiteName {
            UserDefaults().removePersistentDomain(forName: defaultsSuiteName)
        }
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func dir(_ name: String) -> URL {
        folder.appending(path: name, directoryHint: .isDirectory)
    }

    private func circleZoneID(_ id: String, ownerName: String = CKCurrentUserDefaultName) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: ownerName)
    }

    private func makeCircleDailyCK(id: String, author: String, remark: String, zoneID: CKRecordZone.ID) throws -> CKRecord {
        try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .dailyMoment, id: id, fields: [
                "authorAccountID": .string(author), "authorDisplayName": .string(author),
                "captureDate": .date(t0), "createdAt": .date(t0), "updatedAt": .date(t0),
                "mediaKindRaw": .string("photo"), "remarkText": .string(remark),
                SyncSchema.idField: .string(id), SyncSchema.formatField: .int(1)
            ]),
            space: .circle,
            recordName: SyncRecordName.make(type: .dailyMoment, id: id),
            zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }
        ))
    }

    private func makeSharedTripCK(id: String, name: String, zoneID: CKRecordZone.ID) throws -> CKRecord {
        try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .trip, id: id, fields: [
                "name": .string(name),
                "updatedAt": .date(t0),
                "updatedBy": .string("_partner"),
                SyncSchema.idField: .string(id),
                SyncSchema.formatField: .int(1)
            ]),
            space: .shared,
            recordName: SyncRecordName.make(type: .trip, id: id),
            zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }
        ))
    }

    @MainActor
    private func seedLibrary(in container: ModelContainer) throws {
        let ctx = container.mainContext
        let sharedTrip = Trip(id: "t-shared", name: "Porto", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let privateTrip = Trip(id: "t-private", name: "Private Notes", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let ownShared = MediaItem(id: "m-shared", captureDate: t0, width: 800, height: 600, title: "", trip: sharedTrip, updatedAt: t0, updatedBy: MomentsAccount.localID)
        ownShared.ownerAccountID = MomentsAccount.localID
        let ownPrivate = MediaItem(id: "m-private", captureDate: t0, width: 800, height: 600, title: "", trip: privateTrip, updatedAt: t0, updatedBy: MomentsAccount.localID)
        ownPrivate.ownerAccountID = MomentsAccount.localID
        let mem = Memory(id: "mem-shared", text: "River walk", author: .me, authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, updatedBy: MomentsAccount.localID, mediaItem: ownShared)
        [sharedTrip, privateTrip].forEach(ctx.insert)
        [ownShared, ownPrivate].forEach(ctx.insert)
        ctx.insert(mem)
        try ctx.save()
    }

    @MainActor
    func testFetchedInboxPhotoRequiresCurrentShareBase() async throws {
        let phone = try MomentsPersistence.makeContainer(inMemory: true)
        let mac = try MomentsPersistence.makeContainer(inMemory: true)
        containers += [phone, mac]
        let phoneFiles = SharedPreviewFiles(folder: dir("phone-images"))
        let macFiles = SharedPreviewFiles(folder: dir("mac-images"))
        let id = "share-batch-0"
        let preview = SharedPreview.dailyMomentPreviewKey(momentID: id)
        let bitmap = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try XCTUnwrap(bitmap.makeImage())
        let jpeg = try XCTUnwrap(SharedPreview.render(image, maxPixelSize: 16, stripMetadata: true)).data
        let gate = InboxShareGate()
        let generation = "owner|1700000000|_partner"
        XCTAssertTrue(gate.confirm(generation, revision: gate.invalidate()))
        _ = try phoneFiles.write(jpeg, mediaID: preview)
        try phoneFiles.bindInboxDaily(id, to: generation)
        phone.mainContext.insert(DailyMoment(
            id: id, circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            authorDisplayName: "Me", captureDate: t0, createdAt: t0, updatedAt: t0,
            mediaKind: .photo, originalContentHash: SharedPreview.sha256(jpeg), remarkText: "First share"
        ))
        try phone.mainContext.save()
        let sender = try CloudSyncEngine.makeForTesting(
            container: phone, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: dir("phone"),
                          phonePushOnly: true, isOwner: true, inboxGate: gate)],
            accounts: accounts, previews: phoneFiles, dailyCirclesEnabled: { true }
        )
        await sender.testCompleteFetchPass(forZoneID: sharedZoneID)
        let queued = try await sender.enqueueDailyMoment(id: id, target: .couple)
        XCTAssertTrue(queued)
        let sent = await sender.testBuildOutgoingRecords(for: .shared)
        let post = try XCTUnwrap(sent.saves.first { $0.recordType == "DailyMoment" })
        XCTAssertEqual(post["remarkText"] as? String, "First share")
        XCTAssertNotNil(post["preview"] as? CKAsset)

        let account = try SyncStateStore(folder: dir("mac"))
        let state = SyncStateStore.engineFolder(accountFolder: account.folder, role: .owner)
        let macGate = InboxShareGate()
        XCTAssertTrue(macGate.confirm(generation, revision: macGate.invalidate(), created: t0))
        func receiver(partner: String, since: Date) throws -> CloudSyncEngine {
            try account.saveSettings(.init(partnerAccountID: partner, role: .owner, sharingSince: since))
            return try CloudSyncEngine.makeForTesting(
                container: mac, scope: .privateDatabase,
                zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: state, isOwner: true, inboxGate: macGate)],
                accounts: SyncAccountMap(currentAccountID: "_owner", partnerAccountID: partner),
                previews: macFiles, deviceID: "mac", dailyCirclesEnabled: { true }, scaleEnabled: { true }
            )
        }
        let original = try receiver(partner: "_partner", since: t0)
        await original.testApplyFetched(modifications: [post])
        XCTAssertFalse(macFiles.hasInboxReceipt(id), "Missing server timestamp")
        await original.testSetInboxCreationDate(t0.addingTimeInterval(-1))
        await original.testApplyFetched(modifications: [post])
        XCTAssertFalse(macFiles.hasInboxReceipt(id), "Predates the share")
        macGate.invalidate()
        await original.testSetInboxCreationDate(t0.addingTimeInterval(1))
        await original.testApplyFetched(modifications: [post])
        await original.testCompleteFetchPass(forZoneID: sharedZoneID)
        XCTAssertFalse(macFiles.hasInboxReceipt(id))
        let backend = FakeCloudSyncBackend(initialZones: [sharedZoneID])
        await original.testAttachFakeSyncBackend(backend)
        XCTAssertTrue(macGate.confirm(generation, revision: macGate.invalidate(), created: t0))
        let absent = await original.resumeMacInbox(generation: generation)
        XCTAssertFalse(absent, "A cached base alone cannot establish provenance")
        backend.seedRecord(post)
        let verified = await original.resumeMacInbox(generation: generation)
        XCTAssertTrue(verified)
        await original.testAttachFakeSyncBackend(nil)
        XCTAssertTrue(macFiles.permitsInboxDaily(id, generation: generation))
        XCTAssertEqual(macFiles.data(mediaID: preview), jpeg)
        let row = try XCTUnwrap(mac.mainContext.fetch(FetchDescriptor<DailyMoment>()).first)
        XCTAssertEqual(row.remarkText, "First share")
        row.remarkText = "Edited on Mac"
        row.updatedAt = t0.addingTimeInterval(10)
        try mac.mainContext.save()
        _ = await original.reconcile(sharingScope: .selectedTrips([]), localChanges: .unknown)
        let edits = await original.testBuildOutgoingRecords(for: .shared)
        XCTAssertEqual(edits.saves.first { $0.recordID == post.recordID }?["remarkText"] as? String, "Edited on Mac")
        let reply = DailyReply(id: "reply", dailyMomentID: id, text: "Private reply")
        let like = DailyReaction(dailyMomentID: id)
        mac.mainContext.insert(reply)
        mac.mainContext.insert(like)
        try mac.mainContext.save()
        _ = await original.reconcile(sharingScope: .selectedTrips([]), localChanges: .unknown)
        await original.stop()

        func assertHeld(_ engine: CloudSyncEngine, _ reason: String) async {
            let registrations = await engine.testMirrorPendingRegistrations(for: .shared)
            XCTAssertTrue(registrations.isEmpty, reason)
            let batch = await engine.testEncodeNextBatch(for: .shared)
            XCTAssertTrue(batch.saves.isEmpty, "\(reason) \(batch.saves.map(\.recordType))")
            XCTAssertTrue(batch.deletes.isEmpty, reason)
        }

        // A missed teardown leaves both the merge base and pending edits on disk.
        for partner in ["_replacement", "_partner"] {
            macGate.invalidate()
            let stale = try receiver(partner: partner, since: t0.addingTimeInterval(60))
            await stale.testCompleteFetchPass(forZoneID: sharedZoneID)
            await assertHeld(stale, "unverified restart")
            XCTAssertTrue(macGate.confirm("owner|1700000060|\(partner)", revision: macGate.invalidate()))
            _ = await stale.reconcile(sharingScope: .selectedTrips([]))
            await assertHeld(stale, partner)
            await stale.stop()
        }
        let resumed = try receiver(partner: "_partner", since: t0)
        await resumed.testCompleteFetchPass(forZoneID: sharedZoneID)
        XCTAssertTrue(macGate.confirm(generation, revision: macGate.invalidate(), created: t0))
        _ = await resumed.reconcile(sharingScope: .selectedTrips([]))
        let registered = await resumed.testMirrorPendingRegistrations(for: .shared)
        XCTAssertEqual(registered.count, 3)
        macGate.invalidate()
        await assertHeld(resumed, "verification lost after registration")
        XCTAssertTrue(macGate.confirm(generation, revision: macGate.invalidate(), created: t0))
        let resumedBatch = await resumed.testEncodeNextBatch(for: .shared)
        XCTAssertEqual(Set(resumedBatch.saves.map(\.recordType)), ["DailyMoment", "DailyReply", "DailyReaction"])
        let edited = try XCTUnwrap(resumedBatch.saves.first { $0.recordID == post.recordID })
        XCTAssertEqual(edited["remarkText"] as? String, "Edited on Mac")
        let url = try XCTUnwrap((edited["preview"] as? CKAsset)?.fileURL)
        XCTAssertEqual(try Data(contentsOf: url), jpeg)
        try await resumed.forgetSpaceAndClearSiblingEngineStates(.shared)
        mac.mainContext.insert(DailyMoment(
            id: "ordinary", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            authorDisplayName: "Me", createdAt: t0, updatedAt: t0, remarkText: "Ordinary daily"
        ))
        try mac.mainContext.save()

        // Both replacements reuse the owner's zone name. Neither has this post.
        for partner in ["_replacement", "_partner"] {
            let replacement = try receiver(partner: partner, since: t0.addingTimeInterval(60))
            await replacement.testCompleteFetchPass(forZoneID: sharedZoneID)
            _ = await replacement.reconcile(sharingScope: .selectedTrips([]))
            let outgoing = await replacement.testBuildOutgoingRecords(for: .shared)
            XCTAssertFalse(outgoing.saves.contains { $0.recordID == post.recordID }, partner)
            XCTAssertTrue(outgoing.saves.contains { $0["remarkText"] as? String == "Ordinary daily" })
            let pending = await replacement.testPendingKeys(for: sharedZoneID)
            XCTAssertFalse(pending.saves.contains(SyncRecordKey(.dailyMoment, id)))
            XCTAssertEqual(macFiles.data(mediaID: preview), jpeg)
            let retained = try mac.mainContext.fetch(FetchDescriptor<DailyMoment>()).first { $0.id == id }
            XCTAssertEqual(retained?.remarkText, "Edited on Mac")
            try await replacement.forget(space: .shared)
        }

        // An older build might already have queued the retained row. Check
        // registration and record construction before any scope reconciliation.
        var queue = SyncPendingQueue()
        queue.enqueueSave(SyncRecordKey(.dailyMoment, id))
        queue.enqueueSave(SyncRecordKey(.dailyReply, reply.id))
        queue.enqueueSave(SyncRecordKey(.dailyReaction, like.id))
        try SyncStateStore(folder: state).savePending(queue)
        let restarted = try receiver(partner: "_replacement", since: t0.addingTimeInterval(60))
        await restarted.testCompleteFetchPass(forZoneID: sharedZoneID)
        let restored = await restarted.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(restored.saves.contains(SyncRecordKey(.dailyMoment, id)))
        await assertHeld(restarted, "restored children without a parent base")
    }

    @MainActor
    func testMacInboxVerificationRequiresLiveAccountRecipientAndExactCreationDate() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let account = try SyncStateStore(folder: dir("verification"))
        let controller = SharingController(phonePushOnly: false)
        func configure(_ partner: String, _ date: Date) {
            controller.testConfigureAccountSwitchState(
                container: container, accountID: "_owner", settingsStore: account,
                settings: .init(partnerAccountID: partner, role: .owner, sharingSince: date)
            )
        }
        configure("_partner", t0)
        XCTAssertNil(controller.inboxShareGeneration)
        controller.testInboxLookup = { [t0] in ("_owner", "_partner", t0) }
        await controller.verifyInboxShare()
        let original = try XCTUnwrap(controller.inboxShareGeneration)
        controller.testInboxLookup = { throw CKError(.networkUnavailable) }
        await controller.verifyInboxShare()
        XCTAssertNil(controller.inboxShareGeneration)
        controller.testInboxLookup = { [t0] in ("_other", "_partner", t0) }
        await controller.verifyInboxShare()
        XCTAssertNil(controller.inboxShareGeneration)
        controller.testInboxLookup = { [t0] in ("_owner", "_replacement", t0) }
        await controller.verifyInboxShare()
        XCTAssertNil(controller.inboxShareGeneration)
        configure("_replacement", t0)
        await controller.verifyInboxShare()
        XCTAssertNotEqual(try XCTUnwrap(controller.inboxShareGeneration), original)
        let later = t0.addingTimeInterval(0.25)
        configure("_partner", later)
        XCTAssertNil(controller.inboxShareGeneration)
        controller.testInboxLookup = { [t0] in ("_owner", "_partner", t0) }
        await controller.verifyInboxShare()
        XCTAssertNil(controller.inboxShareGeneration)
        controller.testInboxLookup = { ("_owner", "_partner", later) }
        await controller.verifyInboxShare()
        XCTAssertNotEqual(try XCTUnwrap(controller.inboxShareGeneration), original)
    }

    // MARK: - 1. Flag Off: Zero Circle Registration & Identical Direct-Read Behavior

    @MainActor
    func testDailyCirclesFlagOffRegistersZeroCircleSlotsAndLeavesDirectReadUnchanged() async throws {
        DailyCirclesFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(DailyCirclesFlag.isEnabled(in: defaults))
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let initCircleFolder = dir("flag-off-init-circle")
        let dynamicCircleFolder = dir("flag-off-dynamic-circle")

        // Even if a circle registration is passed at init while the flag is off,
        // it is filtered out and zero circle folders are created on disk.
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("flag-off-shared")),
                .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("flag-off-own"), recordNameKey: ownKey),
                .init(kind: .circle(id: "c-init"), zoneID: circleZoneID("c-init"), stateFolder: initCircleFolder)
            ],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("flag-off-previews")),
            dailyCirclesEnabled: flagProvider
        )

        let initZones = await engine.registeredZoneIDs
        let initCircles = await engine.registeredCircleZoneIDs
        XCTAssertEqual(initZones, [sharedZoneID, ownZoneID])
        XCTAssertTrue(initCircles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: initCircleFolder.path))

        // Dynamic registration while flag is off is a clean no-op with zero side effects.
        let registered = try await engine.registerCircleSlot(
            .init(kind: .circle(id: "c-dyn"), zoneID: circleZoneID("c-dyn"), stateFolder: dynamicCircleFolder)
        )
        XCTAssertFalse(registered)
        let zonesAfter = await engine.registeredZoneIDs
        let circlesAfter = await engine.registeredCircleZoneIDs
        XCTAssertEqual(zonesAfter, [sharedZoneID, ownZoneID])
        XCTAssertTrue(circlesAfter.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dynamicCircleFolder.path))

        // Direct read with flag off: sequential, zero batch sleeps, zero retry-after sleeps.
        let readCalls = OSAllocatedUnfairLock<[(CKRecordZone.ID, Int)]>(initialState: [])
        let sleeps = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        await engine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 1, interBatchDelay: 1.0, defaultRetryAfter: 5, maxRetriesPerZone: 2, maxSingleBackoff: 60),
            now: { [t0] in t0 },
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } },
            handler: { zoneID, attempt in
                readCalls.withLock { $0.append((zoneID, attempt)) }
                return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 2.0])
            }
        )
        let report = await engine.readZoneDirectly()
        XCTAssertEqual(report, ZoneDirectRead.BatchRunReport())
        XCTAssertEqual(readCalls.withLock { $0.map(\.0) }, [sharedZoneID, ownZoneID])
        XCTAssertEqual(readCalls.withLock { $0.map(\.1) }, [0, 0])
        XCTAssertTrue(sleeps.withLock { $0.isEmpty }, "flag-off direct read must never sleep or retry")
    }

    // MARK: - 2. Flag On: Register 3 Circles, Unregister 1, Fixed Slots Untouched

    @MainActor
    func testRegisterThreeOwnedCirclesAndUnregisterOneLeavesSharedOwnAndOwnPreviewsUntouched() async throws {
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        try seedLibrary(in: container)

        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("iso-shared")),
                .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("iso-own"), recordNameKey: ownKey)
            ],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("iso-previews")),
            dailyCirclesEnabled: flagProvider
        )

        // Populate base records + archived systemFields on shared and own.
        let initialReconcile = await engine.reconcile(sharingScope: .selectedTrips(["t-shared"]))
        _ = await engine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)
        _ = await engine.testSendAndConfirmNextBatch(forZoneID: ownZoneID, now: t0)

        // Create fresh pending changes on both shared and own, plus a fetch trouble on shared.
        let extraSharedTrip = Trip(id: "t-pending-shared", name: "Pending Shared", updatedAt: t0.addingTimeInterval(60), updatedBy: MomentsAccount.localID)
        let extraPrivateTrip = Trip(id: "t-pending-own", name: "Pending Own", updatedAt: t0.addingTimeInterval(60), updatedBy: MomentsAccount.localID)
        container.mainContext.insert(extraSharedTrip)
        container.mainContext.insert(extraPrivateTrip)
        try container.mainContext.save()
        _ = await engine.reconcile(
            sharingScope: .selectedTrips(["t-shared", "t-pending-shared"]),
            localChanges: SyncLocalChanges(saved: [extraSharedTrip.persistentModelID, extraPrivateTrip.persistentModelID])
        )
        await engine.testSeedFetchTrouble(.offline, in: .shared)

        // Capture exact fixed-slot baselines before any circle mutations.
        let sharedStatusBefore = await engine.status(for: sharedZoneID)
        let ownStatusBefore = await engine.status(for: ownZoneID)
        let sharedPendingBefore = await engine.testPendingKeys(for: sharedZoneID)
        let ownPendingBefore = await engine.testPendingKeys(for: ownZoneID)
        let sharedKeysBefore = await engine.currentZoneKeys(zoneID: sharedZoneID)
        let ownKeysBefore = await engine.currentZoneKeys(zoneID: ownZoneID)
        let sharedTripSysBeforeData = await engine.testBaseSystemFields(for: SyncRecordKey(.trip, "t-shared"), in: sharedZoneID)
        let ownTripSysBeforeData = await engine.testBaseSystemFields(for: SyncRecordKey(.trip, "t-private"), in: ownZoneID)
        let sharedTripSysBefore = try XCTUnwrap(sharedTripSysBeforeData)
        let ownTripSysBefore = try XCTUnwrap(ownTripSysBeforeData)
        XCTAssertEqual(sharedPendingBefore.saves, [SyncRecordKey(.trip, "t-pending-shared")])
        XCTAssertTrue(ownPendingBefore.saves.contains(SyncRecordKey(.trip, "t-pending-own")))
        XCTAssertEqual(sharedStatusBefore.trouble, .offline)
        let excludedBefore = await engine.excludedZoneIDs
        XCTAssertEqual(excludedBefore, [ownPreviewsZoneID])

        // Register 3 owned circle slots dynamically.
        let c1 = circleZoneID("circle-1")
        let c2 = circleZoneID("circle-2")
        let c3 = circleZoneID("circle-3")
        let c2Folder = dir("iso-c2")
        let reg1 = try await engine.registerCircleSlot(.init(kind: .circle(id: "circle-1"), zoneID: c1, stateFolder: dir("iso-c1")))
        let reg2 = try await engine.registerCircleSlot(.init(kind: .circle(id: "circle-2"), zoneID: c2, stateFolder: c2Folder))
        let reg3 = try await engine.registerCircleSlot(.init(kind: .circle(id: "circle-3"), zoneID: c3, stateFolder: dir("iso-c3")))
        XCTAssertTrue(reg1)
        XCTAssertTrue(reg2)
        XCTAssertTrue(reg3)
        // Idempotent duplicate registration returns false without touching anything.
        let reg2Again = try await engine.registerCircleSlot(.init(kind: .circle(id: "circle-2"), zoneID: c2, stateFolder: c2Folder))
        XCTAssertFalse(reg2Again)

        // Non-circle and excluded zones are rejected by registerCircleSlot.
        do {
            _ = try await engine.registerCircleSlot(.init(kind: .ownPreviews, zoneID: ownPreviewsZoneID, stateFolder: dir("iso-bad-prev")))
            XCTFail("expected previewZoneNotAllowedInSyncEngine")
        } catch let error as CloudSyncEngineError {
            XCTAssertEqual(error, .previewZoneNotAllowedInSyncEngine)
        }
        do {
            _ = try await engine.registerCircleSlot(.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("iso-bad-shared")))
            XCTFail("expected invalidCircleZoneName")
        } catch let error as CloudSyncEngineError {
            XCTAssertEqual(error, .invalidCircleZoneName(sharedZoneID.zoneName))
        }

        let circles3 = await engine.registeredCircleZoneIDs
        XCTAssertEqual(circles3, [c1, c2, c3])

        // Fetch one daily moment into each of the 3 circles.
        await engine.testApplyFetched(modifications: [
            try makeCircleDailyCK(id: "dm-c1", author: "_friend1", remark: "Circle 1", zoneID: c1),
            try makeCircleDailyCK(id: "dm-c2", author: "_friend2", remark: "Circle 2", zoneID: c2),
            try makeCircleDailyCK(id: "dm-c3", author: "_friend3", remark: "Circle 3", zoneID: c3)
        ])
        let c1Keys = await engine.currentZoneKeys(zoneID: c1)
        let c2Keys = await engine.currentZoneKeys(zoneID: c2)
        let c3Keys = await engine.currentZoneKeys(zoneID: c3)
        XCTAssertEqual(c1Keys, [SyncRecordKey(.dailyMoment, "dm-c1")])
        XCTAssertEqual(c2Keys, [SyncRecordKey(.dailyMoment, "dm-c2")])
        XCTAssertEqual(c3Keys, [SyncRecordKey(.dailyMoment, "dm-c3")])

        // Unregister 1 circle (circle-2) with forgetState: true; fixed slots cannot be unregistered.
        let unregShared = try await engine.unregisterCircleSlot(zoneID: sharedZoneID, forgetState: true)
        let unregOwn = try await engine.unregisterCircleSlot(zoneID: ownZoneID, forgetState: true)
        let unregPreviews = try await engine.unregisterCircleSlot(zoneID: ownPreviewsZoneID, forgetState: true)
        let unregC2 = try await engine.unregisterCircleSlot(circleID: "circle-2", forgetState: true)
        let unregC2Again = try await engine.unregisterCircleSlot(circleID: "circle-2", forgetState: true)
        XCTAssertFalse(unregShared)
        XCTAssertFalse(unregOwn)
        XCTAssertFalse(unregPreviews)
        XCTAssertTrue(unregC2)
        XCTAssertFalse(unregC2Again)

        let circlesAfter = await engine.registeredCircleZoneIDs
        XCTAssertEqual(circlesAfter, [c1, c3])
        let c1KeysAfter = await engine.currentZoneKeys(zoneID: c1)
        let c3KeysAfter = await engine.currentZoneKeys(zoneID: c3)
        XCTAssertEqual(c1KeysAfter, [SyncRecordKey(.dailyMoment, "dm-c1")])
        XCTAssertEqual(c3KeysAfter, [SyncRecordKey(.dailyMoment, "dm-c3")])
        let c2KindAfter = await engine.slotKind(for: c2)
        XCTAssertNil(c2KindAfter)

        // Assert moments-shared, moments-own, and moments-own-previews are completely unchanged.
        let sharedStatusAfter = await engine.status(for: sharedZoneID)
        let ownStatusAfter = await engine.status(for: ownZoneID)
        let sharedPendingAfter = await engine.testPendingKeys(for: sharedZoneID)
        let ownPendingAfter = await engine.testPendingKeys(for: ownZoneID)
        let sharedKeysAfter = await engine.currentZoneKeys(zoneID: sharedZoneID)
        let ownKeysAfter = await engine.currentZoneKeys(zoneID: ownZoneID)
        let sharedTripSysAfter = await engine.testBaseSystemFields(for: SyncRecordKey(.trip, "t-shared"), in: sharedZoneID)
        let ownTripSysAfter = await engine.testBaseSystemFields(for: SyncRecordKey(.trip, "t-private"), in: ownZoneID)

        XCTAssertEqual(sharedStatusAfter, sharedStatusBefore)
        XCTAssertEqual(ownStatusAfter, ownStatusBefore)
        XCTAssertEqual(sharedPendingAfter.saves, sharedPendingBefore.saves)
        XCTAssertEqual(sharedPendingAfter.deletes, sharedPendingBefore.deletes)
        XCTAssertEqual(ownPendingAfter.saves, ownPendingBefore.saves)
        XCTAssertEqual(ownPendingAfter.deletes, ownPendingBefore.deletes)
        XCTAssertEqual(sharedKeysAfter, sharedKeysBefore)
        XCTAssertEqual(ownKeysAfter, ownKeysBefore)
        XCTAssertEqual(sharedTripSysAfter, sharedTripSysBefore)
        XCTAssertEqual(ownTripSysAfter, ownTripSysBefore)
        let excludedAfter = await engine.excludedZoneIDs
        XCTAssertEqual(excludedAfter, [ownPreviewsZoneID])
        let fetchScope = CloudSyncEngine.fetchChangesScope(requested: .all, excludedZoneIDs: excludedAfter)
        if case .allExcluding(let excluded) = fetchScope {
            XCTAssertEqual(Set(excluded), [ownPreviewsZoneID])
        } else {
            XCTFail("expected own-previews to remain excluded")
        }
        let afterReconcile = await engine.reconcile(sharingScope: .selectedTrips(["t-shared", "t-pending-shared"]))
        XCTAssertEqual(afterReconcile.desiredOwnMediaIDs, initialReconcile.desiredOwnMediaIDs)
    }

    @MainActor
    func testInvitedCirclesOnSharedDatabaseRegisterUnregisterAndLogNoOwnerInfo() async throws {
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let partnerAccounts = SyncAccountMap(currentAccountID: "_partner", partnerAccountID: "_owner")
        let partnerSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_owner")
        let secretOwnerA = "_secret-owner-alpha-991"
        let secretOwnerB = "_secret-owner-beta-992"
        let invitedA = circleZoneID("inv-a", ownerName: secretOwnerA)
        let invitedB = circleZoneID("inv-b", ownerName: secretOwnerB)

        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: partnerSharedZone, stateFolder: dir("inv-shared"))],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: dir("inv-previews")),
            dailyCirclesEnabled: flagProvider
        )

        await engine.testApplyFetched(modifications: [try makeSharedTripCK(id: "t-couple", name: "Couple", zoneID: partnerSharedZone)])
        let coupleSysBeforeData = await engine.testBaseSystemFields(for: SyncRecordKey(.trip, "t-couple"), in: partnerSharedZone)
        let coupleSysBefore = try XCTUnwrap(coupleSysBeforeData)
        let coupleKeysBefore = await engine.currentZoneKeys(zoneID: partnerSharedZone)

        let regA = try await engine.registerCircleSlot(.init(kind: .circle(id: "inv-a"), zoneID: invitedA, stateFolder: dir("inv-ca")))
        let regB = try await engine.registerCircleSlot(.init(kind: .circle(id: "inv-b"), zoneID: invitedB, stateFolder: dir("inv-cb")))
        XCTAssertTrue(regA)
        XCTAssertTrue(regB)
        let registered = await engine.registeredCircleZoneIDs
        XCTAssertEqual(registered, [invitedA, invitedB])

        await engine.testApplyFetched(modifications: [
            try makeCircleDailyCK(id: "dm-inv-a", author: secretOwnerA, remark: "Hi A", zoneID: invitedA),
            try makeCircleDailyCK(id: "dm-inv-b", author: secretOwnerB, remark: "Hi B", zoneID: invitedB)
        ])

        let unregA = try await engine.unregisterCircleSlot(zoneID: invitedA, forgetState: true)
        XCTAssertTrue(unregA)
        let remaining = await engine.registeredCircleZoneIDs
        XCTAssertEqual(remaining, [invitedB])
        let coupleKeysAfter = await engine.currentZoneKeys(zoneID: partnerSharedZone)
        let coupleSysAfter = await engine.testBaseSystemFields(for: SyncRecordKey(.trip, "t-couple"), in: partnerSharedZone)
        XCTAssertEqual(coupleKeysAfter, coupleKeysBefore)
        XCTAssertEqual(coupleSysAfter, coupleSysBefore)

        // Diagnostics journal must never contain ownerName or account identifiers.
        let recentLines = MomentsLog.journal.recent.map(\.codeLine).joined(separator: "\n")
        XCTAssertFalse(recentLines.contains(secretOwnerA))
        XCTAssertFalse(recentLines.contains(secretOwnerB))

        // Circle-only shared engine: unregistering the last circle must not crash status lookup.
        let circleOnlyContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(circleOnlyContainer)
        let onlyEngine = try CloudSyncEngine.makeForTesting(
            container: circleOnlyContainer,
            scope: .sharedDatabase,
            zones: [.init(kind: .circle(id: "solo"), zoneID: circleZoneID("solo", ownerName: secretOwnerA), stateFolder: dir("solo-c"))],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: dir("solo-p")),
            dailyCirclesEnabled: flagProvider
        )
        let unregSolo = try await onlyEngine.unregisterCircleSlot(circleID: "solo", forgetState: true)
        XCTAssertTrue(unregSolo)
        let emptyStatus = await onlyEngine.status
        XCTAssertEqual(emptyStatus, CloudSyncEngine.Status())
    }

    // MARK: - 3. Circle Zone Deletion (`zoneNotFound`) Must Not Affect Partner Share

    @MainActor
    func testRegisteredCircleZoneNotFoundViaSendAndDirectReadDoesNotEndPartnerShare() async throws {
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let partnerAccounts = SyncAccountMap(currentAccountID: "_partner", partnerAccountID: "_owner")
        let partnerSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_owner")
        let friendCircle1 = circleZoneID("gone-1", ownerName: "_friend1")
        let friendCircle2 = circleZoneID("live-2", ownerName: "_friend2")

        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: partnerSharedZone, stateFolder: dir("znf-shared"))],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: dir("znf-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let shareEndedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        await engine.setShareEndedHandler { shareEndedCount.withLock { $0 += 1 } }

        await engine.testApplyFetched(modifications: [try makeSharedTripCK(id: "t-couple-safe", name: "Safe", zoneID: partnerSharedZone)])
        let keysBefore = await engine.currentZoneKeys(zoneID: partnerSharedZone)
        let sysBeforeData = await engine.testBaseSystemFields(for: SyncRecordKey(.trip, "t-couple-safe"), in: partnerSharedZone)
        let sysBefore = try XCTUnwrap(sysBeforeData)

        let regGone = try await engine.registerCircleSlot(.init(kind: .circle(id: "gone-1"), zoneID: friendCircle1, stateFolder: dir("znf-c1")))
        let regLive = try await engine.registerCircleSlot(.init(kind: .circle(id: "live-2"), zoneID: friendCircle2, stateFolder: dir("znf-c2")))
        XCTAssertTrue(regGone)
        XCTAssertTrue(regLive)

        // 1. Send-path handleZoneNotFound on dynamically registered circle does not end partner share.
        await engine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: friendCircle1)
        await engine.testSimulateZoneNotFound(.userDeletedZone, forZoneID: friendCircle1)
        XCTAssertEqual(shareEndedCount.withLock { $0 }, 0)

        // 2. Direct-read zoneNotFound on dynamically registered circle does not end partner share,
        //    and subsequent circle still gets read.
        let readZones = OSAllocatedUnfairLock<[CKRecordZone.ID]>(initialState: [])
        await engine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 60),
            now: { [t0] in t0 },
            sleep: { _ in },
            handler: { zoneID, _ in
                readZones.withLock { $0.append(zoneID) }
                return zoneID == friendCircle1 ? CKError(.zoneNotFound) : nil
            }
        )
        _ = await engine.readZoneDirectly()
        XCTAssertEqual(readZones.withLock { $0 }, [partnerSharedZone, friendCircle1, friendCircle2])
        XCTAssertEqual(shareEndedCount.withLock { $0 }, 0)
        let keysAfterCircleGone = await engine.currentZoneKeys(zoneID: partnerSharedZone)
        let sysAfterCircleGone = await engine.testBaseSystemFields(for: SyncRecordKey(.trip, "t-couple-safe"), in: partnerSharedZone)
        XCTAssertEqual(keysAfterCircleGone, keysBefore)
        XCTAssertEqual(sysAfterCircleGone, sysBefore)

        // 3. Control: partnerShared itself hitting zoneNotFound still ends the couple share.
        await engine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: partnerSharedZone)
        XCTAssertEqual(shareEndedCount.withLock { $0 }, 1)
    }

    // MARK: - 4. ZoneDirectRead Batching, Throttling & Rate-Limit Backoff

    func testZoneDirectReadBatchesAndInterBatchDelaysAndFlagOffParity() async {
        let zones = (1...7).map { circleZoneID("b-\($0)") }

        // Flag OFF: single pass, 0 inter-batch sleeps, 0 retries on rate limit.
        var offSleeps: [TimeInterval] = []
        var offFailures: [CKRecordZone.ID] = []
        let offReport = await ZoneDirectRead.runBatched(
            zoneIDs: zones,
            dailyCirclesEnabled: false,
            policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 2, maxSingleBackoff: 60),
            sleep: { offSleeps.append($0) },
            readZone: { zoneID, _ in
                zoneID == zones[1] ? CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 3.0]) : nil
            },
            onFinalFailure: { zoneID, _ in offFailures.append(zoneID) }
        )
        XCTAssertEqual(offReport.batchesRun, 1)
        XCTAssertEqual(offReport.batches, [zones])
        XCTAssertTrue(offSleeps.isEmpty)
        XCTAssertTrue(offReport.interBatchSleeps.isEmpty)
        XCTAssertTrue(offReport.backoffSleeps.isEmpty)
        XCTAssertEqual(offFailures, [zones[1]])

        // Flag ON: 7 zones with maxZonesPerBatch=3 -> [3, 3, 1] and 2 inter-batch sleeps of 0.5s.
        var onSleeps: [TimeInterval] = []
        let onReport = await ZoneDirectRead.runBatched(
            zoneIDs: zones,
            dailyCirclesEnabled: true,
            policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 2, maxSingleBackoff: 60),
            sleep: { onSleeps.append($0) },
            readZone: { _, _ in nil }
        )
        XCTAssertEqual(onReport.batchesRun, 3)
        XCTAssertEqual(onReport.batches, [Array(zones[0..<3]), Array(zones[3..<6]), [zones[6]]])
        XCTAssertEqual(onReport.interBatchSleeps, [0.5, 0.5])
        XCTAssertEqual(onSleeps, [0.5, 0.5])
        XCTAssertTrue(onReport.backoffSleeps.isEmpty)
        XCTAssertFalse(onReport.stoppedEarlyForRateLimit)
    }

    func testZoneDirectReadBacksOffOnRequestRateLimitedZoneBusyAndPartialFailure() async {
        let z1 = circleZoneID("rl-1")
        let z2 = circleZoneID("rl-2")
        let z3 = circleZoneID("rl-3")
        let z4 = circleZoneID("rl-4")

        // Verify throttleKind unwrapping for direct & partialFailure errors.
        let partialRateLimit = CKError(
            .partialFailure,
            userInfo: [CKPartialErrorsByItemIDKey: [z1: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 4.5])]]
        )
        XCTAssertEqual(ZoneDirectRead.throttleKind(of: partialRateLimit), .requestRateLimited(retryAfter: 4.5))
        let partialBusy = CKError(
            .partialFailure,
            userInfo: [CKPartialErrorsByItemIDKey: [z2: CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 1.5])]]
        )
        XCTAssertEqual(ZoneDirectRead.throttleKind(of: partialBusy), .zoneBusy(retryAfter: 1.5))
        XCTAssertNil(ZoneDirectRead.throttleKind(of: CKError(.zoneNotFound)))

        // 1. Recoverable requestRateLimited (with retryAfter) + zoneBusy (with and without retryAfter).
        //    z2 fails once with requestRateLimited(2.5), succeeds on retry 1.
        //    z3 fails twice with zoneBusy(no retryAfter -> fallback 5.0), exhausts retries (maxRetriesPerZone=1),
        //    reports final failure for z3 ONLY, and z4 still runs!
        var sleeps: [TimeInterval] = []
        var attempts: [CKRecordZone.ID: Int] = [:]
        var finalFailures: [CKRecordZone.ID] = []
        let report = await ZoneDirectRead.runBatched(
            zoneIDs: [z1, z2, z3, z4],
            dailyCirclesEnabled: true,
            policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.25, defaultRetryAfter: 5.0, maxRetriesPerZone: 1, maxSingleBackoff: 60),
            sleep: { sleeps.append($0) },
            readZone: { zoneID, attempt in
                attempts[zoneID, default: 0] += 1
                if zoneID == z2 && attempt == 0 {
                    return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 2.5])
                }
                if zoneID == z3 {
                    return CKError(.zoneBusy) // omits retryAfter -> fallback 5.0
                }
                return nil
            },
            onFinalFailure: { zoneID, _ in finalFailures.append(zoneID) }
        )
        XCTAssertEqual(report.batchesRun, 2)
        XCTAssertEqual(report.batches, [[z1, z2], [z3, z4]])
        XCTAssertEqual(attempts[z1], 1)
        XCTAssertEqual(attempts[z2], 2)
        XCTAssertEqual(attempts[z3], 2)
        XCTAssertEqual(attempts[z4], 1)
        XCTAssertEqual(report.backoffSleeps, [2.5, 5.0])
        XCTAssertEqual(report.interBatchSleeps, [0.25])
        XCTAssertEqual(sleeps, [2.5, 0.25, 5.0])
        XCTAssertEqual(finalFailures, [z3])
        XCTAssertFalse(report.stoppedEarlyForRateLimit)

        // 2. Unrecovered requestRateLimited stops remaining zones immediately.
        var abortAttempts: [CKRecordZone.ID] = []
        var abortFailures: [CKRecordZone.ID] = []
        let abortReport = await ZoneDirectRead.runBatched(
            zoneIDs: [z1, z2, z3, z4],
            dailyCirclesEnabled: true,
            policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5.0, maxRetriesPerZone: 1, maxSingleBackoff: 30),
            sleep: { _ in },
            readZone: { zoneID, _ in
                abortAttempts.append(zoneID)
                if zoneID == z2 {
                    // retryAfter=120 exceeds maxSingleBackoff=30 -> stop immediately without sleeping 120s.
                    return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0])
                }
                return nil
            },
            onFinalFailure: { zoneID, _ in abortFailures.append(zoneID) }
        )
        XCTAssertTrue(abortReport.stoppedEarlyForRateLimit)
        XCTAssertEqual(abortReport.rateLimitWaitSeconds, 120.0)
        XCTAssertTrue(abortReport.backoffSleeps.isEmpty)
        XCTAssertEqual(abortAttempts, [z1, z2])
        XCTAssertEqual(abortFailures, [z2])
    }

    @MainActor
    func testEngineReadZoneDirectlyEnforcesBatchesAndSharedRateLimitGateAcrossPasses() async throws {
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("eng-dr-shared")),
                .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("eng-dr-own"), recordNameKey: ownKey)
            ],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("eng-dr-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let c1 = circleZoneID("dr-1")
        let c2 = circleZoneID("dr-2")
        let c3 = circleZoneID("dr-3")
        let regDR1 = try await engine.registerCircleSlot(.init(kind: .circle(id: "dr-1"), zoneID: c1, stateFolder: dir("eng-dr-c1")))
        let regDR2 = try await engine.registerCircleSlot(.init(kind: .circle(id: "dr-2"), zoneID: c2, stateFolder: dir("eng-dr-c2")))
        let regDR3 = try await engine.registerCircleSlot(.init(kind: .circle(id: "dr-3"), zoneID: c3, stateFolder: dir("eng-dr-c3")))
        XCTAssertTrue(regDR1)
        XCTAssertTrue(regDR2)
        XCTAssertTrue(regDR3)

        let clock = OSAllocatedUnfairLock<Date>(initialState: t0)
        let sleeps = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let calls = OSAllocatedUnfairLock<[(CKRecordZone.ID, Int)]>(initialState: [])
        let shouldRateLimitC1 = OSAllocatedUnfairLock<Bool>(initialState: true)

        await engine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 30),
            now: { clock.withLock { $0 } },
            sleep: { seconds in
                sleeps.withLock { $0.append(seconds) }
                clock.withLock { $0 = $0.addingTimeInterval(seconds) }
            },
            handler: { zoneID, attempt in
                calls.withLock { $0.append((zoneID, attempt)) }
                if zoneID == c1 && shouldRateLimitC1.withLock({ $0 }) {
                    return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 45.0])
                }
                return nil
            }
        )

        // Pass 1: [shared, own] succeed in batch 1, inter-batch sleep 0.5s, batch 2 hits c1 rate limit (45s > 30s cap)
        // -> stops early before reading c2/c3 and arms shared gate for 45s.
        let report1 = await engine.readZoneDirectly()
        XCTAssertEqual(report1.batchesRun, 2)
        XCTAssertEqual(report1.batches, [[sharedZoneID, ownZoneID], [c1]])
        XCTAssertEqual(report1.interBatchSleeps, [0.5])
        XCTAssertTrue(report1.stoppedEarlyForRateLimit)
        XCTAssertEqual(report1.rateLimitWaitSeconds, 45.0)
        XCTAssertEqual(sleeps.withLock { $0 }, [0.5])

        // Pass 2 (20s later, still inside 45s shared rate-limit backoff): skipped completely!
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        let callsBeforePass2 = calls.withLock { $0.count }
        let report2 = await engine.readZoneDirectly()
        XCTAssertEqual(report2.batchesRun, 0)
        XCTAssertEqual(calls.withLock { $0.count }, callsBeforePass2)

        // Pass 3 (30s later -> 50s total since rate limit): shared gate released, all 5 zones read in 3 batches [2, 2, 1].
        shouldRateLimitC1.withLock { $0 = false }
        clock.withLock { $0 = $0.addingTimeInterval(30) }
        sleeps.withLock { $0.removeAll() }
        let report3 = await engine.readZoneDirectly()
        XCTAssertEqual(report3.batchesRun, 3)
        XCTAssertEqual(report3.batches, [[sharedZoneID, ownZoneID], [c1, c2], [c3]])
        XCTAssertEqual(report3.interBatchSleeps, [0.5, 0.5])
        XCTAssertFalse(report3.stoppedEarlyForRateLimit)
    }

    // MARK: - 5. Review Group A Regressions: Overlapping Fetch & Lifecycle Concurrency

    @MainActor
    func testDirectReadErrorsNotSwallowedWhenEngineFetchingOverlapsFlagOffAndFlagOn() async throws {
        let partnerAccounts = SyncAccountMap(currentAccountID: "_partner", partnerAccountID: "_owner")
        let partnerSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_owner")

        // 1. Flag OFF (kill switch): overlapping engineFetching during direct read must NOT swallow partnerShared zoneGone.
        DailyCirclesFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(DailyCirclesFlag.isEnabled(in: defaults))
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }
        let offContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(offContainer)
        let offEngine = try CloudSyncEngine.makeForTesting(
            container: offContainer,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: partnerSharedZone, stateFolder: dir("ov-off-shared"))],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: dir("ov-off-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let offEnded = OSAllocatedUnfairLock<Int>(initialState: 0)
        await offEngine.setShareEndedHandler { offEnded.withLock { $0 += 1 } }
        await offEngine.testConfigureDirectRead(
            now: { [t0] in t0 },
            sleep: { _ in },
            handler: { [weak offEngine] _, _ in
                await offEngine?.testSetEngineFetching(true)
                return CKError(.zoneNotFound)
            }
        )
        _ = await offEngine.readZoneDirectly()
        XCTAssertEqual(offEnded.withLock { $0 }, 1, "flag-off directReadFailed must still call shareEnded when engineFetching overlaps")

        // 2. Flag ON: overlapping engineFetching must not swallow tokenExpired or partnerShared zoneGone,
        //    while circle zoneGone still never ends the couple share.
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let onContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(onContainer)
        let onEngine = try CloudSyncEngine.makeForTesting(
            container: onContainer,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: partnerSharedZone, stateFolder: dir("ov-on-shared"))],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: dir("ov-on-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let onEnded = OSAllocatedUnfairLock<Int>(initialState: 0)
        await onEngine.setShareEndedHandler { onEnded.withLock { $0 += 1 } }
        let friendCircle = circleZoneID("ov-circle", ownerName: "_friend1")
        let regCircle = try await onEngine.registerCircleSlot(
            .init(kind: .circle(id: "ov-circle"), zoneID: friendCircle, stateFolder: dir("ov-on-circle"))
        )
        XCTAssertTrue(regCircle)

        let clock = OSAllocatedUnfairLock<Date>(initialState: t0)
        // 2a. partnerShared gets tokenExpired while engineFetching turns true mid-RPC -> tokenExpired is NOT swallowed.
        await onEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 3, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 60),
            now: { clock.withLock { $0 } },
            sleep: { _ in },
            handler: { [weak onEngine] zoneID, _ in
                if zoneID == partnerSharedZone {
                    await onEngine?.testSetEngineFetching(true)
                    return CKError(.changeTokenExpired)
                }
                return nil
            }
        )
        _ = await onEngine.readZoneDirectly()
        let tokenExpired = await onEngine.testIsDirectReadTokenExpired(forZoneID: partnerSharedZone)
        XCTAssertTrue(tokenExpired, "handleBatchedDirectReadFailure must not swallow tokenExpired when engineFetching overlaps")
        XCTAssertEqual(onEnded.withLock { $0 }, 0)

        // 2b. Reset engineFetching, advance past 15s gap; circle zoneGone while engineFetching overlaps does NOT end partner share.
        await onEngine.testSetEngineFetching(false)
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        await onEngine.testConfigureDirectRead(
            now: { clock.withLock { $0 } },
            sleep: { _ in },
            handler: { [weak onEngine] zoneID, _ in
                if zoneID == friendCircle {
                    await onEngine?.testSetEngineFetching(true)
                    return CKError(.zoneNotFound)
                }
                return nil
            }
        )
        _ = await onEngine.readZoneDirectly()
        XCTAssertEqual(onEnded.withLock { $0 }, 0, "circle zoneGone during overlapping fetch must never end partner share")

        // 2c. Reset engineFetching, advance past 15s gap; partnerShared zoneGone while engineFetching overlaps STILL ends partner share.
        await onEngine.testSetEngineFetching(false)
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        await onEngine.testConfigureDirectRead(
            now: { clock.withLock { $0 } },
            sleep: { _ in },
            handler: { [weak onEngine] zoneID, _ in
                if zoneID == partnerSharedZone {
                    await onEngine?.testSetEngineFetching(true)
                    return CKError(.zoneNotFound)
                }
                return nil
            }
        )
        _ = await onEngine.readZoneDirectly()
        XCTAssertEqual(onEnded.withLock { $0 }, 1, "flag-on partnerShared zoneGone must still call shareEnded when engineFetching overlaps")
    }

    @MainActor
    func testBatchedDirectReadDropsStaleErrorsAcrossUnregisterReregisterAndEngineRestart() async throws {
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }

        // 1. Unregister mid-RPC & unregister+re-register same zoneID mid-RPC:
        //    stale slot errors never sleep, never contaminate the new slot, and never block sibling circles.
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("conc-shared"))],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("conc-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let c1 = circleZoneID("conc-1")
        let c2 = circleZoneID("conc-2")
        let c3 = circleZoneID("conc-3")
        let c2FolderNew = dir("conc-c2-new")
        let c3FolderNew = dir("conc-c3-new")
        let r1 = try await engine.registerCircleSlot(.init(kind: .circle(id: "conc-1"), zoneID: c1, stateFolder: dir("conc-c1")))
        let r2 = try await engine.registerCircleSlot(.init(kind: .circle(id: "conc-2"), zoneID: c2, stateFolder: dir("conc-c2")))
        let r3 = try await engine.registerCircleSlot(.init(kind: .circle(id: "conc-3"), zoneID: c3, stateFolder: dir("conc-c3")))
        XCTAssertTrue(r1 && r2 && r3)

        let sleeps = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let c3Attempts = OSAllocatedUnfairLock<[Int]>(initialState: [])
        await engine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 5, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 2, maxSingleBackoff: 30),
            now: { [t0] in t0 },
            sleep: { [weak engine] seconds in
                sleeps.withLock { $0.append(seconds) }
                // During c3's retry backoff sleep, unregister and re-register c3 as a brand-new slot.
                _ = try? await engine?.unregisterCircleSlot(zoneID: c3, forgetState: true)
                _ = try? await engine?.registerCircleSlot(.init(kind: .circle(id: "conc-3"), zoneID: c3, stateFolder: c3FolderNew))
            },
            handler: { [weak engine] zoneID, attempt in
                if zoneID == c1 {
                    // Unregister c1 mid-RPC, then return zoneBusy -> must be dropped without sleeping.
                    _ = try? await engine?.unregisterCircleSlot(zoneID: c1, forgetState: true)
                    return CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 10.0])
                }
                if zoneID == c2 {
                    // Unregister and immediately re-register c2 mid-RPC, then return tokenExpired -> must not taint new c2.
                    _ = try? await engine?.unregisterCircleSlot(zoneID: c2, forgetState: true)
                    _ = try? await engine?.registerCircleSlot(.init(kind: .circle(id: "conc-2"), zoneID: c2, stateFolder: c2FolderNew))
                    return CKError(.changeTokenExpired)
                }
                if zoneID == c3 {
                    c3Attempts.withLock { $0.append(attempt) }
                    return CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 1.0])
                }
                return nil
            }
        )

        let report = await engine.readZoneDirectly()
        XCTAssertFalse(report.stoppedEarlyForRateLimit)
        XCTAssertEqual(report.batches, [[sharedZoneID, c1, c2, c3]])
        // Only c3's single 1.0s backoff sleep happened; c1's stale 10s zoneBusy never slept.
        XCTAssertEqual(sleeps.withLock { $0 }, [1.0])
        // c3 attempt 1 was skipped because the slot instance changed during the sleep.
        XCTAssertEqual(c3Attempts.withLock { $0 }, [0])
        let newC2Expired = await engine.testIsDirectReadTokenExpired(forZoneID: c2)
        let newC2Ready = await engine.testIsDirectReadGateReady(forZoneID: c2, now: t0)
        XCTAssertFalse(newC2Expired, "stale slot's tokenExpired must never contaminate re-registered slot")
        XCTAssertTrue(newC2Ready, "brand-new re-registered slot gate must remain ready")
        let newC3Ready = await engine.testIsDirectReadGateReady(forZoneID: c3, now: t0)
        XCTAssertTrue(newC3Ready, "re-registered c3 must not inherit stale slot's retry or backoff gate")

        // 2. Engine restart (stop + start) mid-pass: stops subsequent batches and never poisons new engine's shared gate.
        let restartContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(restartContainer)
        let restartEngine = try CloudSyncEngine.makeForTesting(
            container: restartContainer,
            scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("rst-shared")),
                .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("rst-own"), recordNameKey: ownKey)
            ],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("rst-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let rc1 = circleZoneID("rst-1")
        let rc2 = circleZoneID("rst-2")
        let rr1 = try await restartEngine.registerCircleSlot(.init(kind: .circle(id: "rst-1"), zoneID: rc1, stateFolder: dir("rst-c1")))
        let rr2 = try await restartEngine.registerCircleSlot(.init(kind: .circle(id: "rst-2"), zoneID: rc2, stateFolder: dir("rst-c2")))
        XCTAssertTrue(rr1 && rr2)

        let restartCalls = OSAllocatedUnfairLock<[CKRecordZone.ID]>(initialState: [])
        let shouldRestartInFlight = OSAllocatedUnfairLock<Bool>(initialState: true)
        let clock = OSAllocatedUnfairLock<Date>(initialState: t0)

        await restartEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 30),
            now: { clock.withLock { $0 } },
            sleep: { _ in },
            handler: { [weak restartEngine, ownZoneID = self.ownZoneID] zoneID, _ in
                restartCalls.withLock { $0.append(zoneID) }
                if zoneID == ownZoneID && shouldRestartInFlight.withLock({ $0 }) {
                    // Simulate stop() + start() while ownZoneID RPC is in flight, then return a 120s rate limit.
                    await restartEngine?.testSimulateEngineRestart()
                    return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0])
                }
                return nil
            }
        )

        let restartReport = await restartEngine.readZoneDirectly()
        XCTAssertEqual(restartCalls.withLock { $0 }, [sharedZoneID, ownZoneID], "restarted engine must abort before batch 2")
        XCTAssertFalse(restartReport.stoppedEarlyForRateLimit, "stale engine rate-limit error must be dropped")
        XCTAssertEqual(restartReport.rateLimitWaitSeconds, 0)

        // Immediately run direct read on the restarted engine: shared gate was NOT poisoned, so rc1 & rc2 read right away!
        shouldRestartInFlight.withLock { $0 = false }
        restartCalls.withLock { $0.removeAll() }
        let freshReport = await restartEngine.readZoneDirectly()
        XCTAssertEqual(freshReport.batches, [[rc1, rc2]])
        XCTAssertEqual(restartCalls.withLock { $0 }, [rc1, rc2])
    }

    // MARK: - 6. Review Group B Regressions: Cancellation, Extreme RetryAfter & Clock Rollback

    @MainActor
    func testTaskCancellationDuringSleepStopsDirectReadWithoutRetryStorm() async throws {
        let z1 = circleZoneID("cancel-1")
        let z2 = circleZoneID("cancel-2")
        let z3 = circleZoneID("cancel-3")
        let z4 = circleZoneID("cancel-4")

        // 1. Cancellation during retry-after backoff sleep stops immediately with 0 retries and 0 onFinalFailure.
        let backoffAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backoffFailures = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backoffStarted = expectation(description: "backoff sleep started")
        let backoffTask = Task {
            await ZoneDirectRead.runBatched(
                zoneIDs: [z1, z2],
                dailyCirclesEnabled: true,
                policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 3, maxSingleBackoff: 60),
                sleep: { seconds in
                    backoffStarted.fulfill()
                    try? await Task.sleep(for: .seconds(seconds))
                },
                readZone: { _, _ in
                    backoffAttempts.withLock { $0 += 1 }
                    return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 30.0])
                },
                onFinalFailure: { _, _ in
                    backoffFailures.withLock { $0 += 1 }
                }
            )
        }
        await fulfillment(of: [backoffStarted], timeout: 5)
        backoffTask.cancel()
        let backoffReport = await backoffTask.value
        XCTAssertEqual(backoffAttempts.withLock { $0 }, 1, "cancelled backoff must not trigger a zero-delay retry storm")
        XCTAssertEqual(backoffFailures.withLock { $0 }, 0, "cancelled backoff must not fire onFinalFailure")
        XCTAssertFalse(backoffReport.stoppedEarlyForRateLimit)

        // 2. Cancellation during inter-batch sleep aborts before batch 2 starts.
        let interBatchReads = OSAllocatedUnfairLock<[CKRecordZone.ID]>(initialState: [])
        let interBatchStarted = expectation(description: "inter-batch sleep started")
        let interBatchTask = Task {
            await ZoneDirectRead.runBatched(
                zoneIDs: [z1, z2, z3, z4],
                dailyCirclesEnabled: true,
                policy: .init(maxZonesPerBatch: 2, interBatchDelay: 30.0, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 60),
                sleep: { seconds in
                    interBatchStarted.fulfill()
                    try? await Task.sleep(for: .seconds(seconds))
                },
                readZone: { zoneID, _ in
                    interBatchReads.withLock { $0.append(zoneID) }
                    return nil
                }
            )
        }
        await fulfillment(of: [interBatchStarted], timeout: 5)
        interBatchTask.cancel()
        let interBatchReport = await interBatchTask.value
        XCTAssertEqual(interBatchReads.withLock { $0 }, [z1, z2], "batch 2 must never start after cancellation")
        XCTAssertEqual(interBatchReport.batchesRun, 1)

        // 3. CloudSyncEngine.readZoneDirectly() cancellation releases directReading so a subsequent pass runs cleanly.
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("cn-shared"))],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("cn-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let c1 = circleZoneID("cn-1")
        let regC1 = try await engine.registerCircleSlot(.init(kind: .circle(id: "cn-1"), zoneID: c1, stateFolder: dir("cn-c1")))
        XCTAssertTrue(regC1)

        let clock = OSAllocatedUnfairLock<Date>(initialState: t0)
        let engineCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let engineSleepStarted = expectation(description: "engine backoff sleep started")
        await engine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 3, maxSingleBackoff: 60),
            now: { clock.withLock { $0 } },
            sleep: { seconds in
                engineSleepStarted.fulfill()
                try? await Task.sleep(for: .seconds(seconds))
            },
            handler: { zoneID, _ in
                engineCalls.withLock { $0 += 1 }
                return zoneID == self.sharedZoneID ? CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 30.0]) : nil
            }
        )
        let engineTask = Task { await engine.readZoneDirectly() }
        await fulfillment(of: [engineSleepStarted], timeout: 5)
        engineTask.cancel()
        _ = await engineTask.value
        XCTAssertEqual(engineCalls.withLock { $0 }, 1, "engine must not retry or touch next zone after cancellation")

        // Advance past 15s slot gap and confirm directReading was cleanly released.
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        let followUpZones = OSAllocatedUnfairLock<[CKRecordZone.ID]>(initialState: [])
        await engine.testConfigureDirectRead(
            now: { clock.withLock { $0 } },
            sleep: { _ in },
            handler: { zoneID, _ in
                followUpZones.withLock { $0.append(zoneID) }
                return nil
            }
        )
        let followUp = await engine.readZoneDirectly()
        XCTAssertEqual(followUp.batchesRun, 1)
        XCTAssertEqual(followUpZones.withLock { $0 }, [sharedZoneID, c1])
    }

    @MainActor
    func testNonFiniteAndHugeRetryAfterStaleWaitIsolationAndClockRollbackHealing() async throws {
        let z1 = circleZoneID("ext-1")
        let z2 = circleZoneID("ext-2")

        // 1. Non-finite (NaN, +inf, -inf) & huge retryAfter sanitization without crashing Int(...) or locking forever.
        let nanErr = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: Double.nan])
        let infErr = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: Double.infinity])
        let negErr = CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: -10.0])
        let hugeErr = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 1e18])
        let dayErr = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 86_400.0])

        XCTAssertEqual(ZoneDirectRead.throttleKind(of: nanErr), .requestRateLimited(retryAfter: nil))
        XCTAssertEqual(ZoneDirectRead.throttleKind(of: infErr), .requestRateLimited(retryAfter: nil))
        XCTAssertEqual(ZoneDirectRead.throttleKind(of: negErr), .zoneBusy(retryAfter: nil))
        XCTAssertEqual(ZoneDirectRead.failure(of: nanErr), .wait(seconds: 0))
        XCTAssertEqual(ZoneDirectRead.failure(of: infErr), .wait(seconds: 0))

        let capPolicy = ZoneDirectRead.BatchThrottlePolicy(
            maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5,
            maxRetriesPerZone: 1, maxSingleBackoff: 60, maxSharedGateBackoff: 180
        )
        XCTAssertEqual(capPolicy.backoffSeconds(for: .requestRateLimited(retryAfter: .nan)), 5)
        XCTAssertEqual(capPolicy.backoffSeconds(for: .requestRateLimited(retryAfter: .infinity)), 5)
        XCTAssertEqual(capPolicy.backoffSeconds(for: .requestRateLimited(retryAfter: 86_400)), 180)
        XCTAssertEqual(capPolicy.backoffSeconds(for: .requestRateLimited(retryAfter: 1e18)), 180)

        let hugeReport = await ZoneDirectRead.runBatched(
            zoneIDs: [z1, z2],
            dailyCirclesEnabled: true,
            policy: capPolicy,
            sleep: { _ in },
            readZone: { zoneID, _ in zoneID == z1 ? hugeErr : nil }
        )
        XCTAssertTrue(hugeReport.stoppedEarlyForRateLimit)
        XCTAssertEqual(hugeReport.rateLimitWaitSeconds, 180)
        XCTAssertTrue(hugeReport.backoffSleeps.isEmpty)

        // 2. Recovered zone's backoff does NOT pollute rateLimitWaitSeconds.
        let allRecovered = await ZoneDirectRead.runBatched(
            zoneIDs: [z1, z2],
            dailyCirclesEnabled: true,
            policy: capPolicy,
            sleep: { _ in },
            readZone: { zoneID, attempt in
                if zoneID == z1 && attempt == 0 {
                    return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 50.0])
                }
                return nil
            }
        )
        XCTAssertFalse(allRecovered.stoppedEarlyForRateLimit)
        XCTAssertEqual(allRecovered.rateLimitWaitSeconds, 0, "recovered zone must not leave stale rateLimitWaitSeconds")
        XCTAssertEqual(allRecovered.backoffSleeps, [50.0])

        let secondExhausted = await ZoneDirectRead.runBatched(
            zoneIDs: [z1, z2],
            dailyCirclesEnabled: true,
            policy: capPolicy,
            sleep: { _ in },
            readZone: { zoneID, attempt in
                if zoneID == z1 && attempt == 0 {
                    return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 50.0])
                }
                if zoneID == z2 {
                    return CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 5.0])
                }
                return nil
            }
        )
        XCTAssertTrue(secondExhausted.stoppedEarlyForRateLimit)
        XCTAssertEqual(secondExhausted.rateLimitWaitSeconds, 5.0, "rateLimitWaitSeconds must reflect only the final unrecovered zone")

        // 3. ZoneDirectReadGate heals backward clock jumps and caps huge/non-finite waits.
        var gate = ZoneDirectReadGate(minimumGap: 15, maxHold: 180)
        let tHigh = t0.addingTimeInterval(1_000)
        XCTAssertTrue(gate.take(now: tHigh))
        gate.wait(.infinity, now: tHigh)
        XCTAssertTrue(gate.isReady(now: tHigh.addingTimeInterval(15)), "non-finite wait must not lock gate beyond minimumGap")
        gate.wait(86_400, now: tHigh)
        XCTAssertFalse(gate.isReady(now: tHigh.addingTimeInterval(179)))
        XCTAssertTrue(gate.isReady(now: tHigh.addingTimeInterval(180)), "huge wait must be capped by maxHold")
        // Clock rolls backward by 500s -> gate heals immediately and re-establishes normal 15s gap.
        let tRolledBack = tHigh.addingTimeInterval(-500)
        XCTAssertTrue(gate.isReady(now: tRolledBack))
        XCTAssertTrue(gate.take(now: tRolledBack))
        XCTAssertFalse(gate.take(now: tRolledBack.addingTimeInterval(10)))
        XCTAssertTrue(gate.take(now: tRolledBack.addingTimeInterval(15)))

        // 4. CloudSyncEngine.readZoneDirectly(): huge/inf retryAfter never crashes Int(...), caps shared gate,
        //    and heals immediately on wall-clock rollback.
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("ext-shared"))],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("ext-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let c1 = circleZoneID("ext-c1")
        let regC1 = try await engine.registerCircleSlot(.init(kind: .circle(id: "ext-c1"), zoneID: c1, stateFolder: dir("ext-c1")))
        XCTAssertTrue(regC1)

        let clock = OSAllocatedUnfairLock<Date>(initialState: tHigh)
        let mode = OSAllocatedUnfairLock<Int>(initialState: 0) // 0=dayErr(86400), 1=infErr, 2=ok
        let readCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        await engine.testConfigureDirectRead(
            policy: capPolicy,
            now: { clock.withLock { $0 } },
            sleep: { _ in },
            handler: { _, _ in
                readCount.withLock { $0 += 1 }
                switch mode.withLock({ $0 }) {
                case 0: return dayErr
                case 1: return infErr
                default: return nil
                }
            }
        )

        // Pass 1: 86400s retryAfter -> capped at 180s (no crash, no 24h lock).
        let rDay = await engine.readZoneDirectly()
        XCTAssertTrue(rDay.stoppedEarlyForRateLimit)
        XCTAssertEqual(rDay.rateLimitWaitSeconds, 180)

        // 100s later: still held by shared gate (180s cap).
        clock.withLock { $0 = $0.addingTimeInterval(100) }
        let beforeHeld = readCount.withLock { $0 }
        let rHeld = await engine.readZoneDirectly()
        XCTAssertEqual(rHeld.batchesRun, 0)
        XCTAssertEqual(readCount.withLock { $0 }, beforeHeld)

        // Wall clock rolls backward by 600s -> shared gate & slot gate heal immediately, pass runs!
        mode.withLock { $0 = 1 } // returns .infinity -> falls back to defaultRetryAfter=5s, retries once, stops with 5s (no crash)
        clock.withLock { $0 = tHigh.addingTimeInterval(-600) }
        let rInf = await engine.readZoneDirectly()
        XCTAssertTrue(rInf.stoppedEarlyForRateLimit)
        XCTAssertEqual(rInf.rateLimitWaitSeconds, 5.0)

        // Advance 20s past both 5s shared gate and 15s slot gap -> full recovery!
        mode.withLock { $0 = 2 }
        clock.withLock { $0 = $0.addingTimeInterval(20) }
        let rOk = await engine.readZoneDirectly()
        XCTAssertEqual(rOk.batchesRun, 1)
        XCTAssertFalse(rOk.stoppedEarlyForRateLimit)
    }

    // MARK: - 7. Review Round 2 Regressions: Small NTP Rollback vs Large Rollback & Flag-OFF Uncapped Valid Wait

    @MainActor
    func testClockRollbackShiftsSmallStepsWithoutPiercingAndFlagOffPreservesValidLongWait() async throws {
        let tHigh = t0.addingTimeInterval(10_000)

        // 1. Safe log wait conversion never traps on Double(Int.max), 1e20, or non-finite values.
        XCTAssertEqual(ZoneDirectRead.safeLogWaitSeconds(.nan), 0)
        XCTAssertEqual(ZoneDirectRead.safeLogWaitSeconds(.infinity), 0)
        XCTAssertEqual(ZoneDirectRead.safeLogWaitSeconds(-.infinity), 0)
        XCTAssertEqual(ZoneDirectRead.safeLogWaitSeconds(-5), 0)
        XCTAssertEqual(ZoneDirectRead.safeLogWaitSeconds(2.1), 3)
        XCTAssertEqual(ZoneDirectRead.safeLogWaitSeconds(600), 600)
        XCTAssertEqual(ZoneDirectRead.safeLogWaitSeconds(Double(Int.max)), Int(Int32.max))
        XCTAssertEqual(ZoneDirectRead.safeLogWaitSeconds(1e20), Int(Int32.max))

        // 2. Bounded gate (flag ON, maxHold = 180): small NTP rollbacks (-50ms, -2s) preserve remaining wait;
        //    large rollback (> maxHold) self-heals immediately.
        var bounded = ZoneDirectReadGate(minimumGap: 15, maxHold: 180)
        bounded.wait(180, now: tHigh)
        // Immediate -50ms NTP step right after wait(180) must NOT pierce the 180s backoff.
        XCTAssertFalse(bounded.isReady(now: tHigh.addingTimeInterval(-0.05)))
        XCTAssertFalse(bounded.take(now: tHigh.addingTimeInterval(-0.05)))
        // 5s later (175s remaining), then -2.0s NTP step -> remaining wait stays 175s (blocked at +172.9s, opens at +173s).
        XCTAssertFalse(bounded.take(now: tHigh.addingTimeInterval(5)))
        let afterSmallStep = tHigh.addingTimeInterval(3) // -2s from 5s
        XCTAssertFalse(bounded.isReady(now: afterSmallStep))
        XCTAssertFalse(bounded.take(now: afterSmallStep))
        XCTAssertFalse(bounded.isReady(now: afterSmallStep.addingTimeInterval(174.9)))
        XCTAssertTrue(bounded.isReady(now: afterSmallStep.addingTimeInterval(175.0)))
        // Large rollback (-500s > maxHold 180s) heals immediately without permanent lock.
        XCTAssertTrue(bounded.isReady(now: afterSmallStep.addingTimeInterval(-500)))
        XCTAssertTrue(bounded.take(now: afterSmallStep.addingTimeInterval(-500)))

        // 3. Unbounded default gate (flag OFF, maxHold == nil):
        //    - valid >300s CloudKit wait (600s) is preserved verbatim;
        //    - small NTP rollbacks do NOT pierce 15s gap or 600s wait;
        //    - large backward clock jump (-3600s) shifts notBefore so remaining wait stays 15s (never locks for an hour).
        var legacyGate = ZoneDirectReadGate(minimumGap: 15)
        XCTAssertNil(legacyGate.maxHold)
        XCTAssertTrue(legacyGate.take(now: tHigh))
        XCTAssertFalse(legacyGate.take(now: tHigh.addingTimeInterval(-0.05)))
        XCTAssertFalse(legacyGate.take(now: tHigh.addingTimeInterval(-2.0)))
        let afterHourRollback = tHigh.addingTimeInterval(-3_600)
        XCTAssertFalse(legacyGate.take(now: afterHourRollback), "rollback shifts 15s gap instead of piercing")
        XCTAssertTrue(legacyGate.take(now: afterHourRollback.addingTimeInterval(15)), "gate opens after 15s, never locked for 1h")

        legacyGate.wait(600, now: afterHourRollback.addingTimeInterval(15))
        let waitBase = afterHourRollback.addingTimeInterval(15)
        XCTAssertFalse(legacyGate.isReady(now: waitBase.addingTimeInterval(300)), "legacy default gate must not cap valid 600s wait at 300s")
        XCTAssertFalse(legacyGate.isReady(now: waitBase.addingTimeInterval(599)))
        XCTAssertTrue(legacyGate.isReady(now: waitBase.addingTimeInterval(600)))

        // 4. Custom policy where maxSharedGateBackoff == maxSingleBackoff == 60 must not inline-retry an 86,400s wait.
        let equalCapPolicy = ZoneDirectRead.BatchThrottlePolicy(
            maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5,
            maxRetriesPerZone: 2, maxSingleBackoff: 60, maxSharedGateBackoff: 60
        )
        let equalCapReport = await ZoneDirectRead.runBatched(
            zoneIDs: [circleZoneID("eq-1"), circleZoneID("eq-2")],
            dailyCirclesEnabled: true,
            policy: equalCapPolicy,
            sleep: { _ in },
            readZone: { _, _ in CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 86_400.0]) }
        )
        XCTAssertTrue(equalCapReport.stoppedEarlyForRateLimit)
        XCTAssertTrue(equalCapReport.backoffSleeps.isEmpty)
        XCTAssertEqual(equalCapReport.rateLimitWaitSeconds, 60)

        // 5. CloudSyncEngine flag OFF: directReadFailed .wait preserves valid 600s wait verbatim,
        //    does not pierce on small NTP rollback, and never traps on .infinity / 1e20.
        DailyCirclesFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(DailyCirclesFlag.isEnabled(in: defaults))
        let flagProvider: @Sendable () -> Bool = { [suite = self.defaultsSuiteName!] in
            guard let ud = UserDefaults(suiteName: suite) else { return false }
            return DailyCirclesFlag.isEnabled(in: ud)
        }
        let offContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(offContainer)
        let offEngine = try CloudSyncEngine.makeForTesting(
            container: offContainer,
            scope: .privateDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("r2-off-shared"))],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("r2-off-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let offClock = OSAllocatedUnfairLock<Date>(initialState: tHigh)
        let offReads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let offError = OSAllocatedUnfairLock<Error?>(initialState: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 600.0]))
        await offEngine.testConfigureDirectRead(
            now: { offClock.withLock { $0 } },
            sleep: { _ in },
            handler: { _, _ in
                offReads.withLock { $0 += 1 }
                return offError.withLock { $0 }
            }
        )
        _ = await offEngine.readZoneDirectly()
        XCTAssertEqual(offReads.withLock { $0 }, 1)

        // At +300s (previously truncated by 300s cap), must STILL be held.
        offClock.withLock { $0 = tHigh.addingTimeInterval(300) }
        _ = await offEngine.readZoneDirectly()
        XCTAssertEqual(offReads.withLock { $0 }, 1, "flag-off direct read must preserve valid 600s CloudKit wait")

        // Small NTP step (-2s to +298s) must NOT pierce the remaining 300s wait.
        offClock.withLock { $0 = tHigh.addingTimeInterval(298) }
        _ = await offEngine.readZoneDirectly()
        XCTAssertEqual(offReads.withLock { $0 }, 1, "small NTP rollback must not pierce flag-off wait")

        // At +598s (300s after the shifted +298s point): wait expires cleanly and read runs!
        // Also return huge 1e20 retryAfter to prove flag-off log clamping never crashes Int(...).
        offError.withLock { $0 = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 1e20]) }
        offClock.withLock { $0 = tHigh.addingTimeInterval(598) }
        _ = await offEngine.readZoneDirectly()
        XCTAssertEqual(offReads.withLock { $0 }, 2)

        // 6. CloudSyncEngine flag ON: small NTP rollback does NOT pierce shared 180s backoff, while large rollback heals.
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let onContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(onContainer)
        let onEngine = try CloudSyncEngine.makeForTesting(
            container: onContainer,
            scope: .privateDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("r2-on-shared"))],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("r2-on-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let onClock = OSAllocatedUnfairLock<Date>(initialState: tHigh)
        let onReads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let onError = OSAllocatedUnfairLock<Error?>(initialState: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 180.0]))
        await onEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 60, maxSharedGateBackoff: 180),
            now: { onClock.withLock { $0 } },
            sleep: { _ in },
            handler: { _, _ in
                onReads.withLock { $0 += 1 }
                return onError.withLock { $0 }
            }
        )
        let r1 = await onEngine.readZoneDirectly()
        XCTAssertTrue(r1.stoppedEarlyForRateLimit)
        XCTAssertEqual(r1.rateLimitWaitSeconds, 180)
        XCTAssertEqual(onReads.withLock { $0 }, 1)

        // Small NTP step (-0.05s) right after rate limit: must stay held (zero penetration).
        onClock.withLock { $0 = tHigh.addingTimeInterval(-0.05) }
        let rTinyStep = await onEngine.readZoneDirectly()
        XCTAssertEqual(rTinyStep.batchesRun, 0)
        XCTAssertEqual(onReads.withLock { $0 }, 1)

        // Large rollback (-500s > maxSharedGateBackoff 180s): self-heals immediately.
        onError.withLock { $0 = nil }
        onClock.withLock { $0 = tHigh.addingTimeInterval(-500) }
        let rHealed = await onEngine.readZoneDirectly()
        XCTAssertEqual(rHealed.batchesRun, 1)
        XCTAssertEqual(onReads.withLock { $0 }, 2)

        // 7. Round 3 regression A: normal direct read (no .wait ever hit) followed by large rollback (-500s, -3600s)
        //    must self-heal slot.directReadGate immediately instead of locking out for 3615s.
        let normalContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(normalContainer)
        let normalEngine = try CloudSyncEngine.makeForTesting(
            container: normalContainer,
            scope: .privateDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("r3-norm-shared"))],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("r3-norm-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let normClock = OSAllocatedUnfairLock<Date>(initialState: tHigh)
        let normReads = OSAllocatedUnfairLock<Int>(initialState: 0)
        await normalEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 1, maxSingleBackoff: 60, maxSharedGateBackoff: 180),
            now: { normClock.withLock { $0 } },
            sleep: { _ in },
            handler: { _, _ in
                normReads.withLock { $0 += 1 }
                return nil
            }
        )
        let normFirst = await normalEngine.readZoneDirectly()
        XCTAssertEqual(normFirst.batchesRun, 1)
        XCTAssertEqual(normReads.withLock { $0 }, 1)

        // Large rollback (-500s > 180s cap) and (-3600s) after a normal read self-heal immediately.
        normClock.withLock { $0 = tHigh.addingTimeInterval(-500) }
        let normAfter500 = await normalEngine.readZoneDirectly()
        XCTAssertEqual(normAfter500.batchesRun, 1, "slot gate must self-heal on large rollback after a normal read")
        XCTAssertEqual(normReads.withLock { $0 }, 2)

        normClock.withLock { $0 = tHigh.addingTimeInterval(-4_100) }
        let normAfterHour = await normalEngine.readZoneDirectly()
        XCTAssertEqual(normAfterHour.batchesRun, 1, "slot gate must self-heal on 1-hour rollback after a normal read")
        XCTAssertEqual(normReads.withLock { $0 }, 3)

        // 8. Round 3 regression B: medium rollback (-60s <= maxSharedGateBackoff 180s) after requestRateLimited(180)
        //    and zoneBusy(60) shifts BOTH directReadSharedGate and slot.directReadGate in lockstep.
        let shiftClock = OSAllocatedUnfairLock<Date>(initialState: tHigh)
        let shiftReads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let shiftError = OSAllocatedUnfairLock<Error?>(initialState: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 180.0]))
        let shiftContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(shiftContainer)
        let shiftEngine = try CloudSyncEngine.makeForTesting(
            container: shiftContainer,
            scope: .privateDatabase,
            zones: [.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("r3-shift-shared"))],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("r3-shift-previews")),
            dailyCirclesEnabled: flagProvider
        )
        await shiftEngine.testConfigureDirectRead(
            policy: .init(maxZonesPerBatch: 2, interBatchDelay: 0.5, defaultRetryAfter: 5, maxRetriesPerZone: 0, maxSingleBackoff: 60, maxSharedGateBackoff: 180),
            now: { shiftClock.withLock { $0 } },
            sleep: { _ in },
            handler: { _, _ in
                shiftReads.withLock { $0 += 1 }
                return shiftError.withLock { $0 }
            }
        )
        // 8a. requestRateLimited(180) at tHigh -> rollback -60s -> blocked at tHigh-60s, unlocks in lockstep at tHigh+120s (60s earlier than unshifted tHigh+180s).
        let rl1 = await shiftEngine.readZoneDirectly()
        XCTAssertTrue(rl1.stoppedEarlyForRateLimit)
        XCTAssertEqual(shiftReads.withLock { $0 }, 1)

        shiftClock.withLock { $0 = tHigh.addingTimeInterval(-60) }
        let rlHeldAtRollback = await shiftEngine.readZoneDirectly()
        XCTAssertEqual(rlHeldAtRollback.batchesRun, 0, "medium rollback must keep both gates holding")
        XCTAssertEqual(shiftReads.withLock { $0 }, 1)

        // Advance 180s from the shifted point (to tHigh + 120s): both shared gate and slot gate unlock together.
        shiftError.withLock { $0 = CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 60.0]) }
        shiftClock.withLock { $0 = tHigh.addingTimeInterval(120) }
        let rlUnlocked = await shiftEngine.readZoneDirectly()
        XCTAssertEqual(rlUnlocked.batchesRun, 1, "slot gate must shift in lockstep with shared gate and unlock at tHigh+120s")
        XCTAssertEqual(shiftReads.withLock { $0 }, 2)

        // 8b. zoneBusy(60) at tHigh+120s (slot gate only, shared gate clear) -> rollback -60s to tHigh+60s ->
        //     stays held at tHigh+60s, then unlocks at tHigh+120s (60s after shifted point, 60s earlier than unshifted tHigh+180s).
        shiftClock.withLock { $0 = tHigh.addingTimeInterval(60) }
        let zbHeldAtRollback = await shiftEngine.readZoneDirectly()
        XCTAssertEqual(zbHeldAtRollback.batchesRun, 0, "zoneBusy medium rollback must remain held initially")
        XCTAssertEqual(shiftReads.withLock { $0 }, 2)

        shiftError.withLock { $0 = nil }
        shiftClock.withLock { $0 = tHigh.addingTimeInterval(120) }
        let zbUnlocked = await shiftEngine.readZoneDirectly()
        XCTAssertEqual(zbUnlocked.batchesRun, 1, "zoneBusy slot gate must shift and unlock 60s after rollback point")
        XCTAssertEqual(shiftReads.withLock { $0 }, 3)

        // 8c. Switching flag OFF resets slot.directReadGate.maxHold to nil so valid >300s wait is preserved.
        DailyCirclesFlag.setEnabled(false, in: defaults)
        shiftError.withLock { $0 = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 600.0]) }
        shiftClock.withLock { $0 = tHigh.addingTimeInterval(140) }
        _ = await shiftEngine.readZoneDirectly()
        XCTAssertEqual(shiftReads.withLock { $0 }, 4)
        shiftClock.withLock { $0 = tHigh.addingTimeInterval(440) } // +300s later
        _ = await shiftEngine.readZoneDirectly()
        XCTAssertEqual(shiftReads.withLock { $0 }, 4, "switching back to flag-off must clear maxHold and keep 600s wait")
    }

    @MainActor
    func testDynamicallyRegisteredSharedCircleSlotCanTakeDirectReadTokenAndCompletesInitialFetch() async throws {
        DailyCirclesFlag.setEnabled(true, in: defaults)
        let flagProvider: @Sendable () -> Bool = { [defaults = self.defaults!] in
            DailyCirclesFlag.isEnabled(in: defaults)
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let partnerSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_owner")
        let circle2Zone = circleZoneID("lab-circle-2", ownerName: "_owner")
        let circle2Folder = dir("shared-dyn-circle-2")

        container.mainContext.insert(DailyCircle(
            id: "lab-circle-2",
            zoneName: circle2Zone.zoneName,
            zoneOwnerName: circle2Zone.ownerName,
            isSharedDatabase: true,
            name: "Lab Circle Two",
            kind: .group,
            ownerAccountID: "_owner",
            createdAt: t0,
            updatedAt: t0
        ))
        try container.mainContext.save()

        // Partner's sharedEngine started fresh for moments-shared (startedFromSavedState == false).
        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(kind: .partnerShared, zoneID: partnerSharedZone, stateFolder: dir("shared-dyn-partner"))],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("shared-dyn-previews")),
            dailyCirclesEnabled: flagProvider
        )

        // Accepting lab-circle-2 dynamically registers the circle slot on the already-running shared engine.
        let registered = try await sharedEngine.registerCircleSlot(
            .init(kind: .circle(id: "lab-circle-2"), zoneID: circle2Zone, stateFolder: circle2Folder)
        )
        XCTAssertTrue(registered)

        // Shared-database circle slot MUST be eligible to take its direct-read token without waiting for a push,
        // while the fresh partnerShared slot keeps its existing guard until fetched.
        let circleEligible = await sharedEngine.testCanTakeDirectReadToken(forZoneID: circle2Zone)
        XCTAssertTrue(circleEligible, "accepted shared-database circle slot must be able to take direct-read token without pushes")
        let partnerSharedEligible = await sharedEngine.testCanTakeDirectReadToken(for: .shared)
        XCTAssertFalse(partnerSharedEligible, "fresh partnerShared slot must keep its existing direct-read token guard")

        // On privateDatabase, a freshly registered circle slot still waits for `.saveZone` (zoneSavedByEngine).
        let privEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [.init(kind: .own, zoneID: ownZoneID, stateFolder: dir("priv-dyn-own"), recordNameKey: ownKey)],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: dir("priv-dyn-previews")),
            dailyCirclesEnabled: flagProvider
        )
        let ownCircleZone = circleZoneID("lab-circle-own", ownerName: CKCurrentUserDefaultName)
        _ = try await privEngine.registerCircleSlot(
            .init(kind: .circle(id: "lab-circle-own"), zoneID: ownCircleZone, stateFolder: dir("priv-dyn-circle"))
        )
        let privCircleBeforeSave = await privEngine.testCanTakeDirectReadToken(forZoneID: ownCircleZone)
        XCTAssertFalse(privCircleBeforeSave, "privateDatabase circle slot must wait until the zone is saved or fetched")
        await privEngine.testNoteSavedZones([ownCircleZone])
        let privCircleAfterSave = await privEngine.testCanTakeDirectReadToken(forZoneID: ownCircleZone)
        XCTAssertTrue(privCircleAfterSave)

        // Initial-fetch state isolation still holds until direct-read listing finishes,
        // then completing the listing flushes cached engine state and enables arrival announcements.
        try await sharedEngine.testPersistEngineState(Data("shared-engine-state".utf8))
        XCTAssertNil(try SyncStateStore(folder: circle2Folder).engineState(for: .sharedDatabase))
        let announcingBefore = await sharedEngine.testIsAnnouncingArrivals(forZoneID: circle2Zone)
        XCTAssertFalse(announcingBefore)

        let listed = await sharedEngine.testCompleteDirectReadTokenListing(forZoneID: circle2Zone, missing: 0)
        XCTAssertTrue(listed)
        XCTAssertEqual(
            try SyncStateStore(folder: circle2Folder).engineState(for: .sharedDatabase),
            Data("shared-engine-state".utf8),
            "completing direct-read listing must flush cached shared engine state to the circle slot"
        )
        let announcingAfter = await sharedEngine.testIsAnnouncingArrivals(forZoneID: circle2Zone)
        XCTAssertTrue(announcingAfter)
    }
}
