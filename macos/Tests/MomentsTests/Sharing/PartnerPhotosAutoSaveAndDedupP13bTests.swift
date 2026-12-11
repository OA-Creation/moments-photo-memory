import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import os
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// End-to-end headless unit tests for Wave 3 Package P13b:
/// 1. Cross-device `.own` sharded `PHCloudIdentifier` binding prevents
///    duplicate Apple Photos writes on Device B with ZERO CloudKit schema drift.
/// 2. 5-Lock Anti-Burst Dedup Gate preserves 0.1s burst eye/mouth blink frames
///    (passing `dHash <= 2`, stopped by Lock 2 sub-second gate AND Lock 5
///    `16×16` max-tile residual gate) while deduping true JPEG Q=80 recompressions.
/// 3. `3A` matched AirDrop original is bound silently without creating or
///    modifying the `Moments` album; newly saved photos create ONE single flat
///    `Moments` album and inject clean EXIF capture timestamps.
/// 4. `PartnerPhotosWriteGuard` blocks echo-reimport in `PhotosImporter` while
///    preserving pre-existing `.matchedExisting` AirDrop originals.
/// 5. `MediaMetadataReader` sub-second EXIF parsing + `MediaCacheBudget` picker
///    state + `1A` historical backfill Wi-Fi / Low-Power throttling.
@MainActor
final class PartnerPhotosAutoSaveAndDedupP13bTests: XCTestCase {
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private let ownKey = Data(repeating: 0x5A, count: 32)
    private let baseDate = Date(timeIntervalSince1970: 1_760_000_000.250)
    private var containers: [ModelContainer] = []
    private var tempFolders: [URL] = []

    override func tearDown() {
        PartnerPhotosWriteGuard.shared.clearForTesting()
        PartnerAssetBindingStore.shared.clearForTesting()
        containers.removeAll()
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        tempFolders.removeAll()
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container.mainContext
    }

    private func makeTempFolder(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "moments-p13b-\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempFolders.append(url)
        return url
    }

    // MARK: - Test 1: Cross-Device .own Sharded PHCloudIdentifier Binding & Zero Schema Drift

    func testCrossDeviceOwnShardedBindingPreventsDuplicateWriteWithZeroSchemaDrift() async throws {
        let deviceACtx = try makeContext()
        let deviceBCtx = try makeContext()
        let folder = try makeTempFolder("cross-device")
        let previewURL = folder.appending(path: "partner-1.jpg")
        let rendered = try XCTUnwrap(SharedPreview.render(Self.makeSyntheticScene(width: 512, height: 512, blinkPatch: false)))
        try rendered.data.write(to: previewURL)

        // Seed partner-shared MediaItem on both Device A and Device B (sourceRaw == "shared").
        let partnerItemA = MediaItem(
            id: "partner-media-1",
            captureDate: baseDate,
            latitude: 33.5731,
            longitude: -7.5898,
            kind: .photo,
            width: 512,
            height: 512,
            source: .file,
            updatedAt: baseDate,
            localTimeZoneOffsetMinutes: 60
        )
        partnerItemA.ownerAccountID = partnerAccount
        partnerItemA.sourceRaw = SyncModelCoding.sharedSourceRaw
        deviceACtx.insert(partnerItemA)
        try deviceACtx.save()

        let partnerItemB = MediaItem(
            id: "partner-media-1",
            captureDate: baseDate,
            latitude: 33.5731,
            longitude: -7.5898,
            kind: .photo,
            width: 512,
            height: 512,
            source: .file,
            updatedAt: baseDate,
            localTimeZoneOffsetMinutes: 60
        )
        partnerItemB.ownerAccountID = partnerAccount
        partnerItemB.sourceRaw = SyncModelCoding.sharedSourceRaw
        deviceBCtx.insert(partnerItemB)
        try deviceBCtx.save()

        let storeA = PartnerAssetBindingStore(localCacheURL: nil)
        let guardA = PartnerPhotosWriteGuard(storageURL: nil)
        let albumA = FakeAlbumClient()
        let libraryA = FakeLibraryClient(cloudIDForWrittenPrefix: "cloud-partner-")
        let saverA = PartnerPhotosAutoSaver(
            libraryClient: libraryA,
            dedupBackend: FakeDedupBackend(),
            albumClient: albumA,
            bindingStore: storeA,
            writeGuard: guardA,
            previewURLProvider: { $0 == "partner-media-1" ? previewURL : nil },
            motionClipURLProvider: { _ in nil },
            batchYieldNanoseconds: 0,
            now: { self.baseDate },
            onSyncedAlbumCloudID: { cloudID in
                try? PartnerAssetBindingStore.saveAlbumCloudIdentifier(cloudID, in: deviceACtx)
            }
        )

        // Device A saves partner photo once into Apple Photos + flat Moments album.
        let summaryA = await saverA.processItems([PartnerMediaDescriptor(item: partnerItemA)], in: deviceACtx)
        XCTAssertEqual(summaryA.savedNew, 1)
        XCTAssertEqual(summaryA.matchedExisting, 0)
        XCTAssertEqual(libraryA.writtenPayloads.count, 1)
        XCTAssertEqual(albumA.createCount, 1)
        XCTAssertEqual(partnerItemA.sourceRaw, SyncModelCoding.sharedSourceRaw, "Partner MediaItem.sourceRaw must stay shared")

        let bindingA = try XCTUnwrap(storeA.binding(for: "partner-media-1"))
        XCTAssertEqual(bindingA.origin, .savedByMoments)
        XCTAssertFalse(bindingA.cloudIdentifier.isEmpty)

        // Also store auto-save setting in Device A's LocalDecision to verify sync.
        let autoSaveData = try XCTUnwrap(LibraryDecisions.encode("true"))
        deviceACtx.insert(LocalDecision(key: CrossDeviceSyncKeys.partnerAutoSaveToPhotosKey, value: autoSaveData, updatedAt: baseDate))
        try deviceACtx.save()

        // Sync Device A -> Device B over encrypted .own zone using real CloudKitRecordCoding.
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let syncStoreA = SwiftDataSyncStore(context: deviceACtx, accounts: accounts, orphans: SyncOrphanLinks(file: nil))
        let syncStoreB = SwiftDataSyncStore(context: deviceBCtx, accounts: accounts, orphans: SyncOrphanLinks(file: nil))

        let allRecordsA = try syncStoreA.allRecords()
        for record in allRecordsA {
            XCTAssertEqual(SyncSchema.unknownFields(in: record), [], "Zero CloudKit schema drift allowed: \(record.key)")
        }

        // Verify PhoneWriteRule permits iPhone push of our sharded PartnerAssetBinding .own record.
        let shardKey = CrossDeviceSyncKeys.partnerAssetBindingShardKey(forMediaID: "partner-media-1")
        let shardRecordID = CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: shardKey)
        let shardRecord = try XCTUnwrap(allRecordsA.first { $0.type == .peopleGroup && $0.id == shardRecordID })
        let phoneRule = PhoneWriteRule(accounts: accounts, zone: .own(belongs: { $0.type.spaces.contains(.own) }))
        XCTAssertTrue(phoneRule.maySend(shardRecord, in: EmptySyncZoneCopy()))

