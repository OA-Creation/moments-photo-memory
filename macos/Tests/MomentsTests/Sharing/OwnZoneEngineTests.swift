import CloudKit
import Foundation
import MomentsCore
import os
import Security
import SwiftData
import XCTest
@testable import Moments

/// Own-Zone 3B unit tests:
/// - `OwnZoneKeychain` (iCloud Keychain attributes, atomic race, per-account
///   isolation, unsigned fallback; zero host Keychain access);
/// - `OwnPreviewTransport` (incremental Mac uploads, stray cleanup, on-demand
///   single-photo fetch with in-flight deduplication and integrity check);
/// - `CloudSyncEngine` single-database multi-zone scheduler (`moments-shared`
///   + `moments-own`), `nextFetchChangesOptions` exclusion of
///   `moments-own-previews`, cross-zone holds, and `SharingController`
///   engine topology plans.
final class OwnZoneEngineTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "OwnZoneEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - OwnZoneKeychain

    func testOwnZoneKeychainCreatesSynchronizable32ByteKeyAndIsolatesAccounts() throws {
        let backend = MockOwnZoneKeychainBackend()
        let keyA1 = try OwnZoneKeychain.loadOrCreateKey(accountID: "_synthetic-acct-a", backend: backend)
        let keyA2 = try OwnZoneKeychain.loadOrCreateKey(accountID: "_synthetic-acct-a", backend: backend)
        let keyB = try OwnZoneKeychain.loadOrCreateKey(accountID: "_synthetic-acct-b", backend: backend)

        XCTAssertEqual(keyA1.count, 32)
        XCTAssertEqual(keyA1, keyA2, "same account reuses its existing HMAC key")
        XCTAssertEqual(keyB.count, 32)
        XCTAssertNotEqual(keyA1, keyB, "distinct accounts must never share an HMAC key")

        let added = backend.recordedAdds
        XCTAssertEqual(added.count, 2)
        for item in added {
            XCTAssertEqual(item[kSecAttrSynchronizable as String] as? Bool, true)
            XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlock as String)
            #if os(macOS)
            XCTAssertEqual(item[kSecUseDataProtectionKeychain as String] as? Bool, true)
            #endif
            let accountAttr = try XCTUnwrap(item[kSecAttrAccount as String] as? String)
            XCTAssertFalse(accountAttr.contains("_synthetic-acct"), "raw account ID must not sit in Keychain metadata")
        }

        XCTAssertThrowsError(try OwnZoneKeychain.loadOrCreateKey(accountID: "   ", backend: backend)) { error in
            XCTAssertEqual(error as? OwnZoneKeychainError, .invalidAccountID)
        }
    }

    func testOwnZoneKeychainAtomicRaceReturnsWinningKey() throws {
        let winningKey = Data((0..<32).map { UInt8($0 + 1) })
        let backend = MockOwnZoneKeychainBackend()
        // Simulate another device inserting the key between copyMatching and add.
        backend.injectRaceOnFirstAdd(winningKey: winningKey)

        let loaded = try OwnZoneKeychain.loadOrCreateKey(accountID: "_synthetic-race-acct", backend: backend)
        XCTAssertEqual(loaded, winningKey, "errSecDuplicateItem must re-read and return the existing key without overwriting it")
    }

    func testOwnZoneKeychainFallsBackLocallyWhenMissingEntitlement() throws {
        let backend = MockOwnZoneKeychainBackend()
        backend.simulateMissingEntitlementForSynchronizable = true

        let first = try OwnZoneKeychain.loadOrCreateKey(accountID: "_synthetic-unsigned", backend: backend)
        let second = try OwnZoneKeychain.loadOrCreateKey(accountID: "_synthetic-unsigned", backend: backend)
        XCTAssertEqual(first.count, 32)
        XCTAssertEqual(first, second)
        XCTAssertEqual(backend.recordedAdds.last?[kSecAttrSynchronizable as String] as? Bool, nil)
    }

    // MARK: - OwnPreviewTransport

    func testOwnPreviewTransportSyncsMissingUploadsAndDeletesStrays() async throws {
        let key = Data(repeating: 0x42, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews", directoryHint: .isDirectory))
        let bytes1 = Data("synthetic-preview-1".utf8)
        let bytes2 = Data("synthetic-preview-2".utf8)
        _ = try previews.write(bytes1, mediaID: "m1")
        _ = try previews.write(bytes2, mediaID: "m2")

        let backend = MockOwnPreviewBackend()
        let strayName = OwnPreviewTransport.recordName(mediaID: "m-stray", key: key)
        backend.seedRecordName(strayName, in: zoneID)

        let transport = OwnPreviewTransport(
            backend: backend,
            zoneID: zoneID,
            nameKey: key,
            previews: previews,
            uploadBatchSize: 1,
            deleteBatchSize: 10
        )

        await transport.syncPreviews(desiredMediaIDs: ["m1", "m2"], sources: [])

        XCTAssertEqual(backend.ensuredZones, [zoneID])
        let expectedNames: Set<String> = [
            OwnPreviewTransport.recordName(mediaID: "m1", key: key),
            OwnPreviewTransport.recordName(mediaID: "m2", key: key)
        ]
        XCTAssertEqual(backend.presentRecordNames, expectedNames)
        XCTAssertTrue(backend.deletedRecordIDs.contains(CKRecord.ID(recordName: strayName, zoneID: zoneID)))

        // Verify uploaded records are OwnPreviewAsset with encrypted metadata.
        for record in backend.savedRecords {
            XCTAssertEqual(record.recordType, "OwnPreviewAsset")
            XCTAssertTrue(OwnZoneRecordName.isKeyed(record.recordID.recordName))
            XCTAssertNil(record["mediaID"], "mediaID must be encrypted")
            XCTAssertNotNil(record.encryptedValues["mediaID"] as? String)
            XCTAssertNotNil(record["preview"] as? CKAsset)
        }

        // Second pass with identical desired set issues zero uploads or deletes.
        let savesBefore = backend.modifyCallCount
        await transport.syncPreviews(desiredMediaIDs: ["m1", "m2"], sources: [])
        XCTAssertEqual(backend.modifyCallCount, savesBefore)
    }

    func testOwnPreviewTransportSkipsStrayDeletionWhenPruneStraysIsFalse() async throws {
        let key = Data(repeating: 0x44, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews-nopruning", directoryHint: .isDirectory))

        let backend = MockOwnPreviewBackend()
        let keepName = OwnPreviewTransport.recordName(mediaID: "m1", key: key)
        let removeName = OwnPreviewTransport.recordName(mediaID: "m2", key: key)
        backend.seedRecordName(keepName, in: zoneID)
        backend.seedRecordName(removeName, in: zoneID)

        let transport = OwnPreviewTransport(
            backend: backend,
            zoneID: zoneID,
            nameKey: key,
            previews: previews
        )

        // Freshly wiped Mac before initial fetch has empty desiredMediaIDs and pruneStrays == false:
        // MUST NOT touch or delete any existing server previews.
        await transport.syncPreviews(desiredMediaIDs: [], sources: [], pruneStrays: false)
        XCTAssertEqual(backend.presentRecordNames, [keepName, removeName])
        XCTAssertEqual(backend.modifyCallCount, 0)
        XCTAssertTrue(backend.deletedRecordIDs.isEmpty)

        // Once the own zone has finished fetching, pruneStrays == true removes only genuine strays.
        await transport.syncPreviews(desiredMediaIDs: ["m1"], sources: [], pruneStrays: true)
        XCTAssertEqual(backend.presentRecordNames, [keepName])
        XCTAssertEqual(backend.deletedRecordIDs, [CKRecord.ID(recordName: removeName, zoneID: zoneID)])
    }

    func testOwnPreviewTransportFetchOnDemandDeduplicatesAndCaches() async throws {
        let key = Data(repeating: 0x55, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let macPreviews = SharedPreviewFiles(folder: folder.appending(path: "mac-previews", directoryHint: .isDirectory))
        let phonePreviews = SharedPreviewFiles(folder: folder.appending(path: "phone-previews", directoryHint: .isDirectory))
        let previewBytes = Data("synthetic-phone-preview-bytes".utf8)
        _ = try macPreviews.write(previewBytes, mediaID: "m-fetch-1")

        let backend = MockOwnPreviewBackend()
        let macTransport = OwnPreviewTransport(backend: backend, zoneID: zoneID, nameKey: key, previews: macPreviews)
        await macTransport.syncPreviews(desiredMediaIDs: ["m-fetch-1"], sources: [])

        backend.fetchDelayNanoseconds = 60_000_000 // 60ms so concurrent callers overlap
        let phoneTransport = OwnPreviewTransport(backend: backend, zoneID: zoneID, nameKey: key, previews: phonePreviews)

        let results: [URL?] = await withTaskGroup(of: URL?.self) { group in
            for _ in 0..<5 {
                group.addTask { await phoneTransport.fetchPreview(mediaID: "m-fetch-1") }
            }
            var collected: [URL?] = []
            for await url in group { collected.append(url) }
            return collected
        }

        XCTAssertEqual(backend.fetchCallCount, 1, "concurrent fetches for the same mediaID must deduplicate to 1 CloudKit read")
        let resolvedURL = try XCTUnwrap(results.first ?? nil)
        XCTAssertTrue(results.allSatisfy { $0 == resolvedURL })
        XCTAssertEqual(try Data(contentsOf: resolvedURL), previewBytes)

        // Subsequent fetch hits the local cache with zero CloudKit reads.
        let cachedURL = await phoneTransport.fetchPreview(mediaID: "m-fetch-1")
        XCTAssertEqual(cachedURL, resolvedURL)
        XCTAssertEqual(backend.fetchCallCount, 1)
    }

    func testOwnPreviewTransportRejectsMismatchedMediaIDInPayload() async throws {
        let key = Data(repeating: 0x77, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let sourceFile = folder.appending(path: "mismatch.jpg")
        try Data("mismatch-bytes".utf8).write(to: sourceFile)

        // Store a record under m-wanted's recordName whose encrypted mediaID says m-other.
        let recordName = OwnPreviewTransport.recordName(mediaID: "m-wanted", key: key)
        var wrongRecord = SharedPreview.record(
            mediaID: "m-other",
            asset: SyncAssetRef(sha256: SharedPreview.sha256(Data("mismatch-bytes".utf8)), byteCount: 14, pixelWidth: 0, pixelHeight: 0),
            updatedAt: t0
        )
        wrongRecord.fields[SyncSchema.idField] = .string(wrongRecord.id)
        let ckRecord = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: wrongRecord,
                space: .ownPreviews,
                recordName: recordName,
                zoneID: zoneID,
                systemFields: nil,
                assetFile: { _ in sourceFile }
            )
        )

        let backend = MockOwnPreviewBackend()
        backend.seedRecord(ckRecord)
        let phonePreviews = SharedPreviewFiles(folder: folder.appending(path: "phone-mismatch", directoryHint: .isDirectory))
        let transport = OwnPreviewTransport(backend: backend, zoneID: zoneID, nameKey: key, previews: phonePreviews)

        let fetched = await transport.fetchPreview(mediaID: "m-wanted")
        XCTAssertNil(fetched, "record whose encrypted mediaID disagrees with requested mediaID must be rejected")
        XCTAssertFalse(FileManager.default.fileExists(atPath: phonePreviews.url(mediaID: "m-wanted").path))
    }

    // MARK: - CloudSyncEngine Multi-Zone & Excluded Previews

    func testFetchChangesScopeAlwaysExcludesOwnPreviewsZone() {
        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previewsZone = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let excluded: Set<CKRecordZone.ID> = [previewsZone]

        let fromAll = CloudSyncEngine.fetchChangesScope(requested: .all, excludedZoneIDs: excluded)
        XCTAssertFalse(fromAll.contains(previewsZone))
        XCTAssertTrue(fromAll.contains(sharedZone))
        XCTAssertTrue(fromAll.contains(ownZone))

        let fromExcluding = CloudSyncEngine.fetchChangesScope(requested: .allExcluding([sharedZone]), excludedZoneIDs: excluded)
        XCTAssertFalse(fromExcluding.contains(previewsZone))
        XCTAssertFalse(fromExcluding.contains(sharedZone))
        XCTAssertTrue(fromExcluding.contains(ownZone))

        let fromZoneIDs = CloudSyncEngine.fetchChangesScope(requested: .zoneIDs([sharedZone, ownZone, previewsZone]), excludedZoneIDs: excluded)
        XCTAssertFalse(fromZoneIDs.contains(previewsZone))
        XCTAssertTrue(fromZoneIDs.contains(sharedZone))
        XCTAssertTrue(fromZoneIDs.contains(ownZone))
    }

    func testSharingControllerTopologyEnforcesAtMostOneEnginePerDatabase() {
        let notShared = SharingController.engineTopologyPlan(role: nil, hasOwnZoneKey: true)
        XCTAssertEqual(notShared.privateSpaces, [.own])
        XCTAssertEqual(notShared.sharedSpaces, [])
        XCTAssertEqual(notShared.privateExcludedZoneNames, [SyncStateStore.ownPreviewsZoneName])

        let owner = SharingController.engineTopologyPlan(role: .owner, hasOwnZoneKey: true)
        XCTAssertEqual(owner.privateSpaces, [.shared, .own], "owner hosts both zones in ONE privateCloudDatabase engine")
        XCTAssertEqual(owner.sharedSpaces, [])
        XCTAssertEqual(owner.privateExcludedZoneNames, [SyncStateStore.ownPreviewsZoneName])

        let partner = SharingController.engineTopologyPlan(role: .participant, hasOwnZoneKey: true)
        XCTAssertEqual(partner.privateSpaces, [.own])
        XCTAssertEqual(partner.sharedSpaces, [.shared])
        XCTAssertEqual(partner.privateExcludedZoneNames, [SyncStateStore.ownPreviewsZoneName])
    }

    @MainActor
    func testSinglePrivateEngineSchedulesSharedAndOwnZonesIndependently() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let sharedTrip = Trip(id: "t-shared", name: "Shared Trip", updatedAt: t0)
        let privateTrip = Trip(id: "t-private", name: "Private Trip", updatedAt: t0)
        let ownSharedPhoto = MediaItem(id: "m-own-shared", captureDate: t0, width: 100, height: 100, title: "", trip: sharedTrip, updatedAt: t0)
        ownSharedPhoto.ownerAccountID = MomentsAccount.localID
        let ownPrivatePhoto = MediaItem(id: "m-own-private", captureDate: t0, width: 100, height: 100, title: "", trip: privateTrip, updatedAt: t0)
        ownPrivatePhoto.ownerAccountID = MomentsAccount.localID
        let partnerPhoto = MediaItem(id: "m-partner", captureDate: t0, width: 100, height: 100, title: "", trip: sharedTrip, updatedAt: t0)
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerPhoto.ownerAccountID = "_synthetic-partner"

        ctx.insert(sharedTrip)
        ctx.insert(privateTrip)
        ctx.insert(ownSharedPhoto)
        ctx.insert(ownPrivatePhoto)
        ctx.insert(partnerPhoto)
        try ctx.save()

        let key = Data(repeating: 0x33, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let previewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let sharedFolder = folder.appending(path: "owner", directoryHint: .isDirectory)
        let ownFolder = folder.appending(path: "own", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")

        // Validation guards: ownPreviews is forbidden in CKSyncEngine; own requires recordNameKey.
        XCTAssertThrowsError(
            try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [CloudSyncEngine.ZoneRegistration(space: .ownPreviews, zoneID: previewsZoneID, stateFolder: ownFolder)],
                accounts: accounts,
                previews: previews
            )
        ) { error in
            XCTAssertEqual(error as? CloudSyncEngineError, .previewZoneNotAllowedInSyncEngine)
        }
        XCTAssertThrowsError(
            try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: ownFolder, recordNameKey: nil)],
                accounts: accounts,
                previews: previews
            )
        ) { error in
            XCTAssertEqual(error as? CloudSyncEngineError, .missingRecordNameKey(.own))
        }

        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: sharedFolder),
                CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: ownFolder, recordNameKey: key)
            ],
            excludedZoneIDs: [previewsZoneID],
            accounts: accounts,
            previews: previews
        )

        let output = await engine.reconcile(sharingScope: .selectedTrips(["t-shared"]))
        XCTAssertTrue(output.didReconcileOwn)
        XCTAssertEqual(output.desiredOwnMediaIDs, ["m-own-shared", "m-own-private"], "partner's photo must never enter own previews")

        let ownBatch = await engine.testBuildOutgoingRecords(for: .own)
        await engine.testPassOverOwnZone()
        let sharedBatch = await engine.testBuildOutgoingRecords(for: .shared)

        // Shared batch contains plain Trip (t-shared) + ownSharedPhoto; never t-private.
        let sharedTypes = Set(sharedBatch.saves.map(\.recordType))
        XCTAssertTrue(sharedTypes.contains("Trip"))
        XCTAssertTrue(sharedTypes.contains("MediaItem"))
        XCTAssertFalse(sharedTypes.contains { $0.hasPrefix("Own") })
        let sharedMIDs = Set(sharedBatch.saves.compactMap { $0[SyncSchema.idField] as? String })
        XCTAssertTrue(sharedMIDs.contains("t-shared"))
        XCTAssertTrue(sharedMIDs.contains("m-own-shared"))
        XCTAssertFalse(sharedMIDs.contains("t-private"))
        XCTAssertFalse(sharedMIDs.contains("m-own-private"))

        // Own batch contains encrypted OwnTrip (both trips) + encrypted OwnMediaItem (both own photos); never partnerPhoto.
        XCTAssertFalse(ownBatch.saves.isEmpty)
        for ckRecord in ownBatch.saves {
            XCTAssertTrue(ckRecord.recordType.hasPrefix("Own"), "every own-zone record must use Own* type: \(ckRecord.recordType)")
            XCTAssertTrue(OwnZoneRecordName.isKeyed(ckRecord.recordID.recordName), "every own-zone recordName must be keyed")
            for key in ckRecord.allKeys() {
                XCTAssertNil(ckRecord[key], "own-zone metadata field \(key) must never sit in plaintext")
            }
            XCTAssertEqual(ckRecord.recordID.zoneID, ownZoneID)
        }
        let ownMIDs = Set(ownBatch.saves.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        XCTAssertTrue(ownMIDs.contains("t-shared"))
        XCTAssertTrue(ownMIDs.contains("t-private"))
        XCTAssertTrue(ownMIDs.contains("m-own-shared"))
        XCTAssertTrue(ownMIDs.contains("m-own-private"))
        XCTAssertFalse(ownMIDs.contains("m-partner"), "partner's photo must never enter own zone")

        // Forgetting `.shared` leaves `.own`'s pending/state folder intact.
        let laterTrip = Trip(id: "t-later", name: "Later Trip", updatedAt: t0)
        ctx.insert(laterTrip)
        try ctx.save()
        await engine.reconcile(sharingScope: .selectedTrips(["t-shared"]),
                               localChanges: SyncLocalChanges(saved: [laterTrip.persistentModelID]))
        try await engine.forget(space: .shared)
        let sharedStatusAfterForget = await engine.status(for: .shared)
        let ownStatusAfterForget = await engine.status(for: .own)
        XCTAssertEqual(sharedStatusAfterForget.pendingCount, 0)
        XCTAssertGreaterThan(ownStatusAfterForget.pendingCount, 0)
    }

    @MainActor
    func testCrossZoneHoldKeepsLocalRecordWhenSharedZoneDropsItWhileOwnZoneHoldsIt() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x99, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let sharedFolder = folder.appending(path: "hold-shared", directoryHint: .isDirectory)
        let ownFolder = folder.appending(path: "hold-own", directoryHint: .isDirectory)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "hold-previews", directoryHint: .isDirectory))
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")

        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: sharedFolder),
                CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: ownFolder, recordNameKey: key)
            ],
            accounts: accounts,
            previews: previews
        )

        // Fetch the same trip from both `.shared` and `.own`.
        var tripRecord = SyncRecord(type: .trip, id: "t-both")
        tripRecord["name"] = .string("Kyoto")
        tripRecord["updatedAt"] = .date(t0)
        tripRecord[SyncSchema.idField] = .string("t-both")

        let sharedName = SyncRecordName.make(type: .trip, id: "t-both")
        let ownName = OwnZoneRecordName.make(type: .trip, wireID: "t-both", key: key)
        let sharedCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(from: tripRecord, space: .shared, recordName: sharedName, zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil })
        )
        let ownCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(from: tripRecord, space: .own, recordName: ownName, zoneID: ownZoneID, systemFields: nil, assetFile: { _ in nil })
        )
        await engine.testApplyFetched(modifications: [sharedCK, ownCK])

        // Verify the trip landed in SwiftData.
        let tripsBefore = try modelContainer.mainContext.fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(tripsBefore.map(\.id), ["t-both"])

        // Shared zone drops t-both (e.g., unshared on another Mac) while own zone still holds it.
        await engine.testApplyFetched(
            modifications: [],
            deletions: [(id: CKRecord.ID(recordName: sharedName, zoneID: sharedZoneID), type: "Trip")]
        )

        let tripsAfterSharedDrop = try modelContainer.mainContext.fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(tripsAfterSharedDrop.map(\.id), ["t-both"], "own zone holds the record, so shared-zone drop must keep it locally")

        // Once own zone also drops it (using OwnTrip wire type), the trip leaves locally.
        await engine.testApplyFetched(
            modifications: [],
            deletions: [(id: CKRecord.ID(recordName: ownName, zoneID: ownZoneID), type: "OwnTrip")]
        )

        let tripsAfterOwnDrop = try modelContainer.mainContext.fetch(FetchDescriptor<Trip>())
        XCTAssertTrue(tripsAfterOwnDrop.isEmpty, "when the last holding zone drops it via OwnTrip deletion, it leaves locally")
    }

    /// His photo left the shared zone and the partner's Mac took the partner's
    /// words out after it. The fetch lists the words first; they stay on it.
    @MainActor
    func testWhatThePartnerWroteOnHisPhotoStaysWhenThePhotoLeavesTheShare() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let key = Data(repeating: 0x98, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "words-shared", directoryHint: .isDirectory)),
                CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: folder.appending(path: "words-own", directoryHint: .isDirectory), recordNameKey: key)
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "words-previews", directoryHint: .isDirectory))
        )
        let photo = SyncRecord(type: .mediaItem, id: "m-his", fields: [
            SyncSchema.idField: .string("m-his"), "ownerAccountID": .string("_synthetic-owner"),
            "kindRaw": .string(MediaKind.photo.rawValue), "width": .int(100), "height": .int(100), "updatedAt": .date(t0)
        ])
        func words(_ id: String, _ type: SyncRecordType, on parent: String, _ field: String) -> SyncRecord {
            SyncRecord(type: type, id: id, fields: [
                SyncSchema.idField: .string(id), field: .reference(parent), "authorAccountID": .string("_synthetic-partner"),
                "text": .string("partner's words"), "createdAt": .date(t0), "updatedAt": .date(t0)
            ])
        }
        let shared: [SyncRecord] = [photo, words("w", .memory, on: "m-his", "mediaID"), words("r", .comment, on: "w", "memoryID")]
        var arriving: [CKRecord] = []
        for record in shared {
            let name = SyncRecordName.make(type: record.type, id: record.id)
            arriving.append(try XCTUnwrap(CloudKitRecordCoding.ckRecord(from: record, space: .shared, recordName: name, zoneID: sharedZoneID, systemFields: nil, assetFile: { _ in nil })))
        }
        let ownName = OwnZoneRecordName.make(type: .mediaItem, wireID: "m-his", key: key)
        arriving.append(try XCTUnwrap(CloudKitRecordCoding.ckRecord(from: photo, space: .own, recordName: ownName, zoneID: ownZoneID, systemFields: nil, assetFile: { _ in nil })))
        await engine.testApplyFetched(modifications: arriving)
        XCTAssertEqual(try modelContainer.mainContext.fetch(FetchDescriptor<Memory>()).map(\.id), ["w"])

        let gone: [(id: CKRecord.ID, type: CKRecord.RecordType)] = shared.reversed().map { record in
            (id: CKRecord.ID(recordName: SyncRecordName.make(type: record.type, id: record.id), zoneID: sharedZoneID), type: record.type.rawValue)
        }
        await engine.testApplyFetched(modifications: [], deletions: gone)
        let context = ModelContext(modelContainer)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m-his"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Memory>()).map(\.text), ["partner's words"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Comment>()).map(\.id), ["r"])
    }

    @MainActor
    func testOwnZoneEngineInjectsPersonAvatarFilesForRoundTripAndBlocksSharedLeakage() async throws {
        let macContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let secondContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(macContainer)
        containers.append(secondContainer)

        let key = Data(repeating: 0x5A, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")

        let macAvatars = PersonAvatarFiles(folder: folder.appending(path: "mac-avatars", directoryHint: .isDirectory))
        let secondAvatars = PersonAvatarFiles(folder: folder.appending(path: "second-avatars", directoryHint: .isDirectory))

        // Seed a private trip, photo, person, face crop and relation on Mac.
        let macContext = macContainer.mainContext
        let trip = Trip(id: "t-avatar", name: "Private Avatar Trip", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let photo = MediaItem(id: "m-avatar", captureDate: t0, kind: .photo, source: .file, tripID: "t-avatar", updatedAt: t0, updatedBy: MomentsAccount.localID)
        photo.trip = trip
        let person = Person(id: "p-avatar", name: "Alex", hidden: false, createdAt: t0, updatedAt: t0)
        let cropURL = folder.appending(path: "crop.jpg")
        try SharingLabRemote.writeImage(to: cropURL, hue: 0.25)
        let cropData = try Data(contentsOf: cropURL)
        let face = FaceObservation(
            id: "f-avatar",
            mediaID: "m-avatar",
            rect: (x: 0.2, y: 0.2, w: 0.4, h: 0.4),
            embedding: Data(),
            cropData: cropData,
            quality: 0.9,
            personID: "p-avatar",
            confirmed: true,
            assignmentSource: "manual"
        )
        macContext.insert(trip)
        macContext.insert(photo)
        macContext.insert(person)
        macContext.insert(face)
        try macContext.save()

        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "av-shared")),
                CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: folder.appending(path: "av-own"), recordNameKey: key),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "av-mac-previews")),
            avatars: macAvatars
        )

        await macEngine.reconcile(sharingScope: .wholeLibrary)
        let ownBatch = await macEngine.testBuildOutgoingRecords(for: .own, now: t0)
        await macEngine.testPassOverOwnZone(now: t0)
        let sharedBatch = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0)

        // Shared zone must NEVER contain Person or FaceObservation.
        let sharedTypes = Set(sharedBatch.saves.map(\.recordType))
        XCTAssertTrue(sharedTypes.contains("MediaItem"), "photos no longer wait, so a face would show")
        XCTAssertFalse(sharedTypes.contains("Person"))
        XCTAssertFalse(sharedTypes.contains("OwnPerson"))
        XCTAssertFalse(sharedTypes.contains("FaceObservation"))
        XCTAssertFalse(sharedTypes.contains("OwnFaceObservation"))

        // Own zone must contain OwnPerson with a CKAsset avatar backed by macAvatars.
        let ownPersonRecord = try XCTUnwrap(ownBatch.saves.first { $0.recordType == "OwnPerson" })
        XCTAssertTrue(OwnZoneRecordName.isKeyed(ownPersonRecord.recordID.recordName))
        let uploadedAsset = try XCTUnwrap(ownPersonRecord["avatar"] as? CKAsset)
        XCTAssertNotNil(uploadedAsset.fileURL)

        // Second device fetches OwnPerson and automatically persists the avatar to secondAvatars.
        let secondEngine = try CloudSyncEngine.makeForTesting(
            container: secondContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: folder.appending(path: "av-second-own"), phonePushOnly: true, recordNameKey: key),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "av-second-previews")),
            avatars: secondAvatars
        )
        await secondEngine.testApplyFetched(modifications: ownBatch.saves)

        let fetchedPeople = try secondContainer.mainContext.fetch(FetchDescriptor<Person>())
        XCTAssertEqual(fetchedPeople.map(\.id), ["p-avatar"])
        XCTAssertEqual(fetchedPeople.first?.name, "Alex")
        let storedAvatarData = secondAvatars.data(personID: "p-avatar")
        XCTAssertNotNil(storedAvatarData, "second device must persist OwnPerson CKAsset into PersonAvatarFiles")
        XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(try XCTUnwrap(storedAvatarData)))
    }

    @MainActor
    func testFreshSavedOwnZoneUnlocksDirectReadAndSendingAfterEmptyListing() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let trip = Trip(id: "t-private-fresh", name: "Private Trip", updatedAt: t0)
        modelContainer.mainContext.insert(trip)
        try modelContainer.mainContext.save()

        let key = Data(repeating: 0x61, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "fresh-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "fresh-previews", directoryHint: .isDirectory)),
            deviceID: "dev-fresh-own"
        )

        let settledCount = OSAllocatedUnfairLock(initialState: 0)
        await engine.setFetchSettledHandler { settledCount.withLock { $0 += 1 } }
        // Simulate `start()` / `.willFetchChanges` clearing `zoneIsComplete` on a fresh start.
        let maybeCoordinator = await engine.testCoordinator(for: .own)
        let coordinator = try XCTUnwrap(maybeCoordinator)
        coordinator.zoneIsComplete = false

        await engine.reconcile(sharingScope: nil)
        let pendingBefore = await engine.status(for: .own).pendingCount
        XCTAssertEqual(pendingBefore, 1)
        let eligibleBeforeSave = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(eligibleBeforeSave, "fresh zone without engine fetch or save must not take a direct-read token yet")
        let outgoingBeforeSave = await engine.testBuildBatchOutgoing(for: .own, now: t0)
        XCTAssertTrue(outgoingBeforeSave.isEmpty, "format gate must hold outgoing records before the zone is listed")

        // Saving the zone in `.sentDatabaseChanges` enables direct-read token taking
        // without prematurely marking the zone complete or bypassing the format gate.
        await engine.testNoteSavedZones([ownZoneID])
        let eligibleAfterSave = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertTrue(eligibleAfterSave)
        let completeAfterSave = await engine.testIsZoneComplete(for: .own)
        XCTAssertFalse(completeAfterSave)
        let outgoingAfterSave = await engine.testBuildBatchOutgoing(for: .own, now: t0)
        XCTAssertTrue(outgoingAfterSave.isEmpty)

        // Incomplete listing (missing > 0) keeps the zone incomplete and sending locked.
        await engine.testCompleteDirectReadTokenListing(for: .own, missing: 1)
        let completeAfterPartial = await engine.testIsZoneComplete(for: .own)
        XCTAssertFalse(completeAfterPartial)
        let outgoingAfterPartial = await engine.testBuildBatchOutgoing(for: .own, now: t0)
        XCTAssertTrue(outgoingAfterPartial.isEmpty)

        // Complete listing of an empty newly created zone (missing == 0) unlocks
        // zoneIsComplete, formats.maySend, and triggers onFetchSettled to send.
        await engine.testCompleteDirectReadTokenListing(for: .own, missing: 0)
        let completeAfterFull = await engine.testIsZoneComplete(for: .own)
        XCTAssertTrue(completeAfterFull)
        let initialFetchAfterFull = await engine.testStatus(for: .own)?.isInitialFetch
        XCTAssertEqual(initialFetchAfterFull, false)
        XCTAssertEqual(settledCount.withLock { $0 }, 1)
        let outgoingAfterFull = await engine.testBuildBatchOutgoing(for: .own, now: t0)
        XCTAssertEqual(outgoingAfterFull.count, 1)
    }

    @MainActor
    func testSavedOwnZoneWithNewerFormatRecordNeverUnlocksSending() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let trip = Trip(id: "t-local-fmt1", name: "Local Trip", updatedAt: t0)
        modelContainer.mainContext.insert(trip)
        try modelContainer.mainContext.save()

        let key = Data(repeating: 0x62, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "fmt2-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "fmt2-previews", directoryHint: .isDirectory)),
            deviceID: "dev-fmt-guard"
        )

        let settledCount = OSAllocatedUnfairLock(initialState: 0)
        await engine.setFetchSettledHandler { settledCount.withLock { $0 += 1 } }

        await engine.reconcile(sharingScope: nil)
        await engine.testNoteSavedZones([ownZoneID])

        // Simulate an existing record in a newer format fetched when listing the zone WITHOUT
        // pre-running fetchFinished, so `!slot.fetchedSinceStart` stays true and the
        // `needsUpdate != true` guards in `completeDirectReadTokenListing` are exercised.
        var futureRecord = SyncRecord(type: .trip, id: "t-future")
        futureRecord["name"] = .string("Future Trip")
        futureRecord["updatedAt"] = .date(t0)
        futureRecord[SyncSchema.idField] = .string("t-future")
        futureRecord[SyncSchema.formatField] = .int(SyncFormat.current + 1)
        let futureCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: futureRecord,
                space: .own,
                recordName: OwnZoneRecordName.make(type: .trip, wireID: "t-future", key: key),
                zoneID: ownZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
        await engine.testApplyFetched(modifications: [futureCK], finishFetch: false)
        await engine.testCompleteDirectReadTokenListing(for: .own, missing: 0)

        let status = await engine.status(for: .own)
        XCTAssertTrue(status.needsUpdate, "format-2 record must force update-needed even after zone save")
        XCTAssertTrue(status.isInitialFetch, "needsUpdate must keep isInitialFetch true")
        XCTAssertEqual(settledCount.withLock { $0 }, 0, "needsUpdate must suppress fetchFinished / onFetchSettled")
        let isComplete = await engine.testIsZoneComplete(for: .own)
        XCTAssertFalse(isComplete, "refused format-2 records must keep zoneIsComplete false")
        let outgoing = await engine.testBuildBatchOutgoing(for: .own, now: t0)
        XCTAssertTrue(outgoing.isEmpty, "must never send into a newer-format zone")
    }

    @MainActor
    func testOwnZoneTokenTakeZoneNotFoundQueuesZoneSaveOnlyWhenLocalPendingExists() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x63, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "missing-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "missing-previews", directoryHint: .isDirectory)),
            deviceID: "dev-missing-own"
        )

        // Empty library with zero pending records: zoneNotFound must not recreate an empty zone.
        let saveWhenEmpty = await engine.testHandleDirectReadTokenFailure(CKError(.zoneNotFound), in: .own)
        XCTAssertFalse(saveWhenEmpty)

        // With pending local own records and empty bases, zoneNotFound requests queueing saveZone
        // and clears zoneSavedByEngine until the zone is actually saved.
        let trip = Trip(id: "t-pending-own", name: "Pending Own", updatedAt: t0)
        modelContainer.mainContext.insert(trip)
        try modelContainer.mainContext.save()
        await engine.reconcile(sharingScope: nil)
        await engine.testNoteSavedZones([ownZoneID])

        let saveWhenPending = await engine.testHandleDirectReadTokenFailure(CKError(.zoneNotFound), in: .own)
        XCTAssertTrue(saveWhenPending)
        let eligibleAfterGone = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(eligibleAfterGone, "zoneGone must clear zoneSavedByEngine")

        // Pending deletion suppresses recreation even when local records exist.
        try await engine.setZonePendingDeletion(true, zoneID: ownZoneID)
        let saveWhileDeleting = await engine.testHandleDirectReadTokenFailure(CKError(.zoneNotFound), in: .own)
        XCTAssertFalse(saveWhileDeleting)
        try await engine.setZonePendingDeletion(false, zoneID: ownZoneID)

        // userDeletedZone routes through handleOwnZoneRemotelyDeleted instead of blind saveZone.
        let recreated = OSAllocatedUnfairLock(initialState: false)
        await engine.setOwnZoneRecreatedHandler { recreated.withLock { $0 = true } }
        let saveOnUserDeleted = await engine.testHandleDirectReadTokenFailure(CKError(.userDeletedZone), in: .own)
        XCTAssertFalse(saveOnUserDeleted)
        XCTAssertTrue(recreated.withLock { $0 })

        // Push-only iPhone own slot never queues saveZone.
        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "missing-phone-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "missing-phone-previews", directoryHint: .isDirectory)),
            deviceID: "dev-missing-phone"
        )
        let saveOnPhone = await phoneEngine.testHandleDirectReadTokenFailure(CKError(.zoneNotFound), in: .own)
        XCTAssertFalse(saveOnPhone)
    }

    @MainActor
    func testDirectReadTokenFailureEnforcesWaitBackoffRegardlessOfDailyCirclesFlag() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x64, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let clock = OSAllocatedUnfairLock<Date>(initialState: t0)

        // Flag OFF (production default): valid finite CloudKit waits (> 300s) apply verbatim.
        let offEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "wait-off-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "wait-off-previews", directoryHint: .isDirectory)),
            deviceID: "dev-wait-off",
            dailyCirclesEnabled: { false }
        )
        await offEngine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)

        await offEngine.testHandleDirectReadTokenFailure(
            CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 600.0]),
            in: .own
        )
        let offReady1s = await offEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(1))
        let offReady599s = await offEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(599))
        let offReady600s = await offEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(600))
        XCTAssertFalse(offReady1s, "flag-off token-take must honor CloudKit requestRateLimited Retry-After")
        XCTAssertFalse(offReady599s, "flag-off token-take must preserve valid >300s Retry-After verbatim")
        XCTAssertTrue(offReady600s)

        clock.withLock { $0 = t0.addingTimeInterval(600) }
        await offEngine.testHandleDirectReadTokenFailure(
            CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 90.0]),
            in: .own
        )
        let busyReady601s = await offEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(601))
        let busyReady689s = await offEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(689))
        let busyReady690s = await offEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(690))
        XCTAssertFalse(busyReady601s, "flag-off token-take must honor CloudKit zoneBusy Retry-After")
        XCTAssertFalse(busyReady689s)
        XCTAssertTrue(busyReady690s)

        // Huge Retry-After must not crash log count clamping when flag is OFF.
        clock.withLock { $0 = t0.addingTimeInterval(690) }
        await offEngine.testHandleDirectReadTokenFailure(
            CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 1e20]),
            in: .own
        )
        let hugeReady = await offEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(700))
        XCTAssertFalse(hugeReady)

        // Flag ON: waits are clamped to effectiveMaxSharedGateBackoff.
        clock.withLock { $0 = t0 }
        let onEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "wait-on-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "wait-on-previews", directoryHint: .isDirectory)),
            deviceID: "dev-wait-on",
            dailyCirclesEnabled: { true }
        )
        await onEngine.testConfigureDirectRead(
            policy: .init(maxSingleBackoff: 60, maxSharedGateBackoff: 180),
            now: { clock.withLock { $0 } },
            handler: nil
        )
        await onEngine.testHandleDirectReadTokenFailure(
            CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 600.0]),
            in: .own
        )
        let onReady179s = await onEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(179))
        let onReady180s = await onEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0.addingTimeInterval(180))
        XCTAssertFalse(onReady179s, "flag-on token-take must hold until clamped shared-gate backoff")
        XCTAssertTrue(onReady180s, "flag-on token-take must clamp 600s wait to effectiveMaxSharedGateBackoff (180s)")
    }

    @MainActor
    func testStartTakingDirectReadTokenRespectsDirectReadGateAndNeedsUpdate() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x65, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let clock = OSAllocatedUnfairLock<Date>(initialState: t0)

        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "gate-start-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "gate-start-previews", directoryHint: .isDirectory)),
            deviceID: "dev-gate-start",
            dailyCirclesEnabled: { false }
        )
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.testConfigureTokenTake(active: true, handler: { _ in nil })

        // Active Retry-After backoff on directReadGate must block startTakingDirectReadToken.
        await engine.testHandleDirectReadTokenFailure(
            CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]),
            in: .own
        )
        clock.withLock { $0 = t0.addingTimeInterval(10) }
        let startedDuringBackoff = await engine.testStartTakingDirectReadToken(for: .own)
        XCTAssertFalse(startedDuringBackoff, "startTakingDirectReadToken must respect active directReadGate Retry-After backoff")

        // Once backoff expires, the first token-take starts and claims the gate's minimumGap.
        clock.withLock { $0 = t0.addingTimeInterval(120) }
        let startedAfterBackoff = await engine.testStartTakingDirectReadToken(for: .own)
        XCTAssertTrue(startedAfterBackoff)
        for _ in 0..<50 {
            if !(await engine.testIsDirectReading()) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let isReadingAfterSettle = await engine.testIsDirectReading()
        XCTAssertFalse(isReadingAfterSettle)
        clock.withLock { $0 = t0.addingTimeInterval(121) }
        let startedInsideMinGap = await engine.testStartTakingDirectReadToken(for: .own)
        XCTAssertFalse(startedInsideMinGap, "startTakingDirectReadToken must honor directReadGate minimumGap")

        // When needsUpdate == true, startTakingDirectReadToken must not start or consume the gate.
        let updateEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "update-start-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "update-start-previews", directoryHint: .isDirectory)),
            deviceID: "dev-update-start",
            dailyCirclesEnabled: { false }
        )
        await updateEngine.testConfigureDirectRead(now: { [t0] in t0 }, handler: nil)
        await updateEngine.testConfigureTokenTake(active: true, handler: { _ in nil })
        var futureRecord = SyncRecord(type: .trip, id: "t-future-start")
        futureRecord["name"] = .string("Future Start")
        futureRecord["updatedAt"] = .date(t0)
        futureRecord[SyncSchema.idField] = .string("t-future-start")
        futureRecord[SyncSchema.formatField] = .int(SyncFormat.current + 1)
        let futureCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: futureRecord,
                space: .own,
                recordName: OwnZoneRecordName.make(type: .trip, wireID: "t-future-start", key: key),
                zoneID: ownZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
        await updateEngine.testApplyFetched(modifications: [futureCK])
        let needsUpdate = await updateEngine.status(for: .own).needsUpdate
        XCTAssertTrue(needsUpdate)
        let startedWhenNeedsUpdate = await updateEngine.testStartTakingDirectReadToken(for: .own)
        XCTAssertFalse(startedWhenNeedsUpdate, "startTakingDirectReadToken must not run when needsUpdate is true")
        let gateStillReady = await updateEngine.testIsDirectReadGateReady(forZoneID: ownZoneID, now: t0)
        XCTAssertTrue(gateStillReady, "needsUpdate guard should return before consuming directReadGate")
    }

    @MainActor
    func testDetachedTokenTakeAbortsAfterStopGenerationBumpOrSlotReplacement() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let trip = Trip(id: "t-stop-race", name: "Stop Race", updatedAt: t0)
        modelContainer.mainContext.insert(trip)
        try modelContainer.mainContext.save()

        let key = Data(repeating: 0x66, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "stop-race-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "stop-race-previews", directoryHint: .isDirectory)),
            deviceID: "dev-stop-race",
            dailyCirclesEnabled: { true }
        )
        await engine.reconcile(sharingScope: nil)
        await engine.testMarkZoneComplete(for: .own)
        _ = await engine.testSendAndConfirmNextBatch(for: .own, now: t0)
        let basesBefore = await engine.currentZoneKeys(space: .own)
        XCTAssertFalse(basesBefore.isEmpty)

        let recreated = OSAllocatedUnfairLock(initialState: false)
        let rpcCalls = OSAllocatedUnfairLock(initialState: 0)
        await engine.setOwnZoneRecreatedHandler { recreated.withLock { $0 = true } }
        await engine.testConfigureDirectRead(now: { [t0] in t0 }, handler: nil)
        await engine.testConfigureTokenTake(active: true, handler: { _ in
            rpcCalls.withLock { $0 += 1 }
            return CKError(.userDeletedZone)
        })

        // 1. Detached task queued before stop() must abort on entry after stop():
        // zero RPCs, zero handleOwnZoneRemotelyDeleted calls, bases preserved.
        let preStopContext = await engine.testTokenTakeContext(forZoneID: ownZoneID)
        let ctx1 = try XCTUnwrap(preStopContext)
        await engine.stop()
        await engine.testRunDetachedTokenTakeEntry(
            forZoneID: ownZoneID,
            expectedGeneration: ctx1.generation,
            expectedSlotID: ctx1.slotID
        )
        XCTAssertEqual(rpcCalls.withLock { $0 }, 0, "detached token-take must not execute RPC after stop()")
        XCTAssertFalse(recreated.withLock { $0 }, "stopped engine must never trigger handleOwnZoneRemotelyDeleted")
        let deletionsAfterStop = await engine.ownZoneDeletionCount
        XCTAssertEqual(deletionsAfterStop, 0)
        let basesAfterStop = await engine.currentZoneKeys(space: .own)
        XCTAssertEqual(basesAfterStop, basesBefore)
        let readingAfterStop = await engine.testIsDirectReading()
        XCTAssertFalse(readingAfterStop)

        // startTakingDirectReadToken must also refuse to start when stopped.
        let startedWhileStopped = await engine.testStartTakingDirectReadToken(for: .own)
        XCTAssertFalse(startedWhileStopped, "startTakingDirectReadToken must not spawn while engine is stopped")

        // 2. stop() racing while token-take RPC is in flight must drop the returned error
        // and never invoke handleOwnZoneRemotelyDeleted.
        await engine.testConfigureTokenTake(active: true, handler: { [weak engine] _ in
            rpcCalls.withLock { $0 += 1 }
            await engine?.stop()
            return CKError(.userDeletedZone)
        })
        let startedInFlight = await engine.testStartTakingDirectReadToken(for: .own)
        XCTAssertTrue(startedInFlight)
        for _ in 0..<50 {
            if !(await engine.testIsDirectReading()) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rpcCalls.withLock { $0 }, 1)
        XCTAssertFalse(recreated.withLock { $0 }, "in-flight token-take error after stop() must not run handleOwnZoneRemotelyDeleted")
        let deletionsAfterInFlight = await engine.ownZoneDeletionCount
        XCTAssertEqual(deletionsAfterInFlight, 0)
        let basesAfterInFlight = await engine.currentZoneKeys(space: .own)
        XCTAssertEqual(basesAfterInFlight, basesBefore)

        // 3. Generation bump (stop + start) before detached task entry aborts cleanly.
        rpcCalls.withLock { $0 = 0 }
        await engine.testConfigureTokenTake(active: true, handler: { _ in
            rpcCalls.withLock { $0 += 1 }
            return CKError(.zoneNotFound)
        })
        let preRestartContext = await engine.testTokenTakeContext(forZoneID: ownZoneID)
        let ctx2 = try XCTUnwrap(preRestartContext)
        await engine.testSimulateEngineRestart()
        await engine.testRunDetachedTokenTakeEntry(
            forZoneID: ownZoneID,
            expectedGeneration: ctx2.generation,
            expectedSlotID: ctx2.slotID
        )
        XCTAssertEqual(rpcCalls.withLock { $0 }, 0, "stale engineGeneration must abort detached token-take")
        let readingAfterRestart = await engine.testIsDirectReading()
        XCTAssertFalse(readingAfterRestart)

        // 4. Stale slot identity (unregistered and re-registered circle slot) aborts cleanly.
        let circleZone = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "c-stale"), ownerName: CKCurrentUserDefaultName)
        let circleFolder = folder.appending(path: "stop-race-circle", directoryHint: .isDirectory)
        _ = try await engine.registerCircleSlot(.init(kind: .circle(id: "c-stale"), zoneID: circleZone, stateFolder: circleFolder))
        let preReplaceContext = await engine.testTokenTakeContext(forZoneID: circleZone)
        let ctx3 = try XCTUnwrap(preReplaceContext)
        _ = try await engine.unregisterCircleSlot(zoneID: circleZone, forgetState: false)
        _ = try await engine.registerCircleSlot(.init(kind: .circle(id: "c-stale"), zoneID: circleZone, stateFolder: circleFolder))
        await engine.testRunDetachedTokenTakeEntry(
            forZoneID: circleZone,
            expectedGeneration: ctx3.generation,
            expectedSlotID: ctx3.slotID
        )
        XCTAssertEqual(rpcCalls.withLock { $0 }, 0, "stale slot instanceID must abort detached token-take")
        let readingAfterReplace = await engine.testIsDirectReading()
        XCTAssertFalse(readingAfterReplace)
    }

    @MainActor
    func testZoneSavedByEngineResetsAcrossLifecycleAndZoneNotFoundPaths() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x67, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)

        func makeOwnEngine(_ name: String) throws -> CloudSyncEngine {
            try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [
                    CloudSyncEngine.ZoneRegistration(
                        space: .own,
                        zoneID: ownZoneID,
                        stateFolder: folder.appending(path: "\(name)-own", directoryHint: .isDirectory),
                        recordNameKey: key
                    )
                ],
                accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
                previews: SharedPreviewFiles(folder: folder.appending(path: "\(name)-previews", directoryHint: .isDirectory)),
                deviceID: "dev-\(name)"
            )
        }

        // 1. stop() resets zoneSavedByEngine.
        let engine = try makeOwnEngine("lifecycle")
        await engine.testNoteSavedZones([ownZoneID])
        let beforeStop = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertTrue(beforeStop)
        await engine.stop()
        let afterStop = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(afterStop, "stop() must reset zoneSavedByEngine")

        // 2. handleZoneNotFound (empty bases) resets zoneSavedByEngine.
        await engine.testNoteSavedZones([ownZoneID])
        await engine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: ownZoneID)
        let afterSendZNF = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(afterSendZNF, "handleZoneNotFound must reset zoneSavedByEngine")

        // 3. directReadFailed (.zoneGone, empty bases) resets zoneSavedByEngine.
        await engine.testNoteSavedZones([ownZoneID])
        await engine.testSimulateDirectReadZoneGone(CKError(.zoneNotFound), in: .own)
        let afterDirectReadGone = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(afterDirectReadGone, "directReadFailed(.zoneGone) must reset zoneSavedByEngine")

        // 4. .didFetchRecordZoneChanges (.zoneNotFound, empty bases) resets zoneSavedByEngine.
        await engine.testNoteSavedZones([ownZoneID])
        await engine.testSimulateZoneFetchError(CKError(.zoneNotFound), forZoneID: ownZoneID)
        let afterZoneFetchZNF = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(afterZoneFetchZNF, "didFetchRecordZoneChanges(.zoneNotFound) must reset zoneSavedByEngine")

        // 5. .sentDatabaseChanges (deletedZoneIDs) resets zoneSavedByEngine.
        await engine.testNoteSavedZones([ownZoneID])
        await engine.testNoteDeletedZones([ownZoneID])
        let afterDeletedZone = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(afterDeletedZone, "sentDatabaseChanges(deletedZoneIDs) must reset zoneSavedByEngine")

        // 6. stopForAccountChange() (via letGoOfEngine) resets zoneSavedByEngine.
        let acctEngine = try makeOwnEngine("acct")
        await acctEngine.testNoteSavedZones([ownZoneID])
        try await acctEngine.stopForAccountChange()
        let afterAcctChange = await acctEngine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(afterAcctChange, "stopForAccountChange() must reset zoneSavedByEngine")

        // 7. stopAndForget() (via letGoOfEngine) resets zoneSavedByEngine.
        let forgetEngine = try makeOwnEngine("forget")
        await forgetEngine.testNoteSavedZones([ownZoneID])
        try await forgetEngine.stopAndForget()
        let afterForget = await forgetEngine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(afterForget, "stopAndForget() must reset zoneSavedByEngine")
    }

    // MARK: - Q5 A: phonePushOnly on-demand moments-own creation & SyncDeviceRegistry unlock

    @MainActor
    func testPhonePushOnlyFreshLaunchCreatesOwnZoneOnceAndSendsPendingSave() async throws {
        for dailyCircles in [false, true] {
            let label = dailyCircles ? "batched" : "seq"
            let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
            containers.append(modelContainer)
            let ctx = modelContainer.mainContext

            let key = Data(repeating: 0x71, count: 32)
            let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
            let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")
            let ownFolder = folder.appending(path: "phone-q5a-\(label)-own", directoryHint: .isDirectory)
            let previewsFolder = folder.appending(path: "phone-q5a-\(label)-previews", directoryHint: .isDirectory)

            let fake = FakeCloudSyncBackend()
            let engine = try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [
                    CloudSyncEngine.ZoneRegistration(
                        space: .own,
                        zoneID: ownZoneID,
                        stateFolder: ownFolder,
                        phonePushOnly: true,
                        isPartner: false,
                        isOwner: false,
                        recordNameKey: key
                    )
                ],
                accounts: accounts,
                previews: SharedPreviewFiles(folder: previewsFolder),
                deviceID: "dev-fresh-phone-\(label)",
                dailyCirclesEnabled: { dailyCircles }
            )
            await engine.testAttachFakeSyncBackend(fake)
            await engine.start()

            // Fresh start with zero pending saves must NEVER create moments-own or probe CloudKit.
            XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 0, "start() must never blindly create moments-own (\(label))")
            _ = await engine.syncNow(readZone: false)
            XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 0, "empty phone must never create moments-own (\(label))")
            XCTAssertEqual(fake.directReadAttemptCount(for: ownZoneID), 0, "empty phone must not probe moments-own (\(label))")

            // Queue explicit own-zone saves (private trip, photo, memory, and ownerSharingScope).
            let trip = Trip(id: "lab-phone-private-\(label)", name: "Private Walk", updatedAt: t0, updatedBy: MomentsAccount.localID)
            let photo = MediaItem(
                id: "m-priv-\(label)", captureDate: t0, kind: .photo, source: .file,
                tripID: trip.id, updatedAt: t0, updatedBy: MomentsAccount.localID
            )
            photo.ownerAccountID = MomentsAccount.localID
            photo.trip = trip
            let memory = Memory(
                id: "mem-priv-\(label)", text: "Quiet alley", author: .me,
                authorAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0,
                updatedBy: MomentsAccount.localID, mediaItem: photo
            )
            var ledger = OwnerSharingScopeLedger(shareEpoch: OwnerSharingScopeLedger.shareEpoch(from: t0))
            ledger.record(tripID: "t-shared-1", shared: true, at: t0)
            let scopeEncoded = try XCTUnwrap(CrossDeviceSyncKeys.encodeOwnerSharingScope(ledger))
            let scopePayload = try XCTUnwrap(LibraryDecisions.encode(scopeEncoded))
            let scopeDecision = LocalDecision(key: CrossDeviceSyncKeys.ownerSharingScopeKey, value: scopePayload, updatedAt: t0)
            ctx.insert(trip); ctx.insert(photo); ctx.insert(memory); ctx.insert(scopeDecision)
            try ctx.save()

            let savedKeys: Set<SyncRecordKey> = [
                SyncRecordKey(.trip, trip.id),
                SyncRecordKey(.mediaItem, photo.id),
                SyncRecordKey(.memory, memory.id),
                SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID),
            ]
            await engine.phoneSyncPrepare(saved: savedKeys, deleted: [])

            let maySendBefore = await engine.testFormatsMaySend(for: .own)
            XCTAssertFalse(maySendBefore, "SyncDeviceRegistry must stay locked until moments-own is probed/created (\(label))")

            // Sync pass: probes moments-own -> Zone Not Found -> creates moments-own ONCE -> unlocks SyncDeviceRegistry -> uploads records.
            let ran = await engine.syncNow(readZone: false)
            XCTAssertTrue(ran)
            XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 1, "moments-own must be created exactly once (\(label))")
            XCTAssertTrue(fake.hasZone(ownZoneID), "moments-own must exist in fake database (\(label))")
            let maySendAfter = await engine.testFormatsMaySend(for: .own)
            XCTAssertTrue(maySendAfter, "SyncDeviceRegistry must unlock once moments-own exists (\(label))")

            let uploadedRecords = fake.records(in: ownZoneID)
            let uploadedIDs = Set(uploadedRecords.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
            XCTAssertTrue(uploadedIDs.contains(trip.id), "private trip must be uploaded to moments-own (\(label))")
            XCTAssertTrue(uploadedIDs.contains(photo.id), "private photo must be uploaded to moments-own (\(label))")
            XCTAssertTrue(uploadedIDs.contains(memory.id), "private memory must be uploaded to moments-own (\(label))")
            XCTAssertTrue(uploadedIDs.contains(CrossDeviceSyncKeys.ownerSharingScopeRecordID), "ownerSharingScope must be uploaded to moments-own (\(label))")
            XCTAssertTrue(uploadedRecords.contains { $0.recordType == SyncSchema.deviceRecordType }, "device registration must be uploaded (\(label))")
            let pendingAfterFirst = await engine.testPendingKeys(for: ownZoneID)
            XCTAssertTrue(pendingAfterFirst.saves.isEmpty, "all pending saves must drain after upload (\(label))")

            // Follow-up own-zone save and sync passes must NEVER create moments-own a second time.
            let secondMemory = Memory(
                id: "mem-priv-2-\(label)", text: "Second note", author: .me,
                authorAccountID: MomentsAccount.localID, createdAt: t0.addingTimeInterval(30),
                updatedAt: t0.addingTimeInterval(30), updatedBy: MomentsAccount.localID, mediaItem: photo
            )
            ctx.insert(secondMemory)
            try ctx.save()
            await engine.phoneSyncPrepare(saved: [SyncRecordKey(.memory, secondMemory.id)], deleted: [])
            _ = await engine.syncNow(readZone: false)
            _ = await engine.syncNow(readZone: true)

            XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 1, "moments-own must still have been created exactly once (\(label))")
            let uploadedIDsAfterSecond = Set(fake.records(in: ownZoneID).compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
            XCTAssertTrue(uploadedIDsAfterSecond.contains(secondMemory.id), "subsequent own-zone save must upload directly (\(label))")

            await engine.stop()
        }
    }

    @MainActor
    func testPhonePushOnlyOwnerAfterRebuildEnginesCreatesOwnZoneOnDirectReadZoneNotFound() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let key = Data(repeating: 0x72, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")
        let sharedFolder = folder.appending(path: "ps3-owner-shared", directoryHint: .isDirectory)
        let ownFolder = folder.appending(path: "ps3-owner-own", directoryHint: .isDirectory)

        // Simulate post-rebuildEngines: moments-shared exists on CloudKit and already saved engine-private.state,
        // so startedFromSavedState == true while moments-own does NOT exist yet on CloudKit.
        let sharedStateStore = try SyncStateStore(folder: sharedFolder)
        try sharedStateStore.saveEngineState(Data("opaque-saved-state".utf8), for: .privateDatabase)

        let fake = FakeCloudSyncBackend(initialZones: [sharedZoneID])
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: sharedFolder,
                    phonePushOnly: true,
                    isPartner: false,
                    isOwner: true,
                    ownerSharedTripIDsProvider: { ["lab-phone-shared"] }
                ),
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: ownFolder,
                    phonePushOnly: true,
                    isPartner: false,
                    isOwner: true,
                    ownerSharedTripIDsProvider: { ["lab-phone-shared"] },
                    recordNameKey: key
                ),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "ps3-owner-previews", directoryHint: .isDirectory)),
            deviceID: "dev-ps3-owner-phone"
        )
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()

        let privateTrip = Trip(id: "lab-phone-private", name: "Private Trip", updatedAt: t0, updatedBy: MomentsAccount.localID)
        var ledger = OwnerSharingScopeLedger(shareEpoch: OwnerSharingScopeLedger.shareEpoch(from: t0))
        ledger.record(tripID: "lab-phone-shared", shared: true, at: t0)
        let scopeEncoded = try XCTUnwrap(CrossDeviceSyncKeys.encodeOwnerSharingScope(ledger))
        let scopeDecision = LocalDecision(
            key: CrossDeviceSyncKeys.ownerSharingScopeKey,
            value: try XCTUnwrap(LibraryDecisions.encode(scopeEncoded)),
            updatedAt: t0
        )
        ctx.insert(privateTrip); ctx.insert(scopeDecision)
        try ctx.save()

        await engine.phoneSyncPrepare(
            saved: [
                SyncRecordKey(.trip, privateTrip.id),
                SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID),
            ],
            deleted: []
        )
        _ = await engine.syncNow(readZone: false)

        XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 1, "direct-read Zone Not Found must create moments-own exactly once")
        let ownIDs = Set(fake.records(in: ownZoneID).compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        XCTAssertTrue(ownIDs.contains("lab-phone-private"), "lab-phone-private must reach moments-own")
        XCTAssertTrue(ownIDs.contains(CrossDeviceSyncKeys.ownerSharingScopeRecordID), "ownerSharingScope must reach moments-own")
        await engine.stop()
    }

    @MainActor
    func testPhonePushOnlyPartnerNeverCreatesOrWritesOwnZone() async throws {
        XCTAssertFalse(
            CloudSyncEngine.shouldCreateOwnZoneOnZoneNotFound(
                scope: .privateDatabase,
                phonePushOnly: true,
                hasSavedBases: false,
                zonePendingDeletion: false,
                hasPendingSaves: true,
                isPartner: true
            ),
            "Q5 A must never allow a partner phone to create moments-own"
        )

        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let key = Data(repeating: 0x73, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-partner", partnerAccountID: "_synthetic-owner")
        let partnerOwnFolder = folder.appending(path: "partner-q5a-own", directoryHint: .isDirectory)

        let trip = Trip(id: "t-partner-private", name: "Partner Private", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let photo = MediaItem(
            id: "m-partner-private", captureDate: t0, kind: .photo, source: .file,
            tripID: trip.id, updatedAt: t0, updatedBy: MomentsAccount.localID
        )
        photo.ownerAccountID = MomentsAccount.localID
        photo.trip = trip
        let note = CollectionMemory(
            id: "cm-partner-private", scope: .trip, scopeKey: trip.id,
            text: "Private note", authorAccountID: MomentsAccount.localID, createdAt: t0
        )
        ctx.insert(trip); ctx.insert(photo); ctx.insert(note)
        try ctx.save()

        let fake = FakeCloudSyncBackend()
        let partnerEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: partnerOwnFolder,
                    phonePushOnly: true,
                    isPartner: true,
                    isOwner: false,
                    othersTripsProvider: { [] },
                    sharedZoneReadyProvider: { true },
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "partner-q5a-previews", directoryHint: .isDirectory)),
            deviceID: "dev-partner-phone"
        )
        await partnerEngine.testAttachFakeSyncBackend(fake)
        await partnerEngine.start()

        await partnerEngine.phoneSyncPrepare(
            saved: [
                SyncRecordKey(.trip, trip.id),
                SyncRecordKey(.mediaItem, photo.id),
                SyncRecordKey(.collectionMemory, note.id),
            ],
            deleted: [],
            sharedZoneReady: true
        )
        let pending = await partnerEngine.testPendingKeys(for: ownZoneID)
        XCTAssertFalse(pending.saves.isEmpty, "test precondition: partner own slot has pending saves")

        // 1. Fresh partner launch (no saved state) must never probe, create, or write moments-own.
        _ = await partnerEngine.syncNow(readZone: true)
        XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 0, "partner phone must NEVER create moments-own on fresh launch")
        XCTAssertFalse(fake.hasZone(ownZoneID))
        XCTAssertTrue(fake.records(in: ownZoneID).isEmpty, "partner phone must NEVER write records to moments-own")
        let partnerMaySendFresh = await partnerEngine.testFormatsMaySend(for: .own)
        XCTAssertFalse(partnerMaySendFresh)

        // 2. Even if startedFromSavedState is true and direct-read hits Zone Not Found, partner must NEVER create moments-own.
        await partnerEngine.stop()
        let partnerStateStore = try SyncStateStore(folder: partnerOwnFolder)
        try partnerStateStore.saveEngineState(Data("partner-saved-state".utf8), for: .privateDatabase)
        await partnerEngine.start()
        _ = await partnerEngine.syncNow(readZone: true)
        let directReadWantsSave = await partnerEngine.testHandleDirectReadTokenFailure(CKError(.zoneNotFound), in: .own)
        XCTAssertFalse(directReadWantsSave, "direct-read Zone Not Found must NEVER queue saveZone for partner")
        await partnerEngine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: ownZoneID)
        _ = await partnerEngine.syncNow(readZone: false)

        XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 0, "partner phone must NEVER create moments-own on Zone Not Found")
        XCTAssertFalse(fake.hasZone(ownZoneID))
        XCTAssertTrue(fake.records(in: ownZoneID).isEmpty)
        let partnerMaySendAfter = await partnerEngine.testFormatsMaySend(for: .own)
        XCTAssertFalse(partnerMaySendAfter)
        await partnerEngine.stop()
    }

    @MainActor
    func testPhonePushOnlyFreshLaunchRespectsExistingMacNewerFormatAndDeleteGuards() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let key = Data(repeating: 0x74, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)

        let trip = Trip(id: "t-format-guard", name: "Guarded Trip", updatedAt: t0, updatedBy: MomentsAccount.localID)
        ctx.insert(trip)
        try ctx.save()

        // Part A: Mac already created moments-own with a newer SyncFormat device entry.
        // Fresh phone probe must read it, set needsUpdate, NEVER call saveZone, and send ZERO records.
        let futureDevice = SyncDeviceRegistration(
            deviceID: "mac-future",
            platform: "macOS",
            appVersion: "9.9.0",
            reads: SyncFormat.current + 1,
            writes: SyncFormat.current + 1,
            lastSeen: t0
        )
        let futureDeviceCK = CloudKitRecordCoding.ckRecord(
            device: futureDevice,
            zoneID: ownZoneID,
            systemFields: nil,
            currentAccountID: "_synthetic-owner"
        )
        let fakeWithFutureMac = FakeCloudSyncBackend(initialZones: [ownZoneID], initialRecords: [futureDeviceCK])
        let formatEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "format-guard-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "format-guard-previews", directoryHint: .isDirectory)),
            deviceID: "dev-old-phone"
        )
        await formatEngine.testAttachFakeSyncBackend(fakeWithFutureMac)
        await formatEngine.start()
        await formatEngine.phoneSyncPrepare(saved: [SyncRecordKey(.trip, trip.id)], deleted: [])
        _ = await formatEngine.syncNow(readZone: false)

        XCTAssertEqual(fakeWithFutureMac.zoneSaveCount(for: ownZoneID), 0, "existing Mac zone must not be re-saved")
        let needsUpdate = await formatEngine.status(for: .own).needsUpdate
        XCTAssertTrue(needsUpdate, "phone probe must detect Mac's newer SyncFormat and lock sending")
        XCTAssertEqual(fakeWithFutureMac.records(in: ownZoneID).count, 1, "phone must write ZERO records into a newer-format zone")
        await formatEngine.stop()

        // Part B: zonePendingDeletion and userDeletedZone must still block phonePushOnly own-zone creation.
        let fakeDeleteGuard = FakeCloudSyncBackend()
        let guardEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "delete-guard-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "delete-guard-previews", directoryHint: .isDirectory)),
            deviceID: "dev-delete-guard"
        )
        await guardEngine.testAttachFakeSyncBackend(fakeDeleteGuard)
        await guardEngine.start()
        await guardEngine.phoneSyncPrepare(saved: [SyncRecordKey(.trip, trip.id)], deleted: [])
        try await guardEngine.setZonePendingDeletion(true, zoneID: ownZoneID)
        _ = await guardEngine.syncNow(readZone: true)
        XCTAssertEqual(fakeDeleteGuard.zoneSaveCount(for: ownZoneID), 0, "zonePendingDeletion must block on-demand creation")
        XCTAssertFalse(fakeDeleteGuard.hasZone(ownZoneID))

        try await guardEngine.setZonePendingDeletion(false, zoneID: ownZoneID)
        let wantsSaveOnUserDeleted = await guardEngine.testHandleDirectReadTokenFailure(CKError(.userDeletedZone), in: .own)
        XCTAssertFalse(wantsSaveOnUserDeleted, "userDeletedZone must NEVER create moments-own on phonePushOnly")
        XCTAssertEqual(fakeDeleteGuard.zoneSaveCount(for: ownZoneID), 0)
        await guardEngine.stop()
    }

    // MARK: - MF-B1 & MF-B2: Mac-vs-iPhone saveZone race & didFetchChanges stale-flag cleanup

    @MainActor
    func testPhonePushOnlySaveZoneRaceWithNewerMacFormatBlocksUpload() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let key = Data(repeating: 0x75, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)

        let phoneTrip = Trip(id: "t-phone-raced-fmt2", name: "Phone Trip", updatedAt: t0, updatedBy: MomentsAccount.localID)
        ctx.insert(phoneTrip)
        try ctx.save()

        // Mac creates moments-own with a format-2 device registration and format-2 trip
        // right between iPhone's initial .zoneNotFound probe and iPhone's queued .saveZone.
        let futureFormat = SyncFormat.current + 1
        let macDevice = SyncDeviceRegistration(
            deviceID: "mac-raced-fmt2",
            platform: "macOS",
            appVersion: "9.9.0",
            reads: futureFormat,
            writes: futureFormat,
            lastSeen: t0
        )
        let macDeviceCK = CloudKitRecordCoding.ckRecord(
            device: macDevice,
            zoneID: ownZoneID,
            systemFields: nil,
            currentAccountID: "_synthetic-owner"
        )
        var macTripRec = SyncRecord(type: .trip, id: "t-mac-raced-fmt2")
        macTripRec["name"] = .string("Mac Format-2 Trip")
        macTripRec["updatedAt"] = .date(t0)
        macTripRec[SyncSchema.idField] = .string("t-mac-raced-fmt2")
        macTripRec[SyncSchema.formatField] = .int(futureFormat)
        let macTripCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: macTripRec,
                space: .own,
                recordName: OwnZoneRecordName.make(type: .trip, wireID: "t-mac-raced-fmt2", key: key),
                zoneID: ownZoneID,
                systemFields: nil,
                currentAccountID: "_synthetic-owner",
                assetFileByField: { _, _ in nil }
            )
        )

        let fake = FakeCloudSyncBackend(onBeforeSaveZones: { zoneIDs, backend in
            if zoneIDs.contains(ownZoneID) {
                backend.seedZone(ownZoneID)
                backend.seedRecord(macDeviceCK)
                backend.seedRecord(macTripCK)
            }
        })
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "race-fmt2-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "race-fmt2-previews", directoryHint: .isDirectory)),
            deviceID: "dev-phone-raced-fmt2"
        )
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()
        await engine.phoneSyncPrepare(saved: [SyncRecordKey(.trip, phoneTrip.id)], deleted: [])

        _ = await engine.syncNow(readZone: false)

        let needsUpdate = await engine.status(for: .own).needsUpdate
        let maySend = await engine.testFormatsMaySend(for: .own)
        XCTAssertTrue(needsUpdate, "post-saveZone direct read must detect Mac's format-2 zone and set needsUpdate")
        XCTAssertFalse(maySend, "SyncDeviceRegistry must remain locked when Mac raced with a newer format")
        XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 1)
        let recordsInZone = fake.records(in: ownZoneID)
        XCTAssertEqual(recordsInZone.count, 2, "iPhone must upload ZERO records (0 OwnTrip, 0 SyncDevice) into Mac's format-2 zone")
        let uploadedIDs = Set(recordsInZone.compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        XCTAssertFalse(uploadedIDs.contains(phoneTrip.id), "iPhone format-1 trip must NOT be uploaded into Mac's format-2 zone")
        XCTAssertFalse(
            recordsInZone.contains { $0.recordID.recordName == "device-dev-phone-raced-fmt2" },
            "iPhone format-1 SyncDevice must NOT be uploaded into Mac's format-2 zone"
        )
        await engine.stop()
    }

    @MainActor
    func testPhonePushOnlySaveZoneRaceWithOlderMacFormatKeepsLowerWriteFormat() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let key = Data(repeating: 0x76, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)

        let phoneTrip = Trip(id: "t-phone-v2-build", name: "Phone Trip", updatedAt: t0, updatedBy: MomentsAccount.localID)
        ctx.insert(phoneTrip)
        try ctx.save()

        // Active older Mac (reads=1, writes=1) creates moments-own right before newer iPhone (reads=2, oldestWritable=1) runs saveZones.
        let olderMacDevice = SyncDeviceRegistration(
            deviceID: "mac-raced-v1",
            platform: "macOS",
            appVersion: "1.0.0",
            reads: 1,
            writes: 1,
            lastSeen: Date.now
        )
        let olderMacDeviceCK = CloudKitRecordCoding.ckRecord(
            device: olderMacDevice,
            zoneID: ownZoneID,
            systemFields: nil,
            currentAccountID: "_synthetic-owner"
        )
        var macTripRec = SyncRecord(type: .trip, id: "t-mac-v1")
        macTripRec["name"] = .string("Older Mac Trip")
        macTripRec["updatedAt"] = .date(t0)
        macTripRec[SyncSchema.idField] = .string("t-mac-v1")
        macTripRec[SyncSchema.formatField] = .int(1)
        let macTripCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: macTripRec,
                space: .own,
                recordName: OwnZoneRecordName.make(type: .trip, wireID: "t-mac-v1", key: key),
                zoneID: ownZoneID,
                systemFields: nil,
                currentAccountID: "_synthetic-owner",
                assetFileByField: { _, _ in nil }
            )
        )

        let fake = FakeCloudSyncBackend(onBeforeSaveZones: { zoneIDs, backend in
            if zoneIDs.contains(ownZoneID) {
                backend.seedZone(ownZoneID)
                backend.seedRecord(olderMacDeviceCK)
                backend.seedRecord(macTripCK)
            }
        })
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "race-older-mac-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "race-older-mac-previews", directoryHint: .isDirectory)),
            deviceID: "dev-phone-v2-build"
        )
        await engine.testConfigureFormatCapabilities(for: .own, reads: 2, oldestWritable: 1)
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()
        await engine.phoneSyncPrepare(saved: [SyncRecordKey(.trip, phoneTrip.id)], deleted: [])

        _ = await engine.syncNow(readZone: false)

        let recordsInZone = fake.records(in: ownZoneID)
        let uploadedPhoneTrip = try XCTUnwrap(
            recordsInZone.first { ($0.encryptedValues[SyncSchema.idField] as? String) == phoneTrip.id },
            "iPhone pending trip must upload after reading older Mac's zone"
        )
        XCTAssertEqual(
            CloudKitRecordCoding.format(of: uploadedPhoneTrip),
            1,
            "iPhone must write format 1 so it never bumps zoneFormat and locks out the active older Mac"
        )
        let uploadedPhoneDevice = try XCTUnwrap(
            recordsInZone.first { $0.recordID.recordName == "device-dev-phone-v2-build" }
        )
        XCTAssertEqual(
            uploadedPhoneDevice["writes"] as? Int64,
            1,
            "iPhone SyncDevice must register writes=1 when an active reads=1 Mac is already in moments-own"
        )
        let localTripIDs = Set((try ModelContext(modelContainer).fetch(FetchDescriptor<Trip>())).map(\.id))
        XCTAssertTrue(localTripIDs.contains("t-mac-v1"), "Mac's trip must be fetched during the same syncNow pass")
        await engine.stop()
    }

    @MainActor
    func testPhonePushOnlySaveZoneRaceWithSameFormatMacReadsFirstWithoutOverwriteOrShadow() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let phoneKey = Data(repeating: 0x77, count: 32)
        let macKey = Data(repeating: 0x88, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)

        // Phone queues a private trip AND an overlapping trip (older timestamp, nil overrideName) before sync.
        let phoneTrip = Trip(id: "t-phone-raced", name: "Phone Trip", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let phoneOverlap = Trip(id: "t-overlap", name: "Overlap Base", updatedAt: t0, updatedBy: MomentsAccount.localID)
        ctx.insert(phoneTrip); ctx.insert(phoneOverlap)
        try ctx.save()

        // Mac wins the race before saveZones, writing Mac's SyncDevice, t-mac-raced, and t-overlap
        // (with Mac's overrideName and a distinct HMAC key so a blind send would create a shadow duplicate).
        let macDevice = SyncDeviceRegistration(
            deviceID: "mac-raced-same",
            platform: "macOS",
            appVersion: "1.1.0",
            reads: SyncFormat.current,
            writes: SyncFormat.current,
            lastSeen: t0
        )
        let macDeviceCK = CloudKitRecordCoding.ckRecord(
            device: macDevice,
            zoneID: ownZoneID,
            systemFields: nil,
            currentAccountID: "_synthetic-owner"
        )
        var macOnlyRec = SyncRecord(type: .trip, id: "t-mac-raced")
        macOnlyRec["name"] = .string("Mac Raced Trip")
        macOnlyRec["updatedAt"] = .date(t0.addingTimeInterval(10))
        macOnlyRec[SyncSchema.idField] = .string("t-mac-raced")
        macOnlyRec[SyncSchema.formatField] = .int(SyncFormat.current)
        let macOnlyCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: macOnlyRec,
                space: .own,
                recordName: OwnZoneRecordName.make(type: .trip, wireID: "t-mac-raced", key: macKey),
                zoneID: ownZoneID,
                systemFields: nil,
                currentAccountID: "_synthetic-owner",
                assetFileByField: { _, _ in nil }
            )
        )
        var macOverlapRec = SyncRecord(type: .trip, id: "t-overlap")
        macOverlapRec["name"] = .string("Overlap Base")
        macOverlapRec["overrideName"] = .string("Mac Custom Title")
        macOverlapRec["updatedAt"] = .date(t0.addingTimeInterval(20))
        macOverlapRec[SyncSchema.idField] = .string("t-overlap")
        macOverlapRec[SyncSchema.formatField] = .int(SyncFormat.current)
        let macOverlapRecordName = OwnZoneRecordName.make(type: .trip, wireID: "t-overlap", key: macKey)
        let macOverlapCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: macOverlapRec,
                space: .own,
                recordName: macOverlapRecordName,
                zoneID: ownZoneID,
                systemFields: nil,
                currentAccountID: "_synthetic-owner",
                assetFileByField: { _, _ in nil }
            )
        )

        let fake = FakeCloudSyncBackend(onBeforeSaveZones: { zoneIDs, backend in
            if zoneIDs.contains(ownZoneID) {
                backend.seedZone(ownZoneID)
                backend.seedRecord(macDeviceCK)
                backend.seedRecord(macOnlyCK)
                backend.seedRecord(macOverlapCK)
            }
        })
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "race-same-fmt-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    recordNameKey: phoneKey
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "race-same-fmt-previews", directoryHint: .isDirectory)),
            deviceID: "dev-phone-raced-same"
        )
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()
        await engine.phoneSyncPrepare(
            saved: [SyncRecordKey(.trip, phoneTrip.id), SyncRecordKey(.trip, phoneOverlap.id)],
            deleted: []
        )

        // Single syncNow(readZone: false) must read Mac's records BEFORE uploading iPhone's pending trip.
        _ = await engine.syncNow(readZone: false)

        let readCtx = ModelContext(modelContainer)
        let localTrips = try readCtx.fetch(FetchDescriptor<Trip>())
        let localByID = Dictionary(uniqueKeysWithValues: localTrips.map { ($0.id, $0) })
        XCTAssertNotNil(localByID["t-mac-raced"], "Mac's trip must be fetched immediately, never skipped for the session")
        XCTAssertEqual(localByID["t-overlap"]?.overrideName, "Mac Custom Title", "Mac's overrideName must NOT be clobbered")

        let recordsInZone = fake.records(in: ownZoneID)
        let uploadedPhoneTrip = try XCTUnwrap(
            recordsInZone.first { ($0.encryptedValues[SyncSchema.idField] as? String) == phoneTrip.id }
        )
        XCTAssertEqual(CloudKitRecordCoding.format(of: uploadedPhoneTrip), SyncFormat.current)
        let overlapRecords = recordsInZone.filter { ($0.encryptedValues[SyncSchema.idField] as? String) == "t-overlap" }
        XCTAssertEqual(overlapRecords.count, 1, "reading first must populate Mac's recordName and prevent shadow duplicates")
        XCTAssertEqual(overlapRecords.first?.recordID.recordName, macOverlapRecordName)
        XCTAssertEqual(overlapRecords.first?.encryptedValues["overrideName"] as? String, "Mac Custom Title")
        XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 1)
        let isComplete = await engine.testIsZoneComplete(for: .own)
        let maySend = await engine.testFormatsMaySend(for: .own)
        XCTAssertTrue(isComplete)
        XCTAssertTrue(maySend)
        await engine.stop()
    }

    @MainActor
    func testDidFetchChangesClearsStaleOwnZoneMissingRemotelyAndQueuedSaveZone() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let key = Data(repeating: 0x78, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil)

        let trip = Trip(id: "t-mfb2", name: "MFB2 Trip", updatedAt: t0, updatedBy: MomentsAccount.localID)
        ctx.insert(trip)
        try ctx.save()

        let fake = FakeCloudSyncBackend()
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "mfb2-own", directoryHint: .isDirectory),
                    phonePushOnly: true,
                    recordNameKey: key
                )
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "mfb2-previews", directoryHint: .isDirectory)),
            deviceID: "dev-phone-mfb2"
        )
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()
        await engine.phoneSyncPrepare(saved: [SyncRecordKey(.trip, trip.id)], deleted: [])

        // Direct-read probe observes Zone Not Found -> arms ownZoneMissingRemotely and queues .saveZone(ownZoneID).
        _ = await engine.readZoneDirectly()
        XCTAssertEqual(fake.pendingZoneSaves, [ownZoneID], "test precondition: stale .saveZone must be queued after Zone Not Found")

        // Before sendChanges runs, Mac creates moments-own and CKSyncEngine.fetchChanges() fetches it (.didFetchChanges).
        fake.seedZone(ownZoneID)
        await engine.testSimulateEngineFetchedZone(forZoneID: ownZoneID)

        // MF-B2: .didFetchChanges with zoneFetched == true must clear stale .saveZone and ownZoneMissingRemotely.
        XCTAssertTrue(fake.pendingZoneSaves.isEmpty, ".didFetchChanges must remove stale queued .saveZone(moments-own)")
        _ = await engine.syncNow(readZone: false)
        XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 0, "no redundant .saveZone may be issued once .didFetchChanges read moments-own")
        let uploadedIDs = Set(fake.records(in: ownZoneID).compactMap { $0.encryptedValues[SyncSchema.idField] as? String })
        XCTAssertTrue(uploadedIDs.contains(trip.id), "pending own-zone save must still upload cleanly")
        await engine.stop()
    }

    /// Sharing lab 12-19: after `moments-own` was deleted remotely, a Mac send
    /// failed with `.zoneNotFound` and queued `.saveZone(moments-own)`, but the
    /// next pass's fetch (which listed no zone, since a deleted zone has no
    /// changes) dropped that save because the slot had fetched once since start.
    /// The send failed the same way on every pass, and the circle zone's records
    /// behind it never left the Mac.
    @MainActor
    func testFetchThatReadNoZoneKeepsSaveZoneQueuedAfterSendZoneNotFound() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x7A, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let fake = FakeCloudSyncBackend()
        fake.seedZone(ownZoneID)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "dclab-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "dclab-previews", directoryHint: .isDirectory)),
            deviceID: "dev-mac-dclab"
        )
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()

        // The engine reads moments-own once, so the slot has fetched since start.
        await engine.testSimulateEngineFetchedZone(forZoneID: ownZoneID)
        XCTAssertTrue(fake.pendingZoneSaves.isEmpty, "test precondition: a zone the engine read needs no .saveZone")

        // moments-own is deleted remotely; the next send fails with .zoneNotFound.
        fake.removeZone(ownZoneID)
        await engine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: ownZoneID)
        XCTAssertEqual(fake.pendingZoneSaves, [ownZoneID], "test precondition: the failed send queues .saveZone(moments-own)")

        // The next pass fetches first; CKSyncEngine lists no zone, so nothing proves moments-own exists.
        await engine.testSimulateEngineFetchReadingNoZone()
        XCTAssertEqual(
            fake.pendingZoneSaves,
            [ownZoneID],
            "a fetch that did not read moments-own must keep the .saveZone the failed send queued"
        )

        _ = await engine.syncNow(readZone: false)
        XCTAssertTrue(fake.hasZone(ownZoneID), "the next send must recreate moments-own")
        XCTAssertEqual(fake.zoneSaveCount(for: ownZoneID), 1)
        await engine.stop()
    }

    // MARK: - Round D: Owner-Mac detects Owner-iPhone stopped sharing (refreshOwnerShare + directReadFailed)

    @MainActor
    func testRefreshOwnerShareEndsShareOnZoneNotFoundAndStaysSharedOnNetworkError() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let ownTrip = Trip(id: "t-own-keep", name: "Own Keep", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let sharedTrip = Trip(id: "t-shared-keep", name: "Shared Keep", updatedAt: t0, updatedBy: MomentsAccount.localID)
        ctx.insert(ownTrip); ctx.insert(sharedTrip)
        try ctx.save()

        let key = Data(repeating: 0x79, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: sharedZoneID)

        func makeOwnerController(_ label: String) async throws -> (SharingController, SyncStateStore, CloudSyncEngine, OSAllocatedUnfairLock<Int>) {
            let settingsStore = try SyncStateStore(folder: folder.appending(path: "roundD-\(label)-settings", directoryHint: .isDirectory))
            let settings = SyncStateStore.Settings(
                scope: .selectedTrips(["t-shared-keep"]),
                partnerAccountID: "_synthetic-partner",
                role: .owner,
                zoneOwnerName: "_synthetic-owner",
                sharingSince: t0
            )
            try settingsStore.saveSettings(settings)
            let engine = try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [
                    .init(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "roundD-\(label)-shared", directoryHint: .isDirectory)),
                    .init(space: .own, zoneID: ownZoneID, stateFolder: folder.appending(path: "roundD-\(label)-own", directoryHint: .isDirectory), recordNameKey: key),
                ],
                accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
                previews: SharedPreviewFiles(folder: folder.appending(path: "roundD-\(label)-previews", directoryHint: .isDirectory))
            )
            _ = await engine.reconcile(sharingScope: .selectedTrips(["t-shared-keep"]))
            _ = await engine.testSendAndConfirmNextBatch(forZoneID: sharedZoneID, now: t0)
            _ = await engine.testSendAndConfirmNextBatch(forZoneID: ownZoneID, now: t0)

            let rebuilds = OSAllocatedUnfairLock(initialState: 0)
            let controller = SharingController(phonePushOnly: false)
            controller.testOnRebuildEngines = { _ in rebuilds.withLock { $0 += 1 } }
            controller.testConfigureAccountSwitchState(
                container: modelContainer,
                accountID: "_synthetic-owner",
                settingsStore: settingsStore,
                settings: settings,
                ownZoneKey: key,
                privateEngine: engine
            )
            return (controller, settingsStore, engine, rebuilds)
        }

        // 1. Transient networkFailure / rateLimit / partialFailure(networkUnavailable) must keep phase == .shared(isOwner: true).
        let (offlineController, offlineStore, offlineEngine, offlineRebuilds) = try await makeOwnerController("offline")
        for transientError in [
            CKError(.networkFailure),
            CKError(.requestRateLimited),
            CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [shareID: CKError(.networkUnavailable)]]),
        ] {
            offlineController.testFetchOwnerShareOverride = { _ in throw transientError }
            try await offlineController.testRefreshOwnerShare()
            XCTAssertEqual(offlineController.phase, .shared(isOwner: true), "transient error \(transientError.code) must keep Owner-Mac shared")
            XCTAssertEqual(offlineStore.loadSettings().role, .owner)
            XCTAssertEqual(offlineRebuilds.withLock { $0 }, 0)
        }
        let offlineSharedKeys = await offlineEngine.currentZoneKeys(zoneID: sharedZoneID)
        XCTAssertFalse(offlineSharedKeys.isEmpty)

        // 2. zoneNotFound, userDeletedZone, and partialFailure(zoneNotFound) must end the share cleanly while keeping own data intact.
        let goneCases: [(String, CKError)] = [
            ("znf", CKError(.zoneNotFound)),
            ("udz", CKError(.userDeletedZone)),
            ("partial-znf", CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [shareID: CKError(.zoneNotFound)]])),
        ]
        for (label, goneError) in goneCases {
            let (controller, store, engine, rebuilds) = try await makeOwnerController(label)
            let ownKeysBefore = await engine.currentZoneKeys(zoneID: ownZoneID)
            XCTAssertFalse(ownKeysBefore.isEmpty)

            controller.testFetchOwnerShareOverride = { _ in throw goneError }
            try await controller.testRefreshOwnerShare()

            XCTAssertEqual(controller.phase, .notShared, "refreshOwnerShare must end share on \(label)")
            XCTAssertNil(store.loadSettings().role, "owner role must clear on \(label)")
            XCTAssertTrue(controller.sharedTripIDs.isEmpty)
            XCTAssertEqual(rebuilds.withLock { $0 }, 1, "ending share must rebuild engines to keep moments-own running (\(label))")
            let ownKeysAfter = await engine.currentZoneKeys(zoneID: ownZoneID)
            XCTAssertEqual(ownKeysAfter, ownKeysBefore, "moments-own bases must stay 100% intact (\(label))")
            let ownPending = await engine.testPendingKeys(for: ownZoneID)
            XCTAssertTrue(ownPending.deletes.isEmpty, "ending share must queue ZERO own-zone deletes (\(label))")
        }
        let survivingTripIDs = Set((try ModelContext(modelContainer).fetch(FetchDescriptor<Trip>())).map(\.id))
        XCTAssertEqual(survivingTripIDs, ["t-own-keep", "t-shared-keep"], "owner local library must stay 100% intact")
    }

    @MainActor
    func testOwnerMacPrivateDatabaseDirectReadZoneGoneEndsShareOnceWithoutRecreatingAndKeepsOwnIntact() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let ctx = modelContainer.mainContext

        let ownTrip = Trip(id: "t-mac-own", name: "Mac Own", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let sharedTrip = Trip(id: "t-mac-shared", name: "Mac Shared", updatedAt: t0, updatedBy: MomentsAccount.localID)
        ctx.insert(ownTrip); ctx.insert(sharedTrip)
        try ctx.save()

        let key = Data(repeating: 0x7A, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")

        let fake = FakeCloudSyncBackend(initialZones: [sharedZoneID, ownZoneID])
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "roundD-mac-shared", directoryHint: .isDirectory)),
                .init(space: .own, zoneID: ownZoneID, stateFolder: folder.appending(path: "roundD-mac-own", directoryHint: .isDirectory), recordNameKey: key),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "roundD-mac-previews", directoryHint: .isDirectory)),
            deviceID: "dev-owner-mac-roundD"
        )
        let clock = OSAllocatedUnfairLock<Date>(initialState: t0)
        let shareEndedCount = OSAllocatedUnfairLock(initialState: 0)
        await engine.setShareEndedHandler { shareEndedCount.withLock { $0 += 1 } }
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: nil)
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()

        // Reconcile and complete initial Mac sync (pass 1 saves zones, pass 2 reads & uploads records)
        // so both partnerShared and own hold confirmed bases before simulating Owner-iPhone stopSharing.
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-mac-shared"]))
        _ = await engine.syncNow(readZone: false)
        for _ in 0..<50 {
            if !(await engine.testIsDirectReading()) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        clock.withLock { $0 = t0.addingTimeInterval(30) }
        _ = await engine.syncNow(readZone: true)
        let sharedKeysBefore = await engine.currentZoneKeys(zoneID: sharedZoneID)
        let ownKeysBefore = await engine.currentZoneKeys(zoneID: ownZoneID)
        XCTAssertTrue(sharedKeysBefore.contains(SyncRecordKey(.trip, "t-mac-shared")))
        XCTAssertTrue(ownKeysBefore.contains(SyncRecordKey(.trip, "t-mac-own")))
        let sharedZoneSavesBefore = fake.zoneSaveCount(for: sharedZoneID)

        // 1. Transient direct-read errors must NEVER end the share.
        for transient in [CKError(.networkFailure), CKError(.requestRateLimited), CKError(.changeTokenExpired)] {
            await engine.testSimulateDirectReadZoneGone(transient, in: .shared)
        }
        XCTAssertEqual(shareEndedCount.withLock { $0 }, 0, "transient direct-read errors must never end owner share")
        let sharedKeysAfterTransient = await engine.currentZoneKeys(zoneID: sharedZoneID)
        XCTAssertEqual(sharedKeysAfterTransient, sharedKeysBefore)

        // 2. Owner-iPhone deletes moments-shared remotely; a pending edit hitting handleZoneNotFound must NOT re-queue saveZone.
        fake.removeZone(sharedZoneID)
        sharedTrip.name = "Mac Pending Edit"
        sharedTrip.updatedAt = t0.addingTimeInterval(30)
        try ctx.save()
        _ = await engine.reconcile(sharingScope: .selectedTrips(["t-mac-shared"]))
        await engine.testSimulateZoneNotFound(.zoneNotFound, forZoneID: sharedZoneID)
        XCTAssertFalse(fake.pendingZoneSaves.contains(sharedZoneID), "handleZoneNotFound must NOT re-queue saveZone when partnerShared already held bases")
        XCTAssertEqual(fake.zoneSaveCount(for: sharedZoneID), sharedZoneSavesBefore)
        XCTAssertEqual(shareEndedCount.withLock { $0 }, 0, "send-path handleZoneNotFound keeps existing non-ending contract")

        // 3. Direct-read zone-gone on Owner-Mac private-DB partnerShared (with bases / fetchedSinceStart) ends the share ONCE,
        //    never queues saveZone, and keeps moments-own + local library intact.
        await engine.testSimulateDirectReadZoneGone(CKError(.zoneNotFound), in: .shared)
        await engine.testSimulateDirectReadZoneGone(CKError(.zoneNotFound), in: .shared)
        await engine.testSimulateDirectReadZoneGone(CKError(.userDeletedZone), in: .shared)

        XCTAssertEqual(shareEndedCount.withLock { $0 }, 1, "owner Mac direct-read zone-gone must end share exactly once")
        XCTAssertFalse(fake.pendingZoneSaves.contains(sharedZoneID), "must never queue saveZone for deleted moments-shared")
        XCTAssertFalse(fake.hasZone(sharedZoneID), "moments-shared must not be recreated")
        XCTAssertEqual(fake.zoneSaveCount(for: sharedZoneID), sharedZoneSavesBefore)
        let sharedKeysAfterEnd = await engine.currentZoneKeys(zoneID: sharedZoneID)
        let ownKeysAfterEnd = await engine.currentZoneKeys(zoneID: ownZoneID)
        XCTAssertTrue(sharedKeysAfterEnd.isEmpty, "partnerShared slot state must be forgotten when share ends")
        XCTAssertEqual(ownKeysAfterEnd, ownKeysBefore, "moments-own bases must stay 100% intact")
        let ownPending = await engine.testPendingKeys(for: ownZoneID)
        XCTAssertTrue(ownPending.deletes.isEmpty, "ending share must queue ZERO deletes in moments-own")
        let survivingTripIDs = Set((try ModelContext(modelContainer).fetch(FetchDescriptor<Trip>())).map(\.id))
        XCTAssertEqual(survivingTripIDs, ["t-mac-own", "t-mac-shared"], "local trips must stay 100% intact")
        await engine.stop()

        // 4. Fresh Owner-Mac private-DB partnerShared with NO bases, NO token, and !fetchedSinceStart must NOT end on zoneNotFound.
        let freshFake = FakeCloudSyncBackend()
        let freshEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                .init(space: .shared, zoneID: sharedZoneID, stateFolder: folder.appending(path: "roundD-fresh-shared", directoryHint: .isDirectory)),
                .init(space: .own, zoneID: ownZoneID, stateFolder: folder.appending(path: "roundD-fresh-own", directoryHint: .isDirectory), recordNameKey: key),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: folder.appending(path: "roundD-fresh-previews", directoryHint: .isDirectory)),
            deviceID: "dev-owner-mac-fresh"
        )
        let freshEndedCount = OSAllocatedUnfairLock(initialState: 0)
        await freshEngine.setShareEndedHandler { freshEndedCount.withLock { $0 += 1 } }
        await freshEngine.testAttachFakeSyncBackend(freshFake)
        await freshEngine.start()
        await freshEngine.testSimulateDirectReadZoneGone(CKError(.zoneNotFound), in: .shared)
        XCTAssertEqual(freshEndedCount.withLock { $0 }, 0, "fresh Owner-Mac partnerShared with no bases/token/fetch must not end on zoneNotFound")
        await freshEngine.stop()
    }

    @MainActor
    func testIncompleteLibraryListingKeepsZoneIncompleteAndBlocksStrayPreviewCleanup() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x68, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let ownFolder = folder.appending(path: "incomplete-lib-own", directoryHint: .isDirectory)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: ownFolder,
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "incomplete-lib-previews", directoryHint: .isDirectory)),
            deviceID: "dev-incomplete-lib"
        )

        let maybeCoord = await engine.testCoordinator(for: .own)
        let coordinator = try XCTUnwrap(maybeCoord)
        coordinator.zoneIsComplete = false

        let settledCount = OSAllocatedUnfairLock(initialState: 0)
        await engine.setFetchSettledHandler { settledCount.withLock { $0 += 1 } }

        // Prove the exact divergence between SyncDeviceRegistry.missedByListing (0)
        // and directReadLibraryMissingCount (3) when library records fail to list or fetch.
        let present: Set<String> = ["device-other", "ok-trip-1", "ok-media-1", "ok-media-unlisted"]
        let listed: [SyncDeviceRegistry.ListedRecord] = [
            .init(recordName: "device-other", recordType: SyncSchema.deviceRecordType, format: 1),
            .init(recordName: "ok-trip-1", recordType: "OwnTrip", format: 1),
            .init(recordName: "ok-media-1", recordType: "OwnMediaItem", format: 1)
        ]
        let failed: Set<String> = ["ok-trip-1", "ok-media-1"]
        let registry = SyncDeviceRegistry(
            file: folder.appending(path: "incomplete-devices.json"),
            deviceID: "dev-incomplete-lib",
            appVersion: "1.0"
        )
        let formatMissing = registry.missedByListing(present: present, listed: listed, failed: failed)
        XCTAssertEqual(formatMissing, 0)
        let libraryMissing = CloudSyncEngine.directReadLibraryMissingCount(
            present: present,
            listedRecordNames: Set(listed.map(\.recordName)),
            failedRecordNames: failed
        )
        XCTAssertEqual(libraryMissing, 3)

        // On a fresh slot (startedFromSavedState == false, zoneSavedByEngine == false, directReadToken not expired),
        // testCanTakeDirectReadToken(for: .own) directly reflects slot.fetchedSinceStart.
        let fetchedBefore = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(fetchedBefore)

        // 1. libraryMissing > 0 with didApplyChanges == true (partial fetch where some records
        //    succeeded and others failed): zoneIsComplete, isInitialFetch, fetchedSinceStart,
        //    waitedForWholeZone, token persistence gate, and allowStrayPreviewCleanup must all remain guarded.
        coordinator.waitedForWholeZone = true
        let libMissingComplete = await engine.testCompleteDirectReadTokenListing(
            for: .own,
            missing: formatMissing,
            libraryMissing: libraryMissing,
            drainedAllPages: true,
            didApplyChanges: true
        )
        XCTAssertFalse(libMissingComplete, "incomplete library listing must not allow saving the direct-read token")
        let completeAfterLibMissing = await engine.testIsZoneComplete(for: .own)
        XCTAssertFalse(completeAfterLibMissing, "failed or unlisted library records must keep zoneIsComplete false")
        let initialAfterLibMissing = await engine.testStatus(for: .own)?.isInitialFetch
        XCTAssertEqual(initialAfterLibMissing, true, "failed or unlisted library records must keep isInitialFetch true")
        let fetchedAfterLibMissing = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(fetchedAfterLibMissing, "partial listing with applied changes must not flip fetchedSinceStart")
        XCTAssertTrue(coordinator.waitedForWholeZone, "partial listing must not clear waitedForWholeZone")
        XCTAssertEqual(settledCount.withLock { $0 }, 0, "partial listing with applied changes must not fire onFetchSettled")
        let reconcileAfterLibMissing = await engine.reconcile(sharingScope: nil)
        XCTAssertFalse(reconcileAfterLibMissing.allowStrayPreviewCleanup, "must never prune own cloud previews after an incomplete listing")

        // 2. drainedAllPages == false with didApplyChanges == true: must not mark zone complete,
        //    flip fetchedSinceStart, save token, or clear isInitialFetch.
        let partialPagesComplete = await engine.testCompleteDirectReadTokenListing(
            for: .own,
            missing: 0,
            libraryMissing: 0,
            drainedAllPages: false,
            didApplyChanges: true
        )
        XCTAssertFalse(partialPagesComplete, "undrained pages must not allow saving the direct-read token")
        let completeAfterPartialPages = await engine.testIsZoneComplete(for: .own)
        XCTAssertFalse(completeAfterPartialPages, "undrained pages must keep zoneIsComplete false")
        let initialAfterPartialPages = await engine.testStatus(for: .own)?.isInitialFetch
        XCTAssertEqual(initialAfterPartialPages, true)
        let fetchedAfterPartialPages = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(fetchedAfterPartialPages, "undrained pages with applied changes must not flip fetchedSinceStart")
        XCTAssertEqual(settledCount.withLock { $0 }, 0)

        // 3. libraryOwesASave == true (failed saveLocal during applyFetched) with didApplyChanges == true:
        //    must keep zone incomplete and skip fetchFinished completely.
        let saveErrorCalls = OSAllocatedUnfairLock(initialState: 0)
        await engine.testSetInjectSaveError {
            saveErrorCalls.withLock { $0 += 1 }
            return NSError(domain: "TestSave", code: 1)
        }
        var validTrip = SyncRecord(type: .trip, id: "t-save-fail")
        validTrip["name"] = .string("Unsaved Trip")
        validTrip["updatedAt"] = .date(t0)
        validTrip[SyncSchema.idField] = .string("t-save-fail")
        validTrip[SyncSchema.formatField] = .int(1)
        let validCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: validTrip,
                space: .own,
                recordName: OwnZoneRecordName.make(type: .trip, wireID: "t-save-fail", key: key),
                zoneID: ownZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
        await engine.testApplyFetched(modifications: [validCK], finishFetch: false)
        let saveCallsAfterApply = saveErrorCalls.withLock { $0 }
        XCTAssertEqual(saveCallsAfterApply, 1)
        let owesSaveComplete = await engine.testCompleteDirectReadTokenListing(
            for: .own,
            missing: 0,
            libraryMissing: 0,
            drainedAllPages: true,
            didApplyChanges: true
        )
        XCTAssertFalse(owesSaveComplete, "libraryOwesASave must not allow saving the direct-read token")
        XCTAssertEqual(saveErrorCalls.withLock { $0 }, saveCallsAfterApply, "libraryOwesASave must skip both zoneReadToTheEnd and fetchFinished")
        let completeWhileOwesSave = await engine.testIsZoneComplete(for: .own)
        XCTAssertFalse(completeWhileOwesSave, "libraryOwesASave must keep zoneIsComplete false")
        let initialWhileOwesSave = await engine.testStatus(for: .own)?.isInitialFetch
        XCTAssertEqual(initialWhileOwesSave, true)
        let fetchedWhileOwesSave = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertFalse(fetchedWhileOwesSave, "libraryOwesASave with applied changes must not flip fetchedSinceStart")
        XCTAssertEqual(settledCount.withLock { $0 }, 0, "libraryOwesASave must skip fetchFinished and not fire onFetchSettled")
        let reconcileWhileOwesSave = await engine.reconcile(sharingScope: nil)
        XCTAssertFalse(reconcileWhileOwesSave.allowStrayPreviewCleanup)

        // 4. Once save succeeds and listing is complete with 0 missing and all pages drained,
        //    zoneIsComplete flips true, isInitialFetch flips false (and publishes), fetchedSinceStart
        //    flips true, waitedForWholeZone clears, token may save, and stray cleanup is allowed.
        let publishedWithFormats = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        await engine.setSpaceStatusHandler { space, status in
            if space == .own { publishedWithFormats.withLock { $0.append(status.isInitialFetch) } }
        }
        await engine.testSetInjectSaveError(nil)
        await engine.testApplyFetched(modifications: [validCK], finishFetch: false)
        let fullComplete = await engine.testCompleteDirectReadTokenListing(
            for: .own,
            missing: 0,
            libraryMissing: 0,
            drainedAllPages: true,
            didApplyChanges: true
        )
        XCTAssertTrue(fullComplete)
        let completeAfterFull = await engine.testIsZoneComplete(for: .own)
        XCTAssertTrue(completeAfterFull)
        let initialAfterFull = await engine.testStatus(for: .own)?.isInitialFetch
        XCTAssertEqual(initialAfterFull, false)
        let fetchedAfterFull = await engine.testCanTakeDirectReadToken(for: .own)
        XCTAssertTrue(fetchedAfterFull, "complete listing must promote fetchedSinceStart")
        XCTAssertFalse(coordinator.waitedForWholeZone, "complete listing must clear waitedForWholeZone")
        XCTAssertEqual(publishedWithFormats.withLock { $0.last }, false, "clearing isInitialFetch must publish when slot.formats is present too")
        XCTAssertEqual(settledCount.withLock { $0 }, 1, "unified fetchFinished must fire exactly once")
        let reconcileAfterFull = await engine.reconcile(sharingScope: nil)
        XCTAssertTrue(reconcileAfterFull.allowStrayPreviewCleanup)
    }

    @MainActor
    func testCompleteDirectReadTokenListingOrdersZoneCompleteBeforeFetchFinishedAndSuppressesOnNeedsUpdate() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x69, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)

        // Part A: Multi-slot private engine where .own sees format-2 while .partnerShared stays format-1.
        // Even with didApplyChanges == true, needsUpdate must suppress fetchFinished and keep isInitialFetch true.
        let multiEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .shared,
                    zoneID: sharedZoneID,
                    stateFolder: folder.appending(path: "multi-fmt2-shared", directoryHint: .isDirectory)
                ),
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "multi-fmt2-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "multi-fmt2-previews", directoryHint: .isDirectory)),
            deviceID: "dev-multi-fmt2"
        )
        let multiSettled = OSAllocatedUnfairLock(initialState: 0)
        await multiEngine.setFetchSettledHandler { multiSettled.withLock { $0 += 1 } }
        var futureRecord = SyncRecord(type: .trip, id: "t-multi-future")
        futureRecord["name"] = .string("Multi Future")
        futureRecord["updatedAt"] = .date(t0)
        futureRecord[SyncSchema.idField] = .string("t-multi-future")
        futureRecord[SyncSchema.formatField] = .int(SyncFormat.current + 1)
        let futureCK = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: futureRecord,
                space: .own,
                recordName: OwnZoneRecordName.make(type: .trip, wireID: "t-multi-future", key: key),
                zoneID: ownZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
        await multiEngine.testApplyFetched(modifications: [futureCK], finishFetch: false)
        let multiComplete = await multiEngine.testCompleteDirectReadTokenListing(
            for: .own,
            missing: 0,
            libraryMissing: 0,
            drainedAllPages: true,
            didApplyChanges: true
        )
        XCTAssertFalse(multiComplete, "needsUpdate must block saving the direct-read token")
        let ownStatus = await multiEngine.status(for: .own)
        XCTAssertTrue(ownStatus.needsUpdate)
        XCTAssertTrue(ownStatus.isInitialFetch)
        XCTAssertEqual(multiSettled.withLock { $0 }, 0, "didApplyChanges must not invoke fetchFinished when needsUpdate is true")

        // Part B: Ordering — zoneIsComplete is ALREADY true when onFetchSettled fires on didApplyChanges == true,
        // and when slot.formats == nil, clearing isInitialFetch still publishes updated status.
        let noFormatsEngine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "nofmt-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "nofmt-previews", directoryHint: .isDirectory)),
            deviceID: nil
        )
        let maybeNoFmtCoord = await noFormatsEngine.testCoordinator(for: .own)
        let noFmtCoord = try XCTUnwrap(maybeNoFmtCoord)
        noFmtCoord.zoneIsComplete = false
        let observedZoneCompleteAtSettle = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let settledTotal = OSAllocatedUnfairLock(initialState: 0)
        let publishedInitialFlags = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        await noFormatsEngine.setSpaceStatusHandler { space, status in
            if space == .own { publishedInitialFlags.withLock { $0.append(status.isInitialFetch) } }
        }
        await noFormatsEngine.setFetchSettledHandler {
            settledTotal.withLock { $0 += 1 }
            observedZoneCompleteAtSettle.withLock { $0 = noFmtCoord.zoneIsComplete }
        }
        await noFormatsEngine.testCompleteDirectReadTokenListing(
            for: .own,
            missing: 0,
            libraryMissing: 0,
            drainedAllPages: true,
            didApplyChanges: true
        )
        XCTAssertEqual(settledTotal.withLock { $0 }, 1, "fetchFinished must run once on complete listing with changes")
        XCTAssertEqual(observedZoneCompleteAtSettle.withLock { $0 }, true, "zoneIsComplete must be updated before fetchFinished / onFetchSettled fires")
        XCTAssertEqual(publishedInitialFlags.withLock { $0.last }, false, "clearing isInitialFetch must publish even when slot.formats is nil")
    }

    @MainActor
    func testDirectReadTokenListingSettlesDroppedRecordsWhileLibraryOwesSave() async throws {
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let sharedTripWireType = try XCTUnwrap(SyncWireNames.recordTypeName(.trip, in: .shared))

        func makeTripCK(id: String, name: String, space: SyncSpace, zoneID: CKRecordZone.ID, key: Data?) throws -> CKRecord {
            var trip = SyncRecord(type: .trip, id: id)
            trip["name"] = .string(name)
            trip["updatedAt"] = .date(t0)
            trip[SyncSchema.idField] = .string(id)
            trip[SyncSchema.formatField] = .int(1)
            let recordName = if let key {
                OwnZoneRecordName.make(type: .trip, wireID: id, key: key)
            } else {
                SyncRecordName.make(type: .trip, id: id)
            }
            return try XCTUnwrap(
                CloudKitRecordCoding.ckRecord(
                    from: trip,
                    space: space,
                    recordName: recordName,
                    zoneID: zoneID,
                    systemFields: nil,
                    assetFile: { _ in nil }
                )
            )
        }

        // Part A: store.save() fails during applyFetched (context.hasChanges == true, libraryOwesASave == true).
        // Dropped cross-zone records must still be settled into heldBackKeys without retrying saveLocal(),
        // so the subsequent reconcile() never resurrects the dropped record as a pending save.
        do {
            let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
            containers.append(modelContainer)
            let key = Data(repeating: 0x6A, count: 32)
            let sharedFolder = folder.appending(path: "r3-savefail-shared", directoryHint: .isDirectory)
            let ownFolder = folder.appending(path: "r3-savefail-own", directoryHint: .isDirectory)
            let previewsFolder = folder.appending(path: "r3-savefail-previews", directoryHint: .isDirectory)

            // Seed trip t-drop-b in both .shared and .own bases so otherZonesHold is true.
            let seedEngine = try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [
                    CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: sharedFolder),
                    CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: ownFolder, recordNameKey: key)
                ],
                accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
                previews: SharedPreviewFiles(folder: previewsFolder),
                deviceID: "dev-r3-savefail"
            )
            let sharedSeedCK = try makeTripCK(id: "t-drop-b", name: "Held Trip", space: .shared, zoneID: sharedZoneID, key: nil)
            let ownSeedCK = try makeTripCK(id: "t-drop-b", name: "Held Trip", space: .own, zoneID: ownZoneID, key: key)
            await seedEngine.testApplyFetched(modifications: [sharedSeedCK, ownSeedCK], finishFetch: true)

            // Fresh engine with pre-seeded bases on disk and fetchedSinceStart == false.
            let engine = try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [
                    CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: sharedFolder),
                    CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: ownFolder, recordNameKey: key)
                ],
                accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
                previews: SharedPreviewFiles(folder: previewsFolder),
                deviceID: "dev-r3-savefail"
            )
            let maybeSharedCoord = await engine.testCoordinator(for: .shared)
            let sharedCoord = try XCTUnwrap(maybeSharedCoord)
            let settledCount = OSAllocatedUnfairLock(initialState: 0)
            await engine.setFetchSettledHandler { settledCount.withLock { $0 += 1 } }

            let saveErrorCalls = OSAllocatedUnfairLock(initialState: 0)
            await engine.testSetInjectSaveError {
                saveErrorCalls.withLock { $0 += 1 }
                return NSError(domain: "TestSave", code: 2)
            }
            let modCK = try makeTripCK(id: "t-other-mod", name: "Dirty Mod", space: .shared, zoneID: sharedZoneID, key: nil)
            let dropID = CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t-drop-b"), zoneID: sharedZoneID)
            await engine.testApplyFetched(
                modifications: [modCK],
                deletions: [(id: dropID, type: sharedTripWireType)],
                finishFetch: false
            )
            let callsAfterApply = saveErrorCalls.withLock { $0 }
            XCTAssertEqual(callsAfterApply, 1)

            let completeRet = await engine.testCompleteDirectReadTokenListing(
                for: .shared,
                missing: 0,
                libraryMissing: 0,
                drainedAllPages: true,
                didApplyChanges: true
            )
            let dropKey = SyncRecordKey(.trip, "t-drop-b")
            XCTAssertFalse(completeRet, "libraryOwesASave must block token save")
            XCTAssertEqual(saveErrorCalls.withLock { $0 }, callsAfterApply, "must not re-invoke saveLocal() while libraryOwesASave is true")
            XCTAssertEqual(settledCount.withLock { $0 }, 0, "must not fire onFetchSettled while libraryOwesASave is true")
            let fetchedAfter = await engine.testCanTakeDirectReadToken(for: .shared)
            XCTAssertFalse(fetchedAfter, "must not flip fetchedSinceStart while libraryOwesASave is true")
            XCTAssertTrue(sharedCoord.heldBackKeys.contains(dropKey), "dropped cross-zone record must be settled into heldBackKeys even while libraryOwesASave is true")

            await engine.testSetInjectSaveError(nil)
            _ = await engine.reconcile(sharingScope: .wholeLibrary)
            XCTAssertFalse(
                sharedCoord.pending.keys(for: .save).contains(dropKey),
                "reconcile must never resurrect a dropped cross-zone record as a pending save"
            )
            let reloaded = try SyncStateStore(folder: sharedFolder)
            XCTAssertTrue(reloaded.loadHeldBackKeys().contains(dropKey), "heldBackKeys must be persisted to disk")
            XCTAssertFalse(reloaded.loadPending().keys(for: .save).contains(dropKey), "pending.json must not contain a resurrected save")
        }

        // Part B: assetWriteFailedInBatch == true (store.save() SUCCEEDED so !context.hasChanges,
        // while libraryOwesASave == true). Settlement must flush heldBackKeys to disk immediately so
        // an app relaunch before reconcile() cannot resurrect the dropped record.
        do {
            let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
            containers.append(modelContainer)
            let key = Data(repeating: 0x6B, count: 32)
            let sharedFolder = folder.appending(path: "r3-assetfail-shared", directoryHint: .isDirectory)
            let ownFolder = folder.appending(path: "r3-assetfail-own", directoryHint: .isDirectory)
            let okPreviewsFolder = folder.appending(path: "r3-assetfail-ok-previews", directoryHint: .isDirectory)

            let seedEngine = try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [
                    CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: sharedFolder),
                    CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: ownFolder, recordNameKey: key)
                ],
                accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
                previews: SharedPreviewFiles(folder: okPreviewsFolder),
                deviceID: "dev-r3-assetfail"
            )
            let sharedSeedCK = try makeTripCK(id: "t-drop-asset", name: "Asset Held Trip", space: .shared, zoneID: sharedZoneID, key: nil)
            let ownSeedCK = try makeTripCK(id: "t-drop-asset", name: "Asset Held Trip", space: .own, zoneID: ownZoneID, key: key)
            await seedEngine.testApplyFetched(modifications: [sharedSeedCK, ownSeedCK], finishFetch: true)

            // Regular file where previews folder should be so SharedPreviewFiles.write(...) throws (assetWriteFailedInBatch = true).
            let blockedPreviewsFile = folder.appending(path: "r3-blocked-previews-file")
            try Data("blocked".utf8).write(to: blockedPreviewsFile)
            let assetPayloadFile = folder.appending(path: "r3-preview-payload.jpg")
            try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: assetPayloadFile)

            let engine = try CloudSyncEngine.makeForTesting(
                container: modelContainer,
                scope: .privateDatabase,
                zones: [
                    CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: sharedFolder),
                    CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: ownFolder, recordNameKey: key)
                ],
                accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
                previews: SharedPreviewFiles(folder: blockedPreviewsFile),
                deviceID: "dev-r3-assetfail"
            )
            let maybeSharedCoord = await engine.testCoordinator(for: .shared)
            let sharedCoord = try XCTUnwrap(maybeSharedCoord)

            let previewID = SharedPreview.recordID(mediaID: "m-asset-fail")
            let previewRecord = CKRecord(
                recordType: SyncRecordType.previewAsset.rawValue,
                recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .previewAsset, id: previewID), zoneID: sharedZoneID)
            )
            previewRecord[SyncSchema.idField] = previewID as NSString
            previewRecord[SyncSchema.formatField] = 1 as NSNumber
            previewRecord["mediaID"] = "m-asset-fail" as NSString
            previewRecord["updatedAt"] = t0 as NSDate
            previewRecord["preview"] = CKAsset(fileURL: assetPayloadFile)

            let dropID = CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: "t-drop-asset"), zoneID: sharedZoneID)
            await engine.testApplyFetched(
                modifications: [previewRecord],
                deletions: [(id: dropID, type: sharedTripWireType)],
                finishFetch: false
            )
            let completeRet = await engine.testCompleteDirectReadTokenListing(
                for: .shared,
                missing: 0,
                libraryMissing: 0,
                drainedAllPages: true,
                didApplyChanges: true
            )
            let assetDropKey = SyncRecordKey(.trip, "t-drop-asset")
            XCTAssertFalse(completeRet, "assetWriteFailedInBatch (libraryOwesASave) must block token save")
            XCTAssertTrue(sharedCoord.heldBackKeys.contains(assetDropKey), "dropped record must be settled into heldBackKeys")

            // Verify persistence BEFORE reconcile() so an immediate relaunch cannot resurrect the dropped record.
            let reloaded = try SyncStateStore(folder: sharedFolder)
            XCTAssertNil(reloaded.baseEntry(for: assetDropKey), "removeBase was flushed by applyFetched's saveLocal()")
            XCTAssertTrue(
                reloaded.loadHeldBackKeys().contains(assetDropKey),
                "heldBackKeys must be flushed to disk immediately when !context.hasChanges after assetWriteFailedInBatch"
            )
        }
    }

    /// On the partner's Mac the two zones have an engine each: the shared
    /// one hears of a record the own zone dropped as soon as it is dropped.
    @MainActor
    func testTheSharedEngineHearsWhatTheOwnZoneDropped() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let key = Data(repeating: 0x6D, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_synthetic-owner")
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-partner", partnerAccountID: "_synthetic-owner")
        let previews = SharedPreviewFiles(folder: folder.appending(path: "drops-previews", directoryHint: .isDirectory))
        let shared = try CloudSyncEngine.makeForTesting(
            container: modelContainer, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: sharedZoneID,
                          stateFolder: folder.appending(path: "drops-shared", directoryHint: .isDirectory), isPartner: true)],
            accounts: accounts, previews: previews)
        let own = try CloudSyncEngine.makeForTesting(
            container: modelContainer, scope: .privateDatabase,
            zones: [.init(space: .own, zoneID: ownZoneID,
                          stateFolder: folder.appending(path: "drops-own", directoryHint: .isDirectory), recordNameKey: key)],
            accounts: accounts, previews: previews)
        let membership = OSAllocatedUnfairLock<[SyncSpace: Set<SyncRecordKey>]>(initialState: [:])
        let drops = OSAllocatedUnfairLock<Set<SyncRecordKey>>(initialState: [])
        for engine in [shared, own] {
            await engine.setZoneMembershipHandler { space, keys in membership.withLock { $0[space] = keys } }
            await engine.setExternalZoneHold { space, key in
                membership.withLock { map in map.contains { $0.key != space && $0.value.contains(key) } }
            }
            await engine.setOwnZoneDrops(drops)
        }

        let trip = SyncRecordKey(.trip, "t-dropped")
        func seed(space: SyncSpace, zoneID: CKRecordZone.ID, name: String) throws -> CKRecord {
            var record = SyncRecord(type: .trip, id: trip.id)
            record["name"] = .string("Dropped Trip")
            record["updatedAt"] = .date(t0)
            record[SyncSchema.idField] = .string(trip.id)
            record[SyncSchema.formatField] = .int(1)
            return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: record, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }))
        }
        let ownName = OwnZoneRecordName.make(type: .trip, wireID: trip.id, key: key)
        let ownSeed = try seed(space: .own, zoneID: ownZoneID, name: ownName)
        let sharedSeed = try seed(space: .shared, zoneID: sharedZoneID, name: SyncRecordName.make(type: .trip, id: trip.id))
        await own.testApplyFetched(modifications: [ownSeed])
        await shared.testApplyFetched(modifications: [sharedSeed])
        let maybeShared = await shared.testCoordinator(for: .shared)
        let sharedCoordinator = try XCTUnwrap(maybeShared)
        XCTAssertEqual(sharedCoordinator.ownZoneDropped?(trip), false)

        let ownType = try XCTUnwrap(SyncWireNames.recordTypeName(.trip, in: .own))
        await own.testApplyFetched(modifications: [], deletions: [(id: ownSeed.recordID, type: ownType)], finishFetch: false)
        XCTAssertEqual(drops.withLock { $0 }, [trip])
        XCTAssertEqual(sharedCoordinator.ownZoneDropped?(trip), true)

        // Known from the start when the app opens again.
        let reopened = OSAllocatedUnfairLock<Set<SyncRecordKey>>(initialState: [])
        await own.setOwnZoneDrops(reopened)
        XCTAssertEqual(reopened.withLock { $0 }, [trip])
        await shared.stop()
        await own.stop()
    }

    @MainActor
    func testCompleteDirectReadTokenListingClearsWaitedForWholeZoneOnZeroChangeCompleteListing() async throws {
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)

        let key = Data(repeating: 0x6C, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: folder.appending(path: "r3-waited-own", directoryHint: .isDirectory),
                    recordNameKey: key
                )
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: nil),
            previews: SharedPreviewFiles(folder: folder.appending(path: "r3-waited-previews", directoryHint: .isDirectory)),
            deviceID: "dev-r3-waited"
        )
        let maybeCoord = await engine.testCoordinator(for: .own)
        let coordinator = try XCTUnwrap(maybeCoord)
        let settledCount = OSAllocatedUnfairLock(initialState: 0)
        await engine.setFetchSettledHandler { settledCount.withLock { $0 += 1 } }

        // First complete listing sets fetchedSinceStart = true and fires onFetchSettled once.
        let firstComplete = await engine.testCompleteDirectReadTokenListing(
            for: .own,
            missing: 0,
            libraryMissing: 0,
            drainedAllPages: true,
            didApplyChanges: false
        )
        XCTAssertTrue(firstComplete)
        XCTAssertEqual(settledCount.withLock { $0 }, 1)

        // Simulate a subsequent fetch drop or restore wait where fetchedSinceStart is already true.
        coordinator.zoneIsComplete = false
        coordinator.waitedForWholeZone = true

        // Clean 0-change complete listing must clear waitedForWholeZone and notify onFetchSettled.
        let secondComplete = await engine.testCompleteDirectReadTokenListing(
            for: .own,
            missing: 0,
            libraryMissing: 0,
            drainedAllPages: true,
            didApplyChanges: false
        )
        XCTAssertTrue(secondComplete)
        let zoneComplete = await engine.testIsZoneComplete(for: .own)
        XCTAssertTrue(zoneComplete)
        XCTAssertFalse(coordinator.waitedForWholeZone, "clean 0-change complete listing must clear waitedForWholeZone")
        XCTAssertEqual(settledCount.withLock { $0 }, 2, "clearing waitedForWholeZone must fire onFetchSettled")
    }

    @MainActor
    func testFailedArrivalKeysAreScopedToSlotAndClearedOnForgetRemovalAndSignOut() async throws {
        guard folder.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path + "/") else {
            throw XCTSkip("synthetic test data must live below the temporary directory")
        }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let shared = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let sharedFolder = folder.appending(path: "shared")
        let key = SyncRecordKey(.dailyMoment, "same-id")
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: shared, stateFolder: sharedFolder)],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
            dailyCirclesEnabled: { true }
        )
        await engine.testSeedFailedArrival(key, zoneID: shared)
        for id in ["reset", "remove", "signout"] {
            let zone = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: CKCurrentUserDefaultName)
            let directory = folder.appending(path: id)
            let registered = try await engine.registerCircleSlot(.init(kind: .circle(id: id), zoneID: zone, stateFolder: directory))
            XCTAssertTrue(registered)
            await engine.testSeedFailedArrival(key, zoneID: zone)
            let pending = await engine.testHasFailedArrival(key, zoneID: zone)
            XCTAssertTrue(pending)
            switch id {
            case "reset": try await engine.forget(zoneID: zone)
            case "remove":
                let removed = try await engine.unregisterCircleSlot(zoneID: zone)
                XCTAssertTrue(removed)
            default: try await engine.stopForAccountChange()
            }
            let circlePending = await engine.testHasFailedArrival(key, zoneID: zone)
            let sharedPending = await engine.testHasFailedArrival(key, zoneID: shared)
            XCTAssertFalse(circlePending)
            XCTAssertEqual(sharedPending, id != "signout")
        }
    }

    @MainActor
    func testManualSyncVerifiesOwnerExitBeforeEmptyPageRenewsCooldown() async throws {
        try await checkOwnerExitAfterEmptyPage(recentRead: false)
    }

    @MainActor
    func testManualSyncVerifiesOwnerExitAtFirstOpenGateAfterRecentRead() async throws {
        try await checkOwnerExitAfterEmptyPage(recentRead: true)
    }

    @MainActor
    func testAutomaticSendRetryVerifiesHeldOwnerExitOnce() async throws {
        let (engine, fake, coordinator, key, record) = try await makeUnresolvedExit()
        for _ in 0..<12 { _ = await engine.nextRecordZoneChangeBatch(scope: .all) }
        let state = await engine.testOwnerExitRetryState()
        XCTAssertTrue(state.scheduled)
        XCTAssertEqual(fake.recordLookupCount, 0)
        await engine.testRunOwnerExitRetryNow()
        XCTAssertEqual(fake.recordLookupCount, 1)
        XCTAssertEqual(coordinator.unresolvedExitReads().count, 0)
        XCTAssertTrue(coordinator.pending.keys(for: .delete).contains(key))
        XCTAssertEqual(fake.records(in: record.recordID.zoneID).count, 1)
        await engine.stop()
    }

    @MainActor
    func testDirectZoneReadSchedulesOwnerExitRetry() async throws {
        let (engine, fake, coordinator, _, _) = try await makeUnresolvedExit()
        await engine.testConfigureDirectRead { _, _ in nil }
        let before = await engine.testOwnerExitRetryState()
        XCTAssertFalse(before.scheduled)
        await engine.readZoneDirectly()
        let after = await engine.testOwnerExitRetryState()
        XCTAssertTrue(after.scheduled)
        XCTAssertEqual(fake.recordLookupCount, 0)
        XCTAssertEqual(coordinator.unresolvedExitReads().count, 1)
        await engine.stop()
    }

    @MainActor
    func testAutomaticSendRetrySettlesExitWhenServerRecordIsGone() async throws {
        let (engine, fake, coordinator, _, record) = try await makeUnresolvedExit()
        fake.removeSeededRecord(record.recordID)
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        XCTAssertEqual(fake.recordLookupCount, 1)
        XCTAssertTrue(coordinator.unresolvedExitReads().isEmpty)
        XCTAssertTrue(coordinator.pending.keys(for: .delete).isEmpty)
        await engine.stop()
    }

    /// Changed on another device before it was read: the library on disk has
    /// the new words before the zone's copy is queued to leave.
    @MainActor
    func testExitReadSavesAChangeFromElsewhereBeforeRemovingIt() async throws {
        let (engine, fake, coordinator, key, record) = try await makeUnresolvedExit()
        let container = try XCTUnwrap(containers.last)
        let photo = MediaItem(id: "exit-photo-0", captureDate: t0, width: 100, height: 100, title: "", updatedAt: t0)
        container.mainContext.insert(photo)
        try container.mainContext.save()
        record["text"] = "other device" as NSString
        fake.seedRecord(record)
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        let reader = ModelContext(container)
        XCTAssertEqual(try reader.fetch(FetchDescriptor<Memory>()).map(\.text), ["other device"])
        XCTAssertEqual(try reader.fetch(FetchDescriptor<MemoryRevision>()).map(\.text), ["shared exit"])
        XCTAssertTrue(coordinator.unresolvedExitReads().isEmpty)
        XCTAssertTrue(coordinator.pending.keys(for: .delete).contains(key))
        XCTAssertEqual(fake.records(in: record.recordID.zoneID).count, 1)
        await engine.stop()
    }

    /// Queued to leave, then changed elsewhere: the removal waits until the
    /// library on disk has the change.
    @MainActor
    func testALateChangeIsSavedBeforeItsQueuedRemovalGoesOut() async throws {
        let (engine, _, coordinator, key, record) = try await makeUnresolvedExit()
        let container = try XCTUnwrap(containers.last)
        container.mainContext.insert(MediaItem(id: "exit-photo-0", captureDate: t0, width: 100, height: 100, title: "", updatedAt: t0))
        try container.mainContext.save()
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        XCTAssertTrue(coordinator.pending.keys(for: .delete).contains(key))
        // Shared again and answered, then out again: an ordinary removal,
        // not the exit of a first save nobody answered.
        coordinator.updateSharedKeys([key], wholeLibrary: true)
        coordinator.updateSharedKeys([])
        XCTAssertTrue(coordinator.pending.keys(for: .delete).contains(key))
        await engine.testSetInjectSaveError { NSError(domain: "TestSave", code: 1) }
        record["text"] = "other device" as NSString
        await engine.testApplyFetched(modifications: [record])
        await engine.testConfirmRemovals()
        XCTAssertTrue(coordinator.outgoingBatch(markInFlight: false).isEmpty)
        await engine.testSetInjectSaveError(nil)
        await engine.saveLocal()
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<Memory>()).map(\.text), ["other device"])
        XCTAssertEqual(coordinator.outgoingBatch(markInFlight: false).map(\.change.key), [key])
        await engine.stop()
    }

    /// Taken out of the share before its first save was answered; changed
    /// elsewhere, and never fetched here.
    @MainActor
    func testARemovalIsReadAndMergedBeforeItGoesOut() async throws {
        let (engine, fake, coordinator, key, record) = try await makeUnresolvedExit()
        let container = try XCTUnwrap(containers.last)
        container.mainContext.insert(MediaItem(id: "exit-photo-0", captureDate: t0, width: 100, height: 100, title: "", updatedAt: t0))
        try container.mainContext.save()
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        XCTAssertTrue(coordinator.pending.keys(for: .delete).contains(key))
        _ = await engine.nextRecordZoneChangeBatch(scope: .all)
        XCTAssertTrue(coordinator.removalsWaitForReads, "handed out once, read again before the next try")
        record["text"] = "other device" as NSString
        fake.seedRecord(record)
        XCTAssertTrue(coordinator.outgoingBatch(markInFlight: false).isEmpty)
        await engine.testEndOwnerExitUpload(record.recordID.recordName)
        fake.nextRecordError.withLock { $0 = CKError(.networkUnavailable) }
        await engine.testRunOwnerExitRetryNow()
        let offline = await engine.testOwnerExitRetryState()
        XCTAssertTrue(offline.scheduled, "offline goes on trying while a removal waits")
        await engine.testRunOwnerExitRetryNow()
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<Memory>()).map(\.text), ["other device"])
        XCTAssertEqual(coordinator.outgoingBatch(markInFlight: false).map(\.change.key), [key])
        await engine.stop()
    }

    @MainActor
    func testOwnerExitRateLimitHonorsRetryAfterWithoutImmediateRetry() async throws {
        let (engine, fake, coordinator, _, _) = try await makeUnresolvedExit()
        fake.nextRecordError.withLock { $0 = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]) }
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        let state = await engine.testOwnerExitRetryState()
        XCTAssertEqual(fake.recordLookupCount, 1)
        XCTAssertFalse(coordinator.unresolvedExitReads().isEmpty)
        XCTAssertGreaterThanOrEqual(state.delay, 119.9)
        XCTAssertTrue(state.scheduled)
        await engine.stop()
    }

    @MainActor
    func testOwnerExitRetryBurstCoalescesAutomaticSendWakeups() async throws {
        let (engine, fake, coordinator, _, _) = try await makeUnresolvedExit()
        for _ in 0..<100 { _ = await engine.nextRecordZoneChangeBatch(scope: .all) }
        let state = await engine.testOwnerExitRetryState()
        XCTAssertTrue(state.scheduled)
        XCTAssertEqual(fake.recordLookupCount, 0)
        XCTAssertEqual(coordinator.unresolvedExitReads().count, 1)
        await engine.stop()
    }

    @MainActor
    func testOwnerExitRetrySurvivesRestartBeforeGateOpens() async throws {
        let (engine, fake, coordinator, _, record) = try await makeUnresolvedExit()
        await engine.stop()
        XCTAssertEqual(coordinator.unresolvedExitReads().count, 1)
        await engine.start()
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        XCTAssertEqual(fake.recordLookupCount, 1)
        XCTAssertTrue(coordinator.unresolvedExitReads().isEmpty)
        await engine.stop()
    }

    @MainActor
    func testPartnerAndPhonePushOnlyEnginesDoNotScheduleOwnerExitRetry() async throws {
        let partner = try CloudSyncEngine.makeForTesting(
            container: try MomentsPersistence.makeContainer(inMemory: true), scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: CKRecordZone.ID(zoneName: "shared-partner", ownerName: "_synthetic-owner"),
                          stateFolder: folder.appending(path: "partner-state"), isPartner: true)],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-partner", partnerAccountID: "_synthetic-owner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "partner-previews")))
        let partnerScheduled = await partner.testScheduleOwnerExitRetry()
        XCTAssertFalse(partnerScheduled)
        await partner.stop()
        let phone = try CloudSyncEngine.makeForTesting(
            container: try MomentsPersistence.makeContainer(inMemory: true), scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: CKRecordZone.ID(zoneName: "shared-phone", ownerName: CKCurrentUserDefaultName),
                          stateFolder: folder.appending(path: "phone-state"), phonePushOnly: true)],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "phone-previews")))
        let phoneScheduled = await phone.testScheduleOwnerExitRetry()
        XCTAssertFalse(phoneScheduled)
        await phone.stop()
    }

    /// Who reads before a removal: whoever can take something out of the
    /// share by scope, so not the partner's phone, and no other zone.
    func testWhoReadsBeforeRemoving() {
        XCTAssertTrue(CloudSyncEngine.readsRemovals(.partnerShared, .privateDatabase, isPhone: false))
        XCTAssertTrue(CloudSyncEngine.readsRemovals(.partnerShared, .privateDatabase, isPhone: true))
        XCTAssertTrue(CloudSyncEngine.readsRemovals(.partnerShared, .sharedDatabase, isPhone: false))
        XCTAssertFalse(CloudSyncEngine.readsRemovals(.partnerShared, .sharedDatabase, isPhone: true))
        XCTAssertFalse(CloudSyncEngine.readsRemovals(.own, .privateDatabase, isPhone: false))
    }

    @MainActor
    func testOwnerExitNonRateFailuresBackOffAndCapAtFifteenMinutes() async throws {
        let (engine, fake, coordinator, _, _) = try await makeUnresolvedExit()
        var delays: [TimeInterval] = []
        for _ in 0..<8 {
            fake.nextRecordError.withLock { $0 = CKError(.internalError) }
            let scheduled = await engine.testScheduleOwnerExitRetry()
            XCTAssertTrue(scheduled)
            await engine.testRunOwnerExitRetryNow()
            delays.append((await engine.testOwnerExitRetryState()).delay)
        }
        XCTAssertEqual(fake.recordLookupCount, 8)
        XCTAssertEqual(coordinator.unresolvedExitReads().count, 1)
        XCTAssertEqual(delays, [30, 60, 120, 240, 480, 900, 900, 900])
        await engine.stop()
    }

    @MainActor
    func testMissingAndUnreadableExitResultsBackOffUntilVerified() async throws {
        let (engine, fake, coordinator, key, record) = try await makeUnresolvedExit()
        _ = await engine.nextRecordZoneChangeBatch(scope: .all)
        let initial = await engine.testOwnerExitRetryState()
        XCTAssertEqual(initial.delay, 15)
        fake.seedRecord(CKRecord(recordType: record.recordType, recordID: record.recordID))
        for (index, delay) in [30.0, 60, 120, 240, 480, 900, 900].enumerated() {
            fake.omitPointReads(index.isMultiple(of: 2))
            await engine.testRunOwnerExitRetryNow()
            let state = await engine.testOwnerExitRetryState()
            XCTAssertTrue(state.scheduled)
            XCTAssertEqual(state.delay, delay)
            XCTAssertEqual(coordinator.unresolvedExitReads().map(\.key), [key])
            XCTAssertTrue(coordinator.pending.keys(for: .delete).isEmpty)
        }
        fake.omitPointReads(false)
        fake.seedRecord(record)
        await engine.testRunOwnerExitRetryNow()
        let settled = await engine.testOwnerExitRetryState()
        XCTAssertFalse(settled.scheduled)
        XCTAssertEqual(settled.failures, 0)
        XCTAssertTrue(coordinator.pending.keys(for: .delete).contains(key))
        await engine.stop()
    }

    @MainActor
    func testOwnerExitNetworkAndAccountFailuresStopRetrying() async throws {
        let (engine, fake, coordinator, _, _) = try await makeUnresolvedExit()
        for code in [CKError.Code.networkUnavailable, .notAuthenticated] {
            fake.nextRecordError.withLock { $0 = CKError(code) }
            _ = await engine.nextRecordZoneChangeBatch(scope: .all)
            await engine.testRunOwnerExitRetryNow()
            let state = await engine.testOwnerExitRetryState()
            XCTAssertFalse(state.scheduled)
            XCTAssertEqual(coordinator.unresolvedExitReads().count, 1)
        }
        await engine.stop()
    }

    @MainActor
    func testFetchOverLaterExitBatchKeepsRetryTimer() async throws {
        let (engine, fake, coordinator, _, _) = try await makeUnresolvedExit(count: 150)
        fake.nextRecordError.withLock { $0 = CKError(.internalError) }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        fake.pointReadHook.withLock {
            $0 = {
                if reads.withLock({ $0 += 1; return $0 }) == 2 { await engine.testSetEngineFetching(true) }
            }
        }
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        let state = await engine.testOwnerExitRetryState()
        XCTAssertTrue(state.scheduled)
        XCTAssertEqual(fake.recordLookupCount, 150)
        let unresolved = Set(coordinator.unresolvedExitReads().map(\.key))
        XCTAssertEqual(unresolved.count, 51)
        let deletes = coordinator.pending.keys(for: .delete)
        XCTAssertEqual(deletes.count, 99)
        XCTAssertTrue(unresolved.isDisjoint(with: deletes))
        await engine.stop()
    }

    @MainActor
    func testFetchOverOnlyExitBatchKeepsRetryTimer() async throws {
        let (engine, fake, coordinator, key, _) = try await makeUnresolvedExit()
        fake.pointReadHook.withLock { $0 = { await engine.testSetEngineFetching(true) } }
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        let state = await engine.testOwnerExitRetryState()
        XCTAssertTrue(state.scheduled)
        XCTAssertEqual(coordinator.unresolvedExitReads().map(\.key), [key])
        XCTAssertTrue(coordinator.pending.keys(for: .delete).isEmpty)
        await engine.stop()
    }

    @MainActor
    func testEngineStopDuringExitReadLeavesNoRetryTimer() async throws {
        let (engine, fake, coordinator, key, _) = try await makeUnresolvedExit()
        fake.pointReadHook.withLock { $0 = { await engine.stop() } }
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        var state = await engine.testOwnerExitRetryState()
        XCTAssertFalse(state.scheduled)
        // A timer from the stopped engine does nothing either.
        await engine.testRunOwnerExitRetryNow()
        state = await engine.testOwnerExitRetryState()
        XCTAssertFalse(state.scheduled)
        XCTAssertEqual(fake.recordLookupCount, 1)
        XCTAssertEqual(coordinator.unresolvedExitReads().map(\.key), [key])
        XCTAssertTrue(coordinator.pending.keys(for: .delete).isEmpty)
    }

    @MainActor
    func testExitTimerFiringDuringFetchIsRescheduled() async throws {
        let (engine, fake, coordinator, key, _) = try await makeUnresolvedExit()
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testSetEngineFetching(true)
        await engine.testRunOwnerExitRetryNow()
        var state = await engine.testOwnerExitRetryState()
        XCTAssertTrue(state.scheduled)
        XCTAssertEqual(fake.recordLookupCount, 0)
        XCTAssertTrue(coordinator.pending.keys(for: .delete).isEmpty)
        await engine.testSetEngineFetching(false)
        await engine.testRunOwnerExitRetryNow()
        state = await engine.testOwnerExitRetryState()
        XCTAssertFalse(state.scheduled)
        XCTAssertTrue(coordinator.pending.keys(for: .delete).contains(key))
        await engine.stop()
    }

    @MainActor
    func testRejectedExitDoesNotDelayFirstReadOfFinishedUpload() async throws {
        let (engine, fake, coordinator, rejected, _) = try await makeUnresolvedExit()
        let context = try XCTUnwrap(containers.last).mainContext
        let memory = Memory(id: UUID().uuidString, text: "in flight", authorAccountID: MomentsAccount.localID,
                            createdAt: t0, updatedAt: t0, mediaID: "uploading-photo")
        context.insert(memory)
        try context.save()
        let uploading = SyncRecordKey(.memory, memory.id)
        coordinator.updateSharedKeys([uploading], wholeLibrary: true)
        let built = await engine.testEncodeNextBatch(for: .shared)
        let name = try XCTUnwrap(built.saves.first).recordID.recordName
        coordinator.updateSharedKeys([])
        try coordinator.flush(force: true)
        XCTAssertEqual(Set(coordinator.unresolvedExitReads().map(\.key)), [rejected, uploading])

        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        for _ in 0..<4 {
            fake.nextRecordError.withLock { $0 = CKError(.internalError) }
            await engine.testRunOwnerExitRetryNow()
        }
        var state = await engine.testOwnerExitRetryState()
        XCTAssertEqual(state.delay, 240)
        await engine.testEndOwnerExitUpload(name)
        _ = await engine.nextRecordZoneChangeBatch(scope: .all)
        state = await engine.testOwnerExitRetryState()
        XCTAssertTrue(state.scheduled)
        XCTAssertEqual(state.delay, 15)
        XCTAssertTrue(coordinator.pending.keys(for: .delete).isEmpty)
        await engine.stop()
    }

    @MainActor
    func testThrownNetworkFailureStopsExitRetrying() async throws {
        let (engine, fake, coordinator, key, _) = try await makeUnresolvedExit()
        fake.pointReadHook.withLock { $0 = { throw CKError(.networkUnavailable) } }
        let scheduled = await engine.testScheduleOwnerExitRetry()
        XCTAssertTrue(scheduled)
        await engine.testRunOwnerExitRetryNow()
        let state = await engine.testOwnerExitRetryState()
        XCTAssertFalse(state.scheduled)
        XCTAssertEqual(coordinator.unresolvedExitReads().map(\.key), [key])
        XCTAssertTrue(coordinator.pending.keys(for: .delete).isEmpty)
        await engine.stop()
    }

    @MainActor
    private func checkOwnerExitAfterEmptyPage(recentRead: Bool) async throws {
        let (engine, zone) = try await makeArrivalEngine()
        let container = try XCTUnwrap(containers.last)
        let context = container.mainContext
        let memory = Memory(id: "exit-memory", text: "shared", authorAccountID: MomentsAccount.localID,
                            createdAt: t0, updatedAt: t0, mediaID: "exit-photo")
        context.insert(memory)
        try context.save()
        let fake = FakeCloudSyncBackend(initialZones: [zone])
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()
        fake.removePendingZoneSaves(for: zone) // The existing zone already has a token.
        await engine.testCompleteFetchPass(forZoneID: zone)
        let clock = OSAllocatedUnfairLock(initialState: Date.now)
        let pages = OSAllocatedUnfairLock(initialState: 0)
        // A warm incremental reader advances its token without replaying
        // the missing acknowledgement or returning the server copy.
        let warmed = await engine.testApplyDirectReadPage(zoneID: zone, modifications: [], tokenData: Data([0]))
        XCTAssertTrue(warmed)
        await engine.testConfigureDirectRead(now: { clock.withLock { $0 } }, handler: { [weak engine] id, _ in
            guard let engine else { return CKError(.operationCancelled) }
            let page = pages.withLock { count in count += 1; return count }
            let applied = await engine.testApplyDirectReadPage(zoneID: id, modifications: [], tokenData: Data([UInt8(page)]))
            guard applied else { return CKError(.internalError) }
            await engine.testFinishEmptyIncrementalRead()
            return nil
        })
        let coordinator = await engine.testCoordinator(for: .shared)
        let sync = try XCTUnwrap(coordinator)
        let key = SyncRecordKey(.memory, memory.id)
        sync.updateSharedKeys([key], wholeLibrary: true)
        guard case let .save(row, name, fields, change)? = sync.outgoingBatch().first,
              change.key == key else { return XCTFail("Expected first upload") }
        let uploaded = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: row, space: .shared, recordName: name, zoneID: zone, systemFields: fields, assetFile: { _ in nil }
        ))
        fake.seedRecord(uploaded) // The server saved it but the response was lost.
        if recentRead {
            _ = await engine.syncNow(readZone: true)
            clock.withLock { $0 = $0.addingTimeInterval(1) }
        }
        sync.updateSharedKeys([])
        try sync.flush(force: true)
        XCTAssertTrue(sync.pending.isEmpty)
        XCTAssertEqual(sync.unresolvedExitReads().map(\.key), [key])
        memory.text = "private"
        try context.save()
        if recentRead {
            _ = await engine.syncNow(readZone: true)
            XCTAssertEqual(pages.withLock { $0 }, 1)
            XCTAssertEqual(fake.records(in: zone).map(\.recordID), [uploaded.recordID])
            XCTAssertEqual(fake.recordLookupCount, 0)
            clock.withLock { $0 = $0.addingTimeInterval(19) }
        }
        _ = await engine.syncNow(readZone: true)
        XCTAssertEqual(pages.withLock { $0 }, recentRead ? 2 : 1)
        XCTAssertEqual(fake.recordLookupCount, 1)
        XCTAssertTrue(fake.records(in: zone).isEmpty)
        XCTAssertTrue(sync.unresolvedExitReads().isEmpty)
        XCTAssertTrue(sync.pending.isEmpty)
        let reader = ModelContext(container)
        let stored = try reader.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(stored.map(\.text), ["private"])
        await engine.stop()
    }

    @MainActor
    private func makeUnresolvedExit(count: Int = 1) async throws -> (CloudSyncEngine, FakeCloudSyncBackend, SyncCoordinator, SyncRecordKey, CKRecord) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: folder.appending(path: "exit-state"))],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")))
        await engine.testCompleteFetchPass(forZoneID: zone)
        let fake = FakeCloudSyncBackend(initialZones: [zone])
        await engine.testAttachFakeSyncBackend(fake)
        await engine.start()
        fake.removePendingZoneSaves(for: zone)
        let context = container.mainContext
        var keys: [SyncRecordKey] = []
        for index in 0..<count {
            let memory = Memory(id: UUID().uuidString, text: "shared exit", authorAccountID: MomentsAccount.localID,
                                createdAt: t0, updatedAt: t0, mediaID: "exit-photo-\(index)")
            context.insert(memory)
            keys.append(SyncRecordKey(.memory, memory.id))
        }
        try context.save()
        let optionalCoordinator = await engine.testCoordinator(for: .shared)
        let coordinator = try XCTUnwrap(optionalCoordinator)
        coordinator.updateSharedKeys(Set(keys), wholeLibrary: true)
        var records: [CKRecord] = []
        for case let .save(row, name, fields, _) in coordinator.outgoingBatch() {
            let record = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: row, space: .shared, recordName: name, zoneID: zone, systemFields: fields, assetFile: { _ in nil }))
            fake.seedRecord(record)
            records.append(record)
        }
        XCTAssertEqual(records.count, count)
        let key = keys[0]
        let record = try XCTUnwrap(records.first)
        coordinator.updateSharedKeys([])
        try coordinator.flush(force: true)
        XCTAssertEqual(Set(coordinator.unresolvedExitReads().map(\.key)), Set(keys))
        return (engine, fake, coordinator, key, record)
    }

    @MainActor
    private func makeArrivalEngine() async throws -> (CloudSyncEngine, CKRecordZone.ID) {
        guard folder.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path + "/") else {
            throw XCTSkip("synthetic test data must live below the temporary directory")
        }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: folder.appending(path: "state"))],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews"))
        )
        await engine.testCompleteFetchPass(forZoneID: zone)
        return (engine, zone)
    }

    private func arrivalMemory(
        _ id: String, in zone: CKRecordZone.ID, text: String = "original",
        sealed: Bool = false, author: String = "_synthetic-partner"
    ) throws -> CKRecord {
        var record = SyncRecord(type: .memory, id: id)
        record[SyncSchema.idField] = .string(id)
        record[SyncSchema.formatField] = .int(1)
        record["text"] = .string(text)
        record["updatedAt"] = .date(t0)
        record["authorAccountID"] = .string(author)
        record["sealedUntilBothWritten"] = .bool(sealed)
        return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: record, space: .shared, recordName: SyncRecordName.make(type: .memory, id: id),
            zoneID: zone, systemFields: nil, assetFile: { _ in nil }
        ))
    }

    @MainActor
    func testRetryRechecksSealAuthorAndTextBeforePublishing() async throws {
        let (engine, zone) = try await makeArrivalEngine()
        let notices = OSAllocatedUnfairLock(initialState: [SyncArrival]())
        await engine.setArrivalsHandler { batch in notices.withLock { $0 += batch } }
        for afterWork in [false, true] {
            let prefix = afterWork ? "after" : "before"
            let ids = ["sealed", "self", "edited"].map { prefix + $0 }
            let originals = try ids.map { try arrivalMemory($0, in: zone) }
            if afterWork {
                await engine.testSetInjectApplyErrorAfterWork { NSError(domain: "SyntheticApply", code: 7) }
            } else {
                await engine.testSetInjectApplyError { NSError(domain: "SyntheticApply", code: 7) }
            }
            let first = await engine.testApplyFetched(modifications: originals, finishFetch: false)
            XCTAssertFalse(first)
            XCTAssertTrue(notices.withLock { $0.isEmpty })
            await engine.testSetInjectApplyErrorAfterWork(nil)
            await engine.testSetInjectApplyError(nil)
            let latest = try [
                arrivalMemory(ids[0], in: zone, sealed: true),
                arrivalMemory(ids[1], in: zone, author: "_synthetic-owner"),
                arrivalMemory(ids[2], in: zone, text: "updated")
            ]
            for _ in 0..<2 {
                let replay = await engine.testApplyFetched(modifications: latest, finishFetch: false)
                XCTAssertTrue(replay)
            }
            let delivered = notices.withLock { value in defer { value.removeAll() }; return value }
            XCTAssertEqual(delivered.map(\.recordID), [ids[0], ids[2]])
            XCTAssertEqual(delivered.map(\.isSealed), [true, false])
            XCTAssertEqual(delivered.map(\.text), ["", "updated"])
        }
    }

    @MainActor
    func testLaterPageSealsQueuedArrivalBeforeFlush() async throws {
        let (engine, zone) = try await makeArrivalEngine()
        let notices = OSAllocatedUnfairLock(initialState: [SyncArrival]())
        await engine.setArrivalsHandler { batch in notices.withLock { $0 += batch } }
        await engine.testBeginFetchArrivalBatch()
        for sealed in [false, true] {
            let memory = try arrivalMemory("queued", in: zone, sealed: sealed)
            let saved = await engine.testApplyFetched(modifications: [memory], finishFetch: false)
            XCTAssertTrue(saved)
        }
        XCTAssertTrue(notices.withLock { $0.isEmpty })
        await engine.testEndFetchArrivalBatch()
        XCTAssertEqual(notices.withLock { $0.map(\.isSealed) }, [true])
        XCTAssertEqual(notices.withLock { $0.map(\.text) }, [""])
    }

    @MainActor
    func testFailedSaveRetainsArrivalWithAndWithoutEarlierApplyFailure() async throws {
        let (engine, zone) = try await makeArrivalEngine()
        let notices = OSAllocatedUnfairLock(initialState: [String]())
        await engine.setArrivalsHandler { batch in notices.withLock { $0 += batch.map(\.recordID) } }
        for id in ["apply-then-save", "save-only"] {
            let memory = try arrivalMemory(id, in: zone)
            let previous = await engine.testDirectReadTokenData(forZoneID: zone)
            let token = Data(id.utf8)
            if id == "apply-then-save" {
                await engine.testSetInjectApplyError { NSError(domain: "SyntheticApply", code: 7) }
                let applied = await engine.testApplyDirectReadPage(zoneID: zone, modifications: [memory], tokenData: token)
                XCTAssertFalse(applied)
                await engine.testSetInjectApplyError(nil)
            }
            await engine.testSetInjectSaveError { NSError(domain: "SyntheticSave", code: 8) }
            let saved = await engine.testApplyDirectReadPage(zoneID: zone, modifications: [memory], tokenData: token)
            XCTAssertFalse(saved)
            let retained = await engine.testDirectReadTokenData(forZoneID: zone)
            XCTAssertEqual(retained, previous)
            XCTAssertTrue(notices.withLock { $0.isEmpty })
            await engine.testSetInjectSaveError(nil)
            for _ in 0..<2 {
                let replay = await engine.testApplyDirectReadPage(zoneID: zone, modifications: [memory], tokenData: token)
                XCTAssertTrue(replay)
                XCTAssertEqual(notices.withLock { $0 }, [id])
            }
            let advanced = await engine.testDirectReadTokenData(forZoneID: zone)
            XCTAssertEqual(advanced, token)
            notices.withLock { $0.removeAll() }
        }
    }

    @MainActor
    func testDeletionCancelsPreInsertFailureWithoutReverseMapping() async throws {
        let (engine, zone) = try await makeArrivalEngine()
        let ids = ["plain", "hashed / id"]
        let records = try ids.map { try arrivalMemory($0, in: zone) }
        XCTAssertEqual(records.map { SyncRecordName.isHashed($0.recordID.recordName) }, [false, true])
        await engine.testSetInjectApplyError { NSError(domain: "SyntheticApply", code: 7) }
        let applied = await engine.testApplyFetched(modifications: records, finishFetch: false)
        XCTAssertFalse(applied)
        await engine.testSetInjectApplyError(nil)
        let state = try SyncStateStore(folder: folder.appending(path: "state"))
        for id in ids {
            let key = SyncRecordKey(.memory, id)
            XCTAssertFalse(state.hasBase(for: key))
            let pending = await engine.testHasFailedArrival(key, zoneID: zone)
            XCTAssertTrue(pending)
        }
        let deleted = await engine.testApplyFetched(
            modifications: [], deletions: records.map { ($0.recordID, $0.recordType) }, finishFetch: false
        )
        XCTAssertTrue(deleted)
        for id in ids {
            let pending = await engine.testHasFailedArrival(SyncRecordKey(.memory, id), zoneID: zone)
            XCTAssertFalse(pending, id)
        }
    }

    @MainActor
    func testDeletionCancelsFailedCurrentAndQueuedArrivalsBeforeBatchFlush() async throws {
        guard folder.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path + "/") else {
            throw XCTSkip("synthetic test data must live below the temporary directory")
        }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(space: .shared, zoneID: zone, stateFolder: folder.appending(path: "state"))],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews"))
        )
        func memory(_ id: String) throws -> CKRecord {
            var record = SyncRecord(type: .memory, id: id)
            record[SyncSchema.idField] = .string(id)
            record[SyncSchema.formatField] = .int(1)
            record["text"] = .string(id)
            record["updatedAt"] = .date(t0)
            record["authorAccountID"] = .string("_synthetic-partner")
            return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: record, space: .shared, recordName: SyncRecordName.make(type: .memory, id: id),
                zoneID: zone, systemFields: nil, assetFile: { _ in nil }
            ))
        }
        let queued = try memory("queued")
        let hashedID = "failed / hashed"
        let failed = try memory(hashedID)
        XCTAssertTrue(SyncRecordName.isHashed(failed.recordID.recordName))
        let current = try memory("current")
        let survivor = try memory("survivor")
        let ids = OSAllocatedUnfairLock(initialState: [String]())
        await engine.setArrivalsHandler { batch in ids.withLock { $0.append(contentsOf: batch.map(\.recordID)) } }
        await engine.testCompleteFetchPass(forZoneID: zone)
        await engine.testSetInjectApplyErrorAfterWork { NSError(domain: "SyntheticApply", code: 7) }
        let applied = await engine.testApplyFetched(modifications: [queued, failed], finishFetch: false)
        XCTAssertFalse(applied)
        let key = SyncRecordKey(.memory, hashedID)
        let pending = await engine.testHasFailedArrival(key, zoneID: zone)
        XCTAssertTrue(pending)
        await engine.testSetInjectApplyErrorAfterWork(nil)
        await engine.testBeginFetchArrivalBatch()
        let replay = await engine.testApplyFetched(modifications: [queued, survivor], finishFetch: false)
        XCTAssertTrue(replay)
        let deleted = await engine.testApplyFetched(
            modifications: [current],
            deletions: [queued, failed, current].map { ($0.recordID, $0.recordType) },
            finishFetch: false
        )
        XCTAssertTrue(deleted)
        let stillPending = await engine.testHasFailedArrival(key, zoneID: zone)
        XCTAssertFalse(stillPending)
        XCTAssertTrue(ids.withLock { $0.isEmpty })
        await engine.testEndFetchArrivalBatch()
        XCTAssertEqual(ids.withLock { $0 }, ["survivor"])
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Memory>()).map(\.id), ["survivor"])
    }

    @MainActor
    func testIncrementalReadDoesNotAdvancePastFailedPreviewApply() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
        guard folder.standardizedFileURL.path.hasPrefix(tempRoot.standardizedFileURL.path + "/") else {
            throw XCTSkip("synthetic test data must live below the temporary directory")
        }
        let modelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelContainer)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let healthyZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let healthyKey = Data(repeating: 0x71, count: 32)
        let sharedState = folder.appending(path: "state")
        let healthyState = folder.appending(path: "healthy-state")
        let blockedPreviews = folder.appending(path: "blocked-previews")
        try Data("file, not a directory".utf8).write(to: blockedPreviews)
        let engine = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: sharedState),
                CloudSyncEngine.ZoneRegistration(space: .own, zoneID: healthyZoneID, stateFolder: healthyState, recordNameKey: healthyKey)
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: SharedPreviewFiles(folder: blockedPreviews),
            deviceID: "dev-direct-read-failed-apply"
        )
        let payload = folder.appending(path: "payload.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: payload)
        let previewID = SharedPreview.recordID(mediaID: "m-failed-apply")
        let record = CKRecord(recordType: SyncRecordType.previewAsset.rawValue,
                              recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .previewAsset, id: previewID), zoneID: zoneID))
        record[SyncSchema.idField] = previewID as NSString
        record[SyncSchema.formatField] = 1 as NSNumber
        record["mediaID"] = "m-failed-apply" as NSString
        record["updatedAt"] = t0 as NSDate
        record["preview"] = CKAsset(fileURL: payload)

        var memory = SyncRecord(type: .memory, id: "memory-before-failure")
        memory[SyncSchema.idField] = .string(memory.id)
        memory[SyncSchema.formatField] = .int(1)
        memory["text"] = .string("synthetic partner arrival")
        memory["updatedAt"] = .date(t0)
        memory["authorAccountID"] = .string("_synthetic-partner")
        let memoryRecord = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: memory,
                space: .shared,
                recordName: SyncRecordName.make(type: .memory, id: memory.id),
                zoneID: zoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
        let arrivals = OSAllocatedUnfairLock(initialState: [[SyncArrival]]())
        await engine.setArrivalsHandler { batch in arrivals.withLock { $0.append(batch) } }
        await engine.testCompleteFetchPass(forZoneID: zoneID)
        let tokenFile = ZoneChangeTokenFile(stateFolder: sharedState, scope: SyncDatabaseScope.privateDatabase.rawValue)
        let previous = Data("previous-token".utf8)
        let next = Data("next-token".utf8)
        try FileManager.default.createDirectory(at: tokenFile.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try previous.write(to: tokenFile.url)
        let durableApply = await engine.testApplyDirectReadPage(
            zoneID: zoneID,
            modifications: [memoryRecord, record],
            tokenData: next
        )
        XCTAssertFalse(durableApply, "the failed preview write must be reported as non-durable")
        XCTAssertEqual(arrivals.withLock { $0.flatMap { $0 }.count }, 1,
                       "successfully committed sibling records must announce despite the failed preview")
        XCTAssertEqual(try Data(contentsOf: tokenFile.url), previous,
                       "a failed local apply must leave the previous direct-read token in place")

        var healthyTrip = SyncRecord(type: .trip, id: "healthy-trip")
        healthyTrip[SyncSchema.idField] = .string(healthyTrip.id)
        healthyTrip[SyncSchema.formatField] = .int(1)
        healthyTrip["name"] = .string("healthy")
        healthyTrip["updatedAt"] = .date(t0)
        let healthyRecord = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: healthyTrip,
                space: .own,
                recordName: OwnZoneRecordName.make(type: .trip, wireID: healthyTrip.id, key: healthyKey),
                zoneID: healthyZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
        let healthyToken = ZoneChangeTokenFile(stateFolder: healthyState, scope: SyncDatabaseScope.privateDatabase.rawValue)
        try Data("healthy-old".utf8).write(to: healthyToken.url)
        let healthyApplied = await engine.testApplyDirectReadPage(
            zoneID: healthyZoneID,
            modifications: [healthyRecord],
            tokenData: Data("healthy-new".utf8)
        )
        XCTAssertTrue(healthyApplied)
        XCTAssertEqual(try Data(contentsOf: healthyToken.url), Data("healthy-new".utf8),
                       "a healthy zone must advance independently of the failed zone")

        // A fresh engine retries the same record after restart and repairs the failed file.
        let repairedPreviews = SharedPreviewFiles(folder: folder.appending(path: "repaired-previews"))
        let restarted = try CloudSyncEngine.makeForTesting(
            container: modelContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: sharedState),
                CloudSyncEngine.ZoneRegistration(space: .own, zoneID: healthyZoneID, stateFolder: healthyState, recordNameKey: healthyKey)
            ],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: repairedPreviews,
            deviceID: "dev-direct-read-failed-apply-restart"
        )
        let retryArrivals = OSAllocatedUnfairLock(initialState: [[SyncArrival]]())
        await restarted.setArrivalsHandler { batch in retryArrivals.withLock { $0.append(batch) } }
        await restarted.testCompleteFetchPass(forZoneID: zoneID)
        let loadedToken = await restarted.testDirectReadTokenData(forZoneID: zoneID)
        XCTAssertEqual(loadedToken, previous, "a restarted engine must load the retained token before replay")
        let repaired = await restarted.testApplyDirectReadPage(
            zoneID: zoneID,
            modifications: [memoryRecord, record],
            tokenData: Data("retry-token".utf8)
        )
        XCTAssertTrue(repaired)
        XCTAssertEqual(try Data(contentsOf: tokenFile.url), Data("retry-token".utf8),
                       "the restarted engine must persist the retried page token")
        XCTAssertEqual(repairedPreviews.data(mediaID: "m-failed-apply"), Data([0xFF, 0xD8, 0xFF, 0xD9]))
        XCTAssertEqual(retryArrivals.withLock { $0.flatMap { $0 }.count }, 0,
                       "retrying a retained page must not duplicate the already published arrival")

        // A model apply failure after a committed arrival must follow the same
        // rule as the preview failure above.
        let modelFailureContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(modelFailureContainer)
        let modelFailureState = folder.appending(path: "model-failure-state")
        let modelFailurePreviews = SharedPreviewFiles(folder: folder.appending(path: "model-failure-previews"))
        let modelFailureEngine = try CloudSyncEngine.makeForTesting(
            container: modelFailureContainer,
            scope: .privateDatabase,
            zones: [CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: zoneID, stateFolder: modelFailureState)],
            accounts: SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner"),
            previews: modelFailurePreviews,
            deviceID: "dev-direct-read-model-failure"
        )
        var failingMemory = SyncRecord(type: .memory, id: "memory-failure")
        failingMemory[SyncSchema.idField] = .string(failingMemory.id)
        failingMemory[SyncSchema.formatField] = .int(1)
        failingMemory["text"] = .string("failed model apply")
        failingMemory["updatedAt"] = .date(t0)
        failingMemory["authorAccountID"] = .string("_synthetic-partner")
        let failingMemoryRecord = try XCTUnwrap(
            CloudKitRecordCoding.ckRecord(
                from: failingMemory,
                space: .shared,
                recordName: SyncRecordName.make(type: .memory, id: failingMemory.id),
                zoneID: zoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )
        )
        let modelFailureArrivals = OSAllocatedUnfairLock(initialState: [[SyncArrival]]())
        await modelFailureEngine.setArrivalsHandler { batch in modelFailureArrivals.withLock { $0.append(batch) } }
        await modelFailureEngine.testCompleteFetchPass(forZoneID: zoneID)
        let applyCalls = OSAllocatedUnfairLock(initialState: 0)
        await modelFailureEngine.testSetInjectApplyErrorAfterWork {
            let call = applyCalls.withLock { value -> Int in value += 1; return value }
            return call == 2 ? NSError(domain: "SyntheticApply", code: 7) : nil
        }
        let modelToken = ZoneChangeTokenFile(stateFolder: modelFailureState, scope: SyncDatabaseScope.privateDatabase.rawValue)
        try Data("model-old".utf8).write(to: modelToken.url)
        let modelFailed = await modelFailureEngine.testApplyDirectReadPage(
            zoneID: zoneID,
            modifications: [memoryRecord, failingMemoryRecord],
            tokenData: Data("model-new".utf8)
        )
        XCTAssertFalse(modelFailed)
        XCTAssertEqual(try Data(contentsOf: modelToken.url), Data("model-old".utf8))
        func receivedIDs() -> [String] {
            modelFailureArrivals.withLock { $0.flatMap { $0 }.map(\.recordID) }
        }
        XCTAssertEqual(receivedIDs(), [memory.id])
        let failedKey = SyncRecordKey(.memory, failingMemory.id)
        // Retain the server base for reconciliation and authoritative deletion.
        XCTAssertTrue(try SyncStateStore(folder: modelFailureState).hasBase(for: failedKey))
        let check = ModelContext(modelFailureContainer)
        XCTAssertTrue(try check.fetch(FetchDescriptor<Memory>()).contains { $0.id == failingMemory.id })
        for _ in 0..<2 {
            let succeeded = await modelFailureEngine.testApplyDirectReadPage(
                zoneID: zoneID, modifications: [memoryRecord, failingMemoryRecord], tokenData: Data("model-new".utf8)
            )
            XCTAssertTrue(succeeded)
            XCTAssertEqual(receivedIDs(), [memory.id, failingMemory.id])
        }
        XCTAssertEqual(try Data(contentsOf: modelToken.url), Data("model-new".utf8))
    }
}

