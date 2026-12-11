import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// Regression tests for Item 119:
/// - iOS Optimize Storage cloud-offloaded PhotoKit assets & opportunistic
///   local micro-preview -> iCloud sharp upgrade without negative-cache poisoning;
/// - Own-zone `photosCloudIdentifier -> localIdentifier` resolution and
///   CloudKit `OwnPreviewTransport` fallback with `edition(of:)` updates;
/// - Burst-stack hidden member pre-warming at the exact 2-up tile pixel bucket;
/// - Reusable 3-state `PhoneTileLoadingView` / `PhoneTileLoadPhase` contracts.
@MainActor
final class PhoneTileLoadingAndICloudFetchTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() async throws {
        for folder in folders {
            try? FileManager.default.removeItem(at: folder)
        }
        folders.removeAll()
    }

    private func temporaryFolder(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "PhoneTile119-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(url)
        return url
    }

    private func makeJPEGData(width: Int, height: Int, red: CGFloat = 0.72, green: CGFloat = 0.45, blue: CGFloat = 0.34) throws -> Data {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    // MARK: 1. iOS Optimize Storage: cloud-offloaded asset pulls grid thumbnail over network

    func testCloudOffloadedPhotoKitAssetFallsThroughToNetworkAndCachesResult() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "may-offloaded-1", source: .photos, photosLocalIdentifier: "PH/MAY/001")
        context.insert(item)
        try context.save()

        let sharpData = try makeJPEGData(width: 600, height: 600, red: 0.2, green: 0.6, blue: 0.8)
        let mockPhotos = MockICloudPhotosSource()
        mockPhotos.localDataByID["PH/MAY/001"] = nil
        mockPhotos.cloudDataByID["PH/MAY/001"] = sharpData

        let cacheDir = temporaryFolder("offloaded-cache")
        let cache = ThumbnailCache(directory: cacheDir, photos: mockPhotos)
        let thumbnails = PhoneThumbnails(store: LibraryStore(), context: context, cache: cache)

        let first = await thumbnails.image(for: "may-offloaded-1", width: 600, height: 600)
        XCTAssertNotNil(first, "cloud-offloaded photo must load via networkAccessAllowed=true")
        XCTAssertEqual(mockPhotos.recordedRequests.map(\.networkAccess), [false, true])
        XCTAssertNotNil(thumbnails.cachedImage(for: "may-offloaded-1", width: 600, height: 600))

        // Second call hits RAM cache with zero additional PhotoKit calls.
        let second = await thumbnails.image(for: "may-offloaded-1", width: 600, height: 600)
        XCTAssertNotNil(second)
        XCTAssertEqual(mockPhotos.recordedRequests.count, 2)
    }

    // MARK: 2. Opportunistic local micro-preview surfaces immediately then upgrades sharply

    func testOpportunisticLocalMicroPreviewSurfacesBeforeSharpICloudUpgrade() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "may-micro-1", source: .photos, photosLocalIdentifier: "PH/MAY/MICRO")
        context.insert(item)
        try context.save()

        let microData = try makeJPEGData(width: 96, height: 72, red: 0.8, green: 0.3, blue: 0.2)
        let sharpData = try makeJPEGData(width: 600, height: 450, red: 0.2, green: 0.8, blue: 0.3)
        let mockPhotos = MockICloudPhotosSource()
        mockPhotos.localDataByID["PH/MAY/MICRO"] = microData
        mockPhotos.cloudDataByID["PH/MAY/MICRO"] = sharpData

        let cacheDir = temporaryFolder("micro-upgrade-cache")
        let cache = ThumbnailCache(directory: cacheDir, photos: mockPhotos)
        let thumbnails = PhoneThumbnails(store: LibraryStore(), context: context, cache: cache)

        var previewsReceived: [Int] = []
        let finalImage = await thumbnails.image(
            for: "may-micro-1",
            width: 600,
            height: 600,
            onOpportunisticPreview: { preview in
                if let cg = preview.cgImage {
                    previewsReceived.append(max(cg.width, cg.height))
                }
            }
        )

        // Wait one main-actor turn for the preview callback task if still queued.
        await Task.yield()

        let unwrapped = try XCTUnwrap(finalImage)
        XCTAssertEqual(unwrapped.cgImage?.width, 600)
        XCTAssertEqual(previewsReceived, [96], "local 96px micro-thumbnail must surface immediately before iCloud download")
        XCTAssertEqual(mockPhotos.recordedRequests.map(\.networkAccess), [false, true])

        // Disk cache holds the final sharp JPEG, not the degraded micro-preview.
        let diskFiles = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        XCTAssertEqual(diskFiles, ["may-micro-1-600x600.jpg"])
    }

    func testDegradedMicroPreviewDoesNotPoisonDiskCacheWhenICloudIsOffline() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "may-offline-micro", source: .photos, photosLocalIdentifier: "PH/MAY/OFFLINE")
        context.insert(item)
        try context.save()

        let microData = try makeJPEGData(width: 96, height: 72)
        let sharpData = try makeJPEGData(width: 600, height: 450)
        let mockPhotos = MockICloudPhotosSource()
        mockPhotos.localDataByID["PH/MAY/OFFLINE"] = microData
        mockPhotos.cloudDataByID["PH/MAY/OFFLINE"] = nil // Offline on first load

        let cacheDir = temporaryFolder("offline-micro-cache")
        let cache = ThumbnailCache(directory: cacheDir, photos: mockPhotos)
        let thumbnails = PhoneThumbnails(store: LibraryStore(), context: context, cache: cache)

        let offlineResult = await thumbnails.image(for: "may-offline-micro", width: 600, height: 600)
        XCTAssertEqual(offlineResult?.cgImage?.width, 96, "must still show micro-preview rather than blank gray when offline")
        XCTAssertNil(thumbnails.cachedImage(for: "may-offline-micro", width: 600, height: 600), "target bucket must not be poisoned by degraded preview")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? [], [])

        // Network returns -> upgrades to crisp 600px and writes disk cache.
        mockPhotos.cloudDataByID["PH/MAY/OFFLINE"] = sharpData
        let upgraded = await thumbnails.image(for: "may-offline-micro", width: 600, height: 600)
        XCTAssertEqual(upgraded?.cgImage?.width, 600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheDir.path), ["may-offline-micro-600x600.jpg"])
    }

    func testAlreadySharpLocalPhotoNeverHitsICloudNetwork() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "local-sharp-1", source: .photos, photosLocalIdentifier: "PH/LOCAL/SHARP")
        context.insert(item)
        try context.save()

        let mockPhotos = MockICloudPhotosSource()
        mockPhotos.localDataByID["PH/LOCAL/SHARP"] = try makeJPEGData(width: 600, height: 600)

        let cache = ThumbnailCache(directory: temporaryFolder("sharp-local-cache"), photos: mockPhotos)
        let thumbnails = PhoneThumbnails(store: LibraryStore(), context: context, cache: cache)

        let loaded = await thumbnails.image(for: "local-sharp-1", width: 600, height: 600)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(mockPhotos.recordedRequests.map(\.networkAccess), [false], "locally sharp photo must never trigger iCloud download")
    }

    // MARK: 3. Own-zone cloudIdentifier -> localIdentifier resolution & CloudKit fallback

    func testOwnZonePhotoResolvesCloudIdentifierToLocalPhotoKitBeforeCloudKitPreview() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let ownItem = MediaItem(id: "aug-burst-2", source: .file)
        ownItem.ownerAccountID = MomentsAccount.localID
        ownItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownItem.photosCloudIdentifier = "CLOUD/AUG/BURST2"
        context.insert(ownItem)
        try context.save()

        let mockPhotos = MockICloudPhotosSource()
        mockPhotos.cloudDataByID["PH/AUG/BURST2"] = try makeJPEGData(width: 600, height: 600)

        actor Counter {
            var previewFetches = 0
            var cloudLookups = 0
            func bumpPreview() { previewFetches += 1 }
            func bumpCloudLookup() { cloudLookups += 1 }
            func snapshot() -> (Int, Int) { (previewFetches, cloudLookups) }
        }
        let counter = Counter()

        let cache = ThumbnailCache(directory: temporaryFolder("cloud-id-resolve-cache"), photos: mockPhotos)
        let thumbnails = PhoneThumbnails(
            store: LibraryStore(),
            context: context,
            cache: cache,
            fetchOwnPreview: { _ in
                await counter.bumpPreview()
                return nil
            },
            resolveCloudIdentifier: { cloudID in
                await counter.bumpCloudLookup()
                return cloudID == "CLOUD/AUG/BURST2" ? "PH/AUG/BURST2" : nil
            }
        )

        let loaded = await thumbnails.image(for: "aug-burst-2", width: 600, height: 600)
        XCTAssertNotNil(loaded, "own-zone photo must resolve via photosCloudIdentifier -> localIdentifier on this iPhone")
        let (previewFetches, cloudLookups) = await counter.snapshot()
        XCTAssertEqual(cloudLookups, 1)
        XCTAssertEqual(previewFetches, 0, "resolved local/iCloud PhotoKit photo need not fetch OwnPreviewTransport")
    }

    func testOwnZonePhotoFallsBackToCloudKitPreviewAndBumpsEditionWhenPhotoKitReturnsNil() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let previewFiles = SharedPreviewFiles(folder: temporaryFolder("own-fallback-previews"))
        let jpegData = try makeJPEGData(width: 500, height: 500)

        let ownItem = MediaItem(id: "aug-fallback-1", source: .file)
        ownItem.ownerAccountID = MomentsAccount.localID
        ownItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownItem.photosCloudIdentifier = "CLOUD/AUG/MISSING_ON_PHONE"
        context.insert(ownItem)
        try context.save()

        let mockPhotos = MockICloudPhotosSource()
        // PhotoKit returns nil for both local and cloud requests (e.g. deleted from iPhone Photos).
        let cache = ThumbnailCache(directory: temporaryFolder("own-fallback-cache"), photos: mockPhotos)
        let thumbnails = PhoneThumbnails(
            store: LibraryStore(),
            context: context,
            cache: cache,
            fetchOwnPreview: { mediaID in
                try? previewFiles.write(jpegData, mediaID: mediaID)
            },
            resolveCloudIdentifier: { _ in "PH/DELETED/ON/PHONE" }
        )

        let editionBefore = thumbnails.edition(of: "aug-fallback-1")
        let loaded = await thumbnails.image(for: "aug-fallback-1", width: 400, height: 400)
        XCTAssertNotNil(loaded, "must fall back to OwnPreviewTransport when PhotoKit returns nil")
        XCTAssertGreaterThan(thumbnails.edition(of: "aug-fallback-1"), editionBefore)
    }

    // MARK: 4. No permanent negative caching + explicit retry & network recovery

    func testTransientFailureNeverPoisonsCacheAndRecoversOnRetryOrNetworkReturn() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "may-retry-1", source: .photos, photosLocalIdentifier: "PH/MAY/RETRY")
        context.insert(item)
        try context.save()

        let mockPhotos = MockICloudPhotosSource()
        // Both local and network fail while hotspot is down.
        let cache = ThumbnailCache(directory: temporaryFolder("retry-cache"), photos: mockPhotos)
        let thumbnails = PhoneThumbnails(store: LibraryStore(), context: context, cache: cache)

        let first = await thumbnails.image(for: "may-retry-1", width: 400, height: 400)
        XCTAssertNil(first)

        // Network returns and user taps Retry -> edition bumps and image loads cleanly.
        mockPhotos.cloudDataByID["PH/MAY/RETRY"] = try makeJPEGData(width: 400, height: 400)
        let edBefore = thumbnails.edition(of: "may-retry-1")
        thumbnails.retry(photoID: "may-retry-1")
        XCTAssertEqual(thumbnails.edition(of: "may-retry-1"), edBefore + 1)

        let recovered = await thumbnails.image(for: "may-retry-1", width: 400, height: 400)
        XCTAssertNotNil(recovered)

        // Second transient photo recovers automatically via retryMissingSyncedPreviews() when network returns.
        let item2 = MediaItem(id: "may-retry-2", source: .photos, photosLocalIdentifier: "PH/MAY/RETRY2")
        context.insert(item2)
        try context.save()

        let secondMiss = await thumbnails.image(for: "may-retry-2", width: 400, height: 400)
        XCTAssertNil(secondMiss)
        let ed2Before = thumbnails.edition(of: "may-retry-2")
        thumbnails.retryMissingSyncedPreviews()
        XCTAssertEqual(thumbnails.edition(of: "may-retry-2"), ed2Before + 1)
    }

    // MARK: 5. Burst-stack hidden member pre-warming

    func testBurstStackPrewarmWarmsHiddenMembersAtExpanded2UpPixelSize() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let previewFiles = SharedPreviewFiles(folder: temporaryFolder("burst-previews"))
        let jpegData = try makeJPEGData(width: 600, height: 600)

        for id in ["burst-1", "burst-2", "burst-3"] {
            let item = MediaItem(id: id, source: .file)
            item.ownerAccountID = MomentsAccount.localID
            item.sourceRaw = SyncModelCoding.sharedSourceRaw
            context.insert(item)
        }
        try context.save()

        let collapsedSlot = ChapterDaySlot(photoID: "burst-1", stackID: "stack-aug-1", memberIDs: ["burst-1", "burst-2", "burst-3"])
        let standaloneSlot = ChapterDaySlot(photoID: "solo-1", stackID: nil, memberIDs: ["solo-1"])

        XCTAssertEqual(ChapterReadBurstPrewarm.hiddenMemberIDs(for: collapsedSlot), ["burst-2", "burst-3"])
        XCTAssertEqual(ChapterReadBurstPrewarm.hiddenMemberIDs(for: standaloneSlot), [])
        XCTAssertEqual(ChapterReadBurstPrewarm.hiddenMemberIDs(for: nil), [])

        let cache = ThumbnailCache(directory: temporaryFolder("burst-cache"), photos: nil)
        let thumbnails = PhoneThumbnails(
            store: LibraryStore(),
            context: context,
            cache: cache,
            fetchOwnPreview: { mediaID in
                try? previewFiles.write(jpegData, mediaID: mediaID)
            }
        )

        let scale: CGFloat = 3
        await thumbnails.prefetch(
            photoIDs: ChapterReadBurstPrewarm.hiddenMemberIDs(for: collapsedSlot),
            size: ChapterReadBurstPrewarm.expandedPairTileSize,
            scale: scale
        )

        XCTAssertNotNil(
            thumbnails.cachedImage(for: "burst-2", size: ChapterReadBurstPrewarm.expandedPairTileSize, scale: scale),
            "2nd burst photo must be warm in RAM at the exact 2-up pixel size before expanding"
        )
        XCTAssertNotNil(
            thumbnails.cachedImage(for: "burst-3", size: ChapterReadBurstPrewarm.expandedPairTileSize, scale: scale),
            "3rd burst photo must be warm in RAM at the exact 2-up pixel size before expanding"
        )
    }

    // MARK: 6. Reusable 3-state PhoneTileLoadingView & cloud-backing detection

    func testPhoneTileLoadingViewPhasesAndCloudBackingDetection() throws {
        XCTAssertEqual(PhoneTileLoadingView.cloudIndicatorDelay, .milliseconds(350))
        XCTAssertEqual(PhoneTileLoadPhase.loading(isFromCloud: true), PhoneTileLoadPhase.loading(isFromCloud: true))
        XCTAssertNotEqual(PhoneTileLoadPhase.loading(isFromCloud: true), PhoneTileLoadPhase.loading(isFromCloud: false))
        XCTAssertNotEqual(PhoneTileLoadPhase.loading(isFromCloud: true), PhoneTileLoadPhase.failed)

        // Verify all 3-state view variants instantiate cleanly for hosting.
        _ = PhoneTileLoadingView(phase: .loading(isFromCloud: true))
        _ = PhoneTileLoadingView(phase: .loading(isFromCloud: false))
        _ = PhoneTileLoadingView(phase: .failed, showsRetryButton: false)
        _ = PhoneTileLoadingView(phase: .failed, showsRetryButton: true, onRetry: {})
        _ = PhoneTileCloudPill(isFromCloud: true, onPhoto: true)
        _ = PhoneTileUpgradingOverlay(isUpgrading: true)
        _ = PhoneTileRetryButton(action: {})

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let syncedItem = MediaItem(id: "cloud-synced", source: .file)
        syncedItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        let photosItem = MediaItem(id: "cloud-photos", source: .photos, photosLocalIdentifier: "PH/1")
        let demoItem = MediaItem(id: "demo-local", source: .file)
        demoItem.sourceRaw = "demo"
        context.insert(syncedItem)
        context.insert(photosItem)
        context.insert(demoItem)
        try context.save()

        let thumbnails = PhoneThumbnails(
            store: LibraryStore(),
            context: context,
            cache: ThumbnailCache(directory: nil, photos: nil)
        )
        XCTAssertTrue(thumbnails.mayLoadFromCloud(for: "cloud-synced"))
        XCTAssertTrue(thumbnails.mayLoadFromCloud(for: "cloud-photos"))
        XCTAssertFalse(thumbnails.mayLoadFromCloud(for: "demo-local"))
    }
}

private final class MockICloudPhotosSource: PhotosAssetSource, @unchecked Sendable {
    struct Request: Equatable {
        let localIdentifier: String
        let networkAccess: Bool
    }

    var status: PhotosAuthorizationStatus = .authorized
    var localDataByID: [String: Data] = [:]
    var cloudDataByID: [String: Data] = [:]
    private let lock = NSLock()
    private var _recordedRequests: [Request] = []

    var recordedRequests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedRequests
    }

    var authorizationStatus: PhotosAuthorizationStatus { status }
    func requestAuthorization() async -> PhotosAuthorizationStatus { status }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        MockObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        lock.lock()
        _recordedRequests.append(Request(localIdentifier: localIdentifier, networkAccess: networkAccessAllowed))
        lock.unlock()
        if networkAccessAllowed {
            return cloudDataByID[localIdentifier]
        }
        return localDataByID[localIdentifier]
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        nil
    }
}

private final class MockObservation: PhotosChangeObservation {
    func invalidate() {}
}