        // Wire real encrypted CKRecord round-trip through InMemorySyncDriver & InMemorySyncServer.
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let server = InMemorySyncServer()
        let coordA = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "state-a")),
            database: .privateDatabase,
            space: .own,
            local: syncStoreA,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let coordB = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: folder.appending(path: "state-b")),
            database: .privateDatabase,
            space: .own,
            local: syncStoreB,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: self.ownKey) }
        )
        let ownTransport: (SyncRecord, String) -> SyncRecord = { record, name in
            let ck = CloudKitRecordCoding.ckRecord(
                from: record,
                space: .own,
                recordName: name,
                zoneID: ownZoneID,
                systemFields: nil,
                assetFile: { _ in nil }
            )!
            XCTAssertTrue(ck.recordID.recordName.hasPrefix("ok-"))
            let encryptedKeys = Set(ck.encryptedValues.allKeys())
            XCTAssertFalse(encryptedKeys.isEmpty, "Own-zone record must populate encryptedValues")
            for fieldKey in encryptedKeys {
                XCTAssertNil(ck[fieldKey], "Own-zone field \(fieldKey) must never sit in plaintext")
            }
            return CloudKitRecordCoding.syncRecord(from: ck, expectedSpace: .own, storeAsset: { _, _, _ in nil })!
        }

        let ownKeys = OwnZoneScope(accounts: accounts).includedKeys(records: allRecordsA)
        coordA.updateSharedKeys(ownKeys)
        coordA.reconcile(localRecords: allRecordsA)
        InMemorySyncDriver(coordinator: coordA, server: server, transport: ownTransport).send()
        InMemorySyncDriver(coordinator: coordB, server: server, transport: ownTransport).fetch()
        try syncStoreB.save()

        // Device B hydrates binding from .own shard.
        let storeB = PartnerAssetBindingStore(localCacheURL: nil)
        storeB.hydrate(from: deviceBCtx)
        let syncedBindingB = try XCTUnwrap(storeB.binding(for: "partner-media-1"))
        XCTAssertEqual(syncedBindingB.cloudIdentifier, bindingA.cloudIdentifier)
        XCTAssertNotNil(storeB.albumCloudIdentifier())

        let guardB = PartnerPhotosWriteGuard(storageURL: nil)
        let libraryB = FakeLibraryClient(cloudIDForWrittenPrefix: "cloud-b-")
        let albumB = FakeAlbumClient()
        let saverB = PartnerPhotosAutoSaver(
            libraryClient: libraryB,
            dedupBackend: FakeDedupBackend(),
            albumClient: albumB,
            bindingStore: storeB,
            writeGuard: guardB,
            previewURLProvider: { $0 == "partner-media-1" ? previewURL : nil },
            motionClipURLProvider: { _ in nil },
            batchYieldNanoseconds: 0,
            now: { self.baseDate }
        )

        // Phase 1 on Device B: iCloud Photos has NOT downloaded the asset yet ->
        // enters awaitingICloudPhotos grace window with ZERO duplicate write!
        let summaryB1 = await saverB.processItems([PartnerMediaDescriptor(item: partnerItemB)], in: deviceBCtx)
        XCTAssertEqual(summaryB1.awaitingICloudPhotos, 1)
        XCTAssertEqual(summaryB1.savedNew, 0)
        XCTAssertEqual(libraryB.writtenPayloads.count, 0)
        XCTAssertTrue(storeB.isAwaitingICloudPhotos(mediaID: "partner-media-1", now: baseDate))

        // Phase 2 on Device B: iCloud Photos delivers the asset -> maps PHCloudIdentifier -> localID!
        libraryB.cloudToLocal[bindingA.cloudIdentifier] = "deviceB-icloud-local-1"
        libraryB.existingLocalIDs.insert("deviceB-icloud-local-1")

        let summaryB2 = await saverB.processItems([PartnerMediaDescriptor(item: partnerItemB)], in: deviceBCtx)
        XCTAssertEqual(summaryB2.claimedFromCloudID, 1)
        XCTAssertEqual(summaryB2.savedNew, 0)
        XCTAssertEqual(libraryB.writtenPayloads.count, 0, "Device B must NEVER duplicate-write an asset already saved on Device A")
        XCTAssertEqual(storeB.localIdentifier(for: "partner-media-1"), "deviceB-icloud-local-1")
        XCTAssertTrue(guardB.shouldSkipImportEcho(localIdentifier: "deviceB-icloud-local-1", bindingStore: storeB))

        // Verify ThumbnailSource resolves PhotoKit localIdentifier while sourceRaw remains "shared".
        PartnerAssetBindingStore.shared.setLocalIdentifier("deviceB-icloud-local-1", forMediaID: "partner-media-1")
        let thumbSource = ThumbnailSource(item: partnerItemB)
        XCTAssertEqual(thumbSource.photosLocalIdentifier, "deviceB-icloud-local-1")
        XCTAssertEqual(partnerItemB.sourceRaw, SyncModelCoding.sharedSourceRaw)

        // Verify unsharing cleans up partner MediaItem + .own binding without touching Apple Photos.
        let applierB = SyncModelApplier(context: deviceBCtx, accounts: accounts, orphans: SyncOrphanLinks(file: nil))
        _ = try applierB.delete(SyncRecordKey(.mediaItem, "partner-media-1"))
        try deviceBCtx.save()
        let remainingItems = try deviceBCtx.fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(remainingItems.isEmpty)
        let shardAfterDelete = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == shardKey }, in: deviceBCtx)
        XCTAssertNil(shardAfterDelete)
    }

    // MARK: - Test 2: 5-Lock Anti-Burst Dedup Gate (0.1s Burst Blink Saved vs True JPEG Deduped)

    func testFiveLockDedupPreservesBurstBlinkFrameAndDedupesTrueJPEGRecompression() async throws {
        let original = Self.makeSyntheticScene(width: 512, height: 512, blinkPatch: false)
        let burstBlink = Self.makeSyntheticScene(width: 512, height: 512, blinkPatch: true)
        let renderedOriginal = try XCTUnwrap(SharedPreview.render(original))
        let recompressedOriginal = try XCTUnwrap(Self.decodeCGImage(renderedOriginal.data))
        let renderedBurst = try XCTUnwrap(SharedPreview.render(burstBlink))
        let recompressedBurst = try XCTUnwrap(Self.decodeCGImage(renderedBurst.data))

        // Confirm dHash alone WOULD falsely classify the 0.1s blink burst as duplicate (<= 2 bits)!
        let origHash = try XCTUnwrap(PerceptualHash.dHash(original))
        let burstHash = try XCTUnwrap(PerceptualHash.dHash(burstBlink))
        let hamming = try XCTUnwrap(PerceptualHash.hammingDistance(origHash, burstHash))
        XCTAssertLessThanOrEqual(hamming, 2, "Synthetic 2% blink patch should fool 9x8 dHash (<= 2 bits)")

        let wholeSecondDate = Date(timeIntervalSince1970: 1_760_000_100.0)
        let subsecT0 = Date(timeIntervalSince1970: 1_760_000_100.120)
        let subsecBurstNext = Date(timeIntervalSince1970: 1_760_000_100.220) // +0.10s burst frame!

        // 2a) Lock 2 sub-second gate rejects 0.1s burst frame immediately (|dt| = 0.10s > 0.05s).
        let burstItemSubsec = PartnerMediaDescriptor(
            mediaID: "burst-subsec",
            captureDate: subsecBurstNext,
            latitude: 33.5731,
            longitude: -7.5898,
            width: 512,
            height: 512,
            perceptualHash: burstHash
        )
        let origCandidateSubsec = LocalPhotoCandidate(
            localIdentifier: "local-orig-1",
            cloudIdentifier: "cloud-orig-1",
            kind: .photo,
            creationDate: subsecT0,
            latitude: 33.5731,
            longitude: -7.5898,
            pixelWidth: 512,
            pixelHeight: 512,
            duration: nil
        )
        XCTAssertFalse(PartnerPhotosDedupMatcher.passesLock2(item: burstItemSubsec, candidate: origCandidateSubsec).passed)

        // 2b) Lock 5 16x16 max-tile residual gate ALSO saves the blink burst even when timestamps are identical whole-second (.000)!
        let burstMetrics = try XCTUnwrap(PartnerPhotosDedupMatcher.comparePixels(reference: recompressedBurst, candidate: original))
        XCTAssertGreaterThan(burstMetrics.maxTileL1, 0.045, "Blink tile must trigger Lock 5 max-tile L1 spike")
        XCTAssertFalse(burstMetrics.passes(strictPixelGate: false))
        XCTAssertFalse(burstMetrics.passes(strictPixelGate: true))

        let burstBackend = FakeDedupBackend(
            candidates: [
                LocalPhotoCandidate(
                    localIdentifier: "local-orig-whole",
                    cloudIdentifier: "cloud-orig-whole",
                    kind: .photo,
                    creationDate: wholeSecondDate,
                    latitude: 33.5731,
                    longitude: -7.5898,
                    pixelWidth: 512,
                    pixelHeight: 512,
                    duration: nil
                )
            ],
            imagesByLocalID: ["local-orig-whole": original]
        )
        let burstItemWhole = PartnerMediaDescriptor(
            mediaID: "burst-whole",
            captureDate: wholeSecondDate,
            latitude: 33.5731,
            longitude: -7.5898,
            width: 512,
            height: 512,
            perceptualHash: burstHash
        )
        let burstDecision = await PartnerPhotosDedupMatcher.evaluatePhoto(
            item: burstItemWhole,
            referenceImage: recompressedBurst,
            backend: burstBackend
        )
        if case .saveNew = burstDecision {
            // Expected: saved!
        } else {
            XCTFail("0.1s burst blink frame MUST be saved, never skipped; got \(burstDecision)")
        }

        // 2c) True JPEG Q=80 recompressed copy of the exact same photo IS deduped (even under strictPixelGate = true)!
        let sameMetrics = try XCTUnwrap(PartnerPhotosDedupMatcher.comparePixels(reference: recompressedOriginal, candidate: original))
        XCTAssertTrue(sameMetrics.passes(strictPixelGate: true), "True JPEG Q=80 recompression must pass strict Lock 5: \(sameMetrics)")

        let sameItemWhole = PartnerMediaDescriptor(
            mediaID: "same-whole",
            captureDate: wholeSecondDate,
            latitude: 33.5731,
            longitude: -7.5898,
            width: 512,
            height: 512,
            perceptualHash: origHash
        )
        let sameDecision = await PartnerPhotosDedupMatcher.evaluatePhoto(
            item: sameItemWhole,
            referenceImage: recompressedOriginal,
            backend: burstBackend
        )
        XCTAssertEqual(sameDecision, .matchedExisting(localIdentifier: "local-orig-whole", cloudIdentifier: "cloud-orig-whole"))

        // 2d) Lock 3 resolution floor rejects low-res 800px chat thumbnail when partner photo is 2048px.
        let highResItem = PartnerMediaDescriptor(
            mediaID: "highres",
            captureDate: wholeSecondDate,
            width: 3000,
            height: 2000
        )
        let lowResCandidate = LocalPhotoCandidate(
            localIdentifier: "lowres-chat",
            cloudIdentifier: nil,
            kind: .photo,
            creationDate: wholeSecondDate,
            latitude: nil,
            longitude: nil,
            pixelWidth: 800,
            pixelHeight: 533,
            duration: nil
        )
        XCTAssertFalse(PartnerPhotosDedupMatcher.passesLock3(item: highResItem, candidate: lowResCandidate))

        // 2e) Lock 2 rejects GPS > 50m away.
        let farCandidate = LocalPhotoCandidate(
            localIdentifier: "far-gps",
            cloudIdentifier: nil,
            kind: .photo,
            creationDate: wholeSecondDate,
            latitude: 33.5750, // ~210m north
            longitude: -7.5898,
            pixelWidth: 512,
            pixelHeight: 512,
            duration: nil
        )
        XCTAssertFalse(PartnerPhotosDedupMatcher.passesLock2(item: sameItemWhole, candidate: farCandidate).passed)
    }

    // MARK: - Test 3: 3A Matched AirDrop Original Leaves Moments Album Untouched & Video Poster Guard

    func testMatchedAirDropOriginalBoundSilentlyWithoutModifyingMomentsAlbum() async throws {
        let folder = try makeTempFolder("3a-airdrop")
        let original = Self.makeSyntheticScene(width: 512, height: 512, blinkPatch: false)
        let rendered = try XCTUnwrap(SharedPreview.render(original))
        let previewURL = folder.appending(path: "airdrop-shared.jpg")
        try rendered.data.write(to: previewURL)

        let origHash = try XCTUnwrap(PerceptualHash.dHash(original))
        let descriptor = PartnerMediaDescriptor(
            mediaID: "partner-airdrop-1",
            captureDate: baseDate,
            latitude: 33.5731,
            longitude: -7.5898,
            width: 512,
            height: 512,
            perceptualHash: origHash
        )
        let dedupBackend = FakeDedupBackend(
            candidates: [
                LocalPhotoCandidate(
                    localIdentifier: "airdrop-local-1",
                    cloudIdentifier: "airdrop-cloud-1",
                    kind: .photo,
                    creationDate: baseDate,
                    latitude: 33.5731,
                    longitude: -7.5898,
                    pixelWidth: 512,
                    pixelHeight: 512,
                    duration: nil
                )
            ],
            imagesByLocalID: ["airdrop-local-1": original]
        )
        let store = PartnerAssetBindingStore(localCacheURL: nil)
        let writeGuard = PartnerPhotosWriteGuard(storageURL: nil)
        let albumClient = FakeAlbumClient()
        let libraryClient = FakeLibraryClient(cloudIDForWrittenPrefix: "cloud-written-")
        let saver = PartnerPhotosAutoSaver(
            libraryClient: libraryClient,
            dedupBackend: dedupBackend,
            albumClient: albumClient,
            bindingStore: store,
            writeGuard: writeGuard,
            previewURLProvider: { $0 == "partner-airdrop-1" ? previewURL : nil },
            motionClipURLProvider: { _ in nil },
            batchYieldNanoseconds: 0,
            now: { self.baseDate }
        )

        // Also include a partner video with NO true 720p motion clip: must be skipped, NEVER saved as fake photo!
        let videoWithoutClip = PartnerMediaDescriptor(
            mediaID: "partner-video-poster-only",
            kind: .video,
            captureDate: baseDate,
            width: 1920,
            height: 1080,
            duration: 8.5
        )
        let summary = await saver.processItems([descriptor, videoWithoutClip])
        XCTAssertEqual(summary.matchedExisting, 1)
        XCTAssertEqual(summary.savedNew, 0)
        XCTAssertEqual(summary.skippedUnsupported, 1)
        XCTAssertEqual(albumClient.createCount, 0, "3A: matched AirDrop original must NOT create or modify Moments album")
        XCTAssertTrue(libraryClient.writtenPayloads.isEmpty)
        XCTAssertEqual(store.localIdentifier(for: "partner-airdrop-1"), "airdrop-local-1")
        XCTAssertEqual(store.binding(for: "partner-airdrop-1")?.origin, .matchedExisting)
        // Matched pre-existing AirDrop original is NOT flagged as written by Moments!
        XCTAssertFalse(writeGuard.shouldSkipImportEcho(localIdentifier: "airdrop-local-1", bindingStore: store))

        // Verify EXIF injection writes exact DateTimeOriginal + SubsecTimeOriginal + OffsetTimeOriginal.
        let injected = PartnerPhotoEXIFWriter.injectCaptureDateEXIF(
            into: rendered.data,
            captureDate: baseDate,
            offsetMinutes: 60,
            timeZoneIdentifier: nil
        )
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(injected as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any])
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
        let parsed = try XCTUnwrap(MediaMetadataReader.captureDate(from: exif))
        XCTAssertEqual(parsed.offsetMinutes, 60)
        XCTAssertEqual(parsed.date.timeIntervalSince1970, baseDate.timeIntervalSince1970, accuracy: 0.002)
    }

    // MARK: - Test 4: PartnerPhotosWriteGuard Blocks Re-Import Echo in PhotosImporter

    func testPartnerPhotosWriteGuardBlocksReimportEcho() async throws {
        let writeGuard = PartnerPhotosWriteGuard.shared
        writeGuard.clearForTesting()
        PartnerAssetBindingStore.shared.clearForTesting()

        let partnerSavedLocalID = "written-by-moments-partner-1"
        let ownLocalID = "user-own-photo-1"
        writeGuard.register(partnerSavedLocalID)
        XCTAssertTrue(writeGuard.shouldSkipImportEcho(localIdentifier: partnerSavedLocalID))
        XCTAssertFalse(writeGuard.shouldSkipImportEcho(localIdentifier: ownLocalID))

        // Cross-device cloudIdentifier echo check for savedByMoments binding.
        try PartnerAssetBindingStore.shared.recordBinding(
            PartnerAssetBinding(
                mediaID: "remote-partner-photo",
                cloudIdentifier: "remote-cloud-id-99",
                origin: .savedByMoments,
                mediaKindRaw: MediaKind.photo.rawValue
            ),
            localIdentifier: nil,
            writeGuard: writeGuard
        )
        XCTAssertTrue(writeGuard.shouldSkipImportEcho(
            localIdentifier: "unseen-local-id",
            cloudIdentifier: "remote-cloud-id-99"
        ))

        // Verify PhotosImporter skips partner-written assets and imports only the user's own photo.
        let source = FakeEchoPhotosAssetSource(assets: [
            PhotosAssetDescriptor(
                localIdentifier: partnerSavedLocalID,
                cloudIdentifier: "cloud-partner-echo",
                creationDate: baseDate,
                modificationDate: baseDate,
                location: nil,
                mediaType: .image,
                mediaSubtypes: [],
                duration: nil,
                pixelWidth: 2048,
                pixelHeight: 1536,
                isFavorite: false,
                albumIdentifiers: [],
                originalFilename: "IMG_0001.JPG"
            ),
            PhotosAssetDescriptor(
                localIdentifier: ownLocalID,
                cloudIdentifier: "cloud-own-1",
                creationDate: baseDate.addingTimeInterval(60),
                modificationDate: baseDate.addingTimeInterval(60),
                location: nil,
                mediaType: .image,
                mediaSubtypes: [],
                duration: nil,
                pixelWidth: 2048,
                pixelHeight: 1536,
                isFavorite: false,
                albumIdentifiers: [],
                originalFilename: "IMG_0002.JPG"
            )
        ])
        let importer = PhotosImporter(source: source)
        let preview = try await importer.preview(selection: .all)
        XCTAssertEqual(preview.count, 1, "Preview must exclude partner-written echo asset")

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let summary = try await importer.importPhotos(selection: .all, container: container)
        XCTAssertEqual(summary.importedCount, 1)
        let imported = try container.mainContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(imported.map(\.photosLocalIdentifier), [ownLocalID])
    }

    // MARK: - Test 5: MediaMetadataReader Sub-Second EXIF, MediaCacheBudget Picker & 1A Throttling

    func testMediaMetadataReaderSubsecondEXIFAndCacheBudgetAnd1ABackfillThrottling() async throws {
        // 5a) Real JPEG file EXIF SubsecTimeOriginal parsing.
        let folder = try makeTempFolder("exif-subsec")
        let jpegURL = folder.appending(path: "subsec.jpg")
        let rendered = try XCTUnwrap(SharedPreview.render(Self.makeSyntheticScene(width: 128, height: 128, blinkPatch: false)))
        let exactDate = Date(timeIntervalSince1970: 1_760_100_000.456)
        let jpegWithEXIF = PartnerPhotoEXIFWriter.injectCaptureDateEXIF(
            into: rendered.data,
            captureDate: exactDate,
            offsetMinutes: 120,
            timeZoneIdentifier: nil
        )
        try jpegWithEXIF.write(to: jpegURL)

        let reader = MediaMetadataReader()
        let readMetadata = try await reader.read(url: jpegURL)
        let readDate = try XCTUnwrap(readMetadata.captureDate)
        XCTAssertEqual(readDate.timeIntervalSince1970, exactDate.timeIntervalSince1970, accuracy: 0.002)
        XCTAssertEqual(readMetadata.timeZoneOffsetMinutes, 120)

        // Direct subsecond parser edge cases.
        XCTAssertEqual(MediaMetadataReader.parseEXIFSubsecond("05"), 0.05, accuracy: 0.0001)
        XCTAssertEqual(MediaMetadataReader.parseEXIFSubsecond("5"), 0.5, accuracy: 0.0001)
        XCTAssertEqual(MediaMetadataReader.parseEXIFSubsecond(".123"), 0.123, accuracy: 0.0001)
        XCTAssertEqual(MediaMetadataReader.parseEXIFSubsecond("000"), 0.0, accuracy: 0.0001)

        // 5b) MediaCacheBudget picker state & Option 2 Default-ON toggle.
        let suiteName = "moments.p13b.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(PartnerPhotosAutoSaveController.readEnabled(from: defaults), "Option 2 must default ON")
        XCTAssertEqual(MediaCacheBudget.current(in: defaults), .gb1)
        for tier in MediaCacheBudget.allCases {
            XCTAssertFalse(PartnerPhotosAutoSaveController.cacheBudgetLabel(for: tier).isEmpty)
        }

        let cacheFolder = try makeTempFolder("cache-budget")
        let cacheStore = OnDemandCloudMediaStore(cacheFolder: cacheFolder, thumbnailCacheFolder: nil, defaults: defaults)
        PartnerPhotosAutoSaveController.applyCacheBudget(.mb500, defaults: defaults, store: cacheStore)
        XCTAssertEqual(MediaCacheBudget.current(in: defaults), .mb500)

        // 5c) 1A Historical Backfill (> 20 unsaved items) throttles off Wi-Fi / Low-Power, runs on forceImmediate ("Save All Now").
        let previewURL = folder.appending(path: "batch.jpg")
        try rendered.data.write(to: previewURL)
        let batchItems: [PartnerMediaDescriptor] = (0..<25).map { idx in
            PartnerMediaDescriptor(
                mediaID: "hist-\(idx)",
                captureDate: baseDate.addingTimeInterval(Double(idx) * 10),
                width: 128,
                height: 128
            )
        }
        let store1A = PartnerAssetBindingStore(localCacheURL: nil)
        let guard1A = PartnerPhotosWriteGuard(storageURL: nil)
        let library1A = FakeLibraryClient(cloudIDForWrittenPrefix: "cloud-1a-")
        let saver1A = PartnerPhotosAutoSaver(
            libraryClient: library1A,
            dedupBackend: FakeDedupBackend(),
            albumClient: FakeAlbumClient(),
            bindingStore: store1A,
            writeGuard: guard1A,
            conditionProvider: { PartnerAutoSaveConditions(isExpensive: true, isConstrained: false, isLowPowerMode: false) },
            previewURLProvider: { _ in previewURL },
            motionClipURLProvider: { _ in nil },
            batchYieldNanoseconds: 0,
            now: { self.baseDate }
        )

        // On cellular (expensive), > 20 historical items defer politely.
        let deferredSummary = await saver1A.processItems(batchItems, forceImmediate: false)
        XCTAssertEqual(deferredSummary.deferredForConditions, 25)
        XCTAssertEqual(deferredSummary.savedNew, 0)

        // Tapping "Save All Now" (`forceImmediate: true`) bypasses throttle and writes in batches of 10 (10 + 10 + 5 = 25).
        let forcedSummary = await saver1A.processItems(batchItems, forceImmediate: true)
        XCTAssertEqual(forcedSummary.savedNew, 25)
        XCTAssertEqual(library1A.batchSizes, [10, 10, 5])
    }

    // MARK: - Synthetic Scene & Test Doubles

    /// Renders a smooth natural-looking gradient scene with distinct horizontal
    /// & vertical structure (so 9x8 dHash is non-trivial). When `blinkPatch` is
    /// true, alters a localized ~2% region (72×72 px out of 512×512 = 1.98%)
    /// to simulate a 0.1s burst eye blink / smile change.
    private static func makeSyntheticScene(width: Int, height: Int, blinkPatch: Bool) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let fy = Double(y) / Double(max(1, height - 1))
            for x in 0..<width {
                let fx = Double(x) / Double(max(1, width - 1))
                var r = 0.25 + 0.55 * fx + 0.12 * sin(fy * .pi * 2.0)
                var g = 0.30 + 0.45 * fy + 0.10 * cos(fx * .pi * 3.0)
                var b = 0.40 + 0.35 * (1.0 - fx * fy)

                // Localized ~1.5% region aligned with tile (6, 6) in the 16x16 grid,
                // simulating a 0.1s burst eye/mouth blink that fools 9x8 dHash (<= 2 bits)
                // while producing a sharp >0.15 local tile L1 residual in Lock 5.
                if blinkPatch, x >= 192, x < 224, y >= 192, y < 224 {
                    r = max(0.0, r - 0.30)
                    g = max(0.0, g - 0.28)
                    b = max(0.0, b - 0.25)
                }
                let offset = (y * width + x) * 4
                bytes[offset] = UInt8(min(255, max(0, Int((r * 255.0).rounded()))))
                bytes[offset + 1] = UInt8(min(255, max(0, Int((g * 255.0).rounded()))))
                bytes[offset + 2] = UInt8(min(255, max(0, Int((b * 255.0).rounded()))))
                bytes[offset + 3] = 255
            }
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        return context.makeImage()!
    }

    private static func decodeCGImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