// MARK: - Test Doubles

private final class MockOwnZoneKeychainBackend: OwnZoneKeychainBackend, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
        let synchronizable: Bool
    }

    private let lock = NSLock()
    private var storage: [Key: Data] = [:]
    private(set) var recordedAdds: [[String: Any]] = []
    var simulateMissingEntitlementForSynchronizable = false
    private var raceWinningKey: Data?

    func injectRaceOnFirstAdd(winningKey: Data) {
        lock.withLock { raceWinningKey = winningKey }
    }

    private func makeKey(_ query: [String: Any]) -> Key {
        let service = query[kSecAttrService as String] as? String ?? ""
        let account = query[kSecAttrAccount as String] as? String ?? ""
        let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
        return Key(service: service, account: account, synchronizable: sync)
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        lock.withLock {
            let key = makeKey(query)
            if simulateMissingEntitlementForSynchronizable && key.synchronizable {
                return (errSecMissingEntitlement, nil)
            }
            guard let data = storage[key] else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, data)
        }
    }

    func add(_ item: [String: Any]) -> OSStatus {
        lock.withLock {
            let key = makeKey(item)
            if simulateMissingEntitlementForSynchronizable && key.synchronizable {
                return errSecMissingEntitlement
            }
            if let winner = raceWinningKey {
                raceWinningKey = nil
                storage[key] = winner
                return errSecDuplicateItem
            }
            recordedAdds.append(item)
            if storage[key] != nil { return errSecDuplicateItem }
            guard let data = item[kSecValueData as String] as? Data else { return errSecParam }
            storage[key] = data
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            let key = makeKey(query)
            guard storage.removeValue(forKey: key) != nil else { return errSecItemNotFound }
            return errSecSuccess
        }
    }
}

