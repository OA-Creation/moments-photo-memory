import AppKit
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

/// Verifies the Mac fresh-reinstall / device-swap iCloud own-zone fixes:
/// 1. Synced own-zone `MediaItem` tiles fetch encrypted previews on demand via
///    `OwnPreviewTransport` into `ThumbnailCache` even when Apple Photos access
///    is `.notDetermined` or no local original exists.
/// 2. Cold-launch misses before `ownPreviewTransport` connects wake cleanly via
///    `ThumbnailCache.retryMissingSyncedPreviews()`.
/// 3. Concurrent on-demand preview fetches are bounded and offscreen cancelled
///    tasks exit without consuming a network slot.
/// 4. Mac PhotoKit `photosCloudIdentifier -> photosLocalIdentifier` resolution,
///    `allowNetworkAccess: true` fallback for Optimize Mac Storage, and
///    persistent `PhotosLibraryStore.rebindSyncedPhotos` /
///    `PhotosImportController.rebindSyncedPhotosIfNeeded()`.
/// 5. Synced `FaceObservation` rows with empty `cropData` render real face
///    crops (from `PersonAvatarFiles` when available, otherwise cropped off-main
///    from the fetched own-zone preview using Vision bottom-left coordinates or
///    center-square fallback).
@MainActor
final class MacReinstallOwnPreviewAndFaceAvatarTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "MacReinstallTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - 1. On-demand OwnPreviewTransport -> ThumbnailCache (fresh Mac reinstall)

    func testFreshReinstallSyncedMediaItemFetchesOwnPreviewWithoutPhotosPermission() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let accounts = SyncAccountMap(currentAccountID: "acct-owner", partnerAccountID: nil)
        let applier = SyncModelApplier(
            context: context,
            accounts: accounts,
            orphans: SyncOrphanLinks(file: folder.appending(path: "orphans-1.json"))
        )
        var mediaRecord = SyncRecord(type: .mediaItem, id: "reinstall-photo-1")
        mediaRecord.set("captureDate", Date(timeIntervalSince1970: 1_765_000_000))
        mediaRecord.set("kindRaw", MediaKind.photo.rawValue)
        mediaRecord.set("width", 1200)
        mediaRecord.set("height", 900)
        mediaRecord.set("isScreenshot", false)
        mediaRecord.set("ownerAccountID", SyncAccountMap.localAlias)
        mediaRecord.set("updatedAt", Date(timeIntervalSince1970: 1_765_000_000))
        try applier.apply(mediaRecord)
        try context.save()

        let item = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
        XCTAssertEqual(item.sourceRaw, SyncModelCoding.sharedSourceRaw)
        XCTAssertNil(item.photosLocalIdentifier)
        XCTAssertNil(item.originalBookmarkData)
        XCTAssertTrue(SyncModelCoding.isOwnPhoto(item))

        // Seed encrypted preview record in `moments-own-previews` on a mock CloudKit backend.
        let key = Data(repeating: 0x5A, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let serverPreviews = SharedPreviewFiles(folder: folder.appending(path: "server-previews", directoryHint: .isDirectory))
        let localPreviews = SharedPreviewFiles(folder: folder.appending(path: "local-previews", directoryHint: .isDirectory))
        let jpegBytes = try solidJPEG(width: 240, height: 180, red: 235, green: 60, blue: 40)
        let serverFile = try serverPreviews.write(jpegBytes, mediaID: item.id)

        let backend = ReinstallMockOwnPreviewBackend()
        try backend.seedPreview(mediaID: item.id, fileURL: serverFile, data: jpegBytes, key: key, zoneID: zoneID)

        let transport = OwnPreviewTransport(backend: backend, zoneID: zoneID, nameKey: key, previews: localPreviews)
        let photos = ReinstallMockPhotosSource()
        photos.status = .notDetermined

        let thumbDir = folder.appending(path: "thumbs", directoryHint: .isDirectory)
        let cache = ThumbnailCache(
            directory: thumbDir,
            photos: photos,
            fetchOwnPreview: { mediaID in
                await transport.fetchPreview(mediaID: mediaID)
            }
        )

        let rendered = await cache.image(for: item, width: 280, height: 280)
        let pixel = try XCTUnwrap(rendered.flatMap(centrePixel))
        XCTAssertGreaterThan(pixel.red, 190, "expected real fetched preview pixels, not gray placeholder")
        XCTAssertLessThan(pixel.green, 100)
        XCTAssertLessThan(pixel.blue, 90)
        XCTAssertEqual(photos.thumbnailRequests, [], "must never poke PhotoKit when authorization is .notDetermined")
        XCTAssertEqual(backend.fetchCount, 1)
        XCTAssertGreaterThanOrEqual(cache.editions.count(of: item.id), 1, "edition should bump so sibling views refresh")
    }

    // MARK: - 2. Cold-launch race retry when transport connects later

    func testColdLaunchMissWakesUpWhenRetryMissingSyncedPreviewsRuns() async throws {
        let previewURL = folder.appending(path: "delayed-preview.jpg")
        try solidJPEG(width: 160, height: 160, red: 40, green: 210, blue: 70).write(to: previewURL)

        let transportReady = OSAllocatedUnfairLock(initialState: false)
        let cache = ThumbnailCache(
            directory: folder.appending(path: "thumbs-retry", directoryHint: .isDirectory),
            photos: nil,
            fetchOwnPreview: { _ in
                guard transportReady.withLock({ $0 }) else { return nil }
                return previewURL
            }
        )

        let source = ThumbnailSource(id: "cold-launch-1", isSyncedPhoto: true, isOwnPhoto: true)
        let beforeConnect = await cache.image(for: source, width: 120, height: 120)
        XCTAssertNil(beforeConnect, "missing preview before transport connects should return nil without poisoning cache")
        XCTAssertEqual(cache.editions.count(of: source.id), 0)

        // Transport finishes starting and wakes missing tiles.
        transportReady.withLock { $0 = true }
        cache.retryMissingSyncedPreviews()
        XCTAssertEqual(cache.editions.count(of: source.id), 1, "retryMissingSyncedPreviews must bump edition of missed IDs")

        let afterConnect = await cache.image(for: source, width: 120, height: 120)
        let pixel = try XCTUnwrap(afterConnect.flatMap(centrePixel))
        XCTAssertGreaterThan(pixel.green, 170)
        XCTAssertLessThan(pixel.red, 90)
    }

    // MARK: - 3. Bounded concurrency + offscreen cancellation gate

    func testOwnPreviewFetchGateBoundsConcurrencyAndCancelsWaitingTasks() async throws {
        let previewURL = folder.appending(path: "gate-preview.jpg")
        try solidJPEG(width: 80, height: 80, red: 30, green: 90, blue: 220).write(to: previewURL)

        let metrics = OSAllocatedUnfairLock(initialState: (active: 0, maxActive: 0, started: Set<String>()))
        let releaseGate = AsyncGate()

        let cache = ThumbnailCache(
            directory: nil,
            photos: nil,
            fetchOwnPreview: { mediaID in
                metrics.withLock { state in
                    state.active += 1
                    state.maxActive = max(state.maxActive, state.active)
                    state.started.insert(mediaID)
                }
                await releaseGate.wait()
                metrics.withLock { state in
                    state.active -= 1
                }
                return previewURL
            },
            maxConcurrentOwnPreviewFetches: 2
        )

        // Launch 4 tasks with concurrency limit = 2.
        let t1 = Task { await cache.image(for: ThumbnailSource(id: "gate-1", isSyncedPhoto: true), width: 64, height: 64) }
        let t2 = Task { await cache.image(for: ThumbnailSource(id: "gate-2", isSyncedPhoto: true), width: 64, height: 64) }
        let t3 = Task { await cache.image(for: ThumbnailSource(id: "gate-3", isSyncedPhoto: true), width: 64, height: 64) }
        let t4 = Task { await cache.image(for: ThumbnailSource(id: "gate-4", isSyncedPhoto: true), width: 64, height: 64) }

        // Wait briefly until 2 active fetches have entered the gate.
        for _ in 0..<40 {
            if metrics.withLock({ $0.active }) == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(metrics.withLock({ $0.maxActive }), 2, "at most 2 concurrent fetches may run")

        // Cancel one waiting offscreen task before releasing the active ones.
        t4.cancel()
        let r4 = await t4.value
        XCTAssertNil(r4)

        await releaseGate.open()
        let r1 = await t1.value
        let r2 = await t2.value
        let r3 = await t3.value
        XCTAssertNotNil(r1)
        XCTAssertNotNil(r2)
        XCTAssertNotNil(r3)
        XCTAssertLessThanOrEqual(metrics.withLock({ $0.maxActive }), 2)
        XCTAssertFalse(metrics.withLock({ $0.started.contains("gate-4") }), "cancelled waiting cell must not consume a fetch slot")
    }

    // MARK: - 4. PhotoKit cloud-ID resolution, Optimize Mac Storage fallback, and persistent rebinding

    func testCloudIdentifierResolutionAndOptimizeMacStorageNetworkFallback() async throws {
        let photos = ReinstallMockPhotosSource()
        photos.status = .authorized
        photos.cloudToLocal = ["cloud-abc": "local-mac-123"]
        // Simulate Optimize Mac Storage: local-only returns nil, network-allowed returns crisp pixels.
        photos.localOnlyData = nil
        photos.networkData = try solidPNG(width: 400, height: 300, red: 20, green: 140, blue: 245)

        let cache = ThumbnailCache(directory: folder.appending(path: "thumbs-pk", directoryHint: .isDirectory), photos: photos)
        let source = ThumbnailSource(
            id: "synced-cloud-1",
            photosLocalIdentifier: nil,
            isSyncedPhoto: true,
            photosCloudIdentifier: "cloud-abc",
            isOwnPhoto: true
        )

        let image = await cache.image(for: source, width: 320, height: 240, allowNetworkAccess: true)
        let pixel = try XCTUnwrap(image.flatMap(centrePixel))
        XCTAssertGreaterThan(pixel.blue, 200)
        XCTAssertEqual(photos.thumbnailRequests, ["local-mac-123", "local-mac-123"])
        XCTAssertEqual(photos.networkFlags, [false, true], "must try local-only first, then upgrade over network when nil")
    }

    func testRebindSyncedPhotosPersistsLocalIdentifiersWithoutPriorImportScope() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let item = MediaItem(id: "synced-rebind-1", source: .file)
        item.sourceRaw = SyncModelCoding.sharedSourceRaw
        item.ownerAccountID = MomentsAccount.localID
        item.photosLocalIdentifier = nil
        item.photosCloudIdentifier = "cloud-rebind-xyz"
        context.insert(item)
        try context.save()

        let photos = ReinstallMockPhotosSource()
        photos.status = .authorized
        photos.cloudToLocal = ["cloud-rebind-xyz": "mac-local-xyz"]

        let defaults = UserDefaults(suiteName: "MacReinstallTests-\(UUID().uuidString)")!
        let controller = PhotosImportController(importer: PhotosImporter(source: photos), userDefaults: defaults)
        controller.configure(container: container)

        // Fresh reinstall has NO `lastImportSelection`; `catchUpAtLaunch` must still rebind synced own-zone items.
        await controller.catchUpAtLaunch()

        let checkContext = ModelContext(container)
        let rebound = try XCTUnwrap(try checkContext.fetch(FetchDescriptor<MediaItem>()).first)
        XCTAssertEqual(rebound.photosLocalIdentifier, "mac-local-xyz")
        XCTAssertEqual(rebound.photosAssetMissing, false)
        XCTAssertEqual(controller.relinkedCount, 1)
    }

    // MARK: - 5. Synced FaceObservation blank avatar fix (Vision rect crop + OwnPreviewTransport + PersonAvatarFiles)

    func testFaceCropFallbackConvertsVisionCoordinatesAccuratelyAcrossQuadrants() throws {
        // Build a 4-quadrant image:
        // Top-Left = RED, Top-Right = GREEN, Bottom-Left = BLUE, Bottom-Right = YELLOW.
        let quadrantImage = try makeFourQuadrantImage(size: 400)

        // Vision normalized coordinates use BOTTOM-LEFT origin:
        // - Top-left face: x = 0.15, y = 0.65, w = 0.20, h = 0.20 -> must crop RED pixels!
        let topLeftCrop = try XCTUnwrap(
            FaceCropFallback.cropFace(
                from: quadrantImage,
                visionNormalizedRect: CGRect(x: 0.15, y: 0.65, width: 0.20, height: 0.20)
            )
        )
        let tlPixel = try XCTUnwrap(centrePixel(of: topLeftCrop))
        XCTAssertGreaterThan(tlPixel.red, 200, "top-left Vision box must crop top-left RED quadrant, not flipped Y")
        XCTAssertLessThan(tlPixel.green, 50)
        XCTAssertLessThan(tlPixel.blue, 50)

        // - Bottom-right face: x = 0.65, y = 0.15, w = 0.20, h = 0.20 -> must crop YELLOW pixels (R>200, G>200, B<50)!
        let bottomRightCrop = try XCTUnwrap(
            FaceCropFallback.cropFace(
                from: quadrantImage,
                visionNormalizedRect: CGRect(x: 0.65, y: 0.15, width: 0.20, height: 0.20)
            )
        )
        let brPixel = try XCTUnwrap(centrePixel(of: bottomRightCrop))
        XCTAssertGreaterThan(brPixel.red, 200, "bottom-right Vision box must crop bottom-right YELLOW quadrant")
        XCTAssertGreaterThan(brPixel.green, 200)
        XCTAssertLessThan(brPixel.blue, 50)

        // - Zero/missing rect falls back cleanly to a non-nil center square crop.
        let centerFallback = try XCTUnwrap(
            FaceCropFallback.cropFace(from: quadrantImage, visionNormalizedRect: .zero)
        )
        XCTAssertEqual(centerFallback.width, centerFallback.height)
        XCTAssertLessThanOrEqual(centerFallback.width, FaceCropFallback.maxCropPixelSize)
    }

    func testSyncedUnnamedClusterFaceAvatarLoadsFromOwnPreviewTransportOnFreshReinstall() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let accounts = SyncAccountMap(currentAccountID: "acct-owner", partnerAccountID: nil)
        let applier = SyncModelApplier(
            context: context,
            accounts: accounts,
            orphans: SyncOrphanLinks(file: folder.appending(path: "orphans-2.json"))
        )

        // Apply synced own-zone MediaItem and unnamed cluster FaceObservation (cropData is empty!).
        var mediaRecord = SyncRecord(type: .mediaItem, id: "face-photo-1")
        mediaRecord.set("captureDate", Date(timeIntervalSince1970: 1_765_000_000))
        mediaRecord.set("kindRaw", MediaKind.photo.rawValue)
        mediaRecord.set("width", 400)
        mediaRecord.set("height", 400)
        mediaRecord.set("isScreenshot", false)
        mediaRecord.set("ownerAccountID", SyncAccountMap.localAlias)
        mediaRecord.set("updatedAt", Date(timeIntervalSince1970: 1_765_000_000))
        try applier.apply(mediaRecord)

        var faceRecord = SyncRecord(type: .faceObservation, id: "synced-face-1")
        faceRecord.setReference("mediaID", "face-photo-1")
        faceRecord.set("clusterID", "cluster-458")
        faceRecord.set("rectX", 0.15)
        faceRecord.set("rectY", 0.65) // Vision top-left quadrant (RED)
        faceRecord.set("rectWidth", 0.20)
        faceRecord.set("rectHeight", 0.20)
        faceRecord.set("quality", 0.92)
        faceRecord.set("confirmed", false)
        faceRecord.set("assignmentSource", "auto")
        faceRecord.set("ownerAccountID", SyncAccountMap.localAlias)
        faceRecord.set("createdAt", Date(timeIntervalSince1970: 1_765_000_000))
        faceRecord.set("updatedAt", Date(timeIntervalSince1970: 1_765_000_000))
        try applier.apply(faceRecord)
        try context.save()

        let item = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
        let face = try XCTUnwrap(try context.fetch(FetchDescriptor<FaceObservation>()).first)
        XCTAssertTrue(face.cropData.isEmpty, "synced FaceObservation intentionally carries empty cropData")

        // Seed 4-quadrant JPEG into OwnPreviewTransport backend.
        let key = Data(repeating: 0x33, count: 32)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
        let serverPreviews = SharedPreviewFiles(folder: folder.appending(path: "face-server-previews", directoryHint: .isDirectory))
        let localPreviews = SharedPreviewFiles(folder: folder.appending(path: "face-local-previews", directoryHint: .isDirectory))
        let quadrantJPEG = try encodeJPEG(makeFourQuadrantImage(size: 400))
        let serverFile = try serverPreviews.write(quadrantJPEG, mediaID: item.id)

        let backend = ReinstallMockOwnPreviewBackend()
        try backend.seedPreview(mediaID: item.id, fileURL: serverFile, data: quadrantJPEG, key: key, zoneID: zoneID)
        let transport = OwnPreviewTransport(backend: backend, zoneID: zoneID, nameKey: key, previews: localPreviews)

        let cache = ThumbnailCache(
            directory: folder.appending(path: "face-thumbs", directoryHint: .isDirectory),
            photos: nil,
            fetchOwnPreview: { mediaID in
                await transport.fetchPreview(mediaID: mediaID)
            }
        )

        let fallbackSource = FaceCropFallbackSource(face: face, usePersonAvatar: true)
        let cropped = await FaceCropFallback.loadImage(
            for: fallbackSource,
            thumbnailSource: ThumbnailSource(item: item),
            thumbnailCache: cache,
            avatars: PersonAvatarFiles(folder: folder.appending(path: "empty-avatars", directoryHint: .isDirectory))
        )
        let cgImage = try XCTUnwrap(cropped, "unnamed synced cluster face must produce a real cropped CGImage")
        let pixel = try XCTUnwrap(centrePixel(of: cgImage))
        XCTAssertGreaterThan(pixel.red, 190, "expected RED face region from top-left quadrant")
        XCTAssertLessThan(pixel.green, 70)
        XCTAssertLessThan(pixel.blue, 70)
        XCTAssertEqual(backend.fetchCount, 1)
    }

    func testNamedPersonAvatarPrefersSyncedPersonAvatarFileWithoutNetworkFetch() async throws {
        let avatars = PersonAvatarFiles(folder: folder.appending(path: "person-avatars", directoryHint: .isDirectory))
        let greenAvatar = try solidJPEG(width: 128, height: 128, red: 30, green: 225, blue: 45)
        _ = try avatars.write(greenAvatar, personID: "person-maple")

        let fetchCalled = OSAllocatedUnfairLock(initialState: false)
        let cache = ThumbnailCache(
            directory: nil,
            photos: nil,
            fetchOwnPreview: { _ in
                fetchCalled.withLock { $0 = true }
                return nil
            }
        )

        let source = FaceCropFallbackSource(
            faceID: "face-maple-1",
            mediaID: "media-maple-1",
            personID: "person-maple",
            rect: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3),
            usePersonAvatar: true
        )

        let loaded = await FaceCropFallback.loadImage(for: source, thumbnailCache: cache, avatars: avatars)
        let cgImage = try XCTUnwrap(loaded)
        let pixel = try XCTUnwrap(centrePixel(of: cgImage))
        XCTAssertGreaterThan(pixel.green, 190)
        XCTAssertLessThan(pixel.red, 70)
        XCTAssertFalse(fetchCalled.withLock({ $0 }), "existing synced PersonAvatarFiles image should satisfy named person immediately")
    }

    // MARK: - Image helpers

    private func solidCGImage(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) throws -> CGImage {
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
        return try XCTUnwrap(context.makeImage())
    }

    /// Top-Left = Red, Top-Right = Green, Bottom-Left = Blue, Bottom-Right = Yellow.
    private func makeFourQuadrantImage(size: Int) throws -> CGImage {
        let half = CGFloat(size) / 2
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // CGContext drawing coordinates have origin at bottom-left.
        // Bottom-Left = Blue
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: half, height: half))
        // Bottom-Right = Yellow
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: half, y: 0, width: half, height: half))
        // Top-Left = Red
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: half, width: half, height: half))
        // Top-Right = Green
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: half, y: half, width: half, height: half))
        return try XCTUnwrap(context.makeImage())
    }

    private func encodeJPEG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func solidJPEG(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
        try encodeJPEG(solidCGImage(width: width, height: height, red: red, green: green, blue: blue))
    }

    private func solidPNG(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try solidCGImage(width: width, height: height, red: red, green: green, blue: blue), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func centrePixel(_ image: NSImage) -> (red: Int, green: Int, blue: Int)? {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        return centrePixel(of: cgImage)
    }

    private func centrePixel(of cgImage: CGImage) -> (red: Int, green: Int, blue: Int)? {
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            let width = CGFloat(cgImage.width)
            let height = CGFloat(cgImage.height)
            context.draw(cgImage, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
            return true
        }
        return drawn ? (Int(pixel[0]), Int(pixel[1]), Int(pixel[2])) : nil
    }
}

