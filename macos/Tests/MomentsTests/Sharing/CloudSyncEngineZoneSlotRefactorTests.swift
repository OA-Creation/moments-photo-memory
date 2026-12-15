import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Verifies the S2 step-3 `CloudSyncEngine` refactor generalizing
/// `slotsBySpace` into `slotsByZoneID` + `ZoneSlotKind`:
/// 1. `ZoneSlotKind` resolution, `space`/`dailyCircleID` mapping, and
///    duplicate/mismatch registration guards;
/// 2. Equivalence tests proving identical inputs produce identical reconcile,
///    save, delete, cross-zone hold, and forget outcomes via legacy `SyncSpace`
///    and new `CKRecordZone.ID`/`ZoneSlotKind` APIs;
/// 3. Multiple `.circle(id:)` slots coexisting on one engine keyed by
///    `CKRecordZone.ID` with independent membership notifications and state.
final class CloudSyncEngineZoneSlotRefactorTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let ownKey = Data(repeating: 0x6B, count: 32)
    private let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner")
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownPreviewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
    private let alphaCircleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "circle-alpha"), ownerName: CKCurrentUserDefaultName)
    private let betaCircleZoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "circle-beta"), ownerName: CKCurrentUserDefaultName)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "CloudSyncEngineZoneSlotRefactorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func dir(_ name: String) -> URL {
        folder.appending(path: name, directoryHint: .isDirectory)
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

    // MARK: - 1. ZoneSlotKind & Registration Guards

    @MainActor
    func testZoneSlotKindMappingsAndValidationGuards() throws {
        XCTAssertEqual(ZoneSlotKind.own.space, .own)
        XCTAssertNil(ZoneSlotKind.own.dailyCircleID)
        XCTAssertEqual(ZoneSlotKind.ownPreviews.space, .ownPreviews)
        XCTAssertNil(ZoneSlotKind.ownPreviews.dailyCircleID)
        XCTAssertEqual(ZoneSlotKind.partnerShared.space, .shared)
        XCTAssertEqual(ZoneSlotKind.partnerShared.dailyCircleID, SyncModelCoding.coupleCircleID)
        XCTAssertEqual(ZoneSlotKind.circle(id: "circle-alpha").space, .circle)
        XCTAssertEqual(ZoneSlotKind.circle(id: "circle-alpha").dailyCircleID, "circle-alpha")

        XCTAssertEqual(try ZoneSlotKind.resolve(space: .own, zoneID: ownZoneID), .own)
        XCTAssertEqual(try ZoneSlotKind.resolve(space: .ownPreviews, zoneID: ownPreviewsZoneID), .ownPreviews)
        XCTAssertEqual(try ZoneSlotKind.resolve(space: .shared, zoneID: sharedZoneID), .partnerShared)
        XCTAssertEqual(try ZoneSlotKind.resolve(space: .circle, zoneID: alphaCircleZoneID), .circle(id: "circle-alpha"))

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let previews = SharedPreviewFiles(folder: dir("guards-previews"))
        let otherShared = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_partner")
        let friendAlpha = CKRecordZone.ID(zoneName: alphaCircleZoneID.zoneName, ownerName: "_friend")

        let invalidCases: [([CloudSyncEngine.ZoneRegistration], SyncDatabaseScope, CloudSyncEngineError)] = [
            ([.init(kind: .ownPreviews, zoneID: ownPreviewsZoneID, stateFolder: dir("g-prev"))], .privateDatabase, .previewZoneNotAllowedInSyncEngine),
            ([.init(kind: .circle(id: "circle-alpha"), zoneID: betaCircleZoneID, stateFolder: dir("g-mis"))], .privateDatabase, .invalidCircleZoneName(betaCircleZoneID.zoneName)),
            ([.init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("g-s1")), .init(kind: .partnerShared, zoneID: otherShared, stateFolder: dir("g-s2"))], .sharedDatabase, .duplicateZoneOrSpace),
            ([.init(kind: .circle(id: "circle-alpha"), zoneID: alphaCircleZoneID, stateFolder: dir("g-c1")), .init(kind: .circle(id: "circle-alpha"), zoneID: friendAlpha, stateFolder: dir("g-c2"))], .sharedDatabase, .duplicateZoneOrSpace)
        ]
        for (zones, scope, expected) in invalidCases {
            XCTAssertThrowsError(try CloudSyncEngine.makeForTesting(container: container, scope: scope, zones: zones, accounts: accounts, previews: previews)) { error in
                XCTAssertEqual(error as? CloudSyncEngineError, expected)
            }
        }
    }

    // MARK: - 2. Behavioral Equivalence: Reconcile, Save, Delete, Cross-Zone Hold, Forget

    private struct OutgoingSnapshot: Equatable {
        struct RecordSignature: Equatable, Hashable {
            let recordType: String
            let zoneName: String
            let ownerName: String
            let recordName: String
            let plainFields: [String: String]
            let encryptedFields: [String: String]
        }

        let saves: Set<RecordSignature>
        let deletes: Set<String>

        init(batch: (saves: [CKRecord], deletes: [CKRecord.ID])) {
            self.saves = Set(batch.saves.map { record in
                let plain = Dictionary(uniqueKeysWithValues: record.allKeys().compactMap { key in
                    record[key].map { (key, String(describing: $0)) }
                })
                let encrypted = Dictionary(uniqueKeysWithValues: record.encryptedValues.allKeys().compactMap { key in
                    record.encryptedValues[key].map { (key, String(describing: $0)) }
                })
                return RecordSignature(
                    recordType: record.recordType, zoneName: record.recordID.zoneID.zoneName,
                    ownerName: record.recordID.zoneID.ownerName, recordName: record.recordID.recordName,
                    plainFields: plain, encryptedFields: encrypted
                )
            })
            self.deletes = Set(batch.deletes.map { "\($0.zoneID.ownerName)/\($0.zoneID.zoneName)/\($0.recordName)" })
        }
    }

    @MainActor
    private func seedLibrary(in container: ModelContainer) throws {
        let ctx = container.mainContext
        let sharedTrip = Trip(id: "t-shared", name: "Lisbon", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let privateTrip = Trip(id: "t-private", name: "Home Notes", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let ownShared = MediaItem(id: "m-own-shared", captureDate: t0, width: 800, height: 600, title: "", trip: sharedTrip, updatedAt: t0, updatedBy: MomentsAccount.localID)
        ownShared.ownerAccountID = MomentsAccount.localID
        let ownPrivate = MediaItem(id: "m-own-private", captureDate: t0, width: 800, height: 600, title: "", trip: privateTrip, updatedAt: t0, updatedBy: MomentsAccount.localID)
        ownPrivate.ownerAccountID = MomentsAccount.localID
        let partnerPhoto = MediaItem(id: "m-partner", captureDate: t0, width: 800, height: 600, title: "", trip: sharedTrip, updatedAt: t0, updatedBy: "_partner")
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = "_partner"

        let ownMem = Memory(id: "mem-own", text: "Pastel de nata at dawn", author: .me, authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, updatedBy: MomentsAccount.localID, mediaItem: ownShared)
        let partnerMem = Memory(id: "mem-partner", text: "Windy tram ride", author: .partner, authorAccountID: "_partner", createdAt: t0, updatedAt: t0, updatedBy: "_partner", mediaItem: partnerPhoto)
        let coupleDaily = DailyMoment(id: "dm-couple", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID, authorDisplayName: "Owner", createdAt: t0, updatedAt: t0, remarkText: "Morning coffee")
        let friendDaily = DailyMoment(id: "dm-friend", circleID: "circle-alpha", authorAccountID: MomentsAccount.localID, authorDisplayName: "Owner", createdAt: t0, updatedAt: t0, remarkText: "Friends brunch")

        [sharedTrip, privateTrip].forEach(ctx.insert)
        [ownShared, ownPrivate, partnerPhoto].forEach(ctx.insert)
        [ownMem, partnerMem].forEach(ctx.insert)
        [coupleDaily, friendDaily].forEach(ctx.insert)
        try ctx.save()
    }

    /// Runs identical inputs through legacy `SyncSpace` and new
    /// `ZoneSlotKind`/`CKRecordZone.ID` registrations and APIs, asserting
    /// identical reconcile, save, delete, cross-zone hold, and forget outcomes.
    @MainActor
    func testReconcileSaveAndDeleteEquivalenceBetweenLegacySpaceAndZoneSlotKindAPIs() async throws {
        let legacyContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let zoneContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(contentsOf: [legacyContainer, zoneContainer])
        try seedLibrary(in: legacyContainer)
        try seedLibrary(in: zoneContainer)

        let legacyEngine = try CloudSyncEngine.makeForTesting(
            container: legacyContainer, scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: dir("leg-shared")),
                .init(space: .own, zoneID: ownZoneID, stateFolder: dir("leg-own"), recordNameKey: ownKey)
            ],
            excludedZoneIDs: [ownPreviewsZoneID], accounts: accounts, previews: SharedPreviewFiles(folder: dir("leg-previews"))
        )
        let zoneEngine = try CloudSyncEngine.makeForTesting(
            container: zoneContainer, scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("zone-shared")),
                .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("zone-own"), recordNameKey: ownKey)
            ],
            excludedZoneIDs: [ownPreviewsZoneID], accounts: accounts, previews: SharedPreviewFiles(folder: dir("zone-previews"))
        )

        // 1. Initial reconcile: identical ReconcileOutput & outgoing saves.
        let legOut = await legacyEngine.reconcile(sharingScope: .selectedTrips(["t-shared"]))
        let zoneOut = await zoneEngine.reconcile(sharingScope: .selectedTrips(["t-shared"]))
        XCTAssertEqual(legOut.didReconcileOwn, zoneOut.didReconcileOwn)
        XCTAssertEqual(legOut.allowStrayPreviewCleanup, zoneOut.allowStrayPreviewCleanup)
        XCTAssertEqual(legOut.desiredOwnMediaIDs, zoneOut.desiredOwnMediaIDs)
        XCTAssertEqual(legOut.desiredOwnMediaIDs, ["m-own-shared", "m-own-private"])
        XCTAssertEqual(Set(legOut.ownPreviewSources.map(\.mediaID)), Set(zoneOut.ownPreviewSources.map(\.mediaID)))

        let legShared1 = OutgoingSnapshot(batch: await legacyEngine.testBuildOutgoingRecords(for: .shared, now: t0))
        let zoneShared1 = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forZoneID: sharedZoneID, now: t0))
        let kindShared1 = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forKind: .partnerShared, now: t0))
        XCTAssertEqual(legShared1, zoneShared1)
        XCTAssertEqual(zoneShared1, kindShared1)

        let legOwn1 = OutgoingSnapshot(batch: await legacyEngine.testBuildOutgoingRecords(for: .own, now: t0))
        let zoneOwn1 = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forZoneID: ownZoneID, now: t0))
        XCTAssertEqual(legOwn1, zoneOwn1)

        let sharedMIDs = Set(zoneShared1.saves.compactMap { $0.plainFields[SyncSchema.idField] })
        XCTAssertTrue(sharedMIDs.isSuperset(of: ["t-shared", "m-own-shared", "mem-own", "dm-couple"]))
        XCTAssertTrue(sharedMIDs.isDisjoint(with: ["t-private", "m-own-private", "dm-friend"]))
        let ownMIDs = Set(zoneOwn1.saves.compactMap { $0.encryptedFields[SyncSchema.idField] })
        XCTAssertTrue(ownMIDs.isSuperset(of: ["t-shared", "t-private", "m-own-shared", "m-own-private", "mem-own"]))
        XCTAssertTrue(ownMIDs.isDisjoint(with: ["m-partner", "dm-couple", "dm-friend"]))

        // 2. Confirm saves and verify base keys match across space, zoneID, and kind lookups.
        let legSavedS = Set(await legacyEngine.testSendAndConfirmNextBatch(for: .shared, now: t0))
        let zoneSavedS = Set(await zoneEngine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0))
        XCTAssertEqual(legSavedS, zoneSavedS)
        XCTAssertFalse(zoneSavedS.isEmpty)
        let legSavedO = Set(await legacyEngine.testSendAndConfirmNextBatch(for: .own, now: t0))
        let zoneSavedO = Set(await zoneEngine.testSendAndConfirmNextBatch(forZoneID: ownZoneID, now: t0))
        XCTAssertEqual(legSavedO, zoneSavedO)
        XCTAssertFalse(zoneSavedO.isEmpty)

        let legSharedKeys = await legacyEngine.currentZoneKeys(space: .shared)
        let zoneSharedKeys = await zoneEngine.currentZoneKeys(zoneID: sharedZoneID)
        let kindSharedKeys = await zoneEngine.currentZoneKeys(kind: .partnerShared)
        XCTAssertEqual(legSharedKeys, zoneSharedKeys)
        XCTAssertEqual(zoneSharedKeys, kindSharedKeys)
        let legOwnKeys = await legacyEngine.currentZoneKeys(space: .own)
        let zoneOwnKeys = await zoneEngine.currentZoneKeys(zoneID: ownZoneID)
        let kindOwnKeys = await zoneEngine.currentZoneKeys(kind: .own)
        XCTAssertEqual(legOwnKeys, zoneOwnKeys)
        XCTAssertEqual(zoneOwnKeys, kindOwnKeys)

        // 3. Unshare `t-shared` and delete `mem-own` locally -> identical outgoing deletes.
        let legMem = try XCTUnwrap(legacyContainer.mainContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-own" })).first)
        let legDeletedID = legMem.persistentModelID
        legacyContainer.mainContext.delete(legMem)
        try legacyContainer.mainContext.save()

        let zoneMem = try XCTUnwrap(zoneContainer.mainContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-own" })).first)
        let zoneDeletedID = zoneMem.persistentModelID
        zoneContainer.mainContext.delete(zoneMem)
        try zoneContainer.mainContext.save()

        await legacyEngine.testMarkZoneComplete(for: .shared)
        await legacyEngine.testMarkZoneComplete(for: .own)
        await zoneEngine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await zoneEngine.testMarkZoneComplete(forZoneID: ownZoneID)
        _ = await legacyEngine.reconcile(sharingScope: .selectedTrips([]), localChanges: SyncLocalChanges(deleted: [legDeletedID]))
        _ = await zoneEngine.reconcile(sharingScope: .selectedTrips([]), localChanges: SyncLocalChanges(deleted: [zoneDeletedID]))

        let legShared2 = OutgoingSnapshot(batch: await legacyEngine.testBuildOutgoingRecords(for: .shared, now: t0))
        let zoneShared2 = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forZoneID: sharedZoneID, now: t0))
        XCTAssertEqual(legShared2, zoneShared2)
        XCTAssertFalse(zoneShared2.deletes.isEmpty)

        let legOwn2 = OutgoingSnapshot(batch: await legacyEngine.testBuildOutgoingRecords(for: .own, now: t0))
        let zoneOwn2 = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forZoneID: ownZoneID, now: t0))
        XCTAssertEqual(legOwn2, zoneOwn2)
        XCTAssertEqual(zoneOwn2.deletes.count, 1)

        // 4. Remote shared-zone drop keeps local trip while own holds it; own drop removes it.
        let sharedDel = (id: CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t-shared"), zoneID: sharedZoneID), type: "Trip")
        let ownDel = (id: CKRecord.ID(recordName: OwnZoneRecordName.make(type: .trip, wireID: "t-shared", key: ownKey), zoneID: ownZoneID), type: "OwnTrip")
        await legacyEngine.testApplyFetched(modifications: [], deletions: [sharedDel])
        await zoneEngine.testApplyFetched(modifications: [], deletions: [sharedDel])
        XCTAssertEqual(try legacyContainer.mainContext.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\.id)])).map(\.id), ["t-private", "t-shared"])
        XCTAssertEqual(try zoneContainer.mainContext.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\.id)])).map(\.id), ["t-private", "t-shared"])

        await legacyEngine.testApplyFetched(modifications: [], deletions: [ownDel])
        await zoneEngine.testApplyFetched(modifications: [], deletions: [ownDel])
        XCTAssertEqual(try legacyContainer.mainContext.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\.id)])).map(\.id), ["t-private"])
        XCTAssertEqual(try zoneContainer.mainContext.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\.id)])).map(\.id), ["t-private"])

        // 5. Forgetting shared zone clears only shared, leaving own intact.
        try await legacyEngine.forget(space: .shared)
        try await zoneEngine.forget(zoneID: sharedZoneID)
        let legSharedStatus = await legacyEngine.status(for: .shared)
        let zoneSharedStatus = await zoneEngine.status(for: sharedZoneID)
        XCTAssertEqual(legSharedStatus.pendingCount, 0)
        XCTAssertEqual(zoneSharedStatus.pendingCount, 0)
        let legOwnAfter = await legacyEngine.currentZoneKeys(space: .own)
        let zoneOwnAfter = await zoneEngine.currentZoneKeys(zoneID: ownZoneID)
        XCTAssertEqual(legOwnAfter, zoneOwnAfter)
        XCTAssertFalse(zoneOwnAfter.isEmpty)
    }

    @MainActor
    func testPhonePushOnlySaveAndDeleteEquivalenceAcrossLegacyAndZoneIDAPIs() async throws {
        let legacyContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let zoneContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(contentsOf: [legacyContainer, zoneContainer])

        let legacyEngine = try CloudSyncEngine.makeForTesting(
            container: legacyContainer, scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: dir("ph-leg-s"), phonePushOnly: true),
                .init(space: .own, zoneID: ownZoneID, stateFolder: dir("ph-leg-o"), phonePushOnly: true, recordNameKey: ownKey)
            ],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("ph-leg-p"))
        )
        let zoneEngine = try CloudSyncEngine.makeForTesting(
            container: zoneContainer, scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("ph-z-s"), phonePushOnly: true),
                .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("ph-z-o"), phonePushOnly: true, recordNameKey: ownKey)
            ],
            accounts: accounts, previews: SharedPreviewFiles(folder: dir("ph-z-p"))
        )

        var photoRec = SyncRecord(type: .mediaItem, id: "m-phone-1")
        photoRec["kindRaw"] = .string("photo")
        photoRec["width"] = .int(600)
        photoRec["height"] = .int(400)
        photoRec["isScreenshot"] = .bool(false)
        photoRec["ownerAccountID"] = .string("_owner")
        photoRec["updatedAt"] = .date(t0)
        photoRec["updatedBy"] = .string("_owner")
        photoRec[SyncSchema.idField] = .string("m-phone-1")
        photoRec[SyncSchema.formatField] = .int(1)
        let sharedPhotoCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(from: photoRec, space: .shared, recordName: SyncRecordName.make(type: .mediaItem, id: "m-phone-1"), zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }))
        let ownPhotoCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(from: photoRec, space: .own, recordName: OwnZoneRecordName.make(type: .mediaItem, wireID: "m-phone-1", key: ownKey), zoneID: ownZoneID, systemFields: nil, assetFile: { _ in nil }))
        await legacyEngine.testApplyFetched(modifications: [sharedPhotoCK, ownPhotoCK])
        await zoneEngine.testApplyFetched(modifications: [sharedPhotoCK, ownPhotoCK])

        for container in [legacyContainer, zoneContainer] {
            let photo = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-phone-1" })).first)
            container.mainContext.insert(Memory(id: "mem-phone-1", text: "Quick phone note", author: .me, authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, updatedBy: MomentsAccount.localID, mediaItem: photo))
            try container.mainContext.save()
        }

        let memKey = SyncRecordKey(.memory, "mem-phone-1")
        await legacyEngine.phoneSyncPrepare(saved: [memKey], deleted: [])
        await zoneEngine.phoneSyncPrepare(saved: [memKey], deleted: [])

        let legSharedSaves = OutgoingSnapshot(batch: await legacyEngine.testBuildOutgoingRecords(for: .shared, now: t0))
        let zoneSharedSaves = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forZoneID: sharedZoneID, now: t0))
        let legOwnSaves = OutgoingSnapshot(batch: await legacyEngine.testBuildOutgoingRecords(for: .own, now: t0))
        let zoneOwnSaves = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forZoneID: ownZoneID, now: t0))
        XCTAssertEqual(legSharedSaves, zoneSharedSaves)
        XCTAssertEqual(zoneSharedSaves.saves.count, 1)
        XCTAssertEqual(legOwnSaves, zoneOwnSaves)
        XCTAssertEqual(zoneOwnSaves.saves.count, 1)

        _ = await legacyEngine.testSendAndConfirmNextBatch(for: .shared, now: t0)
        _ = await legacyEngine.testSendAndConfirmNextBatch(for: .own, now: t0)
        _ = await zoneEngine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)
        _ = await zoneEngine.testSendAndConfirmNextBatch(forZoneID: ownZoneID, now: t0)

        for container in [legacyContainer, zoneContainer] {
            if let mem = try container.mainContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-phone-1" })).first {
                container.mainContext.delete(mem)
                try container.mainContext.save()
            }
        }
        await legacyEngine.phoneSyncPrepare(saved: [], deleted: [memKey])
        await zoneEngine.phoneSyncPrepare(saved: [], deleted: [memKey])

        let legSharedDel = OutgoingSnapshot(batch: await legacyEngine.testBuildOutgoingRecords(for: .shared, now: t0))
        let zoneSharedDel = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forZoneID: sharedZoneID, now: t0))
        let legOwnDel = OutgoingSnapshot(batch: await legacyEngine.testBuildOutgoingRecords(for: .own, now: t0))
        let zoneOwnDel = OutgoingSnapshot(batch: await zoneEngine.testBuildOutgoingRecords(forZoneID: ownZoneID, now: t0))
        XCTAssertEqual(legSharedDel, zoneSharedDel)
        XCTAssertEqual(zoneSharedDel.deletes.count, 1)
        XCTAssertEqual(legOwnDel, zoneOwnDel)
        XCTAssertEqual(zoneOwnDel.deletes.count, 1)
    }

    // MARK: - 3. Multiple Circle Slots Coexisting by ZoneID

    @MainActor
    func testMultiCircleSlotsCoexistIndependentlyKeyedByZoneID() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)

        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("mc-shared"), phonePushOnly: true),
                .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("mc-own"), phonePushOnly: true, recordNameKey: ownKey),
                .init(kind: .circle(id: "circle-alpha"), zoneID: alphaCircleZoneID, stateFolder: dir("mc-alpha"), phonePushOnly: true, dailyBelongs: { $0.id.hasPrefix("alpha-") }),
                .init(kind: .circle(id: "circle-beta"), zoneID: betaCircleZoneID, stateFolder: dir("mc-beta"), phonePushOnly: true, dailyBelongs: { $0.id.hasPrefix("beta-") })
            ],
            excludedZoneIDs: [ownPreviewsZoneID], accounts: accounts, previews: SharedPreviewFiles(folder: dir("mc-previews"))
        )

        let registeredIDs = await engine.registeredZoneIDs
        XCTAssertEqual(registeredIDs, [sharedZoneID, ownZoneID, alphaCircleZoneID, betaCircleZoneID])
        let alphaKind = await engine.slotKind(for: alphaCircleZoneID)
        let betaKind = await engine.slotKind(for: betaCircleZoneID)
        XCTAssertEqual(alphaKind, .circle(id: "circle-alpha"))
        XCTAssertEqual(betaKind, .circle(id: "circle-beta"))
        let alphaZone = await engine.zoneID(for: .circle(id: "circle-alpha"))
        let betaZone = await engine.zoneID(for: .circle(id: "circle-beta"))
        XCTAssertEqual(alphaZone, alphaCircleZoneID)
        XCTAssertEqual(betaZone, betaCircleZoneID)

        let membershipEvents = OSAllocatedUnfairLock<[CKRecordZone.ID: (kind: ZoneSlotKind, keys: Set<SyncRecordKey>)]>(initialState: [:])
        await engine.setZoneMembershipByZoneHandler { zoneID, kind, keys in
            membershipEvents.withLock { $0[zoneID] = (kind, keys) }
        }

        let alphaCK = try makeCircleDailyCK(id: "alpha-fetched", author: "_friendA", remark: "From alpha", zoneID: alphaCircleZoneID)
        let betaCK = try makeCircleDailyCK(id: "beta-fetched", author: "_friendB", remark: "From beta", zoneID: betaCircleZoneID)
        await engine.testApplyFetched(modifications: [alphaCK, betaCK], deletions: [])

        let alphaKeys = await engine.currentZoneKeys(zoneID: alphaCircleZoneID)
        let betaKeys = await engine.currentZoneKeys(zoneID: betaCircleZoneID)
        XCTAssertEqual(alphaKeys, [SyncRecordKey(.dailyMoment, "alpha-fetched")])
        XCTAssertEqual(betaKeys, [SyncRecordKey(.dailyMoment, "beta-fetched")])

        let recorded = membershipEvents.withLock { $0 }
        XCTAssertEqual(recorded[alphaCircleZoneID]?.kind, .circle(id: "circle-alpha"))
        XCTAssertEqual(recorded[alphaCircleZoneID]?.keys, [SyncRecordKey(.dailyMoment, "alpha-fetched")])
        XCTAssertEqual(recorded[betaCircleZoneID]?.kind, .circle(id: "circle-beta"))
        XCTAssertEqual(recorded[betaCircleZoneID]?.keys, [SyncRecordKey(.dailyMoment, "beta-fetched")])

        container.mainContext.insert(DailyMoment(id: "alpha-local", circleID: "circle-alpha", authorAccountID: MomentsAccount.localID, authorDisplayName: "Owner", createdAt: t0, updatedAt: t0, remarkText: "Local alpha"))
        container.mainContext.insert(DailyMoment(id: "beta-local", circleID: "circle-beta", authorAccountID: MomentsAccount.localID, authorDisplayName: "Owner", createdAt: t0, updatedAt: t0, remarkText: "Local beta"))
        try container.mainContext.save()

        await engine.phoneSyncPrepare(saved: [SyncRecordKey(.dailyMoment, "alpha-local"), SyncRecordKey(.dailyMoment, "beta-local")], deleted: [])
        let alphaOut = await engine.testBuildOutgoingRecords(forZoneID: alphaCircleZoneID, now: t0)
        let betaOut = await engine.testBuildOutgoingRecords(forZoneID: betaCircleZoneID, now: t0)
        XCTAssertEqual(alphaOut.saves.map { $0[SyncSchema.idField] as? String }, ["alpha-local"])
        XCTAssertEqual(alphaOut.saves.map(\.recordID.zoneID), [alphaCircleZoneID])
        XCTAssertEqual(betaOut.saves.map { $0[SyncSchema.idField] as? String }, ["beta-local"])
        XCTAssertEqual(betaOut.saves.map(\.recordID.zoneID), [betaCircleZoneID])

        try await engine.forget(zoneID: alphaCircleZoneID)
        let alphaStatusAfter = await engine.status(for: alphaCircleZoneID)
        let betaStatusAfter = await engine.status(for: betaCircleZoneID)
        let alphaKeysAfter = await engine.currentZoneKeys(zoneID: alphaCircleZoneID)
        let betaKeysAfter = await engine.currentZoneKeys(zoneID: betaCircleZoneID)
        XCTAssertEqual(alphaStatusAfter.pendingCount, 0)
        XCTAssertTrue(alphaKeysAfter.isEmpty)
        XCTAssertEqual(betaStatusAfter.pendingCount, 1)
        XCTAssertEqual(betaKeysAfter, [SyncRecordKey(.dailyMoment, "beta-fetched")])
    }
}
