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

    // MARK: - MF-1: FilmPackager & FilmDirector relay/owner-notification paths use realTitleForSharing

    func testFilmPackagerAndDirectorRelayNeverSendPartnerAlias() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let photoDir = tempDir("film-photo")
        try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
        let photoURL = photoDir.appending(path: "frame.jpg")
        try FilmStandInSamples.poster().write(to: photoURL)
        let bookmark = try photoURL.bookmarkData()

        let item = MediaItem(
            id: "m-film-1", captureDate: t0, width: 480, height: 270,
            originalBookmarkData: bookmark, localDayKey: "2024-07-03"
        )
        item.tripID = "t1"
        item.updatedAt = t0
        let trip = Trip(id: "t1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount, overrideName: "Kyoto Autumn")
        item.trip = trip
        ctx.insert(item); ctx.insert(trip)
        let secretAlias = "Partner Secret Alias"
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName(secretAlias, for: "t1", realName: trip.effectiveName, viewerIsOwner: false, in: ctx, updatedAt: t0.addingTimeInterval(5)))
        try ctx.save()

        let snapshot = TimelineItemSnapshot(item: item)
        let source = TimelineSourceTrip(id: "t1", name: secretAlias, itemIDs: [item.id])
        let doc = TimelineBuilder(calendar: .current).build(items: [snapshot], trips: [source])
        let chapter = try XCTUnwrap(doc.trips.first { $0.id == "t1" })

        // 1) FilmPackager.prepare must override caller-supplied display title with realTitleForSharing.
        let prepared = try FilmPackager.prepare(
            chapter, title: secretAlias, kind: "script", isRelayOwner: false, character: nil,
            container: container, relations: PersonRelations(), knownPlaces: KnownPlaceBook()
        )
        XCTAssertEqual(prepared.input.title, "Kyoto Autumn")
        XCTAssertNotEqual(prepared.input.title, secretAlias)

        // 2) FilmDirector.start -> startRun -> client.createJob -> owner's lookForPartnersFilms()
        // must send and display ONLY the real chapter title, never the partner's private alias.
        let relay = FilmRelayStandIn()
        let ownerStudio = FilmStudio(store: FilmStandInStore(relay: relay))
        try await ownerStudio.join(relay.invite(owner: true))
        let ownerDirector = FilmDirector(studio: ownerStudio, folder: FilmFolder(root: tempDir("owner-film")), pollInterval: .seconds(30))

        let partnerStudio = FilmStudio(store: FilmStandInStore(relay: relay))
        try await partnerStudio.join(relay.invite(owner: false))
        let partnerDirector = FilmDirector(studio: partnerStudio, folder: FilmFolder(root: tempDir("partner-film")), pollInterval: .seconds(30))

        await partnerDirector.start(chapter, title: secretAlias, style: FilmStyle.defaultID, note: nil, container: container)
        let jobID = try XCTUnwrap(partnerDirector.records["t1"]?.jobID, "Partner film run must create a relay job")
        let partnerJob = try XCTUnwrap(partnerDirector.jobs["t1"])
        XCTAssertEqual(partnerJob.id, jobID)
        XCTAssertEqual(partnerJob.title, "Kyoto Autumn", "Relay job title must be the real chapter title")
        XCTAssertNotEqual(partnerJob.title, secretAlias)

        await ownerDirector.lookForPartnersFilms()
        let ownerAsk = try XCTUnwrap(ownerDirector.asks["t1"], "Owner should see partner's ask")
        XCTAssertEqual(ownerAsk.title, "Kyoto Autumn", "Owner ask/notification title must never leak partner alias")
        XCTAssertNotEqual(ownerAsk.title, secretAlias)
    }

    // MARK: - MF-2: SharingController role guard, realName fallback, Mac unsyncedChanges, share exit & unshare

    func testSharingControllerPartnerVsOwnerRealNameFallbackAndMacUnsyncedChanges() throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let sharedTrip = Trip(id: "t1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount, overrideName: "Kyoto Autumn")
        let ownTrip = Trip(id: "own-t", name: "Private Weekend", startDate: t0, endDate: t0, updatedAt: t0)
        ctx.insert(sharedTrip); ctx.insert(ownTrip)
        try ctx.save()

        let store = try SyncStateStore(folder: tempDir("sc-partner"))
        var partnerSettings = SyncStateStore.Settings()
        partnerSettings.role = .participant
        partnerSettings.partnerAccountID = ownerAccount
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureLifecycleState(container: container, settingsStore: store, settings: partnerSettings, phase: .shared(isOwner: false))
        controller.testSetSyncedSharedTripIDs(["t1"])

        XCTAssertTrue(controller.canSetPrivateChapterName(for: "t1"))
        XCTAssertFalse(controller.canSetPrivateChapterName(for: "own-t"))
        XCTAssertFalse(controller.setPrivateChapterName("Blocked Own", for: "own-t", now: t0))

        // Setting alias on received shared trip succeeds and synchronously marks Mac unsyncedChanges.
        XCTAssertFalse(controller.testHasUnsyncedChanges)
        XCTAssertTrue(controller.setPrivateChapterName("My Kyoto", for: "t1", now: t0.addingTimeInterval(10)))
        XCTAssertEqual(controller.privateChapterNameLedger().alias(for: "t1"), "My Kyoto")
        XCTAssertTrue(controller.testHasUnsyncedChanges, "Mac setPrivateChapterName must mark unsyncedChanges synchronously before scheduleSync(after: 0)")

        // Passing the chapter's real name with default realName == nil falls back to Trip.effectiveName and restores.
        XCTAssertTrue(controller.setPrivateChapterName("Kyoto Autumn", for: "t1", now: t0.addingTimeInterval(20)))
        XCTAssertNil(controller.privateChapterNameLedger().alias(for: "t1"))
        XCTAssertTrue(controller.privateChapterNameLedger().isEmpty)

        // Re-set alias, then verify an .owner controller cannot see or write it (role-gated).
        XCTAssertTrue(controller.setPrivateChapterName("Still Secret", for: "t1", now: t0.addingTimeInterval(30)))
        var ownerSettings = SyncStateStore.Settings()
        ownerSettings.role = .owner
        let ownerController = SharingController(phonePushOnly: false)
        ownerController.testConfigureLifecycleState(container: container, settingsStore: try SyncStateStore(folder: tempDir("sc-owner")), settings: ownerSettings, phase: .shared(isOwner: true))
        ownerController.testSetSyncedSharedTripIDs(["t1"])
        XCTAssertFalse(ownerController.canSetPrivateChapterName(for: "t1"))
        XCTAssertFalse(ownerController.setPrivateChapterName("Owner Hack", for: "t1", now: t0.addingTimeInterval(40)))
        XCTAssertTrue(ownerController.privateChapterNameLedger().isEmpty, "privateChapterNameLedger() must return empty whenever role != .participant")
    }

    func testShareExitClearsAliasesAndSyncsTombstonesAcrossLeaveRejoinAndRoleChange() async throws {
        let dev1 = try makeContainer()
        let dev2 = try makeContainer()
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)

        // Seed received shared trip t1 (owner-only photo) and tSurvive (owner photo + partner's own photo so tSurvive stays after leave).
        let t1 = Trip(id: "t1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
        let p1 = MediaItem(id: "m1", captureDate: t0, kind: .photo, source: .file, tripID: "t1", updatedAt: t0, updatedBy: ownerAccount, localDayKey: "2024-07-03")
        p1.sourceRaw = SyncModelCoding.sharedSourceRaw; p1.ownerAccountID = ownerAccount; p1.trip = t1

        let tSurvive = Trip(id: "tSurvive", name: "Osaka", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
        let pOwner = MediaItem(id: "m2", captureDate: t0, kind: .photo, source: .file, tripID: "tSurvive", updatedAt: t0, updatedBy: ownerAccount, localDayKey: "2024-07-03")
        pOwner.sourceRaw = SyncModelCoding.sharedSourceRaw; pOwner.ownerAccountID = ownerAccount; pOwner.trip = tSurvive
        let pOwn = MediaItem(id: "m3", captureDate: t0, kind: .photo, source: .file, tripID: "tSurvive", updatedAt: t0, localDayKey: "2024-07-03")
        pOwn.trip = tSurvive

        for row in [t1, tSurvive] { dev1.mainContext.insert(row) }
        for row in [p1, pOwner, pOwn] { dev1.mainContext.insert(row) }
        try dev1.mainContext.save()

        let dev1OwnEngine = try CloudSyncEngine.makeForTesting(
            container: dev1, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("exit-d1-own"), phonePushOnly: true, isPartner: true, recordNameKey: partnerOwnKey)],
            accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("exit-d1-prev"))
        )
        let dev2OwnEngine = try CloudSyncEngine.makeForTesting(
            container: dev2, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("exit-d2-own"), isPartner: true, recordNameKey: partnerOwnKey)],
            accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("exit-d2-prev"))
        )

        var partnerSettings = SyncStateStore.Settings()
        partnerSettings.role = .participant
        partnerSettings.partnerAccountID = ownerAccount
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureLifecycleState(container: dev1, settingsStore: try SyncStateStore(folder: tempDir("exit-sc")), settings: partnerSettings, phase: .shared(isOwner: false))
        controller.testSetSyncedSharedTripIDs(["t1", "tSurvive"])

        let aliasKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID)
        XCTAssertTrue(controller.setPrivateChapterName("Secret Kyoto", for: "t1", now: t0.addingTimeInterval(10)))
        XCTAssertTrue(controller.setPrivateChapterName("Secret Surviving", for: "tSurvive", now: t0.addingTimeInterval(10)))

        // Push initial aliases to partner's Device 2 via moments-own.
        await dev1OwnEngine.phoneSyncPrepare(saved: [aliasKey], deleted: [])
        let push1 = await dev1OwnEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(12))
        await dev1OwnEngine.testApplyFetched(modifications: push1.saves)
        await dev2OwnEngine.testApplyFetched(modifications: push1.saves)
        XCTAssertEqual(CrossDeviceSyncKeys.loadPrivateChapterNames(in: dev2.mainContext).activeNames, ["t1": "Secret Kyoto", "tSurvive": "Secret Surviving"])

        // Leave share via forgetSyncing(removingReceived: true).
        await controller.testForgetSyncing(removingReceived: true)

        // Both active aliases must be cleared (including on surviving trip tSurvive), tombstones kept, and moments-own sync queued.
        let afterExit = CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(dev1))
        XCTAssertTrue(afterExit.isEmpty, "Share exit must leave zero active partner aliases in LocalDecision")
        XCTAssertNil(afterExit.alias(for: "t1"))
        XCTAssertNil(afterExit.alias(for: "tSurvive"))
        XCTAssertTrue(afterExit.entries.keys.contains("t1"), "Tombstone must be preserved for own-zone sync")
        XCTAssertTrue(controller.testPendingPhoneSavedKeys.contains(aliasKey), "Share exit must queue privateChapterNamesRecordID in moments-own")

        // Sync tombstones via moments-own -> Device 2 clears both aliases too.
        await dev1OwnEngine.phoneSyncPrepare(saved: [aliasKey], deleted: [])
        let pushExit = await dev1OwnEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(25))
        XCTAssertEqual(pushExit.saves.count, 1)
        await dev1OwnEngine.testApplyFetched(modifications: pushExit.saves)
        await dev2OwnEngine.testApplyFetched(modifications: pushExit.saves)
        XCTAssertTrue(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(dev2)).isEmpty, "Partner's second device must clear aliases after share exit")

        // Role change: former partner becomes .owner and shares surviving trip tSurvive -> never leaks old alias.
        var ownerSettings = SyncStateStore.Settings()
        ownerSettings.role = .owner
        controller.testConfigureLifecycleState(container: dev1, settingsStore: try SyncStateStore(folder: tempDir("exit-owner")), settings: ownerSettings, phase: .shared(isOwner: true))
        XCTAssertTrue(controller.privateChapterNameLedger().isEmpty)
        XCTAssertFalse(controller.canSetPrivateChapterName(for: "tSurvive"))
        let survivingTrip = try XCTUnwrap(try ModelContext(dev1).fetch(FetchDescriptor<Trip>(predicate: #Predicate<Trip> { $0.id == "tSurvive" })).first)
        XCTAssertEqual(SyncModelCoding.record(survivingTrip).string("name"), "Osaka")
        XCTAssertNil(SyncModelCoding.record(survivingTrip).string("overrideName"))

        // Rejoin: partner rejoins a share containing t1 -> old alias stays gone; new alias works cleanly.
        controller.testConfigureLifecycleState(container: dev1, settingsStore: try SyncStateStore(folder: tempDir("exit-rejoin")), settings: partnerSettings, phase: .shared(isOwner: false))
        controller.testSetSyncedSharedTripIDs(["t1"])
        XCTAssertNil(controller.privateChapterNameLedger().alias(for: "t1"), "Old alias must never resurrect on rejoin")
        XCTAssertTrue(controller.setPrivateChapterName("Fresh Kyoto", for: "t1", now: t0.addingTimeInterval(60)))
        XCTAssertEqual(controller.privateChapterNameLedger().alias(for: "t1"), "Fresh Kyoto")
    }

    func testOwnerUnshareClearsAliasAndRevokesPartnerAliasEligibility() async throws {
        let partnerDev = try makeContainer()
        let partnerDev2 = try makeContainer()
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let sharedEngine = try CloudSyncEngine.makeForTesting(
            container: partnerDev, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("unshare-shared"), isPartner: true)],
            accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("unshare-prev"))
        )
        let ownEngine1 = try CloudSyncEngine.makeForTesting(
            container: partnerDev, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("unshare-own1"), phonePushOnly: true, isPartner: true, recordNameKey: partnerOwnKey)],
            accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("unshare-prev1"))
        )
        let ownEngine2 = try CloudSyncEngine.makeForTesting(
            container: partnerDev2, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("unshare-own2"), isPartner: true, recordNameKey: partnerOwnKey)],
            accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("unshare-prev2"))
        )

        // Seed t1 and t2 via fetched shared-zone records so sharedEngine tracks both in base keys.
        func makeSharedTripCK(_ id: String, name: String) throws -> CKRecord {
            let trip = Trip(id: id, name: name, startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
            var rec = partnerAccounts.toWire(SyncModelCoding.record(trip))
            rec.fields[SyncSchema.idField] = .string(id)
            rec.fields[SyncSchema.formatField] = .int(SyncFormat.current)
            return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: rec, space: .shared, recordName: SyncRecordName.make(type: .trip, id: id),
                zoneID: sharedZoneID, systemFields: nil, currentAccountID: ownerAccount, assetFileByField: { _, _ in nil }
            ))
        }
        await sharedEngine.testApplyFetched(modifications: [try makeSharedTripCK("t1", name: "Kyoto"), try makeSharedTripCK("t2", name: "Osaka")])

        var partnerSettings = SyncStateStore.Settings()
        partnerSettings.role = .participant
        partnerSettings.partnerAccountID = ownerAccount
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: partnerDev, accountID: partnerAccount,
            settingsStore: try SyncStateStore(folder: tempDir("unshare-sc")),
            settings: partnerSettings, sharedEngine: sharedEngine
        )
        await controller.testWirePartnerSharedHandlers()
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(controller.canSetPrivateChapterName(for: "t1"))
        XCTAssertTrue(controller.canSetPrivateChapterName(for: "t2"))

        let aliasKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID)
        XCTAssertTrue(controller.setPrivateChapterName("Alias Kyoto", for: "t1", now: t0.addingTimeInterval(10)))
        XCTAssertTrue(controller.setPrivateChapterName("Alias Osaka", for: "t2", now: t0.addingTimeInterval(10)))
        await ownEngine1.phoneSyncPrepare(saved: [aliasKey], deleted: [])
        let initialPush = await ownEngine1.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(12))
        await ownEngine1.testApplyFetched(modifications: initialPush.saves)
        await ownEngine2.testApplyFetched(modifications: initialPush.saves)

        // Owner unshares t1 -> shared zone deletes Trip("t1").
        let deletedID = CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t1"), zoneID: sharedZoneID)
        await sharedEngine.testApplyFetched(modifications: [], deletions: [(id: deletedID, type: "Trip")])
        for _ in 0..<5 { await Task.yield() }

        XCTAssertFalse(controller.canSetPrivateChapterName(for: "t1"), "Unshared trip must no longer allow aliasing")
        XCTAssertTrue(controller.canSetPrivateChapterName(for: "t2"), "Still-shared trip remains aliasable")
        let afterUnshare = CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(partnerDev))
        XCTAssertNil(afterUnshare.alias(for: "t1"), "Unshared trip's alias must be cleared")
        XCTAssertEqual(afterUnshare.alias(for: "t2"), "Alias Osaka", "Other shared trip's alias must survive")

        // Sync tombstones to Device 2 -> Device 2 clears t1 and keeps t2.
        await ownEngine1.phoneSyncPrepare(saved: [aliasKey], deleted: [])
        let unsharePush = await ownEngine1.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(30))
        await ownEngine1.testApplyFetched(modifications: unsharePush.saves)
        await ownEngine2.testApplyFetched(modifications: unsharePush.saves)
        let dev2After = CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(partnerDev2))
        XCTAssertNil(dev2After.alias(for: "t1"))
        XCTAssertEqual(dev2After.alias(for: "t2"), "Alias Osaka")
    }

    // MARK: - MF-3: Clock-skew restore advances LocalDecision.updatedAt and repeat restore is a no-op

    func testClockSkewRestoreAdvancesLocalDecisionUpdatedAt() throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let key = CrossDeviceSyncKeys.privateChapterNamesKey

        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName("Fast", for: "t1", viewerIsOwner: false, in: ctx, updatedAt: t0.addingTimeInterval(10)))
        try ctx.save()
        let rowBefore = try XCTUnwrap(try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: ctx))
        let beforeStamp = rowBefore.updatedAt
        XCTAssertEqual(beforeStamp, t0.addingTimeInterval(10))

        // Clock-skewed restore at t+8 bumps entry to t+10.001 -> LocalDecision.updatedAt must advance to t+10.001 too.
        XCTAssertNotNil(try CrossDeviceSyncKeys.restorePrivateChapterName(for: "t1", in: ctx, updatedAt: t0.addingTimeInterval(8)))
        try ctx.save()
        let rowAfter = try XCTUnwrap(try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: ctx))
        let ledger = CrossDeviceSyncKeys.loadPrivateChapterNames(in: ctx)
        let expectedStamp = try XCTUnwrap(ledger.entries["t1"]?.updatedAt)
        XCTAssertEqual(expectedStamp, SyncRecord.normalizedDate(t0.addingTimeInterval(10.001)))
        XCTAssertGreaterThan(rowAfter.updatedAt, beforeStamp)
        XCTAssertEqual(rowAfter.updatedAt, expectedStamp, "Clock-skew restore must advance outer LocalDecision.updatedAt")

        // Repeat restore on already-restored entry is a no-op and does not advance updatedAt.
        XCTAssertNil(try CrossDeviceSyncKeys.restorePrivateChapterName(for: "t1", in: ctx, updatedAt: t0.addingTimeInterval(30)))
        XCTAssertEqual(rowAfter.updatedAt, expectedStamp)
    }

    // MARK: - R2-MF-1 (Probe A): Membership shrink / restore / rewire / non-explicit deletions never wipe aliases

    func testMembershipShrinkRestoreRewireAndNonExplicitDeletionsNeverWipeAliases() async throws {
        let partnerDev = try makeContainer()
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let aliasKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.privateChapterNamesRecordID)

        // Seed active partner aliases for t1 and t2.
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName("Secret Kyoto", for: "t1", viewerIsOwner: false, in: partnerDev.mainContext, updatedAt: t0.addingTimeInterval(10)))
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName("Secret Osaka", for: "t2", viewerIsOwner: false, in: partnerDev.mainContext, updatedAt: t0.addingTimeInterval(10)))
        try partnerDev.mainContext.save()

        func makeSharedTripCK(_ id: String, name: String) throws -> CKRecord {
            let trip = Trip(id: id, name: name, startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
            var rec = partnerAccounts.toWire(SyncModelCoding.record(trip))
            rec.fields[SyncSchema.idField] = .string(id)
            rec.fields[SyncSchema.formatField] = .int(SyncFormat.current)
            return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: rec, space: .shared, recordName: SyncRecordName.make(type: .trip, id: id),
                zoneID: sharedZoneID, systemFields: nil, currentAccountID: ownerAccount, assetFileByField: { _, _ in nil }
            ))
        }

        // 1) Probe A: Restore / engine rewire emits an empty initial membershipUpdate (allBaseKeys() == [])
        // while syncedSharedTripIDs previously held ["t1", "t2"] -> MUST preserve all aliases and queue 0 tombstones.
        let freshSharedEngine = try CloudSyncEngine.makeForTesting(
            container: partnerDev, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("probeA-fresh"), isPartner: true)],
            accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("probeA-prev"))
        )
        let partnerOwnEngine = try CloudSyncEngine.makeForTesting(
            container: partnerDev, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("probeA-own"), phonePushOnly: true, isPartner: true, recordNameKey: partnerOwnKey)],
            accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("probeA-own-prev"))
        )
        var partnerSettings = SyncStateStore.Settings()
        partnerSettings.role = .participant
        partnerSettings.partnerAccountID = ownerAccount
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: partnerDev, accountID: partnerAccount,
            settingsStore: try SyncStateStore(folder: tempDir("probeA-sc")),
            settings: partnerSettings, privateEngine: partnerOwnEngine, sharedEngine: freshSharedEngine
        )
        controller.testSetSyncedSharedTripIDs(["t1", "t2"])
        await controller.testWirePartnerSharedHandlers()
        for _ in 0..<5 { await Task.yield() }

        XCTAssertEqual(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(partnerDev)).activeNames, ["t1": "Secret Kyoto", "t2": "Secret Osaka"], "Restore/rewire empty membership snapshot must never wipe partner aliases")
        let ownOutAfterRewire = await partnerOwnEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(15))
        XCTAssertTrue(ownOutAfterRewire.saves.isEmpty && !controller.testPendingPhoneSavedKeys.contains(aliasKey), "Empty membership snapshot must not queue moments-own tombstones")

        // 2) Partial / out-of-order membership snapshot ({"t1", "t2"} -> {"t1"}) must preserve t2's alias.
        controller.testSetSyncedSharedTripIDs(["t1", "t2"])
        await freshSharedEngine.testApplyFetched(modifications: [try makeSharedTripCK("t1", name: "Kyoto")])
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(partnerDev)).activeNames, ["t1": "Secret Kyoto", "t2": "Secret Osaka"], "Partial membership update must never wipe partner aliases")
        let ownOutAfterPartial = await partnerOwnEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(16))
        XCTAssertTrue(ownOutAfterPartial.saves.isEmpty && !controller.testPendingPhoneSavedKeys.contains(aliasKey))

        // 3) Listing-inferred non-explicit deletion (explicitDeletions: false, as in takeDirectReadTokenCore) must NOT clear aliases.
        await freshSharedEngine.testApplyFetched(modifications: [try makeSharedTripCK("t2", name: "Osaka")])
        let t1RecordID = CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t1"), zoneID: sharedZoneID)
        await freshSharedEngine.testApplyFetched(modifications: [], deletions: [(id: t1RecordID, type: "Trip")], explicitDeletions: false)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(partnerDev)).activeNames, ["t1": "Secret Kyoto", "t2": "Secret Osaka"], "Listing-inferred deletionsMissing must never wipe partner aliases")
        let ownOutAfterNonExplicit = await partnerOwnEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(17))
        XCTAssertTrue(ownOutAfterNonExplicit.saves.isEmpty && !controller.testPendingPhoneSavedKeys.contains(aliasKey))

        // 4) Owner-side deletion on privateDatabase shared slot must NOT touch privateChapterNames.
        let ownerPrivateSharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownerEngine = try CloudSyncEngine.makeForTesting(
            container: partnerDev, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: ownerPrivateSharedZone, stateFolder: tempDir("probeA-owner"), isPartner: false)],
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            previews: SharedPreviewFiles(folder: tempDir("probeA-owner-prev"))
        )
        let ownerTripCK: CKRecord = try {
            let trip = Trip(id: "t2", name: "Osaka", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
            var rec = SyncModelCoding.record(trip)
            rec.fields[SyncSchema.idField] = .string("t2")
            rec.fields[SyncSchema.formatField] = .int(SyncFormat.current)
            return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: rec, space: .shared, recordName: SyncRecordName.make(type: .trip, id: "t2"),
                zoneID: ownerPrivateSharedZone, systemFields: nil, currentAccountID: ownerAccount, assetFileByField: { _, _ in nil }
            ))
        }()
        await ownerEngine.testApplyFetched(modifications: [ownerTripCK])
        await ownerEngine.testApplyFetched(modifications: [], deletions: [(id: ownerTripCK.recordID, type: "Trip")], explicitDeletions: true)
        XCTAssertEqual(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(partnerDev)).activeNames, ["t1": "Secret Kyoto", "t2": "Secret Osaka"], "Owner-side shared deletion must never clear partner aliases")

        // 5) Backup restore catch-up (isCatchingUpAfterRestore == true) must NOT clear aliases even on explicit deletion.
        let restoreRoot = tempDir("probeA-restore-root")
        let acctFolder = restoreRoot.appending(path: "account-test", directoryHint: .isDirectory)
        let acctStore = try SyncStateStore(folder: acctFolder)
        try acctStore.saveSettings(partnerSettings)
        let restoredEngineFolder = SyncStateStore.engineFolder(accountFolder: acctFolder, role: .participant)
        try SyncStateStore.forgetProgressAfterRestore(root: restoreRoot, restoredAt: t0.addingTimeInterval(20))
        let restoringEngine = try CloudSyncEngine.makeForTesting(
            container: partnerDev, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: restoredEngineFolder, isPartner: true)],
            accounts: partnerAccounts, previews: SharedPreviewFiles(folder: tempDir("probeA-restore-prev"))
        )
        await restoringEngine.testApplyFetched(modifications: [try makeSharedTripCK("t2", name: "Osaka")], finishFetch: false)
        let t2RecordID = CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t2"), zoneID: sharedZoneID)
        await restoringEngine.testApplyFetched(modifications: [], deletions: [(id: t2RecordID, type: "Trip")], explicitDeletions: true, finishFetch: false)
        XCTAssertEqual(CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(partnerDev)).activeNames, ["t1": "Secret Kyoto", "t2": "Secret Osaka"], "Restore catch-up must never clear partner aliases")

        // 6) Verified explicit partner deletion on .partnerShared (.sharedDatabase, not catching up) DOES clear t2 and queue moments-own sync.
        await freshSharedEngine.testMarkZoneComplete(forZoneID: sharedZoneID)
        await freshSharedEngine.testApplyFetched(modifications: [], deletions: [(id: t2RecordID, type: "Trip")], explicitDeletions: true)
        var ownOutSaves: [CKRecord] = []
        for _ in 0..<20 {
            if !controller.testPendingPhoneSavedKeys.contains(aliasKey) {
                let probe = await partnerOwnEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(30))
                if !probe.saves.isEmpty { ownOutSaves = probe.saves; break }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let afterConfirmedUnshare = CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(partnerDev))
        XCTAssertNil(afterConfirmedUnshare.alias(for: "t2"), "Confirmed explicit partner unshare must clear t2's alias")
        XCTAssertEqual(afterConfirmedUnshare.alias(for: "t1"), "Secret Kyoto", "Unrelated chapter alias must survive")
        let queuedInController = controller.testPendingPhoneSavedKeys.contains(aliasKey)
        let queuedInOwnEngine = ownOutSaves.contains {
            ($0.encryptedValues[SyncSchema.idField] as? String) == CrossDeviceSyncKeys.privateChapterNamesRecordID
        }
        XCTAssertTrue(queuedInController || queuedInOwnEngine, "Confirmed explicit unshare must queue moments-own tombstone")
    }

    // MARK: - R2-MF-2 (Probe B): FilmPackager & FilmDirector fail closed when Trip is missing

    func testFilmPackagerAndDirectorFailClosedWhenTripIsMissing() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let photoDir = tempDir("probeB-photo")
        try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
        let photoURL = photoDir.appending(path: "frame.jpg")
        try FilmStandInSamples.poster().write(to: photoURL)
        let bookmark = try photoURL.bookmarkData()

        // Photo remains in memory/UI sheet while Trip("t1") has already been deleted/unshared from SwiftData
        // and "t1" has been tombstoned to nil in PrivateChapterNameLedger (Probe B exact scenario).
        let item = MediaItem(id: "m-probeB-1", captureDate: t0, width: 480, height: 270, originalBookmarkData: bookmark, localDayKey: "2024-07-03")
        item.tripID = "t1"
        item.updatedAt = t0
        ctx.insert(item)
        let secretAlias = "Partner Secret Alias"
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName(secretAlias, for: "t1", viewerIsOwner: false, in: ctx, updatedAt: t0.addingTimeInterval(5)))
        XCTAssertNotNil(try CrossDeviceSyncKeys.restorePrivateChapterName(for: "t1", in: ctx, updatedAt: t0.addingTimeInterval(10)))
        try ctx.save()

        let snapshot = TimelineItemSnapshot(item: item)
        let source = TimelineSourceTrip(id: "t1", name: secretAlias, itemIDs: [item.id])
        let doc = TimelineBuilder(calendar: .current).build(items: [snapshot], trips: [source])
        let chapter = try XCTUnwrap(doc.trips.first { $0.id == "t1" })

        // 1) realTitleForSharing fails closed (`nil`) for missing Trip (and still resolves Characters reference).
        XCTAssertNil(FilmPackager.realTitleForSharing(chapterID: "t1", container: container))
        XCTAssertEqual(FilmPackager.realTitleForSharing(chapterID: FilmPackager.charactersReferenceID, container: container), String(localized: "Characters"))

        // 2) FilmPackager.prepare never echoes caller-supplied alias when Trip is missing.
        let prepared = try FilmPackager.prepare(
            chapter, title: secretAlias, kind: "script", isRelayOwner: false, character: nil,
            container: container, relations: PersonRelations(), knownPlaces: KnownPlaceBook()
        )
        XCTAssertEqual(prepared.input.title, "")
        XCTAssertFalse(prepared.input.title.contains(secretAlias))

        // 3) FilmDirector.start & sample fail closed when Trip is missing: no empty FilmChapterRecord,
        // no relay job, no clobbering of an existing record, and drawCharacters uses non-empty "Characters".
        let relay = FilmRelayStandIn()
        let ownerStudio = FilmStudio(store: FilmStandInStore(relay: relay))
        try await ownerStudio.join(relay.invite(owner: true))
        let ownerDirector = FilmDirector(studio: ownerStudio, folder: FilmFolder(root: tempDir("probeB-owner-film")), pollInterval: .seconds(30))

        let partnerStudio = FilmStudio(store: FilmStandInStore(relay: relay))
        try await partnerStudio.join(relay.invite(owner: false))
        let partnerDirector = FilmDirector(studio: partnerStudio, folder: FilmFolder(root: tempDir("probeB-partner-film")), pollInterval: .seconds(30))

        await partnerDirector.start(chapter, title: secretAlias, style: FilmStyle.defaultID, note: nil, container: container)
        XCTAssertNil(partnerDirector.records["t1"], "Missing Trip must not create an empty or aliased FilmChapterRecord")
        XCTAssertNil(partnerDirector.jobs["t1"], "Missing Trip must not send a relay job")

        // Pre-existing record with a valid title must never be overwritten to "" on a missing Trip.
        let existingFolder = FilmFolder(root: tempDir("probeB-existing-film"))
        try existingFolder.save(FilmChapterRecord(chapterID: "t1", title: "Kyoto Autumn", style: FilmStyle.defaultID))
        let existingDirector = FilmDirector(studio: partnerStudio, folder: existingFolder, pollInterval: .seconds(30))
        await existingDirector.start(chapter, title: secretAlias, style: FilmStyle.defaultID, note: nil, container: container)
        XCTAssertEqual(existingDirector.records["t1"]?.title, "Kyoto Autumn", "Missing Trip must not overwrite existing FilmChapterRecord.title to empty")
        XCTAssertNil(existingDirector.jobs["t1"])

        await partnerDirector.drawCharacters(from: chapter, title: secretAlias, note: nil, container: container)
        let charactersTitle = String(localized: "Characters")
        XCTAssertEqual(partnerDirector.characterJob?.title, charactersTitle, "Character job on missing Trip must use non-empty Characters title")
        XCTAssertFalse((partnerDirector.characterJob?.title ?? "").contains(secretAlias))

        await ownerDirector.lookForPartnersFilms()
        XCTAssertNil(ownerDirector.asks["t1"], "Missing Trip must not create an owner ask")
        XCTAssertEqual(ownerDirector.asks[FilmDirector.charactersID]?.title, charactersTitle, "Owner character ask must be non-empty Characters, never empty quotes or alias")

        // sample() also fails closed on missing Trip without creating an empty record or relay job.
        let sampleDirector = FilmDirector(studio: partnerStudio, folder: FilmFolder(root: tempDir("probeB-sample-film")), pollInterval: .seconds(30))
        await sampleDirector.sample(chapter, title: secretAlias, words: "warm watercolor", note: nil, container: container)
        XCTAssertNil(sampleDirector.records["t1"], "sample() on missing Trip must not create an empty or aliased FilmChapterRecord")
        XCTAssertNil(sampleDirector.jobs["t1"], "sample() on missing Trip must not send a relay job")

        // 4) An untitled real Trip with a partner alias uses non-empty fallback "Chapter", never "" or alias.
        let blankTrip = Trip(id: "t-blank", name: "   ", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: ownerAccount)
        let blankItem = MediaItem(id: "m-blank-1", captureDate: t0, width: 480, height: 270, originalBookmarkData: bookmark, localDayKey: "2024-07-03")
        blankItem.tripID = "t-blank"; blankItem.trip = blankTrip; blankItem.updatedAt = t0
        ctx.insert(blankTrip); ctx.insert(blankItem)
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName(secretAlias, for: "t-blank", viewerIsOwner: false, in: ctx, updatedAt: t0.addingTimeInterval(15)))
        try ctx.save()
        let blankDoc = TimelineBuilder(calendar: .current).build(items: [TimelineItemSnapshot(item: blankItem)], trips: [TimelineSourceTrip(id: "t-blank", name: secretAlias, itemIDs: [blankItem.id])])
        let blankChapter = try XCTUnwrap(blankDoc.trips.first { $0.id == "t-blank" })
        await partnerDirector.start(blankChapter, title: secretAlias, style: FilmStyle.defaultID, note: nil, container: container)
        let chapterFallback = String(localized: "Chapter")
        XCTAssertEqual(partnerDirector.records["t-blank"]?.title, chapterFallback, "Untitled Trip must store non-empty fallback title")
        XCTAssertEqual(partnerDirector.jobs["t-blank"]?.title, chapterFallback, "Untitled Trip must send non-empty fallback title")
        XCTAssertFalse((partnerDirector.jobs["t-blank"]?.title ?? "").contains(secretAlias))
    }

    // MARK: - R3-MF-1 (Probes C & D): UserGroup .chapter resolution & non-empty film notification/banner strings

    func testUserGroupChapterResolvesByChapterPrefixAndNotificationsNeverContainEmptyQuotes() async throws {
        let container = try makeContainer()
        let ctx = container.mainContext
        let photoDir = tempDir("probeC-photo")
        try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
        let photoURL = photoDir.appending(path: "frame.jpg")
        try FilmStandInSamples.poster().write(to: photoURL)
        let bookmark = try photoURL.bookmarkData()

        let chapterGroup = UserGroup(id: "g-chapter-1", name: "Summer Wedding", kind: .chapter)
        let manualGroup = UserGroup(id: "g-manual-1", name: "Private Manual Album", kind: .manual)
        let smartGroup = UserGroup(id: "g-smart-1", name: "Smart Group", kind: .smart)
        let stackGroup = UserGroup(id: "g-stack-1", name: "Burst Stack", kind: .stack)
        let item = MediaItem(id: "m-group-1", captureDate: t0, width: 480, height: 270, originalBookmarkData: bookmark, localDayKey: "2024-07-03")
        item.updatedAt = t0
        ctx.insert(chapterGroup); ctx.insert(manualGroup); ctx.insert(smartGroup); ctx.insert(stackGroup); ctx.insert(item)
        try ctx.save()

        // Probe C: chapter.<id> resolves .chapter UserGroup to its real name; raw ID and non-chapter kinds return nil.
        XCTAssertEqual(chapterGroup.chapterPageID, "chapter.g-chapter-1")
        XCTAssertEqual(FilmPackager.realTitleForSharing(chapterID: chapterGroup.chapterPageID, container: container), "Summer Wedding")
        XCTAssertNil(FilmPackager.realTitleForSharing(chapterID: chapterGroup.id, container: container), "Raw group ID without chapter. prefix must not match")
        XCTAssertNil(FilmPackager.realTitleForSharing(chapterID: manualGroup.id, container: container), "Non-chapter .manual group must never match")
        XCTAssertNil(FilmPackager.realTitleForSharing(chapterID: "chapter.\(manualGroup.id)", container: container), "chapter.<manual-id> must never match")
        XCTAssertNil(FilmPackager.realTitleForSharing(chapterID: "chapter.\(smartGroup.id)", container: container), "chapter.<smart-id> must never match")
        XCTAssertNil(FilmPackager.realTitleForSharing(chapterID: "chapter.\(stackGroup.id)", container: container), "chapter.<stack-id> must never match")

        // End-to-end FilmPackager + FilmDirector run on a real UserGroup .chapter uses its real name even if caller passes an alias.
        let secretAlias = "Partner Secret Alias"
        let doc = TimelineBuilder(calendar: .current).build(
            items: [TimelineItemSnapshot(item: item)],
            trips: [TimelineSourceTrip(id: chapterGroup.chapterPageID, name: secretAlias, itemIDs: [item.id])]
        )
        let chapter = try XCTUnwrap(doc.trips.first { $0.id == chapterGroup.chapterPageID })
        let prepared = try FilmPackager.prepare(
            chapter, title: secretAlias, kind: "script", isRelayOwner: false, character: nil,
            container: container, relations: PersonRelations(), knownPlaces: KnownPlaceBook()
        )
        XCTAssertEqual(prepared.input.title, "Summer Wedding")

        let relay = FilmRelayStandIn()
        let ownerStudio = FilmStudio(store: FilmStandInStore(relay: relay))
        try await ownerStudio.join(relay.invite(owner: true))
        let ownerDirector = FilmDirector(studio: ownerStudio, folder: FilmFolder(root: tempDir("probeC-owner-film")), pollInterval: .seconds(30))
        let partnerStudio = FilmStudio(store: FilmStandInStore(relay: relay))
        try await partnerStudio.join(relay.invite(owner: false))
        let partnerDirector = FilmDirector(studio: partnerStudio, folder: FilmFolder(root: tempDir("probeC-partner-film")), pollInterval: .seconds(30))

        await partnerDirector.start(chapter, title: secretAlias, style: FilmStyle.defaultID, note: nil, container: container)
        XCTAssertEqual(partnerDirector.records[chapterGroup.chapterPageID]?.title, "Summer Wedding")
        XCTAssertEqual(partnerDirector.jobs[chapterGroup.chapterPageID]?.title, "Summer Wedding")
        await ownerDirector.lookForPartnersFilms()
        XCTAssertEqual(ownerDirector.asks[chapterGroup.chapterPageID]?.title, "Summer Wedding")

        // Probe D: all 5 film notification strings and banner fallback must never contain empty quotes “”.
        for emptyInput: String? in [nil, "", "   \n"] {
            let titles = [
                FilmDirector.sampleReadyNotificationTitle(for: emptyInput),
                FilmDirector.scriptReadyNotificationTitle(for: emptyInput),
                FilmDirector.filmReadyNotificationTitle(for: emptyInput),
                FilmDirector.partnerStartedNotificationTitle(partnerName: "Partner", chapterTitle: emptyInput),
                FilmDirector.partnerAskNotificationTitle(partnerName: "Partner", chapterTitle: emptyInput),
            ]
            for rendered in titles {
                XCTAssertFalse(rendered.contains("“”"), "Notification must never render empty quotes: \(rendered)")
                XCTAssertTrue(rendered.contains(String(localized: "Chapter")), "Empty chapter title should fall back cleanly: \(rendered)")
            }
        }
        let bannerTitle = FilmDirector.partnerAskNotificationTitle(
            partnerName: "Partner",
            chapterTitle: FilmDirector.nonEmptyTitle("", fallback: "Summer Wedding")
        )
        XCTAssertFalse(bannerTitle.contains("“”"))
        XCTAssertTrue(bannerTitle.contains("Summer Wedding"))
    }

    // MARK: - R4-MF-1 (Probes E1 & E2): Partner or post-leave Film Relay owner fails closed on rewrite/draw/restyle when Trip is missing

    func testPartnerRelayOwnerRewriteDrawRestyleFailClosedWhenTripIsMissing() async throws {
        let secretAlias = "Partner Secret Alias"
        let script = try FilmScript(data: Data(FilmStandInSamples.script.utf8))
        let photoDir = tempDir("probeE-photo")
        try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
        let photoURL = photoDir.appending(path: "frame.jpg")
        try FilmStandInSamples.poster().write(to: photoURL)
        let bookmark = try photoURL.bookmarkData()

        func makeDirector(
            role: FilmStudio.PartnerSharingRole,
            folderLabel: String
        ) async throws -> (director: FilmDirector, trip: TimelineTrip, container: ModelContainer) {
            let container = try makeContainer()
            let ctx = container.mainContext
            let item = MediaItem(id: "m-probeE-\(folderLabel)", captureDate: t0, width: 480, height: 270, originalBookmarkData: bookmark, localDayKey: "2024-07-03")
            item.tripID = "t1"; item.updatedAt = t0
            ctx.insert(item)
            try ctx.save()

            let relay = FilmRelayStandIn()
            relay.outputs[.script] = ["script.json": Data(FilmStandInSamples.script.utf8)]
            relay.outputs[.draw] = ["film.mp4": Data([1, 2]), "poster.jpg": FilmStandInSamples.poster(), "source.zip": Data([3])]
            let studio = FilmStudio(store: FilmStandInStore(relay: relay), partnerSharingRole: { role })
            // This Mac owns the Film Relay (link.isOwner == true), independent of CloudKit sharing role.
            try await studio.join(relay.invite(owner: true))

            let folder = FilmFolder(root: tempDir("probeE-\(folderLabel)"))
            try folder.saveScript(script, for: "t1")
            let baseRecord = FilmChapterRecord(
                chapterID: "t1", title: secretAlias, style: FilmStyle.defaultID,
                scriptReady: true
            )
            let version = FilmChapterRecord.Version(id: "v1", style: FilmStyle.defaultID, madeAt: t0)
            _ = try folder.addVersion(
                version,
                files: ["film.mp4": Data([1]), "poster.jpg": FilmStandInSamples.poster(), "script.json": try script.data()],
                to: baseRecord
            )
            let director = FilmDirector(studio: studio, folder: folder, pollInterval: .seconds(30))
            let doc = TimelineBuilder(calendar: .current).build(
                items: [TimelineItemSnapshot(item: item)],
                trips: [TimelineSourceTrip(id: "t1", name: secretAlias, itemIDs: [item.id])]
            )
            let chapter = try XCTUnwrap(doc.trips.first { $0.id == "t1" })
            return (director, chapter, container)
        }

        // Probe E1: CloudKit sharing .partner who is the Film Relay owner (link.isOwner == true), missing Trip("t1").
        // Even with no ledger entry or with an active alias, rewrite/draw/restyle MUST fail closed (nil job, zero alias sent).
        let (e1Director, e1Chapter, e1Container) = try await makeDirector(role: .partner, folderLabel: "e1")
        await e1Director.rewrite(e1Chapter, wish: "More warmth", container: e1Container)
        XCTAssertNil(e1Director.records["t1"]?.jobID, "Probe E1: CloudKit partner relay owner must fail closed on rewrite")
        XCTAssertNil(e1Director.jobs["t1"])
        await e1Director.draw(e1Chapter, script: script, container: e1Container)
        XCTAssertNil(e1Director.records["t1"]?.jobID, "Probe E1: CloudKit partner relay owner must fail closed on draw")
        XCTAssertNil(e1Director.jobs["t1"])
        await e1Director.restyle(e1Chapter, style: FilmStyle.defaultID, container: e1Container)
        XCTAssertNil(e1Director.records["t1"]?.jobID, "Probe E1: CloudKit partner relay owner must fail closed on restyle")
        XCTAssertNil(e1Director.jobs["t1"])

        // Also with an active alias set in LocalDecision for t1.
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName(secretAlias, for: "t1", viewerIsOwner: false, in: e1Container.mainContext, updatedAt: t0.addingTimeInterval(5)))
        try e1Container.mainContext.save()
        await e1Director.rewrite(e1Chapter, wish: "Warmer palette", container: e1Container)
        XCTAssertNil(e1Director.records["t1"]?.jobID, "Probe E1 (active alias): partner relay owner must fail closed on rewrite")
        XCTAssertNil(e1Director.jobs["t1"])

        // Probe E2: Post-leave CloudKit .none relay owner (link.isOwner == true), missing Trip("t1"),
        // with a nil tombstone for "t1" in PrivateChapterNameLedger.entries["t1"] -> MUST fail closed on rewrite/draw/restyle.
        let (e2Director, e2Chapter, e2Container) = try await makeDirector(role: .none, folderLabel: "e2")
        XCTAssertNotNil(try CrossDeviceSyncKeys.setPrivateChapterName(secretAlias, for: "t1", viewerIsOwner: false, in: e2Container.mainContext, updatedAt: t0.addingTimeInterval(5)))
        XCTAssertNotNil(try CrossDeviceSyncKeys.restorePrivateChapterName(for: "t1", in: e2Container.mainContext, updatedAt: t0.addingTimeInterval(10)))
        try e2Container.mainContext.save()

        await e2Director.rewrite(e2Chapter, wish: "More sunset", container: e2Container)
        XCTAssertNil(e2Director.records["t1"]?.jobID, "Probe E2: post-leave relay owner with tombstone must fail closed on rewrite")
        XCTAssertNil(e2Director.jobs["t1"])
        await e2Director.draw(e2Chapter, script: script, container: e2Container)
        XCTAssertNil(e2Director.records["t1"]?.jobID, "Probe E2: post-leave relay owner with tombstone must fail closed on draw")
        XCTAssertNil(e2Director.jobs["t1"])
        await e2Director.restyle(e2Chapter, style: FilmStyle.defaultID, container: e2Container)
        XCTAssertNil(e2Director.records["t1"]?.jobID, "Probe E2: post-leave relay owner with tombstone must fail closed on restyle")
        XCTAssertNil(e2Director.jobs["t1"])
    }
}