private final class MockOwnPreviewBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private struct State {
        var ensuredZones: [CKRecordZone.ID] = []
        var recordsByID: [CKRecord.ID: CKRecord] = [:]
        var presentNames: Set<String> = []
        var savedRecords: [CKRecord] = []
        var deletedRecordIDs: [CKRecord.ID] = []
        var modifyCallCount = 0
        var fetchCallCount = 0
        var fetchDelayNanoseconds: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var ensuredZones: [CKRecordZone.ID] { state.withLock { $0.ensuredZones } }
    var presentRecordNames: Set<String> { state.withLock { $0.presentNames } }
    var savedRecords: [CKRecord] { state.withLock { $0.savedRecords } }
    var deletedRecordIDs: [CKRecord.ID] { state.withLock { $0.deletedRecordIDs } }
    var modifyCallCount: Int { state.withLock { $0.modifyCallCount } }
    var fetchCallCount: Int { state.withLock { $0.fetchCallCount } }
    var fetchDelayNanoseconds: UInt64 {
        get { state.withLock { $0.fetchDelayNanoseconds } }
        set { state.withLock { $0.fetchDelayNanoseconds = newValue } }
    }

    func seedRecordName(_ name: String, in zoneID: CKRecordZone.ID) {
        _ = state.withLock { $0.presentNames.insert(name) }
    }