// MARK: - Test doubles

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private final class ReinstallMockOwnPreviewBackend: OwnPreviewCloudBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var _fetchCount = 0

    var fetchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _fetchCount
    }

    func seedPreview(mediaID: String, fileURL: URL, data: Data, key: Data, zoneID: CKRecordZone.ID) throws {
        let asset = SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count, pixelWidth: 0, pixelHeight: 0)
        var syncRecord = SharedPreview.record(mediaID: mediaID, asset: asset, updatedAt: Date(timeIntervalSince1970: 0))
        syncRecord.fields[SyncSchema.idField] = .string(syncRecord.id)
        let stamped = SyncFormat.stamped(syncRecord, format: SyncFormat.current)
        let recordName = OwnPreviewTransport.recordName(mediaID: mediaID, key: key)
        guard let ckRecord = CloudKitRecordCoding.ckRecord(
            from: stamped,
            space: .ownPreviews,
            recordName: recordName,
            zoneID: zoneID,
            systemFields: nil,
            assetFile: { _ in fileURL }
        ) else {
            throw NSError(domain: "ReinstallMockOwnPreviewBackend", code: 1)
        }
        lock.lock()
        records[ckRecord.recordID] = ckRecord
        lock.unlock()
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}

    func listPresentRecordNames(in zoneID: CKRecordZone.ID) async throws -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(records.keys.filter { $0.zoneID == zoneID }.map(\.recordName))
    }

    func modifyRecords(
        saving: [CKRecord],
        deleting: [CKRecord.ID]
    ) async throws -> (saved: Set<CKRecord.ID>, deleted: Set<CKRecord.ID>) {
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
        _fetchCount += 1
        return records[id]
    }
}

private final class ReinstallMockPhotosSource: PhotosAssetSource, @unchecked Sendable {
    var status: PhotosAuthorizationStatus = .authorized
    var cloudToLocal: [String: String] = [:]
    var localOnlyData: Data?
    var networkData: Data?
    private(set) var thumbnailRequests: [String] = []
    private(set) var networkFlags: [Bool] = []

    var authorizationStatus: PhotosAuthorizationStatus { status }
    func requestAuthorization() async -> PhotosAuthorizationStatus { status }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        ReinstallPhotosObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        thumbnailRequests.append(localIdentifier)
        networkFlags.append(networkAccessAllowed)
        return networkAccessAllowed ? networkData : localOnlyData
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        nil
    }

    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] {
        var result: [String: String] = [:]
        for id in identifiers {
            if let local = cloudToLocal[id] {
                result[id] = local
            }
        }
        return result
    }
}

private final class ReinstallPhotosObservation: PhotosChangeObservation {
    func invalidate() {}
}