// MARK: - Test Doubles

private final class FakeAlbumClient: PartnerPhotosAlbumClient, @unchecked Sendable {
    private let lock = NSLock()
    private var albumID: String?
    private var albumCloudID: String?
    private(set) var createCount = 0

    func albumExists(localIdentifier: String) async -> Bool {
        lock.withLock { albumID == localIdentifier }
    }

    func resolveAlbumLocalIdentifier(cloudIdentifier: String) async -> String? {
        lock.withLock { albumCloudID == cloudIdentifier ? albumID : nil }
    }

    func findAlbumLocalIdentifier(titled title: String) async -> String? {
        lock.withLock { albumID }
    }

    func createAlbum(titled title: String) async throws -> String {
        lock.withLock {
            createCount += 1
            let id = "moments-album-\(createCount)"
            albumID = id
            albumCloudID = "cloud-moments-album-\(createCount)"
            return id
        }
    }

    func cloudIdentifier(forAlbumLocalIdentifier localIdentifier: String) async -> String? {
        lock.withLock { albumID == localIdentifier ? albumCloudID : nil }
    }
}

private final class FakeLibraryClient: PartnerPhotosLibraryClient, @unchecked Sendable {
    private let lock = NSLock()
    let cloudIDForWrittenPrefix: String
    var permission: PartnerPhotosPermissionState = .authorized
    var cloudToLocal: [String: String] = [:]
    var localToCloud: [String: String] = [:]
    var existingLocalIDs: Set<String> = []
    private(set) var writtenPayloads: [PartnerPhotoWritePayload] = []
    private(set) var batchSizes: [Int] = []