    func seedRecord(_ record: CKRecord) {
        state.withLock {
            $0.recordsByID[record.recordID] = record
            $0.presentNames.insert(record.recordID.recordName)
        }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {
        state.withLock { $0.ensuredZones.append(zoneID) }
    }

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        state.withLock { $0.presentNames }
    }

    func modifyRecords(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        state.withLock { state in
            state.modifyCallCount += 1
            var saved = Set<CKRecord.ID>()
            for record in saving {
                state.recordsByID[record.recordID] = record
                state.presentNames.insert(record.recordID.recordName)
                state.savedRecords.append(record)
                saved.insert(record.recordID)
            }
            var deleted = Set<CKRecord.ID>()
            for id in deleting {
                state.recordsByID.removeValue(forKey: id)
                state.presentNames.remove(id.recordName)
                state.deletedRecordIDs.append(id)
                deleted.insert(id)
            }
            return (saved, deleted)
        }
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        let delay = state.withLock { state -> UInt64 in
            state.fetchCallCount += 1
            return state.fetchDelayNanoseconds
        }
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        return state.withLock { $0.recordsByID[id] }
    }
}

final class FakeCloudSyncBackend: TestFakeCloudSyncBackend, @unchecked Sendable {
    let nextRecordError = OSAllocatedUnfairLock<CKError?>(initialState: nil)
    /// Records the zone names but does not hand over.
    let unreadable = OSAllocatedUnfairLock<Set<CKRecord.ID>>(initialState: [])
    /// While set, every save is refused with it.
    let saveError = OSAllocatedUnfairLock<CKError?>(initialState: nil)
    /// Runs before a point read answers; throwing fails the whole request.
    let pointReadHook = OSAllocatedUnfairLock<(@Sendable () async throws -> Void)?>(initialState: nil)
    private struct State {
        var zones: Set<CKRecordZone.ID> = []
        var zoneSaveCounts: [CKRecordZone.ID: Int] = [:]
        var omitPointReads = false
        var recordLookups = 0
        var directReadAttempts: [CKRecordZone.ID: Int] = [:]
        var recordsByID: [CKRecord.ID: CKRecord] = [:]
        var pendingZoneSaves: [CKRecordZone.ID] = []
        var pendingRecordSaves: [CKRecord.ID] = []
        var pendingRecordDeletes: [CKRecord.ID] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    private let onBeforeSaveZones: (@Sendable ([CKRecordZone.ID], FakeCloudSyncBackend) -> Void)?

