import AppKit
import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import Photos
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// W6a empirical hardening tests covering:
/// - VM2-BUG-3: compact window height cap in `TripCoverPicker`
/// - SIM2-01: 0-byte & corrupt preview detection, deletion, and decode-time eviction
/// - SIM2-02: upgraded preview invalidating stale `ThumbnailCache` disk files
/// - SIM2-03: extreme aspect-ratio sharp cover decoding and clamped PhotoKit requests
/// - X-04: device-swap folder import re-binding for `moments-own` synced items
@MainActor
final class MacAndThumbnailHardeningW6aTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_767_225_600)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "MacAndThumbnailHardeningW6aTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - VM2-BUG-3: TripCoverPicker compact window height

    func testTripCoverPickerScrollHeightFitsCompact652ptWindowWithoutProtruding() {
        let compactScroll = TripCoverPicker.maxScrollHeight(windowHeight: 652)
        // Cover on 652pt window is 261pt; popover chrome (arrow + padding + header) is ~73pt.
        let coverHeight: CGFloat = 261
        let anchorBottomY = coverHeight - 24
        let popoverTotalHeight = compactScroll + 73
        XCTAssertLessThan(anchorBottomY + popoverTotalHeight, 652, "popover must stay inside a 652pt compact window")
        XCTAssertGreaterThanOrEqual(compactScroll, 240)

        let tallScroll = TripCoverPicker.maxScrollHeight(windowHeight: 900)
        XCTAssertEqual(tallScroll, 360)

        let fallbackScroll = TripCoverPicker.maxScrollHeight(windowHeight: nil)
        XCTAssertLessThanOrEqual(fallbackScroll, 300)
    }

    // MARK: - SIM2-01: 0-byte & corrupt preview detection and self-healing

    func testSharedPreviewFilesValidationAndPresenceEvictZeroByteAndCorruptFiles() throws {
        let previews = SharedPreviewFiles(folder: folder.appending(path: "sim2-01-previews", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: previews.folder, withIntermediateDirectories: true)

        let zeroID = "sim2-01-zero-\(UUID().uuidString)"
        let corruptID = "sim2-01-corrupt-\(UUID().uuidString)"
        let zeroURL = previews.url(mediaID: zeroID)
        let corruptURL = previews.url(mediaID: corruptID)

        try Data().write(to: zeroURL)
        try Data("CORRUPT-NOT-A-JPEG-BYTES".utf8).write(to: corruptURL)

        XCTAssertFalse(SharedPreviewFiles.isNonEmptyFile(at: zeroURL))
        XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: corruptURL))
        XCTAssertFalse(SharedPreviewFiles.isReadableImageFile(at: zeroURL))
        XCTAssertFalse(SharedPreviewFiles.isReadableImageFile(at: corruptURL))

        // validatedURL rejects and deletes both 0-byte and corrupt files.
        XCTAssertNil(SharedPreviewFiles.presence.validatedURL(mediaID: zeroID, in: previews))
        XCTAssertNil(SharedPreviewFiles.presence.validatedURL(mediaID: corruptID, in: previews))
        XCTAssertFalse(FileManager.default.fileExists(atPath: zeroURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptURL.path))

        // Once valid JPEG bytes are written, presence forgets the miss and resolves the valid file.
        let validJPEG = try makeJPEGData(width: 480, height: 360, red: 40, green: 180, blue: 90)
        let written = try previews.write(validJPEG, mediaID: corruptID)
        XCTAssertTrue(SharedPreviewFiles.isReadableImageFile(at: written))
        XCTAssertEqual(SharedPreviewFiles.presence.validatedURL(mediaID: corruptID, in: previews), written)
    }

    func testSharedPreviewProducerFlagsZeroByteAndCorruptFilesAsDegraded() throws {
        let zeroURL = folder.appending(path: "zero.jpg")
        try Data().write(to: zeroURL)
        let smallCorruptURL = folder.appending(path: "small-corrupt.jpg")
        try Data("CORRUPT-NOT-A-JPEG-BYTES".utf8).write(to: smallCorruptURL)
        let largeCorruptURL = folder.appending(path: "large-corrupt.jpg")
        try Data(repeating: 0x5A, count: 32_000).write(to: largeCorruptURL)
        let validURL = folder.appending(path: "valid.jpg")
        try makeJPEGData(width: 640, height: 480, red: 20, green: 120, blue: 220).write(to: validURL)
        let missingURL = folder.appending(path: "missing.jpg")

        XCTAssertTrue(SharedPreviewProducer.isDegradedPreviewFile(at: zeroURL, originalWidth: 4032, originalHeight: 3024))
        XCTAssertTrue(SharedPreviewProducer.isDegradedPreviewFile(at: smallCorruptURL, originalWidth: 4032, originalHeight: 3024))
        XCTAssertTrue(SharedPreviewProducer.isDegradedPreviewFile(at: largeCorruptURL, originalWidth: 4032, originalHeight: 3024))
        XCTAssertFalse(SharedPreviewProducer.isDegradedPreviewFile(at: validURL, originalWidth: 4032, originalHeight: 3024))
        XCTAssertFalse(SharedPreviewProducer.isDegradedPreviewFile(at: missingURL, originalWidth: 4032, originalHeight: 3024))
    }

    func testOwnPreviewTransportReplacesZeroByteLocalFileByFetchingFromCloud() async throws {
        let key = Data(repeating: 0x33, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let macPreviews = SharedPreviewFiles(folder: folder.appending(path: "sim2-mac", directoryHint: .isDirectory))
        let phonePreviews = SharedPreviewFiles(folder: folder.appending(path: "sim2-phone", directoryHint: .isDirectory))

        let validJPEG = try makeJPEGData(width: 640, height: 480, red: 220, green: 60, blue: 40)
        _ = try macPreviews.write(validJPEG, mediaID: "m-zero-heal")

        let backend = HardeningOwnPreviewBackend()
        let macTransport = OwnPreviewTransport(backend: backend, zoneID: zoneID, nameKey: key, previews: macPreviews)
        await macTransport.syncPreviews(desiredMediaIDs: ["m-zero-heal"], sources: [])

        // Seed a 0-byte corrupt local file on the receiving device.
        try FileManager.default.createDirectory(at: phonePreviews.folder, withIntermediateDirectories: true)
        try Data().write(to: phonePreviews.url(mediaID: "m-zero-heal"))

        let phoneTransport = OwnPreviewTransport(backend: backend, zoneID: zoneID, nameKey: key, previews: phonePreviews)
        let healedURL = await phoneTransport.fetchPreview(mediaID: "m-zero-heal")
        let resolvedURL = try XCTUnwrap(healedURL)
        XCTAssertEqual(backend.fetchCallCount, 1, "0-byte local file must be deleted and re-fetched from CloudKit")
        XCTAssertEqual(try Data(contentsOf: resolvedURL), validJPEG)
        XCTAssertTrue(SharedPreviewFiles.isReadableImageFile(at: resolvedURL))
    }

    func testThumbnailCacheDecodeTimeEvictsCorruptSyncedPreviewFile() async throws {
        let previews = SharedPreviewFiles(folder: folder.appending(path: "decode-corrupt-previews", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: previews.folder, withIntermediateDirectories: true)
        let mediaID = "m-decode-corrupt-\(UUID().uuidString)"
        let corruptURL = previews.url(mediaID: mediaID)
        try Data("CORRUPT-NOT-A-JPEG-BYTES".utf8).write(to: corruptURL)

        let cacheFolder = folder.appending(path: "decode-corrupt-cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: nil)
        let source = ThumbnailSource(id: mediaID, sharedPreview: corruptURL, isSyncedPhoto: true)

        let result = await cache.image(for: source, width: 240, height: 240)
        XCTAssertNil(result, "corrupt synced preview must return nil, never a pastel stand-in")
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptURL.path), "corrupt preview file must be deleted on decode failure")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)) ?? [], [])
    }

    // MARK: - SIM2-02: Upgraded preview evicts stale ThumbnailCache disk files

    func testUpgradedPreviewReplacesStaleDegradedDiskThumbnail() async throws {
        let previews = SharedPreviewFiles(folder: folder.appending(path: "upgrade-previews", directoryHint: .isDirectory))
        let cacheFolder = folder.appending(path: "upgrade-cache", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: nil)
        let mediaID = "m-upgrade-\(UUID().uuidString)"

        // Step 1: Write degraded 96x72 preview and decode into ThumbnailCache (writes disk JPEG).
        let degradedJPEG = try makeJPEGData(width: 96, height: 72, red: 200, green: 30, blue: 30)
        let previewURL = try previews.write(degradedJPEG, mediaID: mediaID)
        let source = ThumbnailSource(id: mediaID, sharedPreview: previewURL, isSyncedPhoto: true)

        let rawBefore = await cache.image(for: source, width: 480, height: 480)
        let before = try XCTUnwrap(rawBefore)
        XCTAssertEqual(Int(before.size.width), 96)
        XCTAssertEqual(Int(before.size.height), 72)

        // Step 2: Ensure modification timestamp advances, then overwrite with sharp 1600x1200 preview.
        try await Task.sleep(for: .milliseconds(20))
        let sharpJPEG = try makeJPEGData(width: 1600, height: 1200, red: 30, green: 180, blue: 220)
        _ = try previews.write(sharpJPEG, mediaID: mediaID)

        // Case A: Even with only an edition bump on a custom cache instance, mtime check bypasses stale disk file.
        cache.editions.bump([mediaID])
        let rawAfterMtimeUpgrade = await cache.image(for: source, width: 480, height: 480)
        let afterMtimeUpgrade = try XCTUnwrap(rawAfterMtimeUpgrade)
        XCTAssertGreaterThanOrEqual(Int(afterMtimeUpgrade.size.width), 480, "upgraded preview must not stay locked at 96x72")
        XCTAssertGreaterThanOrEqual(Int(afterMtimeUpgrade.size.height), 360)

        // Case B: Explicit invalidatePreviews deletes disk files before bumping edition.
        let editionBefore = cache.editions.count(of: mediaID)
        await cache.invalidatePreviews(for: [mediaID])
        XCTAssertEqual(cache.editions.count(of: mediaID), editionBefore + 1)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)) ?? [], [])
    }

    // MARK: - SIM2-03: Extreme aspect-ratio sharp cover decoding & clamped PhotoKit requests

    func testPhotoKitClampedThumbnailRequestAvoidsExtremeAspectBlurAndOOM() {
        let normal = PhotoKitAssetSource.clampedThumbnailRequest(
            assetPixelWidth: 4000,
            assetPixelHeight: 3000,
            targetSize: CGSize(width: 660, height: 684)
        )
        XCTAssertEqual(normal.contentMode, .aspectFill)
        XCTAssertEqual(normal.targetSize, CGSize(width: 660, height: 684))

        let panorama = PhotoKitAssetSource.clampedThumbnailRequest(
            assetPixelWidth: 12_000,
            assetPixelHeight: 800,
            targetSize: CGSize(width: 660, height: 684)
        )
        XCTAssertEqual(panorama.contentMode, .aspectFit)
        XCTAssertEqual(panorama.targetSize, CGSize(width: 4096, height: 4096))

        let tallScreenshot = PhotoKitAssetSource.clampedThumbnailRequest(
            assetPixelWidth: 800,
            assetPixelHeight: 10_000,
            targetSize: CGSize(width: 660, height: 684)
        )
        XCTAssertEqual(tallScreenshot.contentMode, .aspectFit)
        XCTAssertEqual(tallScreenshot.targetSize, CGSize(width: 4096, height: 4096))
    }

    func testThumbnailCacheCoverMaxPixelSizeAndPanoramaDecodingStaySharpAndBounded() async throws {
        XCTAssertEqual(
            ThumbnailCache.coverMaxPixelSize(sourceWidth: 12_000, sourceHeight: 800, targetWidth: 1200, targetHeight: 900),
            4096
        )
        XCTAssertEqual(
            ThumbnailCache.coverMaxPixelSize(sourceWidth: 800, sourceHeight: 10_000, targetWidth: 1200, targetHeight: 900),
            4096
        )
        XCTAssertEqual(
            ThumbnailCache.coverMaxPixelSize(sourceWidth: 4000, sourceHeight: 3000, targetWidth: 1200, targetHeight: 900),
            1200
        )
        XCTAssertEqual(
            ThumbnailCache.coverMaxPixelSize(sourceWidth: 3000, sourceHeight: 4000, targetWidth: 1200, targetHeight: 900),
            1600
        )

        // End-to-end decode of a wide 6000x400 panorama into a 1200x900 box:
        // long edge scales up to 4096 (capped), giving ~273px height instead of 80px.
        let panoURL = folder.appending(path: "panorama.jpg")
        try makeJPEGData(width: 6000, height: 400, red: 90, green: 140, blue: 210).write(to: panoURL)
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(panoURL.path.utf8)
        let cache = ThumbnailCache(directory: folder.appending(path: "pano-cache", directoryHint: .isDirectory), photos: nil)

        let rawDecoded = await cache.image(for: ThumbnailSource(id: "pano-1", bookmark: bookmark), width: 1200, height: 900)
        let decoded = try XCTUnwrap(rawDecoded)
        XCTAssertLessThanOrEqual(Int(decoded.size.width), 4096)
        XCTAssertGreaterThanOrEqual(Int(decoded.size.width), 3600)
        XCTAssertGreaterThanOrEqual(Int(decoded.size.height), 240, "short edge must stay crisp instead of collapsing to 80px")
    }

    // MARK: - X-04: Device-swap folder import re-binding for moments-own synced items

    func testDeviceSwapFolderImportRebindsOwnSyncedItemByExactContentHashAndPreservesUserData() async throws {
        let importFolder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(importFolder) }
        let fileURL = importFolder.appendingPathComponent("kyoto-shrine.jpg")
        try SyntheticMediaFixture.writeJPEG(
            at: fileURL,
            date: t0,
            offset: "+09:00",
            latitude: 35.0116,
            longitude: 135.7681,
            marker: 71
        )
        let fileHash = try MediaMetadataReader.sha256(url: fileURL)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)

        let syncedTrip = Trip(id: "trip-own-folder-kyoto", name: "Kyoto Folder Trip", startDate: t0, endDate: t0, updatedAt: t0)
        let syncedPlace = Place(id: "place-folder-kyoto", name: "Kyoto", kind: .city, latitude: 35.0116, longitude: 135.7681)
        let syncedItem = MediaItem(
            id: "own-synced-folder-uuid-1",
            captureDate: t0,
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .photo,
            width: 4,
            height: 4,
            source: .file,
            title: "",
            tripID: syncedTrip.id,
            place: syncedPlace,
            trip: syncedTrip,
            updatedAt: t0,
            originalBookmarkData: nil,
            originalContentHash: fileHash,
            localDayKey: "2026-01-01",
            photosLocalIdentifier: nil,
            perceptualHash: "0f0f0f0f0f0f0f0f"
        )
        syncedItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        syncedItem.ownerAccountID = MomentsAccount.localID

        let memory = Memory(id: "mem-folder-1", text: "Morning walk under torii gates", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: syncedItem)
        let tag = Tag(id: "tag-folder-travel", displayName: "Kyoto")
        let face = FaceObservation(
            id: "face-folder-1",
            mediaID: syncedItem.id,
            rect: (x: 0.2, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data([1, 2, 3]),
            cropData: Data([4, 5, 6]),
            quality: 0.9,
            personID: "person-folder-1",
            confirmed: true
        )

        context.insert(syncedTrip)
        context.insert(syncedPlace)
        context.insert(syncedItem)
        context.insert(memory)
        context.insert(tag)
        context.insert(face)
        syncedItem.addTag(tag, context: context)
        syncedItem.setFavorite(true, accountID: MomentsAccount.localID, context: context)
        // Setting a favorite counts as a change now; the photo came by sync at `t0`.
        syncedItem.updatedAt = t0
        try context.save()

        let importer = FolderImporter(
            geocoder: HardeningGeocoder(),
            geocodeCache: ImportGeocodeCache()
        )
        let summary = try await importer.importFolder(importFolder, container: container)
        XCTAssertEqual(summary.importedCount, 0)
        XCTAssertEqual(summary.skippedCount, 1)
        XCTAssertEqual(summary.tripCount, 0)

        let verify = ModelContext(container)
        let allItems = try verify.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(allItems.count, 1, "re-binding must not insert a duplicate MediaItem")
        let rebound = try XCTUnwrap(allItems.first)
        XCTAssertEqual(rebound.id, "own-synced-folder-uuid-1")
        XCTAssertEqual(rebound.source, .file)
        XCTAssertEqual(rebound.sourceRaw, MediaSource.file.rawValue)
        XCTAssertNotNil(rebound.originalBookmarkData)
        XCTAssertEqual(rebound.originalContentHash, fileHash)
        XCTAssertEqual(rebound.originalFileName, "kyoto-shrine.jpg")
        XCTAssertEqual(rebound.updatedAt, t0, "claiming a photo changes nothing synced, so it is no later than an edit elsewhere")
        XCTAssertEqual(rebound.trip?.id, "trip-own-folder-kyoto")
        XCTAssertEqual(rebound.memories.map(\.text), ["Morning walk under torii gates"])
        XCTAssertTrue(rebound.isFavorite)
        XCTAssertEqual(rebound.tags.map(\.displayName), ["Kyoto"])
        XCTAssertEqual(try verify.fetch(FetchDescriptor<Trip>()).count, 1)
        XCTAssertEqual(try verify.fetch(FetchDescriptor<FaceObservation>()).map(\.mediaID), ["own-synced-folder-uuid-1"])
    }

    func testDeviceSwapFolderImportRebindsBySamePhotoMatcherAndNeverHijacksPartnerPhoto() async throws {
        let importFolder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(importFolder) }
        let ownFileURL = importFolder.appendingPathComponent("own-matched.jpg")
        try SyntheticMediaFixture.writeJPEG(
            at: ownFileURL,
            date: t0,
            offset: "+09:00",
            latitude: 35.0116,
            longitude: 135.7681,
            marker: 81
        )
        let partnerCopyURL = importFolder.appendingPathComponent("partner-same-bytes.jpg")
        try SyntheticMediaFixture.writeJPEG(
            at: partnerCopyURL,
            date: t0.addingTimeInterval(3600),
            offset: "+09:00",
            latitude: 35.0200,
            longitude: 135.7700,
            marker: 82
        )
        let ownMetadata = try await MediaMetadataReader().read(url: ownFileURL)
        let partnerCopyHash = try MediaMetadataReader.sha256(url: partnerCopyURL)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = ModelContext(container)

        // Own synced item with NO originalContentHash (e.g. originally imported from Apple Photos on old Mac).
        let ownSynced = MediaItem(
            id: "own-synced-matcher-uuid",
            captureDate: ownMetadata.exactCaptureDate,
            latitude: ownMetadata.latitude,
            longitude: ownMetadata.longitude,
            kind: .photo,
            width: ownMetadata.width,
            height: ownMetadata.height,
            source: .file,
            title: "",
            updatedAt: t0,
            originalBookmarkData: nil,
            originalContentHash: nil,
            photosLocalIdentifier: nil,
            perceptualHash: ownMetadata.perceptualHash
        )
        ownSynced.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownSynced.ownerAccountID = MomentsAccount.localID

        // Partner shared item with the exact same file checksum as partnerCopyURL.
        let partnerShared = MediaItem(
            id: "partner-shared-folder-uuid",
            captureDate: t0.addingTimeInterval(3600),
            latitude: 35.0200,
            longitude: 135.7700,
            kind: .photo,
            width: 4,
            height: 4,
            source: .file,
            updatedAt: t0,
            originalBookmarkData: nil,
            originalContentHash: partnerCopyHash,
            photosLocalIdentifier: nil
        )
        partnerShared.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerShared.ownerAccountID = "partner-account-id"

        context.insert(ownSynced)
        context.insert(partnerShared)
        try context.save()

        let importer = FolderImporter(
            geocoder: HardeningGeocoder(),
            geocodeCache: ImportGeocodeCache()
        )
        let summary = try await importer.importFolder(importFolder, container: container)
        XCTAssertEqual(summary.importedCount, 1, "partner's shared photo is not hijacked; local copy imports as own item")
        XCTAssertEqual(summary.skippedCount, 1, "own synced item re-bound in place via SamePhotoMatcher")

        let verify = ModelContext(container)
        let allItems = try verify.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(allItems.count, 3)

        let reboundOwn = try XCTUnwrap(allItems.first { $0.id == "own-synced-matcher-uuid" })
        XCTAssertEqual(reboundOwn.source, .file)
        XCTAssertNotNil(reboundOwn.originalBookmarkData)
        XCTAssertEqual(reboundOwn.originalContentHash, ownMetadata.contentHash)

        let untouchedPartner = try XCTUnwrap(allItems.first { $0.id == "partner-shared-folder-uuid" })
        XCTAssertEqual(untouchedPartner.sourceRaw, SyncModelCoding.sharedSourceRaw)
        XCTAssertNil(untouchedPartner.originalBookmarkData, "partner shared photo must never be hijacked by folder import")
    }

    // MARK: - Helpers

    private func makeJPEGData(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(
            srgbRed: CGFloat(red) / 255,
            green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255,
            alpha: 1
        ))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
}

private final class HardeningOwnPreviewBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var _fetchCallCount = 0

    var fetchCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _fetchCallCount
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(records.keys.filter { $0.zoneID == zoneID }.map(\.recordName))
    }

    func modifyRecords(saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
        lock.lock()
        defer { lock.unlock() }
        var saved = Set<CKRecord.ID>()
        for record in saving {
            records[record.recordID] = record
            saved.insert(record.recordID)
        }
        var deleted = Set<CKRecord.ID>()
        for id in deleting {
            records.removeValue(forKey: id)
            deleted.insert(id)
        }
        return (saved, deleted)
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        lock.lock()
        defer { lock.unlock() }
        _fetchCallCount += 1
        return records[id]
    }
}

private struct HardeningGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", spot: "Synthetic Spot", timeZoneIdentifier: "Asia/Tokyo")
    }
}
