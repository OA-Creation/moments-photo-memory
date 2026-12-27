import CloudKit
import Foundation
import os
import SwiftData
import XCTest
@testable import Moments
@testable import MomentsCore

/// Step 2 unit tests for App-side scale wiring behind ``SyncScaleFlag`` (default OFF):
/// - `CloudSyncEngine.mirrorPendingIntoEngine` zero SQLite lookups + `buildBatch` `ownersChoices` fallback save;
/// - `CloudSyncEngine.isKnownAsIs` side-stored `recordChangeTag` fast path + legacy `nil` fallback;
/// - `CloudSyncEngine.refreshPartnerOthersTrips` cache hit, invalidation, known/unknown partner, `tripID == nil` fallback;
/// - `SwiftDataSyncStore.applyCheckingPresence` skips secondary SQLite fetch for standard types while keeping presence check for conditional types;
/// - `SyncLibrarySnapshot.resolveKeys` avoids `ordered()` rebuild via `flushPending`;
/// - `SharingController.removeReceivedRecords` off-main execution equivalence, own-photo preservation, and `forgetSyncing` ordering;
/// - `ThumbnailCache.handleMemoryPressure()` -> `SharingController.current?.handleMemoryPressure()` -> `evictColdSyncShards()` keeping dirty shards;
/// - `stop()` / `stopForAccountChange()` forced flush of throttled `pending.json`.
@MainActor
final class SyncScaleStep2Tests: XCTestCase {
    private let ownerAccount = "_synthetic-owner"
    private let partnerAccount = "_synthetic-partner"
    private let t0 = Date(timeIntervalSince1970: 1_786_000_000)
    private var folder: URL!
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "SyncScaleStep2Tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        SharingController.current = nil
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    private func makeDiskContainer(name: String) throws -> ModelContainer {
        let storeURL = folder.appending(path: "\(name).sqlite")
        let container = try MomentsPersistence.makeContainer(url: storeURL)
        containers.append(container)
        return container
    }

    private func makeTaggedCKRecord(
        recordType: String,
        recordName: String,
        zoneID: CKRecordZone.ID,
        changeTag: String
    ) throws -> CKRecord {
        let base = CKRecord(recordType: recordType, recordID: CKRecord.ID(recordName: recordName, zoneID: zoneID))
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        base.encodeSystemFields(with: archiver)
        archiver.encode(changeTag, forKey: "ETag")
        archiver.finishEncoding()
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        unarchiver.requiresSecureCoding = true
        return try XCTUnwrap(CKRecord(coder: unarchiver))
    }

    // MARK: 1. mirrorPendingIntoEngine zero SQLite lookups + OFF equivalence

