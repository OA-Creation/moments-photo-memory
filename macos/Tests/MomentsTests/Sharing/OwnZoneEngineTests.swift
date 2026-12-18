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

        let sharedBatch = await engine.testBuildOutgoingRecords(for: .shared)
        let ownBatch = await engine.testBuildOutgoingRecords(for: .own)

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
        let sharedBatch = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0)
        let ownBatch = await macEngine.testBuildOutgoingRecords(for: .own, now: t0)

        // Shared zone must NEVER contain Person or FaceObservation.
        let sharedTypes = Set(sharedBatch.saves.map(\.recordType))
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

        // Simulate an existing format-2 record fetched when listing the zone WITHOUT
        // pre-running fetchFinished, so `!slot.fetchedSinceStart` stays true and the
        // `needsUpdate != true` guards in `completeDirectReadTokenListing` are exercised.
        var futureRecord = SyncRecord(type: .trip, id: "t-future")
        futureRecord["name"] = .string("Future Trip")
        futureRecord["updatedAt"] = .date(t0)
        futureRecord[SyncSchema.idField] = .string("t-future")
        futureRecord[SyncSchema.formatField] = .int(2)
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
        futureRecord[SyncSchema.formatField] = .int(2)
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
        futureRecord[SyncSchema.formatField] = .int(2)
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