    init(
        initialZones: [CKRecordZone.ID] = [],
        initialRecords: [CKRecord] = [],
        onBeforeSaveZones: (@Sendable ([CKRecordZone.ID], FakeCloudSyncBackend) -> Void)? = nil
    ) {
        var initial = State()
        initial.zones = Set(initialZones)
        for record in initialRecords {
            initial.recordsByID[record.recordID] = record
        }
        self.state = OSAllocatedUnfairLock(initialState: initial)
        self.onBeforeSaveZones = onBeforeSaveZones
    }

    func seedZone(_ zoneID: CKRecordZone.ID) {
        _ = state.withLock { $0.zones.insert(zoneID) }
    }

    func removeZone(_ zoneID: CKRecordZone.ID) {
        state.withLock { s in
            s.zones.remove(zoneID)
            s.recordsByID = s.recordsByID.filter { $0.key.zoneID != zoneID }
        }
    }

    func seedRecord(_ record: CKRecord) {
        state.withLock { $0.recordsByID[record.recordID] = record }
    }

    func removeSeededRecord(_ id: CKRecord.ID) {
        state.withLock { $0.recordsByID.removeValue(forKey: id) }
    }

    var pendingZoneSaves: [CKRecordZone.ID] { state.withLock { $0.pendingZoneSaves } }
    var pendingRecordSaves: [CKRecord.ID] { state.withLock { $0.pendingRecordSaves } }
    var pendingRecordDeletes: [CKRecord.ID] { state.withLock { $0.pendingRecordDeletes } }