    func testMirrorPendingIntoEngineZeroLookupsWhenScaleOnAndMatchesOff() async throws {
        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let trip = Trip(id: "t-mirror", name: "Mirror Trip", updatedAt: t0)
        ctx.insert(trip)
        for i in 0..<500 {
            let item = MediaItem(
                id: "m-mirror-\(i)",
                captureDate: t0.addingTimeInterval(Double(i)),
                width: 800,
                height: 600,
                title: "Photo \(i)",
                trip: trip,
                updatedAt: t0
            )
            item.ownerAccountID = MomentsAccount.localID
            ctx.insert(item)
        }
        try ctx.save()

        let ownKey = Data(repeating: 0x3A, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "mirror-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)

        let engineOff = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "mirror-off", directoryHint: .isDirectory),
                    recordNameKey: ownKey
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { false }
        )
        let engineOn = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "mirror-on", directoryHint: .isDirectory),
                    recordNameKey: ownKey
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        _ = await engineOff.reconcile(sharingScope: nil)
        _ = await engineOn.reconcile(sharingScope: nil)

        let offBefore = await engineOff.testStoreRecordLookupCount()
        let offRegs = await engineOff.testMirrorPendingRegistrations(for: .own)
        let offDelta = await engineOff.testStoreRecordLookupCount() - offBefore

        let onBefore = await engineOn.testStoreRecordLookupCount()
        let onRegs = await engineOn.testMirrorPendingRegistrations(for: .own)
        let onDelta = await engineOn.testStoreRecordLookupCount() - onBefore

        XCTAssertEqual(offRegs.count, 500)
        XCTAssertEqual(onRegs, offRegs, "ON pendingRecordNames must match OFF outgoingBatch registrations")
        XCTAssertEqual(offDelta, 500, "OFF path reads 500 local records")
        XCTAssertEqual(onDelta, 0, "ON path must perform 0 SQLite record lookups")

        let offDeletesOnly = await engineOff.testMirrorPendingRegistrations(for: .own, deletesOnly: true)
        let onDeletesOnly = await engineOn.testMirrorPendingRegistrations(for: .own, deletesOnly: true)
        XCTAssertEqual(onDeletesOnly, offDeletesOnly)
        XCTAssertTrue(onDeletesOnly.isEmpty)
    }

    func testOwnerScopeInvalidationStopsRegistrationAndEncodingUntilFreshPass() async throws {
        for scaled in [false, true] {
            let container = try makeInMemoryContainer()
            let trip = Trip(id: "chosen", name: "Synthetic", updatedAt: t0)
            container.mainContext.insert(trip)
            try container.mainContext.save()
            let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
            let engine = try CloudSyncEngine.makeForTesting(
                container: container, scope: .privateDatabase,
                zones: [.init(space: .shared, zoneID: zone, stateFolder: folder.appending(path: "scope-\(scaled)"))],
                accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
                previews: SharedPreviewFiles(folder: folder.appending(path: "scope-previews")),
                scaleEnabled: { scaled }
            )
            let current = OSAllocatedUnfairLock(initialState: true)
            let scope = SharingScope.selectedTrips([trip.id])
            await engine.reconcile(sharingScope: scope, ownerScopeIsCurrent: { current.withLock { $0 } })
            let before = await engine.testMirrorPendingRegistrations(for: .shared)
            XCTAssertEqual(before.count, 1)
            current.withLock { $0 = false }
            let held = await engine.testMirrorPendingRegistrations(for: .shared)
            XCTAssertTrue(held.isEmpty)
            // A stale pass finishing after invalidation must leave the gate shut.
            await engine.reconcile(sharingScope: scope, ownerScopeIsCurrent: { false })
            let blocked = await engine.testEncodeNextBatch(for: .shared)
            XCTAssertTrue(blocked.saves.isEmpty)
            XCTAssertTrue(blocked.deletes.isEmpty)
            await engine.reconcile(sharingScope: scope, ownerScopeIsCurrent: { true })
            let after = await engine.testMirrorPendingRegistrations(for: .shared)
            XCTAssertEqual(after, before)
            let batch = await engine.testEncodeNextBatch(for: .shared)
            XCTAssertEqual(batch.saves.map { $0.recordType }, ["Trip"])
        }
    }

    // MARK: 2. buildBatch fallback save when ownersChoices reverts pending edit

    func testBuildBatchSavesOwnersChoicesCorrectionWhenOutgoingIsEmpty() async throws {
        try await checkOwnersChoicesCorrection(wholeLibrary: true)
        try await checkOwnersChoicesCorrection(wholeLibrary: false)
    }

    private func checkOwnersChoicesCorrection(wholeLibrary: Bool) async throws {
        let container = try makeDiskContainer(name: "owners-choices-\(wholeLibrary)")
        let ctx = container.mainContext
        let sharedTrip = Trip(id: "t-shared", name: "Shared", updatedAt: t0)
        let otherTrip = Trip(id: "t-other", name: "Other", updatedAt: t0)
        let partnerPhoto = MediaItem(
            id: "m-partner",
            captureDate: t0,
            width: 800,
            height: 600,
            title: "Original",
            trip: sharedTrip,
            updatedAt: t0
        )
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = partnerAccount
        ctx.insert(sharedTrip)
        ctx.insert(otherTrip)
        ctx.insert(partnerPhoto)
        try ctx.save()

        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "owners-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "owners-state-\(wholeLibrary)", directoryHint: .isDirectory)
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        let coordOpt = await engine.testCoordinator(for: .shared)
        let coordinator = try XCTUnwrap(coordOpt)
        let stateOpt = await engine.testStateStore(for: .shared)
        let state = try XCTUnwrap(stateOpt)
        let baseTrip = SyncModelCoding.record(sharedTrip)
        state.setBase(baseTrip, recordName: SyncRecordName.make(type: .trip, id: sharedTrip.id), systemFields: nil, recordChangeTag: "tag-trip")
        let baseRecord = SyncModelCoding.record(partnerPhoto)
        let baseName = SyncRecordName.make(type: .mediaItem, id: partnerPhoto.id)
        state.setBase(baseRecord, recordName: baseName, systemFields: nil, recordChangeTag: "tag-1")
        var selected: Set<SyncRecordKey> = [baseTrip.key, baseRecord.key]
        if wholeLibrary {
            let other = SyncModelCoding.record(otherTrip)
            state.setBase(other, recordName: SyncRecordName.make(type: .trip, id: otherTrip.id), systemFields: nil)
            selected.insert(other.key)
        }
        try state.flushBases()
        coordinator.updateSharedKeys(selected, wholeLibrary: wholeLibrary)

        // Step A: Legitimate title edit queues a pending save for m-partner.
        partnerPhoto.title = "Edited"
        partnerPhoto.updatedAt = t0.addingTimeInterval(30)
        try ctx.save()
        coordinator.localRecordChanged(SyncRecordKey(.mediaItem, "m-partner"))
        XCTAssertTrue(coordinator.pending.hasPendingSave(SyncRecordKey(.mediaItem, "m-partner")))

        // Step B: Before send, title reverts and partner photo is moved to t-other.
        partnerPhoto.title = "Original"
        partnerPhoto.trip = otherTrip
        partnerPhoto.tripID = otherTrip.id
        partnerPhoto.updatedAt = t0.addingTimeInterval(60)
        try ctx.save()

        // Only whole-library registration needs no live ancestry check.
        let lookupsBeforeMirror = await engine.testStoreRecordLookupCount()
        let mirrored = await engine.testMirrorPendingRegistrations(for: .shared)
        let lookupsAfterMirror = await engine.testStoreRecordLookupCount()
        if wholeLibrary {
            XCTAssertEqual(mirrored, [.save(recordName: baseName)])
            XCTAssertEqual(lookupsAfterMirror, lookupsBeforeMirror)
        } else {
            XCTAssertTrue(mirrored.isEmpty)
            XCTAssertGreaterThan(lookupsAfterMirror, lookupsBeforeMirror)
        }

        // buildBatch runs outgoingBatch -> ownersChoices reverts partner photo back to t-shared ->
        // outgoing is empty -> scale-on fallback saveLocal() persists the reversion to SwiftData.
        let outgoing = await engine.testBuildBatchOutgoing(for: .shared, now: t0.addingTimeInterval(120))
        XCTAssertTrue(outgoing.isEmpty, "Reverted partner move must not leave the device")

        let verifyCtx = ModelContext(container)
        let persisted = try XCTUnwrap(
            SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "m-partner" }, in: verifyCtx)
        )
        XCTAssertEqual(persisted.tripID, "t-shared", "ownersChoices reversion must be persisted even when outgoing is empty")
    }

    // MARK: 3. isKnownAsIs side-stored recordChangeTag fast path + nil legacy fallback

    func testIsKnownAsIsFastPathAndLegacyNilFallback() async throws {
        let container = try makeInMemoryContainer()
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "tag-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let stateFolder = folder.appending(path: "tag-state", directoryHint: .isDirectory)

        let engineOn = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: stateFolder)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        let stateOpt = await engineOn.testStateStore(for: .shared)
        let state = try XCTUnwrap(stateOpt)
        let recNew = SyncRecord(type: .trip, id: "t-new", fields: ["name": .string("New"), "updatedAt": .date(t0)])
        let nameNew = SyncRecordName.make(type: .trip, id: "t-new")
        let ckNewSame = try makeTaggedCKRecord(recordType: "Trip", recordName: nameNew, zoneID: zoneID, changeTag: "etag-new")
        let ckNewChanged = try makeTaggedCKRecord(recordType: "Trip", recordName: nameNew, zoneID: zoneID, changeTag: "etag-new-2")
        // Deliberately pass nil systemFields for recNew so only the side-stored recordChangeTag can match.
        state.setBase(recNew, recordName: nameNew, systemFields: nil, recordChangeTag: "etag-new")

        let recLegacy = SyncRecord(type: .trip, id: "t-legacy", fields: ["name": .string("Legacy"), "updatedAt": .date(t0)])
        let nameLegacy = SyncRecordName.make(type: .trip, id: "t-legacy")
        let ckLegacySame = try makeTaggedCKRecord(recordType: "Trip", recordName: nameLegacy, zoneID: zoneID, changeTag: "etag-legacy")
        let ckLegacyChanged = try makeTaggedCKRecord(recordType: "Trip", recordName: nameLegacy, zoneID: zoneID, changeTag: "etag-legacy-2")
        let legacySystemFields = CloudKitRecordCoding.encodeSystemFields(ckLegacySame)
        // Legacy pre-2A entry has nil recordChangeTag and relies on decodeSystemFields fallback.
        state.setBase(recLegacy, recordName: nameLegacy, systemFields: legacySystemFields, recordChangeTag: nil)
        try state.flushBases()
        state.evictCleanShards()
        XCTAssertEqual(state.residentBaseShardCount, 0)

        // Side-stored fast path: matches without loading base shard or decoding systemFields.
        let knownNew = await engineOn.testIsKnownAsIs(ckNewSame, in: .shared)
        let changedNew = await engineOn.testIsKnownAsIs(ckNewChanged, in: .shared)
        XCTAssertTrue(knownNew)
        XCTAssertFalse(changedNew)
        XCTAssertEqual(state.residentBaseShardCount, 0, "Fast path must not reload cold base shards")

        // Unknown record also stays at 0 resident shards.
        let ckUnknown = try makeTaggedCKRecord(recordType: "Trip", recordName: SyncRecordName.make(type: .trip, id: "t-missing"), zoneID: zoneID, changeTag: "etag-x")
        let knownUnknown = await engineOn.testIsKnownAsIs(ckUnknown, in: .shared)
        XCTAssertFalse(knownUnknown)
        XCTAssertEqual(state.residentBaseShardCount, 0)

        // Legacy nil recordChangeTag falls back to decodeSystemFields seamlessly.
        let knownLegacy = await engineOn.testIsKnownAsIs(ckLegacySame, in: .shared)
        let changedLegacy = await engineOn.testIsKnownAsIs(ckLegacyChanged, in: .shared)
        XCTAssertTrue(knownLegacy)
        XCTAssertFalse(changedLegacy)

        // Flag OFF ignores side-stored tag and only uses decodeSystemFields (matches origin/main).
        let engineOff = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: stateFolder)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { false }
        )
        let offNew = await engineOff.testIsKnownAsIs(ckNewSame, in: .shared)
        let offLegacy = await engineOff.testIsKnownAsIs(ckLegacySame, in: .shared)
        XCTAssertFalse(offNew, "OFF path decodes systemFields only")
        XCTAssertTrue(offLegacy)
    }

    // MARK: 4. refreshPartnerOthersTrips cache hit, invalidation, known/unknown partner, tripID == nil

    func testRefreshPartnerOthersTripsCacheHitInvalidationAndBranches() async throws {
        for partnerIDOption in [Optional(partnerAccount), Optional<String>.none] {
            let container = try makeInMemoryContainer()
            let ctx = container.mainContext

            let ownTrip = Trip(id: "t-own", name: "Own", updatedAt: t0)
            let partnerTripA = Trip(id: "t-partner-a", name: "Partner A", updatedAt: t0)
            let partnerTripB = Trip(id: "t-partner-b", name: "Partner B", updatedAt: t0)
            ctx.insert(ownTrip)
            ctx.insert(partnerTripA)
            ctx.insert(partnerTripB)

            let ownPhoto = MediaItem(id: "m-own-1", captureDate: t0, width: 100, height: 100, title: "", trip: ownTrip, updatedAt: t0)
            ownPhoto.ownerAccountID = MomentsAccount.localID
            ctx.insert(ownPhoto)

            // Partner photo with explicit tripID.
            let partnerPhotoA = MediaItem(id: "m-partner-a", captureDate: t0, width: 100, height: 100, title: "", trip: partnerTripA, updatedAt: t0)
            partnerPhotoA.ownerAccountID = partnerAccount
            partnerPhotoA.sourceRaw = SyncModelCoding.sharedSourceRaw
            ctx.insert(partnerPhotoA)

            // Partner photo with tripID == nil but trip relationship set (tests relationship fallback).
            let partnerPhotoB = MediaItem(id: "m-partner-b", captureDate: t0, width: 100, height: 100, title: "", trip: partnerTripB, updatedAt: t0)
            partnerPhotoB.tripID = nil
            partnerPhotoB.ownerAccountID = partnerAccount
            partnerPhotoB.sourceRaw = SyncModelCoding.sharedSourceRaw
            ctx.insert(partnerPhotoB)

            let mem1 = Memory(id: "mem-1", text: "Note 1", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: ownPhoto)
            let mem2 = Memory(id: "mem-2", text: "Note 2", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: ownPhoto)
            ctx.insert(mem1)
            ctx.insert(mem2)
            try ctx.save()

            let ownKey = Data(repeating: 0x42, count: 32)
            let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
            let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: partnerAccount)
            let previews = SharedPreviewFiles(folder: folder.appending(path: "partner-previews-\(partnerIDOption ?? "nil")", directoryHint: .isDirectory))
            let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerIDOption)

            let makeEngine: (Bool, String) throws -> CloudSyncEngine = { enabled, suffix in
                try CloudSyncEngine.makeForTesting(
                    container: container,
                    scope: .privateDatabase,
                    zones: [
                        CloudSyncEngine.ZoneRegistration(
                            space: .own,
                            zoneID: ownZoneID,
                            stateFolder: self.folder.appending(path: "partner-own-\(partnerIDOption ?? "nil")-\(suffix)", directoryHint: .isDirectory),
                            phonePushOnly: true,
                            isPartner: true,
                            recordNameKey: ownKey
                        ),
                        CloudSyncEngine.ZoneRegistration(
                            space: .shared,
                            zoneID: sharedZoneID,
                            stateFolder: self.folder.appending(path: "partner-shared-\(partnerIDOption ?? "nil")-\(suffix)", directoryHint: .isDirectory),
                            phonePushOnly: true,
                            isPartner: true
                        )
                    ],
                    accounts: accounts,
                    previews: previews,
                    scaleEnabled: { enabled }
                )
            }

            let engineOff = try makeEngine(false, "off")
            let engineOn = try makeEngine(true, "on")

            // Complete initial phone catch-up first (sets didPhoneLaunchCatchUp = true).
            await engineOff.phoneSyncPrepare(saved: [], deleted: [])
            await engineOn.phoneSyncPrepare(saved: [], deleted: [])
            // Invalidate cache so edit 1 exercises the cold predicate + tripID == nil fallback query.
            await engineOn.invalidatePartnerOthersTripsCache()

            // Incremental edit 1: cold cache -> 1 fetch for both OFF and ON; identical result sets.
            await engineOff.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "mem-1")], deleted: [])
            await engineOn.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "mem-1")], deleted: [])
            let offTrips1 = await engineOff.testPartnerOthersTrips(for: .own)
            let onTrips1 = await engineOn.testPartnerOthersTrips(for: .own)
            XCTAssertEqual(onTrips1, ["t-partner-a", "t-partner-b"])
            XCTAssertEqual(onTrips1, offTrips1)
            let offFetches1 = await engineOff.testPartnerOthersTripsFetchCount()
            let onFetches1 = await engineOn.testPartnerOthersTripsFetchCount()
            XCTAssertEqual(offFetches1, 1)
            XCTAssertEqual(onFetches1, 1)

            // Incremental edits 2 & 3 on Memory (no MediaItem/Trip change): ON hits cache (0 fetches); OFF scans every time.
            await engineOff.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "mem-2")], deleted: [])
            await engineOn.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "mem-2")], deleted: [])
            await engineOn.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "mem-1")], deleted: [])
            let offFetches2 = await engineOff.testPartnerOthersTripsFetchCount()
            let onFetches2 = await engineOn.testPartnerOthersTripsFetchCount()
            XCTAssertEqual(offFetches2, 2)
            XCTAssertEqual(onFetches2, 1, "Memory edits must hit cachedPartnerOthersTrips")

            // Now partner arrives with a new MediaItem in a third trip via applyFetched -> refreshes cache with t-partner-c.
            let partnerTripC = Trip(id: "t-partner-c", name: "Partner C", updatedAt: t0)
            ctx.insert(partnerTripC)
            try ctx.save()
            let incomingMedia = CKRecord(
                recordType: "MediaItem",
                recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .mediaItem, id: "m-partner-c"), zoneID: sharedZoneID)
            )
            incomingMedia["id"] = "m-partner-c" as CKRecordValue
            incomingMedia["tripID"] = "t-partner-c" as CKRecordValue
            incomingMedia["ownerAccountID"] = partnerAccount as CKRecordValue
            incomingMedia["kindRaw"] = MediaKind.photo.rawValue as CKRecordValue
            incomingMedia["width"] = 100 as CKRecordValue
            incomingMedia["height"] = 100 as CKRecordValue
            incomingMedia["updatedAt"] = t0.addingTimeInterval(30) as CKRecordValue
            await engineOn.testApplyFetched(modifications: [incomingMedia])

            // Next Memory edit sees t-partner-c (populated by fetchFinished/phoneCatchUp or predicate re-fetch).
            await engineOn.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "mem-1")], deleted: [])
            let onTrips3 = await engineOn.testPartnerOthersTrips(for: .own)
            XCTAssertTrue(onTrips3.contains("t-partner-c"))

            // Invalidating explicitly triggers a fresh predicate fetch that also sees t-partner-c.
            await engineOn.invalidatePartnerOthersTripsCache()
            await engineOn.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "mem-1")], deleted: [])
            let onFetches4 = await engineOn.testPartnerOthersTripsFetchCount()
            let onTrips4 = await engineOn.testPartnerOthersTrips(for: .own)
            XCTAssertEqual(onFetches4, 2)
            XCTAssertTrue(onTrips4.contains("t-partner-c"))
        }
    }

    // MARK: 5. SwiftDataSyncStore.applyCheckingPresence skips secondary fetch when scale ON

    func testSwiftDataSyncStoreApplyCheckingPresenceSkipsSecondFetchWhenScaleOn() throws {
        let container = try makeInMemoryContainer()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let storeOff = SwiftDataSyncStore(
            context: ModelContext(container),
            accounts: accounts,
            orphans: SyncOrphanLinks(file: nil),
            scaleEnabled: { false }
        )
        let storeOn = SwiftDataSyncStore(
            context: ModelContext(container),
            accounts: accounts,
            orphans: SyncOrphanLinks(file: nil),
            scaleEnabled: { true }
        )

        let tripRecord = SyncRecord(type: .trip, id: "t-apply-1", fields: ["name": .string("Trip"), "updatedAt": .date(t0)])
        let mediaRecord = SyncRecord(
            type: .mediaItem,
            id: "m-apply-1",
            fields: [
                "kindRaw": .string(MediaKind.photo.rawValue),
                "width": .int(100),
                "height": .int(100),
                "ownerAccountID": .string(partnerAccount),
                "tripID": .reference("t-apply-1"),
                "updatedAt": .date(t0)
            ]
        )

        XCTAssertTrue(storeOff.applyCheckingPresence(tripRecord))
        XCTAssertTrue(storeOff.applyCheckingPresence(mediaRecord))
        XCTAssertEqual(storeOff.recordLookupCount, 2, "OFF path checks presence via record(for:)")

        XCTAssertTrue(storeOn.applyCheckingPresence(tripRecord))
        XCTAssertTrue(storeOn.applyCheckingPresence(mediaRecord))
        XCTAssertEqual(storeOn.recordLookupCount, 0, "ON path skips secondary record(for:) for standard types")
        try storeOn.save()
        XCTAssertNotNil(storeOn.record(for: tripRecord.key))
        XCTAssertNotNil(storeOn.record(for: mediaRecord.key))

        // Failure path returns false when apply throws.
        struct SyntheticApplyError: Error {}
        storeOn.injectApplyError = { SyntheticApplyError() }
        let failedRecord = SyncRecord(type: .trip, id: "t-apply-fail", fields: ["name": .string("Fail"), "updatedAt": .date(t0)])
        XCTAssertFalse(storeOn.applyCheckingPresence(failedRecord))
        storeOn.injectApplyError = nil

        // Conditional types (.previewAsset, .peopleGroup) still verify presence via record(for:).
        let beforeConditional = storeOn.recordLookupCount
        let previewMissing = SyncRecord(type: .previewAsset, id: "preview:missing", fields: ["updatedAt": .date(t0)])
        XCTAssertFalse(storeOn.applyCheckingPresence(previewMissing))
        let invalidPeopleGroup = SyncRecord(
            type: .peopleGroup,
            id: CrossDeviceSyncKeys.personRecipientBindingsRecordID,
            fields: ["updatedAt": .date(t0)]
        )
        XCTAssertFalse(storeOn.applyCheckingPresence(invalidPeopleGroup))
        XCTAssertEqual(storeOn.recordLookupCount - beforeConditional, 2)
    }

    /// A row that was already here says nothing about a write that failed: a
    /// caller that takes the zone's copy away would lose the new words.
    func testApplyCheckingPresenceIsFalseWhenAChangeToAnExistingRowFails() throws {
        struct SyntheticApplyError: Error {}
        for scaleOn in [false, true] {
            let store = SwiftDataSyncStore(
                context: ModelContext(try makeInMemoryContainer()),
                accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
                orphans: SyncOrphanLinks(file: nil),
                coupleRitualsEnabled: { true },
                scaleEnabled: { scaleOn }
            )
            let milestone = SyncRecord(type: .milestoneDate, id: "ms-apply", fields: [
                "title": .string("Old"), "kindRaw": .string("anniversary"), "dayKey": .string("2022-06-15"),
                "repeatsYearly": .bool(true), "createdByAccountID": .string(partnerAccount),
                "createdAt": .date(t0), "updatedAt": .date(t0)
            ])
            let trip = SyncRecord(type: .trip, id: "t-apply", fields: ["name": .string("Old"), "updatedAt": .date(t0)])
            for (old, field) in [(milestone, "title"), (trip, "name")] {
                XCTAssertTrue(store.applyCheckingPresence(old), "\(old.type), scale \(scaleOn)")
                var changed = old
                changed[field] = .string("New")
                changed["updatedAt"] = .date(t0.addingTimeInterval(60))
                store.injectApplyError = { SyntheticApplyError() }
                XCTAssertFalse(store.applyCheckingPresence(changed), "\(old.type), scale \(scaleOn)")
                store.injectApplyError = nil
                XCTAssertEqual(store.record(for: old.key)?.string(field), "Old", "\(old.type), scale \(scaleOn)")
                XCTAssertTrue(store.applyCheckingPresence(changed), "\(old.type), scale \(scaleOn)")
                XCTAssertEqual(store.record(for: old.key)?.string(field), "New", "\(old.type), scale \(scaleOn)")
            }
        }
    }

    // MARK: 6. SyncLibrarySnapshot.resolveKeys avoids ordered() rebuild when scale ON

    func testSyncLibrarySnapshotResolveKeysSkipsOrderedRebuildWhenScaleOn() throws {
        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let trip = Trip(id: "t-snap", name: "Snap", updatedAt: t0)
        let photo = MediaItem(id: "m-snap", captureDate: t0, width: 100, height: 100, title: "", trip: trip, updatedAt: t0)
        let memA = Memory(id: "mem-a", text: "A", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        let memB = Memory(id: "mem-b", text: "B", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        ctx.insert(trip)
        ctx.insert(photo)
        ctx.insert(memA)
        ctx.insert(memB)
        try ctx.save()

        let snapOff = SyncLibrarySnapshot(scaleEnabled: { false })
        let snapOn = SyncLibrarySnapshot(scaleEnabled: { true })
        _ = try snapOff.read(in: ctx)
        _ = try snapOn.read(in: ctx)
        XCTAssertEqual(snapOff.orderedRebuildCount, 1)
        XCTAssertEqual(snapOn.orderedRebuildCount, 1)

        // Note a pending change on memA so isLoaded && !pending.isEmpty.
        memA.text = "A edited"
        try ctx.save()
        let pendingChange = SyncLocalChanges(saved: [memA.persistentModelID])
        snapOff.note(pendingChange)
        snapOn.note(pendingChange)

        // Resolve a second change on memB.
        memB.text = "B edited"
        try ctx.save()
        let resolveChange = SyncLocalChanges(saved: [memB.persistentModelID])

        let resOff = try snapOff.resolveKeys(for: resolveChange, in: ctx)
        let resOn = try snapOn.resolveKeys(for: resolveChange, in: ctx)

        XCTAssertEqual(resOn.saved, resOff.saved)
        XCTAssertEqual(resOn.deleted, resOff.deleted)
        XCTAssertEqual(resOn.unknownRows, resOff.unknownRows)
        XCTAssertEqual(snapOff.orderedRebuildCount, 2, "OFF path calls read(in:) which rebuilds ordered()")
        XCTAssertEqual(snapOn.orderedRebuildCount, 1, "ON path calls flushPending(in:) without rebuilding ordered()")
    }

    // MARK: 7. ThumbnailCache.handleMemoryPressure() -> SharingController -> evictColdSyncShards()

    func testThumbnailCacheMemoryPressureEvictsCleanShardsAndKeepsDirtyShards() async throws {
        let container = try makeInMemoryContainer()
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "mem-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: zoneID,
                    stateFolder: folder.appending(path: "mem-state", directoryHint: .isDirectory)
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        let stateOpt = await engine.testStateStore(for: .shared)
        let state = try XCTUnwrap(stateOpt)
        // Populate 20 bases across multiple shards and flush them (all clean).
        for i in 0..<20 {
            let rec = SyncRecord(type: .trip, id: "t-mem-\(i)", fields: ["name": .string("T\(i)"), "updatedAt": .date(t0)])
            state.setBase(rec, recordName: SyncRecordName.make(type: .trip, id: rec.id), systemFields: nil, recordChangeTag: "e-\(i)")
        }
        try state.flushBases()
        for i in 0..<20 {
            _ = state.base(for: SyncRecordKey(.trip, "t-mem-\(i)"))
        }
        let residentBefore = state.residentBaseShardCount
        XCTAssertGreaterThan(residentBefore, 1)

        // Dirty exactly 1 shard without flushing.
        let dirtyRec = SyncRecord(type: .trip, id: "t-dirty-pinned", fields: ["name": .string("Dirty"), "updatedAt": .date(t0)])
        state.setBase(dirtyRec, recordName: SyncRecordName.make(type: .trip, id: dirtyRec.id), systemFields: nil, recordChangeTag: "e-dirty")

        let settingsStore = try SyncStateStore(folder: folder.appending(path: "mem-settings", directoryHint: .isDirectory))
        let controller = SharingController()
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: ownerAccount,
            settingsStore: settingsStore,
            privateEngine: engine
        )
        SharingController.current = controller

        // With flag OFF, ThumbnailCache.handleMemoryPressure() must NOT evict sync shards.
        controller.testSyncScaleEnabled = false
        ThumbnailCache.shared.handleMemoryPressure()
        await controller.testWaitForMemoryPressure()
        XCTAssertGreaterThanOrEqual(state.residentBaseShardCount, residentBefore, "Flag OFF must not evict sync shards")

        // With flag ON, ThumbnailCache.handleMemoryPressure() evicts all clean shards while keeping the 1 dirty shard pinned.
        controller.testSyncScaleEnabled = true
        ThumbnailCache.shared.handleMemoryPressure()
        await controller.testWaitForMemoryPressure()
        XCTAssertEqual(state.residentBaseShardCount, 1, "Only the 1 dirty shard may stay resident after memory pressure")
        XCTAssertEqual(state.base(for: dirtyRec.key)?.fields["name"]?.stringValue, "Dirty")
    }

    // MARK: 9. stop() and stopForAccountChange() force-flush throttled pending.json

    func testStopAndStopForAccountChangeForceFlushThrottledPending() async throws {
        for useAccountChange in [false, true] {
            let container = try makeInMemoryContainer()
            let ctx = container.mainContext
            for i in 0..<900 {
                ctx.insert(Trip(id: "t-stop-\(i)", name: "S\(i)", updatedAt: t0))
            }
            try ctx.save()

            let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
            let stateFolder = folder.appending(path: "stop-flush-\(useAccountChange)", directoryHint: .isDirectory)
            let previews = SharedPreviewFiles(folder: folder.appending(path: "stop-previews-\(useAccountChange)", directoryHint: .isDirectory))
            let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
            let engine = try CloudSyncEngine.makeForTesting(
                container: container,
                scope: .privateDatabase,
                zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: stateFolder)],
                accounts: accounts,
                previews: previews,
                scaleEnabled: { true }
            )

            _ = await engine.reconcile(sharingScope: .wholeLibrary)
            let coordOpt = await engine.testCoordinator(for: .shared)
            let coordinator = try XCTUnwrap(coordOpt)
            XCTAssertEqual(coordinator.pending.count, 900)

            // Confirm one batch (default limit 300 -> 600 remain > 500 throttle threshold).
            // Unforced flush inside saveLocal() is throttled, so disk pending.json still holds 900.
            let sent = await engine.testSendAndConfirmNextBatch(for: .shared, now: t0)
            XCTAssertGreaterThan(sent.count, 0)
            let remainingInMemory = coordinator.pending.count
            XCTAssertGreaterThan(remainingInMemory, 500)

            let diskBeforeStop = try SyncStateStore(folder: stateFolder, scaleEnabled: true).loadPending()
            XCTAssertEqual(diskBeforeStop.count, 900, "Unforced flush inside throttle window must skip pending.json rewrite")

            if useAccountChange {
                try await engine.stopForAccountChange()
            } else {
                await engine.stop()
            }

            let diskAfterStop = try SyncStateStore(folder: stateFolder, scaleEnabled: true).loadPending()
            XCTAssertEqual(diskAfterStop.count, remainingInMemory, "Shutdown must force-flush throttled pending.json")
        }
    }

    // MARK: 10. Regression (Must-Fix #1): stop()/stopForAccountChange() must not flush bases while libraryOwesASave == true

    func testStopAndStopForAccountChangeDoNotFlushBasesWhenLibraryOwesASave() async throws {
        struct SyntheticSaveError: Error, Sendable {}

        for useAccountChange in [false, true] {
            let container = try makeDiskContainer(name: "owes-save-\(useAccountChange)")
            let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
            let stateFolder = folder.appending(path: "owes-save-state-\(useAccountChange)", directoryHint: .isDirectory)
            let previews = SharedPreviewFiles(folder: folder.appending(path: "owes-save-previews-\(useAccountChange)", directoryHint: .isDirectory))
            let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
            let engine = try CloudSyncEngine.makeForTesting(
                container: container,
                scope: .privateDatabase,
                zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: stateFolder)],
                accounts: accounts,
                previews: previews,
                scaleEnabled: { true }
            )

            // Inject persistent save failure before applying a fetched server record.
            await engine.testSetInjectSaveError { SyntheticSaveError() }
            let tripName = SyncRecordName.make(type: .trip, id: "t-unsaved-fetched")
            let tripRecord = SyncRecord(
                type: .trip,
                id: "t-unsaved-fetched",
                fields: [
                    SyncSchema.idField: .string("t-unsaved-fetched"),
                    "name": .string("Unsaved Trip"),
                    "updatedAt": .date(t0)
                ]
            )
            let ckTrip = try XCTUnwrap(
                CloudKitRecordCoding.ckRecord(
                    from: tripRecord,
                    space: .shared,
                    recordName: tripName,
                    zoneID: zoneID,
                    systemFields: nil,
                    assetFileByField: { _, _ in nil }
                )
            )
            await engine.testApplyFetched(modifications: [ckTrip])

            let tripKey = SyncRecordKey(.trip, "t-unsaved-fetched")
            let stateOpt = await engine.testStateStore(for: .shared)
            let state = try XCTUnwrap(stateOpt)
            XCTAssertTrue(state.hasBase(for: tripKey), "Fetched trip must be in memory bases/ before shutdown")
            // SwiftData does not have the trip and disk bases/ must not have it before shutdown.
            let verifyCtx = ModelContext(container)
            XCTAssertNil(try SyncModelCoding.find(Trip.self, #Predicate { $0.id == "t-unsaved-fetched" }, in: verifyCtx))
            XCTAssertFalse(try SyncStateStore(folder: stateFolder, scaleEnabled: true).hasBase(for: tripKey))

            // Shutdown while save is still failing must NOT flush bases/ ahead of SwiftData.
            if useAccountChange {
                try await engine.stopForAccountChange()
            } else {
                await engine.stop()
            }

            let diskStore = try SyncStateStore(folder: stateFolder, scaleEnabled: true)
            XCTAssertFalse(
                diskStore.hasBase(for: tripKey),
                "Shutdown (\(useAccountChange ? "stopForAccountChange" : "stop")) must never flush bases/ while libraryOwesASave == true"
            )
        }
    }

    // MARK: 11. Regression (Must-Fix #3): buildBatch drains stale/missing/pushOnly discards without stalling and flushes pending.json

    func testBuildBatchDrainsStaleAndPushOnlyDiscardsWithoutStallingAndFlushesPending() async throws {
        // Case A: K = 310 missing/stale saves (> default sendBatchLimit 300) ahead of 2 valid MediaItem saves.
        let containerA = try makeDiskContainer(name: "batch-drain-a")
        let ctxA = ModelContext(containerA)
        for i in 0..<310 {
            ctxA.insert(Trip(id: String(format: "t-stale-%03d", i), name: "Stale \(i)", updatedAt: t0))
        }
        let validTrip = Trip(id: "t-valid-keep", name: "Keep", updatedAt: t0)
        ctxA.insert(validTrip)
        for i in 0..<2 {
            let item = MediaItem(id: "m-valid-\(i)", captureDate: t0, width: 100, height: 100, title: "", trip: validTrip, updatedAt: t0)
            item.ownerAccountID = MomentsAccount.localID
            ctxA.insert(item)
        }
        try ctxA.save()

        let ownKey = Data(repeating: 0x7A, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let stateFolderA = folder.appending(path: "batch-drain-a", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "batch-drain-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let engineA = try CloudSyncEngine.makeForTesting(
            container: containerA,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: stateFolderA, recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )
        _ = await engineA.reconcile(sharingScope: nil)

        // Delete the 310 stale trips directly in SwiftData so local.record(for:) returns nil for all of them.
        // Trips have lower uploadRank than MediaItem, so all 310 sit ahead of validTrip + the 2 MediaItems.
        let deleteCtxA = ModelContext(containerA)
        for trip in try deleteCtxA.fetch(FetchDescriptor<Trip>()) where trip.id.hasPrefix("t-stale-") {
            deleteCtxA.delete(trip)
        }
        try deleteCtxA.save()

        let outgoingA = await engineA.testBuildBatchOutgoing(for: .own, now: t0)
        XCTAssertEqual(outgoingA.count, 3, "buildBatch must drain past 310 stale trips and return the 3 valid records in one pass")

        // Case B: All-stale saves where context.hasChanges == false must flush pending.json and publish status.pendingCount == 0.
        let containerB = try makeDiskContainer(name: "batch-drain-b")
        let ctxB = ModelContext(containerB)
        for i in 0..<5 {
            let item = MediaItem(id: "m-gone-\(i)", captureDate: t0, width: 100, height: 100, title: "", updatedAt: t0)
            item.ownerAccountID = MomentsAccount.localID
            ctxB.insert(item)
        }
        try ctxB.save()
        let stateFolderB = folder.appending(path: "batch-drain-b", directoryHint: .isDirectory)
        let engineB = try CloudSyncEngine.makeForTesting(
            container: containerB,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: stateFolderB, recordNameKey: ownKey)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )
        _ = await engineB.reconcile(sharingScope: nil)
        XCTAssertEqual(try SyncStateStore(folder: stateFolderB, scaleEnabled: true).loadPending().count, 5)

        let deleteCtxB = ModelContext(containerB)
        for item in try deleteCtxB.fetch(FetchDescriptor<MediaItem>()) {
            deleteCtxB.delete(item)
        }
        try deleteCtxB.save()

        let outgoingB = await engineB.testBuildBatchOutgoing(for: .own, now: t0)
        XCTAssertTrue(outgoingB.isEmpty)
        let statusB = await engineB.testStatus(for: .own)
        XCTAssertEqual(statusB?.pendingCount, 0, "Published status.pendingCount must update to 0 after discarding stale items")
        let diskPendingB = try SyncStateStore(folder: stateFolderB, scaleEnabled: true).loadPending()
        XCTAssertEqual(diskPendingB.count, 0, "pending.json on disk must flush discarded items even when context.hasChanges == false")

        // Case C: Phone pushOnly-disallowed save (context.hasChanges == false) must flush pending.json and publish pendingCount == 0.
        let containerC = try makeDiskContainer(name: "batch-drain-c")
        let ctxC = ModelContext(containerC)
        let partnerTripC = Trip(id: "t-push-c", name: "Partner", updatedAt: t0)
        let partnerPhotoC = MediaItem(id: "m-push-c", captureDate: t0, width: 100, height: 100, title: "", trip: partnerTripC, updatedAt: t0)
        partnerPhotoC.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhotoC.ownerAccountID = partnerAccount
        let myMemC = Memory(id: "mem-push-c", text: "Phone note", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: partnerPhotoC)
        ctxC.insert(partnerTripC)
        ctxC.insert(partnerPhotoC)
        ctxC.insert(myMemC)
        try ctxC.save()

        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: partnerAccount)
        let stateFolderC = folder.appending(path: "batch-drain-c", directoryHint: .isDirectory)
        let engineC = try CloudSyncEngine.makeForTesting(
            container: containerC,
            scope: .sharedDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: stateFolderC, phonePushOnly: true, isPartner: true)],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )
        let stateCOpt = await engineC.testStateStore(for: .shared)
        let stateC = try XCTUnwrap(stateCOpt)
        stateC.setBase(SyncModelCoding.record(partnerPhotoC), recordName: SyncRecordName.make(type: .mediaItem, id: partnerPhotoC.id), systemFields: nil)
        try stateC.flushBases()
        await engineC.phoneSyncPrepare(saved: [SyncRecordKey(.memory, myMemC.id)], deleted: [])
        XCTAssertEqual(try SyncStateStore(folder: stateFolderC, scaleEnabled: true).loadPending().count, 1)

        // Partner photo leaves the shared zone -> pushOnly now refuses myMemC without mutating SwiftData.
        stateC.removeBase(SyncRecordKey(.mediaItem, partnerPhotoC.id))
        try stateC.flushBases()

        let outgoingC = await engineC.testBuildBatchOutgoing(for: .shared, now: t0)
        XCTAssertTrue(outgoingC.isEmpty)
        let statusC = await engineC.testStatus(for: .shared)
        XCTAssertEqual(statusC?.pendingCount, 0)
        XCTAssertEqual(try SyncStateStore(folder: stateFolderC, scaleEnabled: true).loadPending().count, 0)
    }

    // MARK: 12. Regression (Must-Fix #5): applyCheckingPresence checks .circleMeta and .knownPlaceBook

    func testSwiftDataSyncStoreApplyCheckingPresenceChecksCircleMetaAndKnownPlaceBook() throws {
        let container = try makeInMemoryContainer()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let storeOn = SwiftDataSyncStore(
            context: ModelContext(container),
            accounts: accounts,
            orphans: SyncOrphanLinks(file: nil),
            dailyCirclesEnabled: { true },
            scaleEnabled: { true }
        )

        let before = storeOn.recordLookupCount
        // Cross-circle mismatched .circleMeta early-returns in applyCircleMeta without inserting.
        let mismatchedCircle = SyncRecord(
            type: .circleMeta,
            id: "circle-other",
            fields: ["name": .string("Other"), "updatedAt": .date(t0)]
        )
        var circleApplied = true
        storeOn.withApplyCircleID("circle-expected") {
            circleApplied = storeOn.applyCheckingPresence(mismatchedCircle)
        }
        XCTAssertFalse(circleApplied, "Mismatched .circleMeta must return false from applyCheckingPresence")

        // Non-canonical .knownPlaceBook ID is not materialized by SyncModelCoding.record(for:).
        let badBook = SyncRecord(
            type: .knownPlaceBook,
            id: "non-canonical-book",
            fields: ["payload": .string("{}"), "updatedAt": .date(t0)]
        )
        XCTAssertFalse(storeOn.applyCheckingPresence(badBook), "Non-canonical .knownPlaceBook must return false from applyCheckingPresence")
        XCTAssertEqual(storeOn.recordLookupCount - before, 2, "Both .circleMeta and .knownPlaceBook must check presence via record(for:)")

        // Matching .circleMeta returns true.
        let matchingCircle = SyncRecord(
            type: .circleMeta,
            id: "circle-expected",
            fields: ["name": .string("Expected"), "updatedAt": .date(t0)]
        )
        var matchedApplied = false
        storeOn.withApplyCircleID("circle-expected") {
            matchedApplied = storeOn.applyCheckingPresence(matchingCircle)
        }
        XCTAssertTrue(matchedApplied)
    }

    // MARK: 13. Regression (Must-Fix #2): two-engine participant invalidation (sharedEngine -> privateEngine) + phoneCatchUp

    func testTwoEngineParticipantInvalidatesCachedPartnerOthersTripsAcrossEnginesAndPhoneCatchUp() async throws {
        let container = try makeDiskContainer(name: "two-engine-partner")
        let ctx = ModelContext(container)

        let tripA = Trip(id: "trip-A", name: "Mixed A", updatedAt: t0)
        let tripB = Trip(id: "trip-B", name: "Partner B", updatedAt: t0)
        let tripC = Trip(id: "trip-C", name: "Partner C", updatedAt: t0)
        ctx.insert(tripA)
        ctx.insert(tripB)
        ctx.insert(tripC)

        let ownPhotoA = MediaItem(id: "m-own-a", captureDate: t0, width: 100, height: 100, title: "", trip: tripA, updatedAt: t0)
        ownPhotoA.ownerAccountID = MomentsAccount.localID
        let partnerPhotoA = MediaItem(id: "m-partner-a", captureDate: t0, width: 100, height: 100, title: "", trip: tripA, updatedAt: t0)
        partnerPhotoA.ownerAccountID = partnerAccount
        partnerPhotoA.sourceRaw = SyncModelCoding.sharedSourceRaw
        let myMem = Memory(id: "mem-own-a", text: "Mine", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: ownPhotoA)
        ctx.insert(ownPhotoA)
        ctx.insert(partnerPhotoA)
        ctx.insert(myMem)
        try ctx.save()

        let ownKey = Data(repeating: 0x8B, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: partnerAccount)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "two-engine-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)

        // Real production .participant two-engine topology:
        // sharedEngine on .sharedDatabase hosts .shared; privateEngine on .privateDatabase hosts .own.
        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "two-engine-shared", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    isPartner: true
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )
        let privateEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "two-engine-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    isPartner: true,
                    recordNameKey: ownKey
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        let settingsStore = try SyncStateStore(folder: folder.appending(path: "two-engine-settings", directoryHint: .isDirectory))
        let controller = SharingController(phonePushOnly: true)
        controller.testSyncScaleEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: ownerAccount,
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(partnerAccountID: partnerAccount, role: .participant, zoneOwnerName: partnerAccount),
            ownZoneKey: ownKey,
            privateEngine: privateEngine,
            sharedEngine: sharedEngine
        )
        await controller.testWireConfiguredEngines()

        // Seed sharedEngine's base for partnerPhotoA so fetchedDeletion removes it from SwiftData.
        let sharedStateOpt = await sharedEngine.testStateStore(for: .shared)
        let sharedState = try XCTUnwrap(sharedStateOpt)
        let partnerPhotoAName = SyncRecordName.make(type: .mediaItem, id: partnerPhotoA.id)
        sharedState.setBase(SyncModelCoding.record(partnerPhotoA), recordName: partnerPhotoAName, systemFields: nil)
        try sharedState.flushBases()

        // 1. Launch catch-up + first incremental edit populates privateEngine cache = ["trip-A"].
        await privateEngine.phoneSyncPrepare(saved: [], deleted: [])
        await privateEngine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, myMem.id)], deleted: [])
        let initialTrips = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(initialTrips, ["trip-A"])

        // 2. Partner photo removed via sharedEngine -> must invalidate privateEngine's cache so trip-A is no longer stuck!
        await sharedEngine.testApplyFetched(
            modifications: [],
            deletions: [(id: CKRecord.ID(recordName: partnerPhotoAName, zoneID: sharedZoneID), type: "MediaItem")]
        )
        await privateEngine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, myMem.id)], deleted: [])
        let afterRemoveTrips = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(afterRemoveTrips, [], "Deleting partner photo on sharedEngine must invalidate privateEngine's cachedPartnerOthersTrips")

        // 3. Partner photo added in trip-B via sharedEngine -> must invalidate privateEngine's cache so trip-B appears!
        let partnerPhotoBName = SyncRecordName.make(type: .mediaItem, id: "m-partner-b")
        let partnerPhotoBRecord = SyncRecord(
            type: .mediaItem,
            id: "m-partner-b",
            fields: [
                SyncSchema.idField: .string("m-partner-b"),
                "tripID": .reference("trip-B"),
                "ownerAccountID": .string(partnerAccount),
                "kindRaw": .string(MediaKind.photo.rawValue),
                "width": .int(100),
                "height": .int(100),
                "updatedAt": .date(t0.addingTimeInterval(60))
            ]
        )
        let ckPartnerPhotoB = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: partnerPhotoBRecord,
                space: .shared,
                recordName: partnerPhotoBName,
                zoneID: sharedZoneID,
                systemFields: nil,
                assetFileByField: { _, _ in nil }
            )
        )
        await sharedEngine.testApplyFetched(modifications: [ckPartnerPhotoB])
        await privateEngine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, myMem.id)], deleted: [])
        let afterAddTrips = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(afterAddTrips, ["trip-B"], "Adding partner photo on sharedEngine must invalidate privateEngine's cachedPartnerOthersTrips")

        // 4. phoneCatchUp updates cachedPartnerOthersTrips so a subsequent incremental edit does not revert to older cache.
        let partnerPhotoCName = SyncRecordName.make(type: .mediaItem, id: "m-partner-c")
        let partnerPhotoCRecord = SyncRecord(
            type: .mediaItem,
            id: "m-partner-c",
            fields: [
                SyncSchema.idField: .string("m-partner-c"),
                "tripID": .reference("trip-C"),
                "ownerAccountID": .string(partnerAccount),
                "kindRaw": .string(MediaKind.photo.rawValue),
                "width": .int(100),
                "height": .int(100),
                "updatedAt": .date(t0.addingTimeInterval(120))
            ]
        )
        let ckPartnerPhotoC = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: partnerPhotoCRecord,
                space: .shared,
                recordName: partnerPhotoCName,
                zoneID: sharedZoneID,
                systemFields: nil,
                assetFileByField: { _, _ in nil }
            )
        )
        await sharedEngine.testApplyFetched(modifications: [ckPartnerPhotoC])

        await privateEngine.testPhoneCatchUp(for: .own)
        let afterCatchUpTrips = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(afterCatchUpTrips, ["trip-B", "trip-C"])
        // Next incremental edit (no MediaItem/Trip change) must stay ["trip-B", "trip-C"] with 0 extra DB fetch.
        let fetchesBeforePostCatchUpEdit = await privateEngine.testPartnerOthersTripsFetchCount()
        await privateEngine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, myMem.id)], deleted: [])
        let afterPostCatchUpEditTrips = await privateEngine.testPartnerOthersTrips(for: .own)
        let fetchesAfterPostCatchUpEdit = await privateEngine.testPartnerOthersTripsFetchCount()
        XCTAssertEqual(afterPostCatchUpEditTrips, ["trip-B", "trip-C"], "phoneCatchUp must update cachedPartnerOthersTrips instead of leaving stale cache")
        XCTAssertEqual(fetchesAfterPostCatchUpEdit, fetchesBeforePostCatchUpEdit, "Post-catchUp Memory edit should hit cache populated by phoneCatchUp")

        // 5. resetStaleParticipantStateIfNeeded clears received partner records and invalidates privateEngine's cache.
        try await controller.resetStaleParticipantStateIfNeeded(
            store: settingsStore,
            newZoneOwnerName: "_new-owner",
            newSharingSince: t0.addingTimeInterval(3_600)
        )
        await privateEngine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, myMem.id)], deleted: [])
        let afterResetTrips = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(afterResetTrips, [], "resetStaleParticipantStateIfNeeded must invalidate privateEngine's cachedPartnerOthersTrips")
    }

    // MARK: 14. Regression (R2-1): partnerTripsEpoch seqlock ordering (post-commit writer + pre/post-read reader)

    func testPartnerTripsEpochOnlyBumpsAfterSaveLocalCommitsAndHandlesConcurrentRead() async throws {
        struct SyntheticSaveError: Error, Sendable {}

        // Subtest A: applyFetched with failing saveLocal() must NOT bump partnerTripsEpoch before SQLite commits;
        // once a subsequent retry commits SQLite, the epoch bumps.
        let containerA = try makeDiskContainer(name: "r2-1-writer")
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: partnerAccount)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "r2-1-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let epochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: containerA,
            scope: .sharedDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "r2-1-shared", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    isPartner: true
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )
        await sharedEngine.setPartnerTripsChangedHandler {
            epochLock.withLock { $0 &+= 1 }
        }
        await sharedEngine.testSetInjectSaveError { SyntheticSaveError() }

        let mediaName = SyncRecordName.make(type: .mediaItem, id: "m-r2-unsaved")
        let mediaRec = SyncRecord(
            type: .mediaItem,
            id: "m-r2-unsaved",
            fields: [
                SyncSchema.idField: .string("m-r2-unsaved"),
                "tripID": .reference("trip-r2"),
                "ownerAccountID": .string(partnerAccount),
                "kindRaw": .string(MediaKind.photo.rawValue),
                "width": .int(100),
                "height": .int(100),
                "updatedAt": .date(t0)
            ]
        )
        let ckMedia = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: mediaRec,
                space: .shared,
                recordName: mediaName,
                zoneID: sharedZoneID,
                systemFields: nil,
                assetFileByField: { _, _ in nil }
            )
        )
        await sharedEngine.testApplyFetched(modifications: [ckMedia])
        XCTAssertEqual(
            epochLock.withLock { $0 },
            0,
            "partnerTripsEpoch must not bump before saveLocal() commits to SQLite"
        )

        // Clear save error and let shutdown retry saveLocal() -> SQLite commits -> epoch now bumps.
        await sharedEngine.testSetInjectSaveError(nil)
        await sharedEngine.stop()
        XCTAssertEqual(
            epochLock.withLock { $0 },
            1,
            "partnerTripsEpoch must bump once the delayed saveLocal() commits to SQLite"
        )

        // Subtest B: drainOutgoingBatch ownersChoices reversion on .partnerShared must bump partnerTripsEpoch after commit.
        let containerB = try makeDiskContainer(name: "r2-1-owners")
        let ctxB = ModelContext(containerB)
        let sharedTripB = Trip(id: "t-r2-shared", name: "Shared", updatedAt: t0)
        let otherTripB = Trip(id: "t-r2-other", name: "Other", updatedAt: t0)
        let partnerPhotoB = MediaItem(id: "m-r2-owner", captureDate: t0, width: 100, height: 100, title: "Original", trip: sharedTripB, updatedAt: t0)
        partnerPhotoB.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhotoB.ownerAccountID = partnerAccount
        ctxB.insert(sharedTripB)
        ctxB.insert(otherTripB)
        ctxB.insert(partnerPhotoB)
        try ctxB.save()

        let ownerZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownersEpoch = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let ownerEngine = try CloudSyncEngine.makeForTesting(
            container: containerB,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: ownerZoneID,
                    stateFolder: folder.appending(path: "r2-1-owners-state", directoryHint: .isDirectory)
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )
        await ownerEngine.setPartnerTripsChangedHandler {
            ownersEpoch.withLock { $0 &+= 1 }
        }
        let coordBOpt = await ownerEngine.testCoordinator(for: .shared)
        let coordB = try XCTUnwrap(coordBOpt)
        let stateBOpt = await ownerEngine.testStateStore(for: .shared)
        let stateB = try XCTUnwrap(stateBOpt)
        stateB.setBase(SyncModelCoding.record(sharedTripB), recordName: SyncRecordName.make(type: .trip, id: sharedTripB.id), systemFields: nil)
        stateB.setBase(SyncModelCoding.record(partnerPhotoB), recordName: SyncRecordName.make(type: .mediaItem, id: partnerPhotoB.id), systemFields: nil)
        try stateB.flushBases()
        coordB.updateSharedKeys([SyncRecordKey(.trip, sharedTripB.id), SyncRecordKey(.mediaItem, partnerPhotoB.id)])

        partnerPhotoB.title = "Temp"
        partnerPhotoB.updatedAt = t0.addingTimeInterval(30)
        try ctxB.save()
        coordB.localRecordChanged(SyncRecordKey(.mediaItem, partnerPhotoB.id))

        partnerPhotoB.title = "Original"
        partnerPhotoB.trip = otherTripB
        partnerPhotoB.tripID = otherTripB.id
        partnerPhotoB.updatedAt = t0.addingTimeInterval(60)
        try ctxB.save()

        let outgoingB = await ownerEngine.testBuildBatchOutgoing(for: .shared, now: t0.addingTimeInterval(120))
        XCTAssertTrue(outgoingB.isEmpty)
        XCTAssertGreaterThan(
            ownersEpoch.withLock { $0 },
            0,
            "drainOutgoingBatch ownersChoices reversion on .partnerShared must bump partnerTripsEpoch after commit"
        )

        // Subtest C: Reader seqlock — if epoch advances during a read, reader must NOT stamp the post-read epoch
        // onto pre-commit rows (next read must refresh and see newly committed partner trip).
        let containerC = try makeDiskContainer(name: "r2-1-reader")
        let ctxC = ModelContext(containerC)
        let ownTripC = Trip(id: "t-r2-own", name: "Own", updatedAt: t0)
        let lateTripC = Trip(id: "t-r2-late", name: "Late Partner", updatedAt: t0)
        let ownPhotoC = MediaItem(id: "m-r2-own", captureDate: t0, width: 100, height: 100, title: "", trip: ownTripC, updatedAt: t0)
        ownPhotoC.ownerAccountID = MomentsAccount.localID
        let memC = Memory(id: "mem-r2-c", text: "Note", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: ownPhotoC)
        ctxC.insert(ownTripC)
        ctxC.insert(lateTripC)
        ctxC.insert(ownPhotoC)
        ctxC.insert(memC)
        try ctxC.save()

        let ownKey = Data(repeating: 0x9C, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let privateEngine = try CloudSyncEngine.makeForTesting(
            container: containerC,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "r2-1-reader-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    isPartner: true,
                    recordNameKey: ownKey
                )
            ],
            accounts: accounts,
            previews: previews,
            scaleEnabled: { true }
        )

        // Complete initial launch catch-up at epoch 1.
        let readerEpoch = OSAllocatedUnfairLock<(calls: Int, value: UInt64)>(initialState: (0, 1))
        await privateEngine.setPartnerTripsEpochProvider {
            readerEpoch.withLock { $0.value }
        }
        await privateEngine.phoneSyncPrepare(saved: [], deleted: [])
        await privateEngine.invalidatePartnerOthersTripsCache()

        // Simulate a concurrent writer bumping epoch 1 -> 2 between the pre-read and post-read samples
        // inside phoneCatchUp (and also inside incremental phoneSyncPrepare).
        readerEpoch.withLock { $0 = (0, 1) }
        await privateEngine.setPartnerTripsEpochProvider {
            readerEpoch.withLock { state in
                state.calls += 1
                if state.calls >= 2 { state.value = 2 }
                return state.value
            }
        }
        await privateEngine.testPhoneCatchUp(for: .own)
        let beforeLateTrips = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(beforeLateTrips, [])

        // Now the concurrent writer's partner photo is visible in SQLite at epoch 2.
        let lateCtx = ModelContext(containerC)
        let fetchedLateTrip = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "t-r2-late" }, in: lateCtx))
        let latePartnerPhoto = MediaItem(id: "m-r2-late", captureDate: t0, width: 100, height: 100, title: "", trip: fetchedLateTrip, updatedAt: t0)
        latePartnerPhoto.ownerAccountID = partnerAccount
        latePartnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        lateCtx.insert(latePartnerPhoto)
        try lateCtx.save()

        // Next incremental edit at epoch 2 must refresh (not hit stale [] cached at epoch 2) and see "t-r2-late".
        await privateEngine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, memC.id)], deleted: [])
        let afterConcurrentTrips = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(
            afterConcurrentTrips,
            ["t-r2-late"],
            "Concurrent epoch bump during read must not stamp post-read epoch onto pre-commit rows"
        )
    }

    // MARK: 15. Regression (R2-2): phoneSyncPrepare needsCatchUp invalidates store.snapshot on partnerTripsEpoch change

    func testPhoneSyncPrepareNeedsCatchUpInvalidatesSnapshotOnPartnerTripsEpochChange() async throws {
        let container = try makeDiskContainer(name: "r2-2-needscatchup")
        let ctx = ModelContext(container)

        let tripA = Trip(id: "trip-r2-A", name: "Mixed A", updatedAt: t0)
        let tripB = Trip(id: "trip-r2-B", name: "Partner B", updatedAt: t0)
        ctx.insert(tripA)
        ctx.insert(tripB)

        let ownPhoto = MediaItem(id: "m-r2-own-a", captureDate: t0, width: 100, height: 100, title: "", trip: tripA, updatedAt: t0)
        ownPhoto.ownerAccountID = MomentsAccount.localID
        let partnerPhotoA = MediaItem(id: "m-r2-partner-a", captureDate: t0, width: 100, height: 100, title: "", trip: tripA, updatedAt: t0)
        partnerPhotoA.ownerAccountID = partnerAccount
        partnerPhotoA.sourceRaw = SyncModelCoding.sharedSourceRaw
        let myMem = Memory(id: "mem-r2-2", text: "Mine", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: ownPhoto)
        ctx.insert(ownPhoto)
        ctx.insert(partnerPhotoA)
        ctx.insert(myMem)
        try ctx.save()

        let ownKey = Data(repeating: 0xAD, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: partnerAccount)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let circleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "circle-r2"), ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "r2-2-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)

        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "r2-2-shared", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    isPartner: true
                )
            ],
            accounts: accounts,
            previews: previews,
            dailyCirclesEnabled: { true },
            scaleEnabled: { true }
        )
        let privateEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "r2-2-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    isPartner: true,
                    recordNameKey: ownKey
                )
            ],
            accounts: accounts,
            previews: previews,
            dailyCirclesEnabled: { true },
            scaleEnabled: { true }
        )

        let settingsStore = try SyncStateStore(folder: folder.appending(path: "r2-2-settings", directoryHint: .isDirectory))
        let controller = SharingController(phonePushOnly: true)
        controller.testDailyCirclesEnabled = true
        controller.testSyncScaleEnabled = true
        controller.testConfigureAccountSwitchState(
            container: container,
            accountID: ownerAccount,
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(partnerAccountID: partnerAccount, role: .participant, zoneOwnerName: partnerAccount),
            ownZoneKey: ownKey,
            privateEngine: privateEngine,
            sharedEngine: sharedEngine
        )
        await controller.testWireConfiguredEngines()

        // Seed sharedEngine base for partnerPhotoA so deletion removes it from SQLite.
        let sharedStateOpt = await sharedEngine.testStateStore(for: .shared)
        let sharedState = try XCTUnwrap(sharedStateOpt)
        let photoAName = SyncRecordName.make(type: .mediaItem, id: partnerPhotoA.id)
        sharedState.setBase(SyncModelCoding.record(partnerPhotoA), recordName: photoAName, systemFields: nil)
        try sharedState.flushBases()

        // 1. Initial phoneSyncPrepare loads privateEngine.store.snapshot with partnerPhotoA ("trip-r2-A").
        await privateEngine.phoneSyncPrepare(saved: [], deleted: [])
        let initialR2Trips = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(initialR2Trips, ["trip-r2-A"])

        // 2. sharedEngine removes partnerPhotoA and adds partnerPhotoB in "trip-r2-B", bumping partnerTripsEpoch.
        let photoBName = SyncRecordName.make(type: .mediaItem, id: "m-r2-partner-b")
        let photoBRec = SyncRecord(
            type: .mediaItem,
            id: "m-r2-partner-b",
            fields: [
                SyncSchema.idField: .string("m-r2-partner-b"),
                "tripID": .reference("trip-r2-B"),
                "ownerAccountID": .string(partnerAccount),
                "kindRaw": .string(MediaKind.photo.rawValue),
                "width": .int(100),
                "height": .int(100),
                "updatedAt": .date(t0.addingTimeInterval(60))
            ]
        )
        let ckPhotoB = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: photoBRec,
                space: .shared,
                recordName: photoBName,
                zoneID: sharedZoneID,
                systemFields: nil,
                assetFileByField: { _, _ in nil }
            )
        )
        await sharedEngine.testApplyFetched(
            modifications: [ckPhotoB],
            deletions: [(id: CKRecord.ID(recordName: photoAName, zoneID: sharedZoneID), type: "MediaItem")]
        )

        // 3. Register a new phonePushOnly circle slot on privateEngine so needsCatchUp == true while localChanges is empty.
        _ = try await privateEngine.registerCircleSlot(
            CloudSyncEngine.ZoneRegistration(
                kind: .circle(id: "circle-r2"),
                zoneID: circleZoneID,
                stateFolder: folder.appending(path: "r2-2-circle", directoryHint: .isDirectory),
                phonePushOnly: true
            ),
            dailyCirclesEnabled: true
        )
        await privateEngine.phoneSyncPrepare(saved: [], deleted: [])
        let afterNeedsCatchUp = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(
            afterNeedsCatchUp,
            ["trip-r2-B"],
            "phoneSyncPrepare needsCatchUp must invalidate store.snapshot on partnerTripsEpoch change"
        )

        // 4. Subsequent incremental edit must also see ["trip-r2-B"], not poisoned ["trip-r2-A"].
        await privateEngine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, myMem.id)], deleted: [])
        let afterNextEdit = await privateEngine.testPartnerOthersTrips(for: .own)
        XCTAssertEqual(afterNextEdit, ["trip-r2-B"])
    }
}
