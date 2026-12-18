import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Falsifiable tests for V13-5:
/// 1. `CloudSyncEngine` flag gate when `CoupleRitualsFlag` is OFF (zero upload,
///    zero fetch/apply, `isKnownAsIs == true` on direct read, zero deletions,
///    and `hasRemainingOwnZoneRecords == false`) vs ON (full sync + private-photo
///    capsule isolation).
/// 2. `SharingController.removeReceivedRecords` across all 17 tables (removing
///    partner rituals and orphans on removed photos/memories, keeping 100% of
///    own rituals, clearing dangling `tripID`/`linkedTripID`/`visitedTripID`).
/// 3. `OwnZoneGhostEviction` protecting capsule-attached photos, cleaning
///    dangling stamps, and gating `moments.capsule.openedIDs`.
@MainActor
final class CoupleRitualEngineGateAndLeaveTests: XCTestCase {
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private let ownKey = Data(repeating: 0x3C, count: 32)
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private var tempFolder: URL!
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        tempFolder = FileManager.default.temporaryDirectory
            .appending(path: "moments-v13-5-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: tempFolder)
        super.tearDown()
    }

    private func makeContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    private func makeEngine(
        container: ModelContainer,
        folderName: String,
        coupleRitualsEnabled: @escaping @Sendable () -> Bool
    ) throws -> CloudSyncEngine {
        let root = tempFolder.appending(path: folderName, directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: root.appending(path: "previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let zones: [CloudSyncEngine.ZoneRegistration] = [
            .init(
                space: .shared,
                zoneID: sharedZoneID,
                stateFolder: root.appending(path: "shared", directoryHint: .isDirectory)
            ),
            .init(
                space: .own,
                zoneID: ownZoneID,
                stateFolder: root.appending(path: "own", directoryHint: .isDirectory),
                recordNameKey: ownKey
            ),
        ]
        return try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: zones,
            accounts: accounts,
            previews: previews,
            coupleRitualsEnabled: coupleRitualsEnabled
        )
    }

    // MARK: - 1. CloudSyncEngine Flag Gate (OFF blocks upload, direct-read, fetch/apply, deletions; ON syncs + isolates private capsule)

    func testCloudSyncEngineCoupleRitualsFlagGateBlocksAllPathsWhenOffAndSyncsWhenOn() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext

        // Seed shared trip + private trip + all 4 ritual types + openedIDs decision.
        let sharedTrip = Trip(id: "t-shared", name: "Shared", updatedAt: t0)
        let privateTrip = Trip(id: "t-private", name: "Private", updatedAt: t0)
        let sharedPhoto = MediaItem(id: "m-shared", captureDate: t0, width: 800, height: 600, trip: sharedTrip, updatedAt: t0)
        let privatePhoto = MediaItem(id: "m-private", captureDate: t0, width: 800, height: 600, trip: privateTrip, updatedAt: t0)
        let sharedMemory = Memory(id: "mem-shared", text: "Shared memory", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: sharedPhoto)
        let stamp = MemoryStamp(memoryID: "mem-shared", accountID: SyncAccountMap.localAlias, stampKindRaw: MemoryStampKind.love.rawValue, changedAt: t0)
        let standaloneCap = TimeCapsule(id: "cap-standalone", text: "Standalone sealed", unlockDayKey: "2028-06-15", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let sharedPhotoCap = TimeCapsule(id: "cap-shared-photo", mediaID: "m-shared", tripID: "t-shared", text: "Shared photo sealed", unlockDayKey: "2028-06-15", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let privatePhotoCap = TimeCapsule(id: "cap-private-photo", mediaID: "m-private", text: "Private photo sealed", unlockDayKey: "2028-06-15", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let milestone = MilestoneDate(id: MilestoneDate.togetherStartID, title: "Together", kind: .togetherStart, dayKey: "2022-06-15", createdAt: t0, updatedAt: t0)
        let wishlist = WishlistPlace(id: "wish-1", displayName: "Synthetic Harbor", reason: "Autumn light", createdAt: t0, updatedAt: t0)
        let openedDecision = LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-opened-1"])))),
            updatedAt: t0
        )
        ctx.insert(sharedTrip)
        ctx.insert(privateTrip)
        ctx.insert(sharedPhoto)
        ctx.insert(privatePhoto)
        ctx.insert(sharedMemory)
        ctx.insert(stamp)
        ctx.insert(standaloneCap)
        ctx.insert(sharedPhotoCap)
        ctx.insert(privatePhotoCap)
        ctx.insert(milestone)
        ctx.insert(wishlist)
        ctx.insert(openedDecision)
        try ctx.save()

        // 1A) Flag OFF: reconcile queues ZERO couple-ritual records on either `.shared` or `.own`.
        let engineOff = try makeEngine(container: container, folderName: "flag-off", coupleRitualsEnabled: { false })
        await engineOff.testMarkZoneComplete(forZoneID: sharedZoneID)
        await engineOff.testMarkZoneComplete(forZoneID: ownZoneID)
        await engineOff.reconcile(sharingScope: .selectedTrips(["t-shared"]))

        let sharedPendingOff = await engineOff.testPendingKeys(for: sharedZoneID)
        let ownPendingOff = await engineOff.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(sharedPendingOff.saves.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty, "flag OFF must queue 0 couple rituals in .shared")
        XCTAssertTrue(ownPendingOff.saves.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty, "flag OFF must queue 0 couple rituals in .own")

        // 1B) Flag OFF direct-read `isKnownAsIs` skips all 4 ritual types + `openedIDs` so full payloads are never fetched.
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let incomingSharedRituals: [SyncRecord] = [
            SyncRecord(type: .memoryStamp, id: "mem-shared:\(partnerAccount)", fields: [
                "memoryID": .reference("mem-shared"), "accountID": .string(partnerAccount),
                "stampKindRaw": .string("hug"), "changedAt": .date(t0),
            ]),
            SyncRecord(type: .timeCapsule, id: "cap-from-partner", fields: [
                "authorAccountID": .string(partnerAccount), "text": .string("Partner sealed"),
                "unlockDayKey": .string("2028-09-01"), "sealedAt": .date(t0),
                "createdAt": .date(t0), "updatedAt": .date(t0),
            ]),
            SyncRecord(type: .milestoneDate, id: "ms-from-partner", fields: [
                "title": .string("Anniversary"), "kindRaw": .string("anniversary"),
                "dayKey": .string("2023-06-15"), "repeatsYearly": .bool(true),
                "createdByAccountID": .string(partnerAccount), "createdAt": .date(t0), "updatedAt": .date(t0),
            ]),
            SyncRecord(type: .wishlistPlace, id: "wish-from-partner", fields: [
                "displayName": .string("Kyoto"), "proposedByAccountID": .string(partnerAccount),
                "createdAt": .date(t0), "updatedAt": .date(t0),
            ]),
        ]
        var sharedCKRecords: [CKRecord] = []
        for rec in incomingSharedRituals {
            var wire = accounts.toWire(rec)
            wire.fields[SyncSchema.idField] = .string(wire.id)
            let ck = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: wire, space: .shared,
                recordName: SyncRecordName.make(type: rec.type, id: wire.id),
                zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil }
            ))
            sharedCKRecords.append(ck)
            let known = await engineOff.testIsKnownAsIs(ck, in: .shared)
            XCTAssertTrue(known, "flag OFF must treat \(rec.type.rawValue) as known-as-is to avoid fetching")
        }

        // Also verify OwnPeopleGroup for `moments.capsule.openedIDs` is skipped when flag OFF.
        let incomingOpened = SyncRecord(type: .peopleGroup, id: CrossDeviceSyncKeys.capsuleOpenedIDsRecordID, fields: [
            SyncSchema.idField: .string(CrossDeviceSyncKeys.capsuleOpenedIDsRecordID),
            "name": .string(CrossDeviceSyncKeys.capsuleOpenedIDsKey),
            "memberPersonIDs": .string(#"["cap-from-other-mac"]"#),
            "sortOrder": .int(-1),
            "ownerAccountID": .string(ownerAccount),
            "updatedAt": .date(t0.addingTimeInterval(60)),
        ])
        let openedCKName = OwnZoneRecordName.make(type: .peopleGroup, wireID: incomingOpened.id, key: ownKey)
        let openedCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: incomingOpened, space: .own, recordName: openedCKName, zoneID: ownZoneID, systemFields: nil, assetFile: { _ in nil }
        ))
        let openedKnownOff = await engineOff.testIsKnownAsIs(openedCK, in: .own)
        XCTAssertTrue(openedKnownOff, "flag OFF must skip OwnPeopleGroup openedIDs during direct read")

        // 1C) Flag OFF `applyFetched` applies ZERO incoming ritual modifications and ZERO deletions.
        let ownStampCKName = OwnZoneRecordName.make(type: .memoryStamp, wireID: "mem-shared:\(ownerAccount)", key: ownKey)
        await engineOff.testApplyFetched(
            modifications: sharedCKRecords + [openedCK],
            deletions: [(id: CKRecord.ID(recordName: ownStampCKName, zoneID: ownZoneID), type: "OwnMemoryStamp")]
        )
        let partnerStampID = "mem-shared:\(partnerAccount)"
        let checkCtx = ModelContext(container)
        XCTAssertNil(try SyncModelCoding.find(MemoryStamp.self, #Predicate { $0.id == partnerStampID }, in: checkCtx))
        XCTAssertNil(try SyncModelCoding.find(TimeCapsule.self, #Predicate { $0.id == "cap-from-partner" }, in: checkCtx))
        XCTAssertNil(try SyncModelCoding.find(MilestoneDate.self, #Predicate { $0.id == "ms-from-partner" }, in: checkCtx))
        XCTAssertNil(try SyncModelCoding.find(WishlistPlace.self, #Predicate { $0.id == "wish-from-partner" }, in: checkCtx))
        let openedRowOff = try XCTUnwrap(try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == "moments.capsule.openedIDs" }, in: checkCtx))
        XCTAssertEqual(CrossDeviceSyncKeys.decodeStringSet(LibraryDecisions.decode(openedRowOff.value)), ["cap-opened-1"])

        // 1D) Own-zone-only ritual container: `hasRemainingOwnZoneRecords` is false while OFF, true while ON.
        let ritualOnlyContainer = try makeContainer()
        ritualOnlyContainer.mainContext.insert(MilestoneDate(id: "ms-only", title: "Only", dayKey: "2024-01-01", createdAt: t0, updatedAt: t0))
        try ritualOnlyContainer.mainContext.save()
        let ritualOnlyOff = try makeEngine(container: ritualOnlyContainer, folderName: "ritual-only-off", coupleRitualsEnabled: { false })
        let hasOwnOff = await ritualOnlyOff.testHasRemainingOwnZoneRecords()
        XCTAssertFalse(hasOwnOff, "flag OFF must report zero remaining own-zone records when only rituals exist")
        let ritualOnlyOn = try makeEngine(container: ritualOnlyContainer, folderName: "ritual-only-on", coupleRitualsEnabled: { true })
        let hasOwnOn = await ritualOnlyOn.testHasRemainingOwnZoneRecords()
        XCTAssertTrue(hasOwnOn, "flag ON must report remaining own-zone records when own rituals exist")

        // 1E) Flag ON: reconcile queues shared rituals (excluding private-photo capsule from `.shared`),
        // and `applyFetched` applies incoming partner rituals + unions `openedIDs`.
        let engineOn = try makeEngine(container: container, folderName: "flag-on", coupleRitualsEnabled: { true })
        await engineOn.testMarkZoneComplete(forZoneID: sharedZoneID)
        await engineOn.testMarkZoneComplete(forZoneID: ownZoneID)
        await engineOn.reconcile(sharingScope: .selectedTrips(["t-shared"]))

        let sharedPendingOn = await engineOn.testPendingKeys(for: sharedZoneID)
        let ownPendingOn = await engineOn.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(sharedPendingOn.saves.contains(SyncRecordKey(.memoryStamp, stamp.id)))
        XCTAssertTrue(sharedPendingOn.saves.contains(SyncRecordKey(.timeCapsule, standaloneCap.id)))
        XCTAssertTrue(sharedPendingOn.saves.contains(SyncRecordKey(.timeCapsule, sharedPhotoCap.id)))
        XCTAssertFalse(sharedPendingOn.saves.contains(SyncRecordKey(.timeCapsule, privatePhotoCap.id)), "private-photo capsule must never enter .shared")
        XCTAssertTrue(sharedPendingOn.saves.contains(SyncRecordKey(.milestoneDate, milestone.id)))
        XCTAssertTrue(sharedPendingOn.saves.contains(SyncRecordKey(.wishlistPlace, wishlist.id)))
        XCTAssertTrue(ownPendingOn.saves.contains(SyncRecordKey(.timeCapsule, privatePhotoCap.id)), "private-photo capsule stays in .own")
        XCTAssertTrue(ownPendingOn.saves.contains(SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)))

        await engineOn.testApplyFetched(modifications: sharedCKRecords + [openedCK])
        let verifyCtx = ModelContext(container)
        XCTAssertNotNil(try SyncModelCoding.find(MemoryStamp.self, #Predicate { $0.id == partnerStampID }, in: verifyCtx))
        XCTAssertNotNil(try SyncModelCoding.find(TimeCapsule.self, #Predicate { $0.id == "cap-from-partner" }, in: verifyCtx))
        XCTAssertNotNil(try SyncModelCoding.find(MilestoneDate.self, #Predicate { $0.id == "ms-from-partner" }, in: verifyCtx))
        XCTAssertNotNil(try SyncModelCoding.find(WishlistPlace.self, #Predicate { $0.id == "wish-from-partner" }, in: verifyCtx))
        let openedRowOn = try XCTUnwrap(try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == "moments.capsule.openedIDs" }, in: verifyCtx))
        XCTAssertEqual(
            CrossDeviceSyncKeys.decodeStringSet(LibraryDecisions.decode(openedRowOn.value)),
            ["cap-from-other-mac", "cap-opened-1"]
        )
    }

    // MARK: - 2. Leave-Sharing 17-Table Cleanup (Q3: partner rituals removed, own rituals preserved, dangling trip links cleared)

    func testRemoveReceivedRecordsCleansAll17TablesKeepingOwnRitualsAndClearingDanglingTripRefs() throws {
        let container = try makeContainer()
        let ctx = container.mainContext

        let partnerTrip = Trip(id: "t-partner", name: "Partner Trip", updatedAt: t0)
        let ownTrip = Trip(id: "t-own", name: "Own Trip", updatedAt: t0)
        let partnerPhoto = MediaItem(id: "m-partner", captureDate: t0, width: 800, height: 600, source: .file, trip: partnerTrip, updatedAt: t0)
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = partnerAccount
        let ownPhoto = MediaItem(id: "m-own", captureDate: t0, width: 800, height: 600, source: .file, trip: ownTrip, updatedAt: t0)
        ownPhoto.ownerAccountID = SyncAccountMap.localAlias

        let partnerMem = Memory(id: "mem-partner", text: "Partner words", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaItem: partnerPhoto)
        let ownMem = Memory(id: "mem-own", text: "Own words", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: ownPhoto)

        // MemoryStamps: 3 cases (partner on own mem -> delete, own on partner mem -> delete orphan, own on own mem -> keep).
        let partnerStampOnOwnMem = MemoryStamp(memoryID: "mem-own", accountID: partnerAccount, stampKindRaw: MemoryStampKind.hug.rawValue, changedAt: t0)
        let ownStampOnPartnerMem = MemoryStamp(memoryID: "mem-partner", accountID: SyncAccountMap.localAlias, stampKindRaw: MemoryStampKind.love.rawValue, changedAt: t0)
        let ownStampOnOwnMem = MemoryStamp(memoryID: "mem-own", accountID: SyncAccountMap.localAlias, stampKindRaw: MemoryStampKind.laughed.rawValue, changedAt: t0)

        // TimeCapsules: partner standalone -> delete, partner on own photo -> delete, own on partner photo -> delete orphan,
        // own standalone with partner tripID -> keep & clear tripID, own on own photo with own tripID -> keep & keep tripID.
        let partnerStandaloneCap = TimeCapsule(id: "cap-p-standalone", authorAccountID: partnerAccount, text: "Partner", unlockDayKey: "2028-01-01", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let partnerOnOwnPhotoCap = TimeCapsule(id: "cap-p-on-own", mediaID: "m-own", authorAccountID: partnerAccount, text: "Partner on own", unlockDayKey: "2028-01-01", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let ownOnPartnerPhotoCap = TimeCapsule(id: "cap-own-on-p", mediaID: "m-partner", tripID: "t-partner", authorAccountID: SyncAccountMap.localAlias, text: "Orphan", unlockDayKey: "2028-01-01", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let ownStandaloneDanglingTripCap = TimeCapsule(id: "cap-own-dangling-trip", tripID: "t-partner", authorAccountID: SyncAccountMap.localAlias, text: "Keep", unlockDayKey: "2028-01-01", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let ownSurvivingPhotoCap = TimeCapsule(id: "cap-own-keep", mediaID: "m-own", tripID: "t-own", authorAccountID: SyncAccountMap.localAlias, text: "Keep too", unlockDayKey: "2028-01-01", sealedAt: t0, createdAt: t0, updatedAt: t0)

        // MilestoneDates: partner -> delete, own with dangling partner trip -> keep & clear linkedTripID, own with own trip -> keep & keep linkedTripID.
        let partnerMilestone = MilestoneDate(id: MilestoneDate.togetherStartID, title: "Partner Start", kind: .togetherStart, dayKey: "2022-06-15", linkedTripID: "t-partner", createdByAccountID: partnerAccount, createdAt: t0, updatedAt: t0)
        let ownMilestoneDangling = MilestoneDate(id: "ms-own-dangling", title: "Own Dangling", dayKey: "2023-01-01", linkedTripID: "t-partner", createdByAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0)
        let ownMilestoneKeep = MilestoneDate(id: "ms-own-keep", title: "Own Keep", dayKey: "2024-01-01", linkedTripID: "t-own", createdByAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0)

        // WishlistPlaces: partner -> delete, own with dangling partner trip -> keep & clear visitedTripID, own with own trip -> keep & keep visitedTripID.
        let partnerWish = WishlistPlace(id: "wp-partner", displayName: "Partner Wish", proposedByAccountID: partnerAccount, visitedTripID: "t-partner", createdAt: t0, updatedAt: t0)
        let ownWishDangling = WishlistPlace(id: "wp-own-dangling", displayName: "Own Dangling", proposedByAccountID: SyncAccountMap.localAlias, visitedTripID: "t-partner", createdAt: t0, updatedAt: t0)
        let ownWishKeep = WishlistPlace(id: "wp-own-keep", displayName: "Own Keep", proposedByAccountID: SyncAccountMap.localAlias, visitedTripID: "t-own", createdAt: t0, updatedAt: t0)

        ctx.insert(partnerTrip)
        ctx.insert(ownTrip)
        ctx.insert(partnerPhoto)
        ctx.insert(ownPhoto)
        ctx.insert(partnerMem)
        ctx.insert(ownMem)
        ctx.insert(partnerStampOnOwnMem)
        ctx.insert(ownStampOnPartnerMem)
        ctx.insert(ownStampOnOwnMem)
        ctx.insert(partnerStandaloneCap)
        ctx.insert(partnerOnOwnPhotoCap)
        ctx.insert(ownOnPartnerPhotoCap)
        ctx.insert(ownStandaloneDanglingTripCap)
        ctx.insert(ownSurvivingPhotoCap)
        ctx.insert(partnerMilestone)
        ctx.insert(ownMilestoneDangling)
        ctx.insert(ownMilestoneKeep)
        ctx.insert(partnerWish)
        ctx.insert(ownWishDangling)
        ctx.insert(ownWishKeep)
        try ctx.save()

        try SharingController.removeReceivedRecords(in: container, previews: nil, removeThumbnails: false)

        let verify = ModelContext(container)
        XCTAssertEqual(try verify.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Trip>()).map(\.id), ["t-own"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<MemoryStamp>()).map(\.id), [ownStampOnOwnMem.id])

        let keptCapsules = try verify.fetch(FetchDescriptor<TimeCapsule>()).sorted { $0.id < $1.id }
        XCTAssertEqual(keptCapsules.map(\.id), ["cap-own-dangling-trip", "cap-own-keep"])
        let clearedCap = try XCTUnwrap(keptCapsules.first { $0.id == "cap-own-dangling-trip" })
        XCTAssertNil(clearedCap.tripID)
        XCTAssertGreaterThan(clearedCap.updatedAt, t0)
        XCTAssertEqual(keptCapsules.first { $0.id == "cap-own-keep" }?.tripID, "t-own")

        let keptMilestones = try verify.fetch(FetchDescriptor<MilestoneDate>()).sorted { $0.id < $1.id }
        XCTAssertEqual(keptMilestones.map(\.id), ["ms-own-dangling", "ms-own-keep"])
        let clearedMs = try XCTUnwrap(keptMilestones.first { $0.id == "ms-own-dangling" })
        XCTAssertNil(clearedMs.linkedTripID)
        XCTAssertGreaterThan(clearedMs.updatedAt, t0)
        XCTAssertEqual(clearedMs.updatedBy, MomentsAccount.localID)
        XCTAssertEqual(keptMilestones.first { $0.id == "ms-own-keep" }?.linkedTripID, "t-own")

        let keptWishes = try verify.fetch(FetchDescriptor<WishlistPlace>()).sorted { $0.id < $1.id }
        XCTAssertEqual(keptWishes.map(\.id), ["wp-own-dangling", "wp-own-keep"])
        let clearedWish = try XCTUnwrap(keptWishes.first { $0.id == "wp-own-dangling" })
        XCTAssertNil(clearedWish.visitedTripID)
        XCTAssertGreaterThan(clearedWish.updatedAt, t0)
        XCTAssertEqual(clearedWish.updatedBy, MomentsAccount.localID)
        XCTAssertEqual(keptWishes.first { $0.id == "wp-own-keep" }?.visitedTripID, "t-own")
    }

    // MARK: - 3. OwnZoneGhostEviction protects capsule photos, cleans dangling stamps, and gates openedIDs

    func testOwnZoneGhostEvictionProtectsCapsulePhotoAndGatesOpenedIDs() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext

        // Photo 1: unbacked synced own photo WITH a sealed TimeCapsule -> MUST be protected from ghost eviction.
        let protectedPhoto = MediaItem(id: "m-capsule-protected", captureDate: t0, width: 800, height: 600, source: .file, updatedAt: t0)
        protectedPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        protectedPhoto.ownerAccountID = SyncAccountMap.localAlias
        let capsule = TimeCapsule(id: "cap-protect", mediaID: "m-capsule-protected", text: "Sealed words protect photo", unlockDayKey: "2028-01-01", sealedAt: t0, createdAt: t0, updatedAt: t0)

        // Photo 2: unbacked synced own photo with empty memory + dangling stamp -> evicted along with its stamp.
        let ghostPhoto = MediaItem(id: "m-ghost", captureDate: t0, width: 800, height: 600, source: .file, updatedAt: t0)
        ghostPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        ghostPhoto.ownerAccountID = SyncAccountMap.localAlias
        let emptyMem = Memory(id: "mem-empty", text: "   ", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: ghostPhoto)
        let danglingStamp = MemoryStamp(memoryID: "mem-empty", accountID: SyncAccountMap.localAlias, stampKindRaw: MemoryStampKind.love.rawValue, changedAt: t0)

        ctx.insert(protectedPhoto)
        ctx.insert(capsule)
        ctx.insert(ghostPhoto)
        ctx.insert(emptyMem)
        ctx.insert(danglingStamp)
        try ctx.save()

        let baseKeys: Set<SyncRecordKey> = [
            SyncRecordKey(.mediaItem, "m-capsule-protected"),
            SyncRecordKey(.mediaItem, "m-ghost"),
        ]
        let outcome = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: ctx,
            ownZoneBaseKeys: baseKeys,
            otherZonesHold: { _ in false },
            previews: nil,
            avatars: nil,
            photosSource: nil,
            coupleRitualsEnabled: true
        )
        try ctx.save()
        XCTAssertEqual(outcome.evictedMediaCount, 1)
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m-capsule-protected"])
        XCTAssertTrue(try ctx.fetch(FetchDescriptor<MemoryStamp>()).isEmpty, "dangling stamp on evicted ghost memory must be cleaned")

        // Pure shell library with only `moments.capsule.openedIDs`: untouched when flag OFF, evicted when flag ON.
        let shellContainer = try makeContainer()
        let shellCtx = shellContainer.mainContext
        shellCtx.insert(LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-1"])))),
            updatedAt: t0
        ))
        try shellCtx.save()

        let openedBase: Set<SyncRecordKey> = [SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)]
        let offRes = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: shellCtx, ownZoneBaseKeys: openedBase, otherZonesHold: { _ in false },
            previews: nil, avatars: nil, photosSource: nil, coupleRitualsEnabled: false
        )
        try shellCtx.save()
        XCTAssertEqual(offRes.evictedDecisionCount, 0)
        XCTAssertEqual(try shellCtx.fetch(FetchDescriptor<LocalDecision>()).count, 1)

        let onRes = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: shellCtx, ownZoneBaseKeys: openedBase, otherZonesHold: { _ in false },
            previews: nil, avatars: nil, photosSource: nil, coupleRitualsEnabled: true
        )
        try shellCtx.save()
        XCTAssertEqual(onRes.evictedDecisionCount, 1)
        XCTAssertTrue(try shellCtx.fetch(FetchDescriptor<LocalDecision>()).isEmpty)
    }

    // MARK: - 4. Review Fix (1): SyncLibrarySnapshot invalidates on live CoupleRitualsFlag toggles

    func testLiveFlagToggleInvalidatesSyncLibrarySnapshotWithoutDeletingOpenedIDs() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let openedKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)

        ctx.insert(MilestoneDate(id: MilestoneDate.togetherStartID, title: "Together", kind: .togetherStart, dayKey: "2022-06-15", createdAt: t0, updatedAt: t0))
        ctx.insert(LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-opened-1"])))),
            updatedAt: t0
        ))
        try ctx.save()

        let flag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let engine = try makeEngine(
            container: container,
            folderName: "live-snapshot-toggle",
            coupleRitualsEnabled: { flag.withLock { $0 } }
        )
        await engine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await engine.testMarkZoneComplete(forZoneID: ownZoneID)

        // Part A (OFF -> ON): prime SyncLibrarySnapshot while OFF, then flip ON with zero new SwiftData edits.
        await engine.reconcile(sharingScope: .selectedTrips([]))
        let ownPendingOff = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertFalse(ownPendingOff.saves.contains(openedKey), "flag OFF must not queue openedIDs")

        flag.withLock { $0 = true }
        await engine.reconcile(sharingScope: .selectedTrips([]))
        let ownPendingAfterOn = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(
            ownPendingAfterOn.saves.contains(openedKey),
            "OFF -> ON on a live engine must invalidate SyncLibrarySnapshot and queue moments.capsule.openedIDs"
        )

        // Confirm initial ON upload so `openedKey` and `MilestoneDate` live in ownSlot.state.base & scopeKeys.
        _ = await engine.testSendAndConfirmNextBatch(forZoneID: ownZoneID, now: t0)
        _ = await engine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)
        let ownPendingSynced = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(ownPendingSynced.saves.isEmpty && ownPendingSynced.deletes.isEmpty)

        // Part B (ON -> OFF + unrelated LocalDecision save -> ON): must NEVER queue a CloudKit DELETE for openedIDs
        // and must cause zero resend storm for unchanged rituals.
        flag.withLock { $0 = false }
        let unrelated = LocalDecision(
            key: CrossDeviceSyncKeys.recentReadActivityIDs,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["act-1"])))),
            updatedAt: t0.addingTimeInterval(30)
        )
        ctx.insert(unrelated)
        try ctx.save()
        let unrelatedChanges = SyncLocalChanges(saved: [unrelated.persistentModelID])
        await engine.reconcile(sharingScope: .selectedTrips([]), localChanges: unrelatedChanges)
        let ownPendingWhileOff = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertFalse(ownPendingWhileOff.deletes.contains(openedKey), "flag OFF must never delete openedIDs")
        XCTAssertFalse(ownPendingWhileOff.saves.contains(openedKey), "flag OFF must never save openedIDs")

        flag.withLock { $0 = true }
        await engine.reconcile(sharingScope: .selectedTrips([]))
        let ownPendingBackOn = await engine.testPendingKeys(for: ownZoneID)
        let sharedPendingBackOn = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertFalse(
            ownPendingBackOn.deletes.contains(openedKey),
            "ON -> OFF -> ON must NEVER queue a server DELETE for moments.capsule.openedIDs"
        )
        XCTAssertTrue(
            ownPendingBackOn.saves.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty,
            "unchanged rituals must not trigger a resend storm on ON -> OFF -> ON"
        )
        XCTAssertTrue(
            sharedPendingBackOn.saves.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty
                && sharedPendingBackOn.deletes.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty,
            "unchanged shared rituals must produce 0 saves and 0 deletes on ON -> OFF -> ON"
        )
    }

    // MARK: - 5. Review Fix (2): phonePushOnly slots read CoupleRitualsFlag live (OFF -> ON -> OFF)

    func testPhonePushOnlyEngineRespectsLiveCoupleRitualsFlagToggle() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext

        let milestone = MilestoneDate(id: MilestoneDate.togetherStartID, title: "Together", kind: .togetherStart, dayKey: "2022-06-15", createdAt: t0, updatedAt: t0)
        let wishlist = WishlistPlace(id: "wp-phone", displayName: "Synthetic Harbor", reason: "Sunset", createdAt: t0, updatedAt: t0)
        let capsule = TimeCapsule(id: "cap-phone", text: "Phone sealed note", unlockDayKey: "2028-06-15", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let opened = LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-opened-phone"])))),
            updatedAt: t0
        )
        ctx.insert(milestone)
        ctx.insert(wishlist)
        ctx.insert(capsule)
        ctx.insert(opened)
        try ctx.save()

        let flag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let root = tempFolder.appending(path: "phone-push-live", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: root.appending(path: "previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let zones: [CloudSyncEngine.ZoneRegistration] = [
            .init(
                space: .shared,
                zoneID: sharedZoneID,
                stateFolder: root.appending(path: "shared", directoryHint: .isDirectory),
                phonePushOnly: true
            ),
            .init(
                space: .own,
                zoneID: ownZoneID,
                stateFolder: root.appending(path: "own", directoryHint: .isDirectory),
                phonePushOnly: true,
                recordNameKey: ownKey
            ),
        ]
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: zones,
            accounts: accounts,
            previews: previews,
            coupleRitualsEnabled: { flag.withLock { $0 } }
        )
        await engine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await engine.testMarkZoneComplete(forZoneID: ownZoneID)

        let msKey = SyncRecordKey(.milestoneDate, milestone.id)
        let wpKey = SyncRecordKey(.wishlistPlace, wishlist.id)
        let capKey = SyncRecordKey(.timeCapsule, capsule.id)
        let openedKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)

        // 1) Initialized while OFF: both phonePushOnly slots block all couple rituals + openedIDs.
        await engine.phoneSyncPrepare(saved: [msKey, wpKey, capKey, openedKey], deleted: [])
        await engine.testPhoneCatchUp(for: .shared)
        await engine.testPhoneCatchUp(for: .own)
        let sharedOff = await engine.testPendingKeys(for: sharedZoneID)
        let ownOff = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(sharedOff.saves.isEmpty, "phonePushOnly .shared must queue 0 saves while flag OFF")
        XCTAssertTrue(ownOff.saves.isEmpty, "phonePushOnly .own must queue 0 saves while flag OFF")

        // 2) Flip OFF -> ON on the SAME live engine: both slots immediately permit uploads.
        flag.withLock { $0 = true }
        await engine.phoneSyncPrepare(saved: [msKey, wpKey, capKey, openedKey], deleted: [])
        await engine.testPhoneCatchUp(for: .shared)
        await engine.testPhoneCatchUp(for: .own)
        let sharedOn = await engine.testPendingKeys(for: sharedZoneID)
        let ownOn = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(sharedOn.saves.contains(msKey), "phonePushOnly .shared must upload MilestoneDate after OFF -> ON")
        XCTAssertTrue(sharedOn.saves.contains(wpKey), "phonePushOnly .shared must upload WishlistPlace after OFF -> ON")
        XCTAssertTrue(sharedOn.saves.contains(capKey), "phonePushOnly .shared must upload TimeCapsule after OFF -> ON")
        XCTAssertTrue(ownOn.saves.contains(openedKey), "phonePushOnly .own must upload moments.capsule.openedIDs after OFF -> ON")
        XCTAssertTrue(ownOn.saves.contains(msKey), "phonePushOnly .own must upload own MilestoneDate after OFF -> ON")

        _ = await engine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)
        _ = await engine.testSendAndConfirmNextBatch(forZoneID: ownZoneID, now: t0)

        // 3) Flip ON -> OFF on the SAME live engine: new ritual writes are blocked again.
        flag.withLock { $0 = false }
        let wp2 = WishlistPlace(id: "wp-phone-off-again", displayName: "Blocked Harbor", createdAt: t0.addingTimeInterval(60), updatedAt: t0.addingTimeInterval(60))
        ctx.insert(wp2)
        try ctx.save()
        let wp2Key = SyncRecordKey(.wishlistPlace, wp2.id)
        await engine.phoneSyncPrepare(saved: [wp2Key], deleted: [])
        await engine.testPhoneCatchUp(for: .shared)
        await engine.testPhoneCatchUp(for: .own)
        let sharedOffAgain = await engine.testPendingKeys(for: sharedZoneID)
        let ownOffAgain = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertFalse(sharedOffAgain.saves.contains(wp2Key), "phonePushOnly .shared must block new rituals after ON -> OFF")
        XCTAssertFalse(ownOffAgain.saves.contains(wp2Key), "phonePushOnly .own must block new rituals after ON -> OFF")
    }

    // MARK: - 6. Review Fix (4) + Combined ON -> OFF -> ON Live-Toggle Regression

    func testLiveFlagOnOffOnPreservesHoldsOpenedIDsAndPhonePushGate() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext

        let wishlist = WishlistPlace(id: "wp-held-live", displayName: "Held Harbor", reason: "Partner deleted", createdAt: t0, updatedAt: t0)
        let milestone = MilestoneDate(id: MilestoneDate.togetherStartID, title: "Together", kind: .togetherStart, dayKey: "2022-06-15", createdAt: t0, updatedAt: t0)
        let opened = LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-live-1"])))),
            updatedAt: t0
        )
        ctx.insert(wishlist)
        ctx.insert(milestone)
        ctx.insert(opened)
        try ctx.save()

        let wpKey = SyncRecordKey(.wishlistPlace, wishlist.id)
        let msKey = SyncRecordKey(.milestoneDate, milestone.id)
        let openedKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)

        let flag = OSAllocatedUnfairLock<Bool>(initialState: true)
        let macEngine = try makeEngine(
            container: container,
            folderName: "combined-mac-live",
            coupleRitualsEnabled: { flag.withLock { $0 } }
        )
        await macEngine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await macEngine.testMarkZoneComplete(forZoneID: ownZoneID)

        // Companion phonePushOnly engine sharing the same live flag closure.
        let phoneRoot = tempFolder.appending(path: "combined-phone-live", directoryHint: .isDirectory)
        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: phoneRoot.appending(path: "shared", directoryHint: .isDirectory), phonePushOnly: true),
                .init(space: .own, zoneID: ownZoneID, stateFolder: phoneRoot.appending(path: "own", directoryHint: .isDirectory), phonePushOnly: true, recordNameKey: ownKey),
            ],
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: SharedPreviewFiles(folder: phoneRoot.appending(path: "previews", directoryHint: .isDirectory)),
            coupleRitualsEnabled: { flag.withLock { $0 } }
        )
        await phoneEngine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await phoneEngine.testMarkZoneComplete(forZoneID: ownZoneID)

        // 1) ON: Mac syncs wishlist, milestone, and openedIDs into `.shared` and `.own`.
        await macEngine.reconcile(sharingScope: .selectedTrips([]))
        let sharedSent = await macEngine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)
        _ = await macEngine.testSendAndConfirmNextBatch(forZoneID: ownZoneID, now: t0)
        XCTAssertTrue(sharedSent.contains(SyncRecordName.make(type: .wishlistPlace, id: wishlist.id)))

        // Partner deletes `wp-held-live` from `.shared` while `.own` still holds it -> held back.
        let wpRecordName = SyncRecordName.make(type: .wishlistPlace, id: wishlist.id)
        await macEngine.testApplyFetched(
            modifications: [],
            deletions: [(id: CKRecord.ID(recordName: wpRecordName, zoneID: sharedZoneID), type: SyncRecordType.wishlistPlace.rawValue)]
        )
        let heldBeforeOff = await macEngine.testCoordinator(for: .shared)?.heldBackKeys.contains(wpKey) ?? false
        XCTAssertTrue(heldBeforeOff, "partner deletion while .own holds wishlist must hold key back in .shared")

        // 2) Flip ON -> OFF: write unrelated LocalDecision to exercise SyncLibrarySnapshot reread while OFF,
        // run Mac reconcile (calls releaseHolds), and verify phonePushOnly rejects new ritual writes.
        flag.withLock { $0 = false }
        let unrelated = LocalDecision(
            key: CrossDeviceSyncKeys.recentReadActivityIDs,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["act-live"])))),
            updatedAt: t0.addingTimeInterval(30)
        )
        ctx.insert(unrelated)
        try ctx.save()
        await macEngine.reconcile(sharingScope: .selectedTrips([]), localChanges: SyncLocalChanges(saved: [unrelated.persistentModelID]))

        let heldAfterOff = await macEngine.testCoordinator(for: .shared)?.heldBackKeys.contains(wpKey) ?? false
        XCTAssertTrue(heldAfterOff, "releaseHolds while flag OFF must keep held-back wishlist key")

        await phoneEngine.phoneSyncPrepare(saved: [msKey, openedKey], deleted: [])
        let phoneSharedWhileOff = await phoneEngine.testPendingKeys(for: sharedZoneID)
        let phoneOwnWhileOff = await phoneEngine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(
            phoneSharedWhileOff.saves.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty,
            "phonePushOnly .shared must block couple rituals while OFF"
        )
        XCTAssertTrue(
            phoneOwnWhileOff.saves.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty,
            "phonePushOnly .own must block couple rituals and openedIDs while OFF"
        )

        // 3) Flip back OFF -> ON:
        //    - Fix (4): `wp-held-live` stays held back and is NOT resurrected into `.shared`.
        //    - Fix (1): `openedIDs` is NOT deleted from `.own` and unchanged rituals produce 0 saves / 0 deletes.
        //    - Fix (2): `phonePushOnly` immediately resumes uploading rituals + `openedIDs`.
        flag.withLock { $0 = true }
        await macEngine.reconcile(sharingScope: .selectedTrips([]))
        let macSharedBackOn = await macEngine.testPendingKeys(for: sharedZoneID)
        let macOwnBackOn = await macEngine.testPendingKeys(for: ownZoneID)
        XCTAssertFalse(macSharedBackOn.saves.contains(wpKey), "held-back partner-deleted wishlist must NEVER resurrect into .shared")
        XCTAssertFalse(macOwnBackOn.deletes.contains(openedKey), "moments.capsule.openedIDs must NEVER be deleted on ON -> OFF -> ON")
        XCTAssertTrue(macSharedBackOn.saves.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty, "no resend storm in .shared")
        XCTAssertTrue(macOwnBackOn.saves.filter { SyncCoordinator.isCoupleRitualKey($0) }.isEmpty, "no resend storm in .own")

        await phoneEngine.phoneSyncPrepare(saved: [msKey, openedKey], deleted: [])
        let phoneSharedBackOn = await phoneEngine.testPendingKeys(for: sharedZoneID)
        let phoneOwnBackOn = await phoneEngine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(phoneSharedBackOn.saves.contains(msKey), "phonePushOnly .shared must resume uploading after OFF -> ON")
        XCTAssertTrue(phoneOwnBackOn.saves.contains(openedKey), "phonePushOnly .own must resume uploading openedIDs after OFF -> ON")
    }

    // MARK: - 7. Review Fix (3): OwnZoneGhostEviction flag-OFF protection & fail-closed fetch error

    func testOwnZoneGhostEvictionFlagOffPreservesAllRitualsAndFetchErrorFailsClosed() async throws {
        struct SimulatedFetchError: Error {}

        // Part A: Flag OFF must NEVER evict MemoryStamp, empty TimeCapsule, MilestoneDate,
        // WishlistPlace, or LocalDecision(capsuleOpenedIDs) even when a ghost photo is evicted.
        let offContainer = try makeContainer()
        let offCtx = offContainer.mainContext
        let ghostPhoto = MediaItem(id: "m-ghost-off", captureDate: t0, width: 800, height: 600, source: .file, updatedAt: t0)
        ghostPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        ghostPhoto.ownerAccountID = SyncAccountMap.localAlias
        let emptyMem = Memory(id: "mem-empty-off", text: "   ", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: ghostPhoto)
        let stampOff = MemoryStamp(memoryID: "mem-empty-off", accountID: SyncAccountMap.localAlias, stampKindRaw: MemoryStampKind.love.rawValue, changedAt: t0)
        let emptyCapOff = TimeCapsule(id: "cap-empty-off", mediaID: "m-ghost-off", text: "   ", unlockDayKey: "2028-06-15", sealedAt: t0, createdAt: t0, updatedAt: t0)
        let msOff = MilestoneDate(id: "ms-off", title: "Off Milestone", kind: .custom, dayKey: "2024-05-01", createdAt: t0, updatedAt: t0)
        let wpOff = WishlistPlace(id: "wp-off", displayName: "Off Harbor", createdAt: t0, updatedAt: t0)
        let openedOff = LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-off-1"])))),
            updatedAt: t0
        )
        offCtx.insert(ghostPhoto)
        offCtx.insert(emptyMem)
        offCtx.insert(stampOff)
        offCtx.insert(emptyCapOff)
        offCtx.insert(msOff)
        offCtx.insert(wpOff)
        offCtx.insert(openedOff)
        try offCtx.save()

        let offOutcome = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: offCtx,
            ownZoneBaseKeys: [
                SyncRecordKey(.mediaItem, "m-ghost-off"),
                SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID),
            ],
            otherZonesHold: { _ in false },
            previews: nil,
            avatars: nil,
            photosSource: nil,
            coupleRitualsEnabled: false
        )
        try offCtx.save()
        XCTAssertEqual(offOutcome.evictedMediaCount, 1)
        XCTAssertEqual(try offCtx.fetch(FetchDescriptor<MemoryStamp>()).map(\.id), [stampOff.id], "flag OFF must not evict MemoryStamp")
        XCTAssertEqual(try offCtx.fetch(FetchDescriptor<TimeCapsule>()).map(\.id), ["cap-empty-off"], "flag OFF must not evict empty TimeCapsule")
        XCTAssertEqual(try offCtx.fetch(FetchDescriptor<MilestoneDate>()).map(\.id), ["ms-off"], "flag OFF must not evict MilestoneDate")
        XCTAssertEqual(try offCtx.fetch(FetchDescriptor<WishlistPlace>()).map(\.id), ["wp-off"], "flag OFF must not evict WishlistPlace")
        XCTAssertEqual(try offCtx.fetch(FetchDescriptor<LocalDecision>()).map(\.key), [CrossDeviceSyncKeys.capsuleOpenedIDsKey], "flag OFF must not evict openedIDs decision")

        // Part B: Flag ON with surviving own standalone rituals preserves all rituals AND keeps
        // `hasAnySurvivingOwnContent == true` so `moments.capsule.openedIDs` is NOT evicted.
        let onContainer = try makeContainer()
        let onCtx = onContainer.mainContext
        onCtx.insert(TimeCapsule(id: "cap-own-standalone", text: "Standalone", unlockDayKey: "2028-06-15", sealedAt: t0, createdAt: t0, updatedAt: t0))
        onCtx.insert(MilestoneDate(id: "ms-own-keep", title: "Keep", kind: .custom, dayKey: "2024-06-15", createdAt: t0, updatedAt: t0))
        onCtx.insert(WishlistPlace(id: "wp-own-keep", displayName: "Keep Bay", createdAt: t0, updatedAt: t0))
        onCtx.insert(LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-own-standalone"])))),
            updatedAt: t0
        ))
        try onCtx.save()

        let onOutcome = try await OwnZoneGhostEviction.evictUnbackedGhosts(
            in: onCtx,
            ownZoneBaseKeys: [SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)],
            otherZonesHold: { _ in false },
            previews: nil,
            avatars: nil,
            photosSource: nil,
            coupleRitualsEnabled: true
        )
        try onCtx.save()
        XCTAssertEqual(onOutcome.evictedDecisionCount, 0, "surviving own rituals must keep hasAnySurvivingOwnContent true and preserve openedIDs")
        XCTAssertEqual(try onCtx.fetch(FetchDescriptor<TimeCapsule>()).map(\.id), ["cap-own-standalone"])
        XCTAssertEqual(try onCtx.fetch(FetchDescriptor<MilestoneDate>()).map(\.id), ["ms-own-keep"])
        XCTAssertEqual(try onCtx.fetch(FetchDescriptor<WishlistPlace>()).map(\.id), ["wp-own-keep"])
        XCTAssertEqual(try onCtx.fetch(FetchDescriptor<LocalDecision>()).map(\.key), [CrossDeviceSyncKeys.capsuleOpenedIDsKey])

        // Part C: Failed MilestoneDate/WishlistPlace fetch while flag ON must fail closed (throw
        // before mutating context, evicting ZERO media or decisions).
        let errContainer = try makeContainer()
        let errCtx = errContainer.mainContext
        let errGhost = MediaItem(id: "m-ghost-err", captureDate: t0, width: 800, height: 600, source: .file, updatedAt: t0)
        errGhost.sourceRaw = SyncModelCoding.sharedSourceRaw
        errGhost.ownerAccountID = SyncAccountMap.localAlias
        errCtx.insert(errGhost)
        errCtx.insert(LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-err-1"])))),
            updatedAt: t0
        ))
        try errCtx.save()

        var threwFetchError = false
        do {
            _ = try await OwnZoneGhostEviction.evictUnbackedGhosts(
                in: errCtx,
                ownZoneBaseKeys: [
                    SyncRecordKey(.mediaItem, "m-ghost-err"),
                    SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID),
                ],
                otherZonesHold: { _ in false },
                previews: nil,
                avatars: nil,
                photosSource: nil,
                coupleRitualsEnabled: true,
                fetchCoupleRituals: { _ in throw SimulatedFetchError() }
            )
        } catch is SimulatedFetchError {
            threwFetchError = true
        }
        XCTAssertTrue(threwFetchError, "failed MilestoneDate/WishlistPlace fetch must propagate instead of swallowing with try?")
        XCTAssertFalse(errCtx.hasChanges, "failed fetch must abort before mutating ModelContext")
        XCTAssertEqual(try errCtx.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m-ghost-err"])
        XCTAssertEqual(try errCtx.fetch(FetchDescriptor<LocalDecision>()).map(\.key), [CrossDeviceSyncKeys.capsuleOpenedIDsKey])
    }
}