    init(cloudIDForWrittenPrefix: String) {
        self.cloudIDForWrittenPrefix = cloudIDForWrittenPrefix
    }

    func permissionState() -> PartnerPhotosPermissionState {
        lock.withLock { permission }
    }

    func requestReadWritePermission() async -> PartnerPhotosPermissionState {
        lock.withLock { permission }
    }

    func localIdentifiers(forCloudIdentifiers cloudIdentifiers: [String]) async -> [String: String] {
        lock.withLock {
            var result: [String: String] = [:]
            for cid in cloudIdentifiers {
                if let lid = cloudToLocal[cid] { result[cid] = lid }
            }
            return result
        }
    }

    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String] {
        lock.withLock {
            var result: [String: String] = [:]
            for lid in localIdentifiers {
                if let cid = localToCloud[lid] { result[lid] = cid }
            }
            return result
        }
    }

    func assetExists(localIdentifier: String) async -> Bool {
        lock.withLock { existingLocalIDs.contains(localIdentifier) }
    }

    func writeBatch(
        _ payloads: [PartnerPhotoWritePayload],
        albumLocalIdentifier: String,
        writeGuard: PartnerPhotosWriteGuard
    ) async throws -> [String: String] {
        lock.withLock {
            batchSizes.append(payloads.count)
            var mapped: [String: String] = [:]
            for payload in payloads {
                writtenPayloads.append(payload)
                let localID = "local-\(payload.mediaID)-\(writtenPayloads.count)"
                let cloudID = "\(cloudIDForWrittenPrefix)\(payload.mediaID)"
                // Synchronously register BEFORE returning, mirroring live PHPhotoLibrary.performChanges.
                writeGuard.register(localID)
                existingLocalIDs.insert(localID)
                localToCloud[localID] = cloudID
                cloudToLocal[cloudID] = localID
                mapped[payload.mediaID] = localID
            }
            return mapped
        }
    }
}