    func hasZone(_ zoneID: CKRecordZone.ID) -> Bool {
        state.withLock { $0.zones.contains(zoneID) }
    }

    func zoneSaveCount(for zoneID: CKRecordZone.ID) -> Int {
        state.withLock { $0.zoneSaveCounts[zoneID] ?? 0 }
    }

    func directReadAttemptCount(for zoneID: CKRecordZone.ID) -> Int {
        state.withLock { $0.directReadAttempts[zoneID] ?? 0 }
    }

    func records(in zoneID: CKRecordZone.ID) -> [CKRecord] {
        state.withLock { s in
            s.recordsByID.values.filter { $0.recordID.zoneID == zoneID }
        }
    }

    func addPendingZoneSave(_ zoneID: CKRecordZone.ID) {
        state.withLock { s in
            if !s.pendingZoneSaves.contains(zoneID) {
                s.pendingZoneSaves.append(zoneID)
            }
        }
    }

    func removePendingZoneSaves(for zoneID: CKRecordZone.ID) {
        state.withLock { s in
            s.pendingZoneSaves.removeAll { $0 == zoneID }
        }
    }

    func addPendingRecordChanges(saves: [CKRecord.ID], deletes: [CKRecord.ID]) {
        state.withLock { s in
            for id in saves where !s.pendingRecordSaves.contains(id) {
                s.pendingRecordSaves.append(id)
            }
            for id in deletes where !s.pendingRecordDeletes.contains(id) {
                s.pendingRecordDeletes.append(id)
            }
        }
    }

