import CloudKit
import Foundation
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

    // MARK: 2. buildBatch fallback save when ownersChoices reverts pending edit

    func testBuildBatchSavesOwnersChoicesCorrectionWhenOutgoingIsEmpty() async throws {
        let container = try makeDiskContainer(name: "owners-choices")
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
                    stateFolder: folder.appending(path: "owners-state", directoryHint: .isDirectory)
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
        try state.flushBases()
        coordinator.updateSharedKeys([SyncRecordKey(.trip, "t-shared"), SyncRecordKey(.mediaItem, "m-partner")])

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

        // Mirroring with scale ON does 0 local lookups and leaves the edit untouched until buildBatch.
        let lookupsBeforeMirror = await engine.testStoreRecordLookupCount()
        let mirrored = await engine.testMirrorPendingRegistrations(for: .shared)
        let lookupsAfterMirror = await engine.testStoreRecordLookupCount()
        XCTAssertEqual(mirrored, [.save(recordName: baseName)])
        XCTAssertEqual(lookupsAfterMirror, lookupsBeforeMirror)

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

            // Now partner arrives with a new MediaItem in a third trip via applyFetched -> invalidates cache.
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

            // Next Memory edit refreshes cache and sees t-partner-c.
            await engineOn.phoneSyncPrepare(saved: [SyncRecordKey(.memory, "mem-1")], deleted: [])
            let onFetches3 = await engineOn.testPartnerOthersTripsFetchCount()
            let onTrips3 = await engineOn.testPartnerOthersTrips(for: .own)
            XCTAssertEqual(onFetches3, 2, "Fetched MediaItem must invalidate cachedPartnerOthersTrips")
            XCTAssertTrue(onTrips3.contains("t-partner-c"))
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

    // MARK: 7. SharingController.removeReceivedRecords off-main equivalence & own preservation

    func testRemoveReceivedRecordsOffMainEquivalenceAndOwnPreservation() async throws {
        func populate(_ container: ModelContainer, previews: SharedPreviewFiles) throws {
            let ctx = ModelContext(container)
            let partnerPlace = Place(id: "place-partner", name: "Partner Cafe", kind: .spot)
            let ownPlace = Place(id: "place-own", name: "Own Cafe", kind: .spot)
            let partnerTrip = Trip(id: "t-partner-only", name: "Partner Only", updatedAt: t0)
            let mixedTrip = Trip(id: "t-mixed", name: "Mixed", updatedAt: t0)
            ctx.insert(partnerPlace)
            ctx.insert(ownPlace)
            ctx.insert(partnerTrip)
            ctx.insert(mixedTrip)

            let partnerItem = MediaItem(
                id: "m-partner-rm",
                captureDate: t0,
                width: 100,
                height: 100,
                source: .file,
                tripID: partnerTrip.id,
                place: partnerPlace,
                trip: partnerTrip,
                localDayKey: "2026-04-01"
            )
            partnerItem.sourceRaw = SyncModelCoding.sharedSourceRaw
            partnerItem.ownerAccountID = partnerAccount

            let ownZoneItem = MediaItem(
                id: "m-own-zone-keep",
                captureDate: t0,
                width: 100,
                height: 100,
                source: .file,
                tripID: mixedTrip.id,
                place: ownPlace,
                trip: mixedTrip,
                localDayKey: "2026-05-01"
            )
            ownZoneItem.sourceRaw = SyncModelCoding.sharedSourceRaw
            ownZoneItem.ownerAccountID = MomentsAccount.localID

            let localItem = MediaItem(
                id: "m-local-keep",
                captureDate: t0,
                width: 100,
                height: 100,
                source: .file,
                tripID: mixedTrip.id,
                place: ownPlace,
                trip: mixedTrip,
                localDayKey: "2026-05-01"
            )
            localItem.ownerAccountID = MomentsAccount.localID
            ctx.insert(partnerItem)
            ctx.insert(ownZoneItem)
            ctx.insert(localItem)

            let partnerMem = Memory(id: "mem-partner", text: "Hers", author: .partner, authorAccountID: partnerAccount, mediaItem: partnerItem)
            let ownMem = Memory(id: "mem-own", text: "Mine", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: ownZoneItem)
            ctx.insert(partnerMem)
            ctx.insert(ownMem)

            let pNote = PhotoNote(id: "pn-p", mediaID: partnerItem.id, authorAccountID: partnerAccount, text: "note", status: .done)
            let oNote = PhotoNote(id: "pn-o", mediaID: ownZoneItem.id, authorAccountID: MomentsAccount.localID, text: "note", status: .done)
            let tag = Tag(id: "tag-1", displayName: "Trip")

            for model in [
                Comment(id: "c-partner", memoryID: partnerMem.id, text: "c", authorAccountID: partnerAccount, createdAt: t0),
                Comment(id: "c-own", memoryID: ownMem.id, text: "c2", authorAccountID: MomentsAccount.localID, createdAt: t0),
                Favorite(mediaID: partnerItem.id, accountID: partnerAccount, isFavorite: true, mediaItem: partnerItem),
                Favorite(mediaID: ownZoneItem.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: ownZoneItem),
                Moments.PlaceOverride(mediaID: partnerItem.id, accountID: partnerAccount, nameOverride: "P", mediaItem: partnerItem),
                pNote,
                oNote,
                PlaceNote(id: "pln-p", placeName: "Partner Cafe", text: "latte", authorAccountID: partnerAccount, sourceNoteID: pNote.id),
                PlaceNote(id: "pln-o", placeName: "Own Cafe", text: "tea", authorAccountID: MomentsAccount.localID),
                CollectionMemory(id: "cm-p", scope: .trip, scopeKey: partnerTrip.id, text: "t", authorAccountID: partnerAccount),
                CollectionMemory(id: "cm-o", scope: .trip, scopeKey: mixedTrip.id, text: "t2", authorAccountID: MomentsAccount.localID),
                UserGroupItem(id: "ugi-p", groupID: "g1", mediaID: partnerItem.id, addedBy: partnerAccount),
                UserGroupItem(id: "ugi-o", groupID: "g1", mediaID: ownZoneItem.id, addedBy: MomentsAccount.localID),
                FaceObservation(id: "f-p", mediaID: partnerItem.id, rect: (0, 0, 0.5, 0.5), embedding: Data(), cropData: Data(), quality: 0.9),
                FaceObservation(id: "f-o", mediaID: ownZoneItem.id, rect: (0, 0, 0.5, 0.5), embedding: Data(), cropData: Data(), quality: 0.9),
                FaceScanRecord(id: partnerItem.id),
                FaceScanRecord(id: ownZoneItem.id),
                tag
            ] as [any PersistentModel] {
                ctx.insert(model)
            }
            partnerItem.addTag(tag, context: ctx)
            try ctx.save()

            _ = try previews.write(Data([1, 2, 3]), mediaID: partnerItem.id)
            _ = try previews.write(Data([4, 5, 6]), mediaID: ownZoneItem.id)
        }

        let containerOff = try makeDiskContainer(name: "rm-off")
        let containerOn = try makeDiskContainer(name: "rm-on")
        let previewsOff = SharedPreviewFiles(folder: folder.appending(path: "rm-previews-off", directoryHint: .isDirectory))
        let previewsOn = SharedPreviewFiles(folder: folder.appending(path: "rm-previews-on", directoryHint: .isDirectory))
        try populate(containerOff, previews: previewsOff)
        try populate(containerOn, previews: previewsOn)

        // OFF (sync) vs ON (Task.detached off-main)
        try SharingController.removeReceivedRecords(in: containerOff, previews: previewsOff, removeThumbnails: false)
        let removedOn = try await Task.detached(priority: .userInitiated) {
            try SharingController.removeReceivedRecordsOffMain(in: containerOn, previews: previewsOn)
        }.value

        XCTAssertEqual(removedOn, ["m-partner-rm"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewsOn.url(mediaID: "m-partner-rm").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: previewsOn.url(mediaID: "m-own-zone-keep").path))

        func snapshotIDs(_ container: ModelContainer) throws -> [String: [String]] {
            let ctx = ModelContext(container)
            return [
                "media": try ctx.fetch(FetchDescriptor<MediaItem>()).map(\.id).sorted(),
                "trips": try ctx.fetch(FetchDescriptor<Trip>()).map(\.id).sorted(),
                "memories": try ctx.fetch(FetchDescriptor<Memory>()).map(\.id).sorted(),
                "comments": try ctx.fetch(FetchDescriptor<Comment>()).map(\.id).sorted(),
                "favorites": try ctx.fetch(FetchDescriptor<Favorite>()).compactMap(\.mediaID).sorted(),
                "placeOverrides": try ctx.fetch(FetchDescriptor<Moments.PlaceOverride>()).compactMap(\.mediaID).sorted(),
                "mediaTags": try ctx.fetch(FetchDescriptor<MediaTag>()).compactMap(\.mediaID).sorted(),
                "photoNotes": try ctx.fetch(FetchDescriptor<PhotoNote>()).map(\.id).sorted(),
                "placeNotes": try ctx.fetch(FetchDescriptor<PlaceNote>()).map(\.id).sorted(),
                "collectionMemories": try ctx.fetch(FetchDescriptor<CollectionMemory>()).map(\.id).sorted(),
                "groupItems": try ctx.fetch(FetchDescriptor<UserGroupItem>()).map(\.id).sorted(),
                "faces": try ctx.fetch(FetchDescriptor<FaceObservation>()).map(\.id).sorted(),
                "faceScans": try ctx.fetch(FetchDescriptor<FaceScanRecord>()).map(\.id).sorted()
            ]
        }

        let idsOff = try snapshotIDs(containerOff)
        let idsOn = try snapshotIDs(containerOn)
        XCTAssertEqual(idsOn, idsOff)
        XCTAssertEqual(idsOn["media"], ["m-local-keep", "m-own-zone-keep"])
        XCTAssertEqual(idsOn["trips"], ["t-mixed"])

        // Also exercise SharingController's async removeReceivedRecords() with testSyncScaleEnabled = true.
        let controllerContainer = try makeDiskContainer(name: "rm-controller")
        try populate(controllerContainer, previews: previewsOn)
        let settingsStore = try SyncStateStore(folder: folder.appending(path: "rm-settings", directoryHint: .isDirectory))
        let controller = SharingController()
        controller.testSyncScaleEnabled = true
        controller.testConfigureAccountSwitchState(
            container: controllerContainer,
            accountID: ownerAccount,
            settingsStore: settingsStore,
            settings: SyncStateStore.Settings(role: .participant)
        )
        try await controller.testRemoveReceivedRecords()
        let controllerIDs = try snapshotIDs(controllerContainer)
        XCTAssertEqual(controllerIDs["media"], ["m-local-keep", "m-own-zone-keep"])
    }

    // MARK: 8. ThumbnailCache.handleMemoryPressure() -> SharingController -> evictColdSyncShards()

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
}
