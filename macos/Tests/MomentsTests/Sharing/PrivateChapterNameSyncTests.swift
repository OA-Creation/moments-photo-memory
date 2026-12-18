import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// End-to-end Mac Sharing/Sync tests for PS-6a (partner private chapter names):
/// - Private alias never encoded into any `moments-shared` or `moments-circle-*` record
/// - Owner never receives it and cannot set an alias
/// - Partner's alias syncs across her own devices via `moments-own` (`OwnPeopleGroup`)
/// - Restore removes the active key and clears it on her other device (including LWW conflicts)
/// - Setting/restoring never touches `Trip` or any shared/circle zone
@MainActor
final class PrivateChapterNameSyncTests: XCTestCase {
    private var folders: [URL] = []
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_720_000_000)
    private let partnerOwnKey = Data(repeating: 0x5C, count: 32)
    private let ownerAccount = "_synthetic-owner"
    private let partnerAccount = "_synthetic-partner"
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_synthetic-owner")
    private let circleZoneID = CKRecordZone.ID(zoneName: "moments-circle-c1", ownerName: CKCurrentUserDefaultName)

    override func tearDown() async throws {
        containers.removeAll()
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    private func tempDir(_ label: String) -> URL {
        let base = FileManager.default.temporaryDirectory.standardizedFileURL
        let url = base.appending(path: "PrivateChapterNameSyncTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        precondition(url.standardizedFileURL.path.hasPrefix(base.path), "Temp dir must stay inside temporaryDirectory")
        folders.append(url)
        return url
    }

    private func makeContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    private func allRecordStrings(_ record: CKRecord) -> [String] {
        var values: [String] = [record.recordType, record.recordID.recordName]
        for key in record.allKeys() {
            if let s = record[key] as? String { values.append(s) }
        }
        for key in record.encryptedValues.allKeys() {
            if let s = record.encryptedValues[key] as? String { values.append(s) }
        }
        return values
    }

    func testAliasNeverEncodedIntoSharedOrCircleAndNeverTouchesTrip() async throws {
        let partnerContainer = try makeContainer()
        let ctx = partnerContainer.mainContext
        let trip = Trip(id: "t1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount, overrideName: "Kyoto Autumn")
        let photo = MediaItem(id: "m1", captureDate: t0, kind: .photo, source: .file, tripID: "t1", updatedAt: t0, updatedBy: ownerAccount, localDayKey: "2024-07-03")
        photo.sourceRaw = SyncModelCoding.sharedSourceRaw
        photo.ownerAccountID = ownerAccount
        photo.trip = trip
        let circle = DailyCircle(id: "c1", name: "Friends", kind: .group, iconGlyph: "sun.max", ownerAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0)
        ctx.insert(trip); ctx.insert(photo); ctx.insert(circle)
        try ctx.save()

        // Partner sets a private alias for t1.
        let alias = "Maple Secret Trip"
        let encoded = try CrossDeviceSyncKeys.setPrivateChapterName(
            alias, for: "t1", realName: trip.effectiveName, viewerIsOwner: false, in: ctx, updatedAt: t0.addingTimeInterval(10)
        )
        XCTAssertNotNil(encoded)
        try ctx.save()

        // Trip itself must be completely untouched.
        XCTAssertEqual(trip.name, "Kyoto")
        XCTAssertEqual(trip.overrideName, "Kyoto Autumn")
        XCTAssertEqual(trip.updatedAt, t0)
        XCTAssertEqual(ChapterDisplayTitleResolver.realTitleForSharing(trip), "Kyoto Autumn")
        XCTAssertEqual(ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: .owner), "Kyoto Autumn")
        XCTAssertEqual(ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: .partner(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ctx))), alias)

        // SyncModelCoding.record(trip) never carries the alias.
        let tripRecord = SyncModelCoding.record(trip)
        XCTAssertEqual(tripRecord.string("name"), "Kyoto")
        XCTAssertEqual(tripRecord.string("overrideName"), "Kyoto Autumn")
        XCTAssertFalse(tripRecord.fields.values.contains { $0.stringValue?.contains(alias) == true })

        // Verify via CloudSyncEngine across .shared, .circle, and .own:
        // alias appears ONLY in moments-own and NEVER in moments-shared or moments-circle-*.
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let previews = SharedPreviewFiles(folder: tempDir("leak-previews"))
        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: partnerContainer,
            scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("leak-shared"), phonePushOnly: true, isPartner: true)],
            accounts: partnerAccounts,
            previews: previews
        )
        let privateEngine = try CloudSyncEngine.makeForTesting(
            container: partnerContainer,
            scope: .privateDatabase,
            zones: [
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("leak-own"), phonePushOnly: true, isPartner: true, recordNameKey: partnerOwnKey),
                .init(space: .circle, zoneID: circleZoneID, stateFolder: tempDir("leak-circle"), phonePushOnly: true),
            ],
            accounts: partnerAccounts,
            previews: previews
        )

        let aliasSyncKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID)
        await sharedEngine.phoneSyncPrepare(saved: [aliasSyncKey, SyncRecordKey(.trip, "t1")], deleted: [])
        await privateEngine.phoneSyncPrepare(saved: [aliasSyncKey, SyncRecordKey(.circleMeta, "c1")], deleted: [])

        let sharedOut = await sharedEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(15))
        let circleOut = await privateEngine.testBuildOutgoingRecords(for: .circle, now: t0.addingTimeInterval(15))
        let ownOut = await privateEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(15))

        XCTAssertTrue(sharedOut.saves.isEmpty, "Private alias must never queue any moments-shared save")
        for rec in sharedOut.saves + circleOut.saves {
            XCTAssertFalse(allRecordStrings(rec).contains { $0.contains(alias) }, "Alias leaked into \(rec.recordID.zoneID.zoneName)")
        }
        let ownAliasRec = try XCTUnwrap(ownOut.saves.first {
            ($0.encryptedValues[SyncSchema.idField] as? String) == CrossDeviceSyncKeys.privateChapterNamesRecordID
        })
        XCTAssertEqual(ownAliasRec.recordID.zoneID, ownZoneID)
        XCTAssertEqual(ownAliasRec.recordType, "OwnPeopleGroup")
        XCTAssertNil(ownAliasRec[SyncSchema.idField], "OwnPeopleGroup must stay encrypted")
    }

    func testAliasSyncsToPartnersOtherDeviceOwnerNeverReceivesAndRestoreRemovesKey() async throws {
        let partnerDev1 = try makeContainer()
        let partnerDev2 = try makeContainer()
        let ownerDev = try makeContainer()
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)

        // Seed the same received shared trip on partner's two devices and on owner's device.
        for container in [partnerDev1, partnerDev2, ownerDev] {
            let trip = Trip(id: "t1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
            container.mainContext.insert(trip)
            try container.mainContext.save()
        }

        let dev1Engine = try CloudSyncEngine.makeForTesting(
            container: partnerDev1,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("d1-own"), phonePushOnly: true, isPartner: true, othersTripsProvider: { ["t1"] }, recordNameKey: partnerOwnKey)],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: tempDir("d1-prev"))
        )
        let dev2Engine = try CloudSyncEngine.makeForTesting(
            container: partnerDev2,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("d2-own"), isPartner: true, othersTripsProvider: { ["t1"] }, recordNameKey: partnerOwnKey)],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: tempDir("d2-prev"))
        )

        // 1) Partner sets private alias on Device 1 -> syncs via moments-own to Device 2.
        let aliasKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID)
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName("My Kyoto", for: "t1", realName: "Kyoto", viewerIsOwner: false, in: partnerDev1.mainContext, updatedAt: t0.addingTimeInterval(10)))
        try partnerDev1.mainContext.save()

        await dev1Engine.phoneSyncPrepare(saved: [aliasKey], deleted: [])
        let push1 = await dev1Engine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(10))
        XCTAssertEqual(push1.saves.count, 1)
        await dev1Engine.testApplyFetched(modifications: push1.saves)
        await dev2Engine.testApplyFetched(modifications: push1.saves)

        let dev2Ledger = CrossDeviceSyncKeys.loadPrivateChapterNames(in: partnerDev2.mainContext)
        XCTAssertEqual(dev2Ledger.alias(for: "t1"), "My Kyoto", "Partner's second device must receive her alias")
        XCTAssertEqual(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ownerDev.mainContext).activeNames, [:], "Owner never receives partner's alias")

        // 2) Partner restores real name on Device 1 -> removes active key locally and clears it on Device 2.
        XCTAssertNotNil(try CrossDeviceSyncKeys.restorePrivateChapterName(for: "t1", in: partnerDev1.mainContext, updatedAt: t0.addingTimeInterval(20)))
        try partnerDev1.mainContext.save()
        let dev1AfterRestore = CrossDeviceSyncKeys.loadPrivateChapterNames(in: partnerDev1.mainContext)
        XCTAssertNil(dev1AfterRestore.alias(for: "t1"))
        XCTAssertTrue(dev1AfterRestore.activeNames.isEmpty)

        await dev1Engine.phoneSyncPrepare(saved: [aliasKey], deleted: [])
        let push2 = await dev1Engine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(20))
        XCTAssertEqual(push2.saves.count, 1)
        await dev1Engine.testApplyFetched(modifications: push2.saves)
        await dev2Engine.testApplyFetched(modifications: push2.saves)

        let dev2AfterRestore = CrossDeviceSyncKeys.loadPrivateChapterNames(in: partnerDev2.mainContext)
        XCTAssertNil(dev2AfterRestore.alias(for: "t1"), "Restore must propagate to partner's second device and remove the key")
        XCTAssertTrue(dev2AfterRestore.activeNames.isEmpty)
        let dev2Trip = try XCTUnwrap(try partnerDev2.mainContext.fetch(FetchDescriptor<Trip>()).first)
        XCTAssertEqual(ChapterDisplayTitleResolver.displayTitle(for: dev2Trip, viewer: .partner(dev2AfterRestore)), "Kyoto")
    }

    func testOwnerCannotSetAliasViaStoreOrSharingController() throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        ctx.insert(Trip(id: "t1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0))
        try ctx.save()

        // Owner refused at storage layer.
        XCTAssertNil(try CrossDeviceSyncKeys.setPrivateChapterName("Blocked", for: "t1", viewerIsOwner: true, in: ctx, updatedAt: t0))
        XCTAssertTrue(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ctx).entries.isEmpty)

        // Owner refused at SharingController layer too.
        let controller = SharingController()
        XCTAssertFalse(controller.canSetPrivateChapterName(for: "t1"))
        XCTAssertFalse(controller.setPrivateChapterName("Blocked", for: "t1", realName: "Kyoto", now: t0))
    }

    func testConcurrentServerRecordConflictMergesPerTripAndRestoreWins() async throws {
        let dev1 = try makeContainer()
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let dev1Engine = try CloudSyncEngine.makeForTesting(
            container: dev1,
            scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("conflict-own"), phonePushOnly: true, isPartner: true, recordNameKey: partnerOwnKey)],
            accounts: partnerAccounts,
            previews: SharedPreviewFiles(folder: tempDir("conflict-prev"))
        )

        // Base state: t1 -> "Old Kyoto" at t+10.
        let aliasKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID)
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName("Old Kyoto", for: "t1", viewerIsOwner: false, in: dev1.mainContext, updatedAt: t0.addingTimeInterval(10)))
        try dev1.mainContext.save()
        await dev1Engine.phoneSyncPrepare(saved: [aliasKey], deleted: [])
        let baseOut = await dev1Engine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(10))
        await dev1Engine.testApplyFetched(modifications: baseOut.saves)

        // Local Device 1 restores t1 at t+25.
        XCTAssertNotNil(try CrossDeviceSyncKeys.restorePrivateChapterName(for: "t1", in: dev1.mainContext, updatedAt: t0.addingTimeInterval(25)))
        try dev1.mainContext.save()
        await dev1Engine.phoneSyncPrepare(saved: [aliasKey], deleted: [])

        // Meanwhile server holds Device 2's concurrent edit: t1 still "Old Kyoto" (t+10), t2 -> "My Osaka" (t+20).
        var serverLedger = PrivateChapterNameLedger()
        serverLedger.setAlias("Old Kyoto", for: "t1", viewerIsOwner: false, at: t0.addingTimeInterval(10))
        serverLedger.setAlias("My Osaka", for: "t2", viewerIsOwner: false, at: t0.addingTimeInterval(20))
        var serverSyncRec = partnerAccounts.toWire(SyncModelCoding.syncedDecisionRecord(
            key: CrossDeviceSyncKeys.privateChapterNamesKey,
            payload: try XCTUnwrap(SyncMerger.encodePrivateChapterNames(serverLedger)),
            updatedAt: t0.addingTimeInterval(20)
        ))
        serverSyncRec.fields[SyncSchema.idField] = .string(CrossDeviceSyncKeys.privateChapterNamesRecordID)
        serverSyncRec.fields[SyncSchema.formatField] = .int(SyncFormat.current)
        let recordName = OwnZoneRecordName.make(type: .peopleGroup, wireID: CrossDeviceSyncKeys.privateChapterNamesRecordID, key: partnerOwnKey)
        let serverCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: serverSyncRec,
            space: .own,
            recordName: recordName,
            zoneID: ownZoneID,
            systemFields: nil,
            currentAccountID: partnerAccount,
            assetFileByField: { _, _ in nil }
        ))

        let conflict = await dev1Engine.testSimulateServerRecordConflict(serverRecord: serverCK, for: .own, now: t0.addingTimeInterval(30))
        XCTAssertEqual(conflict?.needsUpload, true)

        let merged = CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(dev1))
        XCTAssertNil(merged.alias(for: "t1"), "Newer local restore must win over server's older alias")
        XCTAssertEqual(merged.alias(for: "t2"), "My Osaka", "Server's concurrent alias on t2 must survive")
    }

    func testLocalizedOwnerGreyLineUsesMainWindowCatalog() {
        let named = ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: "Kyoto Autumn", ownerDisplayName: "Lin")
        let unnamed = ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: "Kyoto Autumn", ownerDisplayName: nil)
        XCTAssertNotNil(named)
        XCTAssertNotNil(unnamed)
        XCTAssertTrue(named?.contains("Lin") == true && named?.contains("Kyoto Autumn") == true)
        XCTAssertTrue(unnamed?.contains("Kyoto Autumn") == true)
        XCTAssertNil(ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: "  ", ownerDisplayName: "Lin"))
    }
}