    func removePendingRecordChanges(for zoneID: CKRecordZone.ID) {
        state.withLock { s in
            s.pendingRecordSaves.removeAll { $0.zoneID == zoneID }
            s.pendingRecordDeletes.removeAll { $0.zoneID == zoneID }
        }
    }

    func removePendingRecordChanges(_ ids: [CKRecord.ID]) {
        let drop = Set(ids)
        state.withLock { s in
            s.pendingRecordSaves.removeAll { drop.contains($0) }
            s.pendingRecordDeletes.removeAll { drop.contains($0) }
        }
    }

    func directReadPage(
        zoneID: CKRecordZone.ID,
        desiredKeys: [CKRecord.FieldKey]?
    ) async throws -> (modifications: [CKRecord], presentIDs: [CKRecord.ID]) {
        let hidden = unreadable.withLock { $0 }
        return try state.withLock { s in
            s.directReadAttempts[zoneID, default: 0] += 1
            guard s.zones.contains(zoneID) else {
                throw CKError(.zoneNotFound)
            }
            let zoneRecords = s.recordsByID.values.filter { $0.recordID.zoneID == zoneID }
            return (zoneRecords.filter { !hidden.contains($0.recordID) }, zoneRecords.map(\.recordID))
        }
    }

    func omitPointReads(_ omit: Bool) { state.withLock { $0.omitPointReads = omit } }