private final class FakeDedupBackend: PartnerPhotosDedupBackend, @unchecked Sendable {
    let candidates: [LocalPhotoCandidate]
    let imagesByLocalID: [String: CGImage]

    init(candidates: [LocalPhotoCandidate] = [], imagesByLocalID: [String: CGImage] = [:]) {
        self.candidates = candidates
        self.imagesByLocalID = imagesByLocalID
    }

    func fetchCandidates(kind: MediaKind, around date: Date, windowSeconds: TimeInterval) async -> [LocalPhotoCandidate] {
        candidates.filter { candidate in
            guard candidate.kind == kind, let creationDate = candidate.creationDate else { return false }
            return abs(creationDate.timeIntervalSince(date)) <= windowSeconds
        }
    }

    func offlineCGImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize) async -> CGImage? {
        imagesByLocalID[localIdentifier]
    }

    func offlineVideoFrames(forLocalIdentifier localIdentifier: String, fractions: [Double]) async -> [CGImage]? {
        nil
    }
}

private final class EmptySyncZoneCopy: SyncZoneCopy {
    func zoneRecord(for key: SyncRecordKey) -> SyncRecord? { nil }
    func isInZone(_ key: SyncRecordKey) -> Bool { false }
    func isQueuedToSave(_ key: SyncRecordKey) -> Bool { false }
    func zoneDayKeys() -> Set<String> { [] }
    func zonePlaceNoteKeys() -> Set<String> { [] }
}

private final class NoOpChangeObservation: PhotosChangeObservation {
    func invalidate() {}
}

private final class FakeEchoPhotosAssetSource: PhotosAssetSource, @unchecked Sendable {
    let assets: [PhotosAssetDescriptor]

    init(assets: [PhotosAssetDescriptor]) {
        self.assets = assets
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAlbums() async throws -> [PhotosAlbumDescriptor] { [] }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { assets }
    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] { [] }
    func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String> { Set(assets.map(\.localIdentifier)) }
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] { [:] }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }
    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? { nil }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation { NoOpChangeObservation() }
    func currentChangeToken() -> Data? { nil }
    func history(since token: Data) async throws -> PhotosHistory { PhotosHistory(batches: [], token: token) }
    func filterLocalIdentifiers(_ identifiers: [String], in selection: PhotosImportSelection) async throws -> [String] { identifiers }
    func importableAssets(in selection: PhotosImportSelection) async throws -> [PhotosLibraryCandidate] { [] }
}
