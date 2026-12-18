import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import os
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// Headless engine-wiring tests for P-PhoneShare PS-2:
/// - Three-endpoint (`Owner iPhone` <-> `Owner Mac` <-> `Partner`) `phoneShareTrips` / `phoneUnshareTrips`
/// - Cross-device `OwnerSharingScopeLedger` sync & out-of-order Mac adoption fallback
/// - `PhoneDailyStore.promoteOwn` & `ShareExtensionInbox.drain` with append-only `OwnPreviewTransport.uploadOwnPhonePreviews`
/// - Missing-preview backfill on Mac-originated chapters with zero `PreviewAsset` deletions
/// - Delete guard unbroken + Q5 A on-demand `moments-own` creation + R7 participant guard
/// - `stopSharing` clears scope ledger and allows clean restart without stale tombstones
@MainActor
final class PhoneShareEngineTests: XCTestCase {
    private var folders: [URL] = []
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_720_000_000)
    private let ownKey = Data(repeating: 0x3A, count: 32)
    private let ownerAccount = "_synthetic-owner"
    private let partnerAccount = "_synthetic-partner"
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownPreviewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)

    override func tearDown() async throws {
        containers.removeAll()
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    private func copyRecord(_ record: CKRecord, toZoneID zoneID: CKRecordZone.ID) -> CKRecord {
        let copied = CKRecord(recordType: record.recordType, recordID: CKRecord.ID(recordName: record.recordID.recordName, zoneID: zoneID))
        for key in record.allKeys() {
            if let asset = record[key] as? CKAsset, let url = asset.fileURL {
                copied[key] = CKAsset(fileURL: url)
            } else {
                copied[key] = record[key]
            }
        }
        return copied
    }

    private func tempDir(_ label: String) -> URL {
        let base = FileManager.default.temporaryDirectory.standardizedFileURL
        let url = base.appending(path: "PhoneShareEngineTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        precondition(url.standardizedFileURL.path.hasPrefix(base.path), "Test folder must stay inside temporaryDirectory")
        folders.append(url)
        return url
    }

    private func makeJPEG(width: Int = 96, height: Int = 96) throws -> Data {
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.65, green: 0.42, blue: 0.30, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private final actor RecordingOwnPreviewBackend: OwnPreviewCloudBackend {
        var listCalls = 0
        var ensureCalls = 0
        var savedRecords: [String: CKRecord] = [:]
        var deletedRecordIDs: [CKRecord.ID] = []
        private var storedRecords: [String: CKRecord] = [:]

        func seedRecord(_ record: CKRecord) {
            storedRecords[record.recordID.recordName] = record
        }

        func ensureZone(_ zoneID: CKRecordZone.ID) async throws {
            ensureCalls += 1
        }

        func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
            listCalls += 1
            return Set(storedRecords.keys)
        }

        func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
            let outcome = try await modifyRecordsDetailed(saving: saving, deleting: deleting)
            return (outcome.saved, outcome.deleted)
        }

        func modifyRecordsDetailed(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> OwnPreviewModifyOutcome {
            var saved = Set<CKRecord.ID>()
            for r in saving {
                savedRecords[r.recordID.recordName] = r
                storedRecords[r.recordID.recordName] = r
                saved.insert(r.recordID)
            }
            var deleted = Set<CKRecord.ID>()
            for id in deleting {
                deletedRecordIDs.append(id)
                storedRecords.removeValue(forKey: id.recordName)
                deleted.insert(id)
            }
            return OwnPreviewModifyOutcome(saved: saved, deleted: deleted)
        }

        func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
            storedRecords[id.recordName]
        }

        func stats() -> (listCalls: Int, ensureCalls: Int, savedNames: Set<String>, deletedCount: Int) {
            (listCalls, ensureCalls, Set(savedRecords.keys), deletedRecordIDs.count)
        }
    }

    // MARK: 1. Three-endpoint share subgraph push + unshare from shared-only

    func testPhoneShareTripPushesSubgraphAndUnshareRemovesFromSharedOnly() async throws {
        let jpeg = try makeJPEG()
        let ownerAccounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)

        let phoneContainer = try makeInMemoryContainer()
        let macContainer = try makeInMemoryContainer()
        let partnerContainer = try makeInMemoryContainer()

        let phonePreviews = SharedPreviewFiles(folder: tempDir("t1-phone-previews"))
        let partnerPreviews = SharedPreviewFiles(folder: tempDir("t1-partner-previews"))

        // Seed owner iPhone with trip t1, own photo, preview file, and memory.
        let phoneCtx = phoneContainer.mainContext
        let t1 = Trip(id: "t1", name: "Lisbon", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let p1 = MediaItem(id: "m1", captureDate: t0, kind: .photo, source: .file, tripID: "t1", updatedAt: t0, updatedBy: MomentsAccount.localID, localDayKey: "2024-07-03")
        p1.sourceRaw = SyncModelCoding.sharedSourceRaw
        p1.ownerAccountID = MomentsAccount.localID
        p1.trip = t1
        let mem1 = Memory(id: "mem1", text: "Warm evening tram", author: .me, authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0, updatedBy: MomentsAccount.localID, mediaItem: p1)
        phoneCtx.insert(t1); phoneCtx.insert(p1); phoneCtx.insert(mem1)
        try phoneCtx.save()
        _ = try phonePreviews.write(jpeg, mediaID: "m1")

        let sharedScopeBox = OSAllocatedUnfairLock<Set<String>>(initialState: ["t1"])
        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: phoneContainer,
            scope: .privateDatabase,
            zones: [
                .init(
                    space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t1-phone-shared"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { sharedScopeBox.withLock { $0 } }
                ),
                .init(
                    space: .own, zoneID: ownZoneID, stateFolder: tempDir("t1-phone-own"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { sharedScopeBox.withLock { $0 } }, recordNameKey: ownKey
                ),
            ],
            accounts: ownerAccounts,
            previews: phonePreviews
        )
        let partnerZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: ownerAccount)
        let partnerEngine = try CloudSyncEngine.makeForTesting(
            container: partnerContainer,
            scope: .sharedDatabase,
            zones: [
                .init(space: .shared, zoneID: partnerZoneID, stateFolder: tempDir("t1-partner-shared"), phonePushOnly: true, isPartner: true),
            ],
            accounts: partnerAccounts,
            previews: partnerPreviews
        )
        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("t1-mac-own"), recordNameKey: ownKey),
            ],
            accounts: ownerAccounts,
            previews: SharedPreviewFiles(folder: tempDir("t1-mac-previews"))
        )

        // First push t1 + m1 + mem1 to moments-own so Mac also has it in .own.
        await phoneEngine.phoneSyncPrepare(
            saved: [SyncRecordKey(.trip, "t1"), SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.memory, "mem1")],
            deleted: []
        )
        let ownOut = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0)
        await phoneEngine.testApplyFetched(modifications: ownOut.saves)
        await macEngine.testApplyFetched(modifications: ownOut.saves)

        // Now iPhone explicitly shares t1 into moments-shared.
        let queued = await phoneEngine.phoneShareTrips(["t1"])
        XCTAssertTrue(queued.contains(SyncRecordKey(.trip, "t1")))
        XCTAssertTrue(queued.contains(SyncRecordKey(.mediaItem, "m1")))
        XCTAssertTrue(queued.contains(SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "m1"))))
        XCTAssertTrue(queued.contains(SyncRecordKey(.memory, "mem1")))

        let sharedOut = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0)
        // Confirm into owner's base (as server ack does) and deliver to Partner (in partner's shared zoneID).
        await phoneEngine.testApplyFetched(modifications: sharedOut.saves)
        let partnerRecords = sharedOut.saves.map { copyRecord($0, toZoneID: partnerZoneID) }
        await partnerEngine.testApplyFetched(modifications: partnerRecords)

        let partnerCtx = partnerContainer.mainContext
        XCTAssertEqual(try partnerCtx.fetch(FetchDescriptor<Trip>()).map(\.id), ["t1"])
        XCTAssertEqual(try partnerCtx.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m1"])
        XCTAssertEqual(try partnerCtx.fetch(FetchDescriptor<Memory>()).map(\.text), ["Warm evening tram"])
        XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: partnerPreviews.url(mediaID: "m1")))

        // Now owner iPhone unshares t1: must remove from moments-shared ONLY, leaving local + .own intact.
        sharedScopeBox.withLock { $0 = [] }
        let removed = await phoneEngine.phoneUnshareTrips(["t1"], remainingSharedTripIDs: [])
        XCTAssertTrue(removed.contains(SyncRecordKey(.trip, "t1")))
        XCTAssertTrue(removed.contains(SyncRecordKey(.mediaItem, "m1")))

        let unshareOut = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(30))
        XCTAssertFalse(unshareOut.deletes.isEmpty)
        let partnerDeletions: [(id: CKRecord.ID, type: CKRecord.RecordType)] = unshareOut.deletes.compactMap { delID in
            guard let orig = sharedOut.saves.first(where: { $0.recordID.recordName == delID.recordName }) else { return nil }
            return (CKRecord.ID(recordName: delID.recordName, zoneID: partnerZoneID), orig.recordType)
        }
        await partnerEngine.testApplyFetched(modifications: [], deletions: partnerDeletions)

        XCTAssertTrue(try partnerCtx.fetch(FetchDescriptor<Trip>()).isEmpty, "Partner must lose unshared trip")
        XCTAssertTrue(try partnerCtx.fetch(FetchDescriptor<MediaItem>()).isEmpty, "Partner must lose unshared photo")
        XCTAssertEqual(try phoneCtx.fetch(FetchDescriptor<Trip>()).map(\.id), ["t1"], "Owner iPhone local trip must stay intact")
        XCTAssertEqual(try phoneCtx.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m1"], "Owner iPhone local photo must stay intact")
        let ownAfterUnshare = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(40))
        XCTAssertTrue(ownAfterUnshare.deletes.isEmpty, "Unsharing must emit ZERO deletes to moments-own")
        XCTAssertEqual(try macContainer.mainContext.fetch(FetchDescriptor<Trip>()).map(\.id), ["t1"])
    }

    // MARK: 2. Owner Mac adopts phone scope change (normal + out-of-order) and never reverts

    func testOwnerMacAdoptsPhoneScopeChangeAndNeverRevertsSharedOrUnsharedTrip() async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let phoneContainer = try makeInMemoryContainer()
        let macContainer = try makeInMemoryContainer()
        // Seed identical trips t1, t2, t3 on both Owner iPhone and Owner Mac.
        for container in [phoneContainer, macContainer] {
            let ctx = container.mainContext
            for (id, name) in [("t1", "Old Shared"), ("t2", "Phone Added"), ("t3", "Out of Order")] {
                let trip = Trip(id: id, name: name, startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
                let photo = MediaItem(id: "m-\(id)", captureDate: t0, kind: .photo, source: .file, tripID: id, updatedAt: t0, updatedBy: MomentsAccount.localID)
                photo.ownerAccountID = MomentsAccount.localID
                photo.trip = trip
                ctx.insert(trip); ctx.insert(photo)
            }
            try ctx.save()
        }

        let phoneSettingsStore = try SyncStateStore(folder: tempDir("t2-phone-settings"))
        let macSettingsStore = try SyncStateStore(folder: tempDir("t2-mac-settings"))
        let initialSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]),
            partnerAccountID: partnerAccount,
            role: .owner,
            zoneOwnerName: ownerAccount,
            sharingSince: t0
        )
        try phoneSettingsStore.saveSettings(initialSettings)
        try macSettingsStore.saveSettings(initialSettings)

        let phoneController = SharingController(phonePushOnly: true)
        let macController = SharingController(phonePushOnly: false)

        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: phoneContainer,
            scope: .privateDatabase,
            zones: [
                .init(
                    space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t2-phone-shared"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t1", "t2", "t3"] }
                ),
                .init(
                    space: .own, zoneID: ownZoneID, stateFolder: tempDir("t2-phone-own"),
                    phonePushOnly: true, isOwner: true, recordNameKey: ownKey
                ),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: tempDir("t2-phone-previews"))
        )
        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t2-mac-shared")),
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("t2-mac-own"), recordNameKey: ownKey),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: tempDir("t2-mac-previews"))
        )

        phoneController.testConfigureAccountSwitchState(
            container: phoneContainer, accountID: ownerAccount, settingsStore: phoneSettingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: phoneEngine
        )
        macController.testConfigureAccountSwitchState(
            container: macContainer, accountID: ownerAccount, settingsStore: macSettingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: macEngine
        )
        await phoneController.testWireConfiguredEngines()
        await macController.testWireConfiguredEngines()

        // Seed Mac's initial shared zone with t1 already synced.
        await macEngine.reconcile(sharingScope: .selectedTrips(["t1"]))
        _ = await macEngine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)

        // (A) iPhone shares t2 -> writes ownerSharingScope -> pushes via .own -> Mac adopts & keeps t2.
        phoneController.setTrip("t2", shared: true)
        await phoneController.testWaitForPendingSync()
        let phoneOwnAdd = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(10))
        let phoneSharedAdd = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(10))
        await macEngine.testApplyFetched(modifications: phoneOwnAdd.saves + phoneSharedAdd.saves)
        _ = macController.reloadOwnerSharingScopeFromStore()
        XCTAssertTrue(macController.sharedTripIDs.contains("t2"))

        await macEngine.reconcile(sharingScope: macController.testSettingsSnapshot.scope)
        let macAfterAdd = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(15))
        XCTAssertTrue(macAfterAdd.deletes.isEmpty, "Mac must NOT delete t2 that iPhone just shared")

        // (B) iPhone unshares t1 -> Mac adopts tombstone -> reconcile must NOT re-upload t1.
        phoneController.setTrip("t1", shared: false)
        await phoneController.testWaitForPendingSync()
        let phoneOwnUnshare = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(30))
        await macEngine.testApplyFetched(modifications: phoneOwnUnshare.saves)
        _ = macController.reloadOwnerSharingScopeFromStore()
        XCTAssertFalse(macController.sharedTripIDs.contains("t1"))
        XCTAssertTrue(macController.sharedTripIDs.contains("t2"))

        await macEngine.reconcile(sharingScope: macController.testSettingsSnapshot.scope)
        let macAfterUnshare = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(35))
        let reuploadedTripIDs = Set(macAfterUnshare.saves.filter { $0.recordType == "Trip" }.compactMap { $0[SyncSchema.idField] as? String })
        XCTAssertFalse(reuploadedTripIDs.contains("t1"), "Mac must NEVER re-upload a trip iPhone unshared")

        // (C) Out-of-order: Mac receives t3 in moments-shared BEFORE moments-own syncs ownerSharingScope.
        let t3Record = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t3"), zoneID: sharedZoneID))
        t3Record[SyncSchema.idField] = "t3"
        t3Record["name"] = "Out of Order"
        t3Record["updatedAt"] = t0.addingTimeInterval(60)
        t3Record[SyncSchema.formatField] = Int64(SyncFormat.current)
        await macEngine.testApplyFetched(modifications: [t3Record])
        // Let the MainActor callback from onOwnerSharedTripsFetched settle.
        for _ in 0..<50 {
            if macController.sharedTripIDs.contains("t3") { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(macController.sharedTripIDs.contains("t3"), "Out-of-order shared trip t3 must be adopted on owner Mac")

        await macEngine.reconcile(sharingScope: macController.testSettingsSnapshot.scope)
        let macAfterOutOfOrder = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(65))
        let deletedT3 = macAfterOutOfOrder.deletes.contains { $0.recordName == SyncRecordName.make(type: .trip, id: "t3") }
        XCTAssertFalse(deletedT3, "Mac must NOT delete out-of-order phone-shared trip t3 before moments-own arrives")
    }

    // MARK: 3. Daily promoteOwn + ShareExtensionInbox push own media/preview without leaking private to .shared

    func testPhoneDailyPromoteAndShareExtensionPushOwnMediaAndPreviewWithoutLeakingToShared() async throws {
        let jpeg = try makeJPEG()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let previews = SharedPreviewFiles(folder: tempDir("t3-previews"))
        let backend = RecordingOwnPreviewBackend()
        let transport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: previews)

        // Seed a preexisting shared trip `t-shared` and an own DailyMoment to promote into a NEW private chapter.
        let ctx = container.mainContext
        let sharedTrip = Trip(id: "t-shared", name: "Shared Chapter", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let daily = DailyMoment(
            id: "dm-1", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            authorDisplayName: "Me", captureDate: t0, createdAt: t0, updatedAt: t0,
            mediaKind: .photo, originalContentHash: "hash-dm-1", placeName: "Harbor", remarkText: "Quiet harbor morning"
        )
        ctx.insert(sharedTrip)
        ctx.insert(daily)
        try ctx.save()
        _ = try previews.write(jpeg, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-1"))

        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(
                    space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t3-shared"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t-shared"] }
                ),
                .init(
                    space: .own, zoneID: ownZoneID, stateFolder: tempDir("t3-own"),
                    phonePushOnly: true, isOwner: true, recordNameKey: ownKey
                ),
            ],
            accounts: accounts,
            previews: previews
        )
        // Mark `t-shared` as already present in moments-shared base.
        let sharedTripRecord = CKRecord(recordType: "Trip", recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t-shared"), zoneID: sharedZoneID))
        sharedTripRecord[SyncSchema.idField] = "t-shared"
        sharedTripRecord["name"] = "Shared Chapter"
        sharedTripRecord["updatedAt"] = t0
        sharedTripRecord[SyncSchema.formatField] = Int64(SyncFormat.current)
        await engine.testApplyFetched(modifications: [sharedTripRecord])

        let settingsStore = try SyncStateStore(folder: tempDir("t3-settings"))
        let settings = SyncStateStore.Settings(scope: .selectedTrips(["t-shared"]), partnerAccountID: partnerAccount, role: .owner, zoneOwnerName: ownerAccount, sharingSince: t0)
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: settings, ownZoneKey: ownKey, ownPreviewTransport: transport, privateEngine: engine
        )

        // (A) Promote own DailyMoment into a NEW private chapter via PhoneDailyStore.promoteOwn.
        let shelf = ChapterShelf(store: LibraryStore())
        let dailyStore = PhoneDailyStore(
            container: container,
            shelf: shelf,
            previews: previews,
            sharingScope: { .selectedTrips(["t-shared"]) },
            dailyCirclesEnabled: { true },
            onLocalSave: { saved, deleted in controller.notePhoneSave(saved: saved, deleted: deleted) }
        )
        let promo = try dailyStore.promoteOwn(momentID: "dm-1", to: .newChapter(name: "Private Diary"), now: t0.addingTimeInterval(10))

        // (B) Drain ShareExtensionInbox batch into the SHARED chapter `t-shared`.
        let inbox = ShareExtensionInbox(rootURL: tempDir("t3-inbox"))
        _ = try inbox.queue.stageBatch(
            id: "share-ext-batch-1",
            destination: .chapter(id: "t-shared", name: "Shared Chapter"),
            memoryText: "Added from Share Extension",
            images: [ShareExtensionStagedImage(jpegData: jpeg, captureDate: t0.addingTimeInterval(20), placeName: "Cafe")],
            now: t0.addingTimeInterval(20)
        )
        let drained = await inbox.drain(
            container: container, previews: previews, sharing: controller,
            authorDisplayName: "Me", dailyCirclesEnabled: true, now: t0.addingTimeInterval(20)
        )
        XCTAssertEqual(drained.importedImages, 1)

        // Run the scheduled phone sync pass immediately (zero sleep).
        _ = controller.scheduleSync(after: 0)
        await controller.testWaitForPendingSync()

        let ownOut = await engine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(30))
        let sharedOut = await engine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(30))

        // Private promoted chapter & media go to .own, NEVER to .shared.
        let ownTripNames = Set(ownOut.saves.filter { $0.recordType == "OwnTrip" }.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        let ownMediaIDs = Set(ownOut.saves.filter { $0.recordType == "OwnMediaItem" }.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        XCTAssertTrue(ownTripNames.contains(promo.tripID))
        XCTAssertTrue(ownMediaIDs.contains(promo.mediaItemID))

        let sharedIDs = Set(sharedOut.saves.compactMap { $0[SyncSchema.idField] as? String })
        XCTAssertFalse(sharedIDs.contains(promo.tripID), "Private promoted trip MUST NOT leak into moments-shared")
        XCTAssertFalse(sharedIDs.contains(promo.mediaItemID), "Private promoted photo MUST NOT leak into moments-shared")

        // Share Extension photo in `t-shared` goes to BOTH .own and .shared (including PreviewAsset + Memory).
        let extMediaIDs = ownMediaIDs.subtracting([promo.mediaItemID])
        let extMediaID: String = try XCTUnwrap(extMediaIDs.first)
        XCTAssertTrue(sharedIDs.contains(extMediaID), "Share Extension photo in shared trip must push to moments-shared")
        XCTAssertTrue(sharedIDs.contains(SharedPreview.recordID(mediaID: extMediaID)), "Share Extension preview must push to moments-shared")

        // OwnPreviewTransport must have uploaded BOTH previews append-only: 0 list calls, 0 deletes!
        let stats = await backend.stats()
        XCTAssertEqual(stats.listCalls, 0, "uploadOwnPhonePreviews must NEVER call listPresentRecordNames")
        XCTAssertEqual(stats.deletedCount, 0, "uploadOwnPhonePreviews must NEVER delete server previews")
        XCTAssertTrue(stats.savedNames.contains(OwnPreviewTransport.recordName(mediaID: promo.mediaItemID, key: ownKey)))
        XCTAssertTrue(stats.savedNames.contains(OwnPreviewTransport.recordName(mediaID: extMediaID, key: ownKey)))
    }

    // MARK: 4. Mac-originated chapter missing local preview: backfill without emitting PreviewAsset delete

    func testPhoneShareMacOriginatedChapterBackfillsMissingPreviewWithoutEmittingPreviewDeletion() async throws {
        let jpeg = try makeJPEG()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let phonePreviews = SharedPreviewFiles(folder: tempDir("t4-phone-previews"))
        let macPreviews = SharedPreviewFiles(folder: tempDir("t4-mac-previews"))

        // Seed Mac's encrypted OwnPreviewAsset in the fake OwnPreviewCloudBackend (NOT yet on phone disk!).
        _ = try macPreviews.write(jpeg, mediaID: "m-mac")
        let backend = RecordingOwnPreviewBackend()
        let macTransport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: macPreviews)
        _ = await macTransport.uploadOwnPhonePreviews(mediaIDs: ["m-mac"])

        // Phone has Mac's trip + photo metadata, but ZERO local preview file on disk.
        let ctx = container.mainContext
        let trip = Trip(id: "t-mac", name: "Mac Chapter", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let photo = MediaItem(id: "m-mac", captureDate: t0, kind: .photo, source: .file, tripID: "t-mac", updatedAt: t0, updatedBy: MomentsAccount.localID)
        photo.sourceRaw = SyncModelCoding.sharedSourceRaw
        photo.ownerAccountID = MomentsAccount.localID
        photo.trip = trip
        ctx.insert(trip); ctx.insert(photo)
        try ctx.save()
        XCTAssertFalse(SharedPreviewFiles.isNonEmptyFile(at: phonePreviews.url(mediaID: "m-mac")))

        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(
                    space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t4-phone-shared"),
                    phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t-mac"] }
                ),
            ],
            accounts: accounts,
            previews: phonePreviews
        )

        // (A) Without fetchMissingPreview (e.g. offline): shares metadata with ZERO PreviewAsset deletions.
        _ = await phoneEngine.phoneShareTrips(["t-mac"], fetchMissingPreview: nil)
        let offlineOut = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0)
        XCTAssertTrue(offlineOut.deletes.isEmpty, "Missing local preview must NEVER emit a PreviewAsset deletion")
        XCTAssertFalse(offlineOut.saves.contains { $0.recordType == "PreviewAsset" })

        // (B) With OwnPreviewTransport.fetchPreview backfill: fetches JPEG on demand and queues PreviewAsset.
        let phoneTransport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: phonePreviews)
        let queued = await phoneEngine.phoneShareTrips(["t-mac"]) { mediaID in
            await phoneTransport.fetchPreview(mediaID: mediaID)
        }
        XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: phonePreviews.url(mediaID: "m-mac")))
        XCTAssertTrue(queued.contains(SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "m-mac"))))
        let onlineOut = await phoneEngine.testBuildOutgoingRecords(for: .shared, now: t0.addingTimeInterval(10))
        XCTAssertTrue(onlineOut.deletes.isEmpty)
        XCTAssertTrue(onlineOut.saves.contains { $0.recordType == "PreviewAsset" })
    }

    // MARK: 5. Delete guard, Q5 A own-zone on-demand rule, append-only OwnPreviewTransport, and R7 participant guard

    func testPhoneOwnZoneDeleteGuardUnbrokenAndQ5AAndParticipantGuards() async throws {
        // Q5 A: phonePushOnly creates moments-own on .zoneNotFound ONLY for explicit pendingSaves.
        XCTAssertFalse(
            CloudSyncEngine.shouldQueueZoneSave(scope: .privateDatabase, hasSavedEngineState: false, zonePendingDeletion: false, phonePushOnly: true),
            "start() must never blindly create moments-own on phonePushOnly"
        )
        XCTAssertFalse(
            CloudSyncEngine.shouldCreateOwnZoneOnZoneNotFound(scope: .privateDatabase, phonePushOnly: true, hasSavedBases: false, zonePendingDeletion: false, hasPendingSaves: false),
            "Q5 A: empty pendingSaves must NOT create moments-own on phonePushOnly"
        )
        XCTAssertTrue(
            CloudSyncEngine.shouldCreateOwnZoneOnZoneNotFound(scope: .privateDatabase, phonePushOnly: true, hasSavedBases: false, zonePendingDeletion: false, hasPendingSaves: true),
            "Q5 A: explicit pendingSaves on fresh pure-iPhone account MUST allow creating moments-own"
        )
        XCTAssertFalse(
            CloudSyncEngine.shouldCreateOwnZoneOnZoneNotFound(scope: .privateDatabase, phonePushOnly: true, hasSavedBases: true, zonePendingDeletion: false, hasPendingSaves: true),
            "Q5 A: zone with prior saved bases follows remote-deletion recovery, not blind recreate"
        )

        // Append-only OwnPreviewTransport.uploadOwnPhonePreviews never lists or prunes existing server strays.
        let jpeg = try makeJPEG()
        let previews = SharedPreviewFiles(folder: tempDir("t5-previews"))
        _ = try previews.write(jpeg, mediaID: "m-new")
        let backend = RecordingOwnPreviewBackend()
        let stray = CKRecord(recordType: "OwnPreviewAsset", recordID: CKRecord.ID(recordName: OwnPreviewTransport.recordName(mediaID: "m-stray", key: ownKey), zoneID: ownPreviewsZoneID))
        await backend.seedRecord(stray)
        let transport = OwnPreviewTransport(backend: backend, zoneID: ownPreviewsZoneID, nameKey: ownKey, previews: previews)
        let uploaded = await transport.uploadOwnPhonePreviews(mediaIDs: ["m-new"])
        XCTAssertEqual(uploaded, ["m-new"])
        let stats = await backend.stats()
        XCTAssertEqual(stats.listCalls, 0)
        XCTAssertEqual(stats.deletedCount, 0)

        // R7: Participant cannot call phoneShareTrips or phoneUnshareTrips.
        let container = try makeInMemoryContainer()
        let partnerEngine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t5-partner"), phonePushOnly: true, isPartner: true)],
            accounts: SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount),
            previews: previews
        )
        let partnerQueued = await partnerEngine.phoneShareTrips(["t1"])
        let partnerRemoved = await partnerEngine.phoneUnshareTrips(["t1"], remainingSharedTripIDs: [])
        XCTAssertTrue(partnerQueued.isEmpty)
        XCTAssertTrue(partnerRemoved.isEmpty)
    }

    // MARK: 6. stopSharing clears scope ledger and allows clean restart without stale tombstones

    func testStopSharingClearsScopeLedgerAndAllowsCleanRestart() async throws {
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let container = try makeInMemoryContainer()
        let settingsStore = try SyncStateStore(folder: tempDir("t6-settings"))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: tempDir("t6-shared"), phonePushOnly: true, isOwner: true, ownerSharedTripIDsProvider: { ["t1", "t2"] }),
                .init(space: .own, zoneID: ownZoneID, stateFolder: tempDir("t6-own"), phonePushOnly: true, isOwner: true, recordNameKey: ownKey),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: tempDir("t6-previews"))
        )
        let initialSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]), partnerAccountID: partnerAccount, role: .owner,
            zoneOwnerName: ownerAccount, sharingSince: t0
        )
        try settingsStore.saveSettings(initialSettings)

        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: initialSettings, ownZoneKey: ownKey, privateEngine: engine
        )

        // Share t1, then unshare t1 so a `t1: false` tombstone exists in the ledger.
        controller.recordOwnerSharingScope(tripIDs: ["t1"], shared: true, now: t0, replaceEpoch: true)
        controller.recordOwnerSharingScope(tripIDs: ["t1"], shared: false, now: t0.addingTimeInterval(10))
        let staleLedger = try XCTUnwrap(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container)))
        XCTAssertEqual(staleLedger.entries["t1"]?.shared, false)

        // Stop sharing (forgetSyncing): clears local ownerSharingScope ledger and queues deletion in .own.
        await controller.testForgetSyncing(removingReceived: false)
        XCTAssertNil(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container)), "stopSharing must clear local scope ledger")
        XCTAssertGreaterThan(controller.testPendingPhoneDeletedCount, 0, "stopSharing must queue ownerScope deletion in moments-own")

        // Restart a fresh share with [t2] (and even re-sharing t1) at a later epoch: stale tombstone must not interfere.
        let restartedSettings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1", "t2"]), partnerAccountID: nil, role: .owner,
            zoneOwnerName: ownerAccount, sharingSince: t0.addingTimeInterval(600)
        )
        controller.testConfigureAccountSwitchState(
            container: container, accountID: ownerAccount, settingsStore: settingsStore,
            settings: restartedSettings, ownZoneKey: ownKey
        )
        controller.recordOwnerSharingScope(tripIDs: ["t1", "t2"], shared: true, now: t0.addingTimeInterval(605), replaceEpoch: true)
        let freshLedger = try XCTUnwrap(CrossDeviceSyncKeys.loadOwnerSharingScope(in: ModelContext(container)))
        let mergedWithStale = OwnerSharingScopeLedger.merge(staleLedger, freshLedger)
        XCTAssertEqual(mergedWithStale.sharedTripIDs, ["t1", "t2"], "Fresh shareEpoch must completely discard pre-stopSharing tombstones")
        XCTAssertGreaterThan(freshLedger.shareEpoch, staleLedger.shareEpoch)

        // SyncMerger also merges concurrent ownerSharingScope OwnPeopleGroup edits losslessly in both timestamp orders.
        var macL = OwnerSharingScopeLedger(shareEpoch: freshLedger.shareEpoch)
        macL.record(tripID: "tA", shared: true, at: t0.addingTimeInterval(700))
        var phoneL = OwnerSharingScopeLedger(shareEpoch: freshLedger.shareEpoch)
        phoneL.record(tripID: "tB", shared: true, at: t0.addingTimeInterval(690))
        let recMac = SyncModelCoding.syncedDecisionRecord(key: CrossDeviceSyncKeys.ownerSharingScopeKey, payload: try XCTUnwrap(SyncMerger.encodeOwnerSharingScope(macL)), updatedAt: t0.addingTimeInterval(700))
        let recPhone = SyncModelCoding.syncedDecisionRecord(key: CrossDeviceSyncKeys.ownerSharingScopeKey, payload: try XCTUnwrap(SyncMerger.encodeOwnerSharingScope(phoneL)), updatedAt: t0.addingTimeInterval(690))
        let mergedRecord = SyncMerger.merge(base: nil, local: recMac, server: recPhone)
        let decodedMerged = try XCTUnwrap(SyncMerger.decodeOwnerSharingScope(mergedRecord.merged["memberPersonIDs"]?.stringValue))
        XCTAssertEqual(decodedMerged.sharedTripIDs, ["tA", "tB"])
        XCTAssertTrue(mergedRecord.conflictingFields.isEmpty)
    }
}