    var recordLookupCount: Int { state.withLock { $0.recordLookups } }

    func fetchRecords(ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try await pointReadHook.withLock { $0 }?()
        let hidden = unreadable.withLock { $0 }
        return state.withLock { s in
            s.recordLookups += ids.count
            if s.omitPointReads { return [:] }
            var results: [CKRecord.ID: Result<CKRecord, Error>] = [:]
            for id in ids {
                if hidden.contains(id) {
                    results[id] = .failure(CKError(.serviceUnavailable))
                } else if let error = nextRecordError.withLock({ value in defer { value = nil }; return value }) {
                    results[id] = .failure(error)
                } else if let record = s.recordsByID[id] {
                    results[id] = .success(record)
                } else {
                    results[id] = .failure(CKError(.unknownItem))
                }
            }
            return results
        }
    }

    func saveZones(_ zoneIDs: [CKRecordZone.ID]) async -> (saved: [CKRecordZone.ID], failed: [(CKRecordZone.ID, CKError)]) {
        onBeforeSaveZones?(zoneIDs, self)
        return state.withLock { s in
            var saved: [CKRecordZone.ID] = []
            for zoneID in zoneIDs {
                s.zones.insert(zoneID)
                s.zoneSaveCounts[zoneID, default: 0] += 1
                saved.append(zoneID)
            }
            return (saved, [])
        }
    }

    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async -> (
        saved: [CKRecord],
        failedSaves: [(CKRecord, CKError)],
        deleted: [CKRecord.ID],
        failedDeletes: [(CKRecord.ID, CKError)]
    ) {
        let refusal = saveError.withLock { $0 }
        return state.withLock { s in
            var saved: [CKRecord] = []
            var failedSaves: [(CKRecord, CKError)] = []
            for record in saving {
                if let refusal {
                    failedSaves.append((record, refusal))
                    continue
                }
                guard s.zones.contains(record.recordID.zoneID) else {
                    failedSaves.append((record, CKError(.zoneNotFound)))
                    continue
                }
                s.recordsByID[record.recordID] = record
                saved.append(record)
            }
            var deleted: [CKRecord.ID] = []
            var failedDeletes: [(CKRecord.ID, CKError)] = []
            for id in deleting {
                guard s.zones.contains(id.zoneID) else {
                    failedDeletes.append((id, CKError(.zoneNotFound)))
                    continue
                }
                s.recordsByID.removeValue(forKey: id)
                deleted.append(id)
            }
            return (saved, failedSaves, deleted, failedDeletes)
        }
    }
}
