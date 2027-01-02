#if os(macOS)
import AppKit
private typealias PlatformImage = NSImage
#else
import UIKit
private typealias PlatformImage = UIImage
#endif
import CoreLocation
import Foundation
import MomentsCore
@preconcurrency import Photos

#if os(macOS)
typealias PhotoKitRequestedImage = NSImage
#else
typealias PhotoKitRequestedImage = UIImage
#endif

/// The process-wide boundary for the system library. A test can inject a
/// PhotosAssetSource or a cached asset and an image requester, but can never
/// fall back to the user's library, even if Photos access was already granted.
struct PhotoKitAccess: Sendable {
    static let isEnabled = !TestDataIsolationGuard.isTestProcess
    static let system = PhotoKitAccess()

    private let readStatus: @Sendable () -> PHAuthorizationStatus
    private let requestAccess: @Sendable () async -> PHAuthorizationStatus

    init(
        readStatus: @escaping @Sendable () -> PHAuthorizationStatus = {
            PHPhotoLibrary.authorizationStatus(for: .readWrite)
        },
        requestAccess: @escaping @Sendable () async -> PHAuthorizationStatus = {
            await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
    ) {
        self.readStatus = readStatus
        self.requestAccess = requestAccess
    }

    var authorizationStatus: PHAuthorizationStatus {
        Self.isEnabled ? readStatus() : .denied
    }

    func requestAuthorization() async -> PHAuthorizationStatus {
        guard Self.isEnabled else { return .denied }
        return await requestAccess()
    }

    static func asset(for localIdentifier: String) -> PHAsset? {
        guard isEnabled else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
    }
}

/// The two `PHImageManager` calls an image load needs, so tests can stand in
/// for PhotoKit and see which requests were cancelled.
protocol PhotoKitImageRequesting: AnyObject, Sendable {
    func requestImage(
        for asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode,
        deliveryMode: PHImageRequestOptionsDeliveryMode,
        networkAccessAllowed: Bool,
        resultHandler: @escaping (PhotoKitRequestedImage?, [AnyHashable: Any]?) -> Void
    ) -> PHImageRequestID
    func cancelImageRequest(_ requestID: PHImageRequestID)
}

/// The system's caching image manager behind `PhotoKitImageRequesting`.
private final class SystemPhotoKitImageRequester: PhotoKitImageRequesting, @unchecked Sendable {
    private let manager = PHCachingImageManager()

    func requestImage(
        for asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode,
        deliveryMode: PHImageRequestOptionsDeliveryMode,
        networkAccessAllowed: Bool,
        resultHandler: @escaping (PhotoKitRequestedImage?, [AnyHashable: Any]?) -> Void
    ) -> PHImageRequestID {
        let options = PHImageRequestOptions()
        options.deliveryMode = deliveryMode
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = networkAccessAllowed
        options.isSynchronous = false
        return manager.requestImage(for: asset, targetSize: targetSize, contentMode: contentMode, options: options, resultHandler: resultHandler)
    }

    func cancelImageRequest(_ requestID: PHImageRequestID) {
        manager.cancelImageRequest(requestID)
    }
}

/// One `requestImage` call tied to the Swift task that awaits it: when the
/// task is cancelled (a grid cell scrolled away), PhotoKit's request is
/// cancelled too and the awaiting code resumes at once. Without this every
/// request a fling started, iCloud downloads included, ran to the end and
/// the cells left on screen waited behind them.
final class PendingPhotoKitImageRequest<Result: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result, Never>?
    private var requestID: PHImageRequestID?
    private var isCancelled = false
    private var isFinished = false
    /// PhotoKit delivered its final callback, so its request needs no cancel.
    private var isFinishedByPhotoKit = false
    private let cancelledResult: Result
    private let cancelRequest: @Sendable (PHImageRequestID) -> Void

    init(cancelledResult: Result, cancelRequest: @escaping @Sendable (PHImageRequestID) -> Void) {
        self.cancelledResult = cancelledResult
        self.cancelRequest = cancelRequest
    }

    /// Keeps the continuation; false (and resumed) when the task was
    /// cancelled before the request started, so nothing is asked of PhotoKit.
    func attach(_ continuation: CheckedContinuation<Result, Never>) -> Bool {
        lock.lock()
        if isCancelled {
            isFinished = true
            lock.unlock()
            continuation.resume(returning: cancelledResult)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    /// Records PhotoKit's request, cancelling it at once if the task was
    /// cancelled while it was being made.
    func started(_ requestID: PHImageRequestID) {
        lock.lock()
        self.requestID = requestID
        let cancelNow = isCancelled && !isFinishedByPhotoKit
        lock.unlock()
        if cancelNow { cancelRequest(requestID) }
    }

    /// PhotoKit's final callback; later callbacks are ignored.
    func finish(_ result: Result) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        isFinishedByPhotoKit = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: result)
    }

    /// The awaiting task was cancelled: cancel PhotoKit's request (if it is
    /// still running) and resume the task without waiting for PhotoKit.
    func cancel() {
        lock.lock()
        isCancelled = true
        let requestID = isFinishedByPhotoKit ? nil : self.requestID
        var continuation: CheckedContinuation<Result, Never>?
        if !isFinished {
            isFinished = true
            continuation = self.continuation
            self.continuation = nil
        }
        lock.unlock()
        if let requestID { cancelRequest(requestID) }
        continuation?.resume(returning: cancelledResult)
    }
}

/// Implemented by `PhotoKitAssetSource` (and test doubles exercising the
/// direct `CGImage` path) to declare that `thumbnailImage` is authoritative
/// and `ThumbnailCache` should never fall back to `thumbnailData` on a miss.
protocol DirectThumbnailImageSource: AnyObject {}

public final class PhotoKitAssetSource: NSObject, PhotosAssetSource, DirectThumbnailImageSource, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    /// One source for every image load that has no source of its own. Each
    /// instance builds a PHCachingImageManager, which is too costly per photo.
    public static let shared = PhotoKitAssetSource()
    private static let enrichmentQueue = DispatchQueue(
        label: "com.momentsphotomemory.Moments.photokit-enrich",
        qos: .utility,
        attributes: .concurrent
    )

    private let access: PhotoKitAccess
    private let imageRequester: (any PhotoKitImageRequesting)?
    private var changeHandlers: [UUID: @Sendable (PhotosChangeEvent) -> Void] = [:]
    private var observedFetchResult: PHFetchResult<PHAsset>?
    private var assetCache: [String: PHAsset] = [:]
    private let lock = NSLock()

    public override convenience init() {
        self.init(imageRequester: PhotoKitAccess.isEnabled ? SystemPhotoKitImageRequester() : nil)
    }

    init(imageRequester: (any PhotoKitImageRequesting)?, access: PhotoKitAccess = .system) {
        self.imageRequester = imageRequester
        self.access = access
        super.init()
    }

    public var authorizationStatus: PhotosAuthorizationStatus {
        Self.mapAuthorization(access.authorizationStatus)
    }

    public func requestAuthorization() async -> PhotosAuthorizationStatus {
        Self.mapAuthorization(await access.requestAuthorization())
    }

    public func fetchAlbums() async throws -> [PhotosAlbumDescriptor] {
        guard PhotoKitAccess.isEnabled else { return [] }
        var albums: [PhotosAlbumDescriptor] = []
        let sources: [(PHAssetCollectionType, PHAssetCollectionSubtype)] = [
            (.album, .albumRegular),
            (.smartAlbum, .smartAlbumUserLibrary)
        ]
        for (type, subtype) in sources {
            let collections = PHAssetCollection.fetchAssetCollections(with: type, subtype: subtype, options: nil)
            collections.enumerateObjects { collection, _, _ in
                guard let title = collection.localizedTitle, !title.isEmpty else { return }
                albums.append(PhotosAlbumDescriptor(localIdentifier: collection.localIdentifier, title: title))
            }
        }
        return albums.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func fetchPHAssets(selection: PhotosImportSelection) -> [PHAsset] {
        guard PhotoKitAccess.isEnabled else { return [] }
        switch selection {
        case .all:
            return Self.collect(PHAsset.fetchAssets(with: nil as PHFetchOptions?))
        case .identifiers(let identifiers):
            return Self.chunks(identifiers).flatMap {
                Self.collect(PHAsset.fetchAssets(withLocalIdentifiers: $0, options: nil))
            }
        case .dateRange(let start, let end):
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", start as NSDate, end as NSDate)
            return Self.collect(PHAsset.fetchAssets(with: options))
        case .albums(let identifiers):
            var seen = Set<String>()
            var values: [PHAsset] = []
            let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: identifiers, options: nil)
            collections.enumerateObjects { collection, _, _ in
                let result = PHAsset.fetchAssets(in: collection, options: nil)
                result.enumerateObjects { asset, _, _ in
                    if seen.insert(asset.localIdentifier).inserted { values.append(asset) }
                }
            }
            return values
        }
    }

    public func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        let assets = fetchPHAssets(selection: selection)
        lock.withLock { assetCache = Self.assetCacheDictionary(from: assets) }
        let cloudIdentifiers = Self.cloudIdentifiers(for: assets.map(\.localIdentifier))
        let albumIdentifiers: [String]
        if case .albums(let selected) = selection {
            albumIdentifiers = selected
        } else {
            albumIdentifiers = []
        }
        return assets.map { asset in
            Self.descriptor(
                asset,
                cloudIdentifier: cloudIdentifiers[asset.localIdentifier],
                albumIdentifiers: albumIdentifiers,
                includeOriginalFilename: true
            )
        }
    }

    public func fetchLightweightAssets(selection: PhotosImportSelection, includesScreenshots: Bool) async throws -> [PhotosAssetDescriptor] {
        let assets = fetchPHAssets(selection: selection)
        lock.withLock { assetCache = Self.assetCacheDictionary(from: assets) }
        let albumIdentifiers: [String]
        if case .albums(let selected) = selection {
            albumIdentifiers = selected
        } else {
            albumIdentifiers = []
        }
        var descriptors: [PhotosAssetDescriptor] = []
        descriptors.reserveCapacity(assets.count)
        for asset in assets {
            if !includesScreenshots && asset.mediaSubtypes.contains(.photoScreenshot) { continue }
            guard !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(
                localIdentifier: asset.localIdentifier,
                cloudIdentifier: nil
            ) else { continue }
            descriptors.append(Self.descriptor(
                asset,
                cloudIdentifier: nil,
                albumIdentifiers: albumIdentifiers,
                includeOriginalFilename: false
            ))
        }
        return descriptors
    }

    public func enrichAssets(_ assets: [PhotosAssetDescriptor]) async throws -> [PhotosAssetDescriptor] {
        guard PhotoKitAccess.isEnabled, !assets.isEmpty else { return [] }
        try Task.checkCancellation()
        let identifiers = assets.map(\.localIdentifier)
        let cloudChunks = try await Self.mapOffCooperativePool(Self.chunks(identifiers), maxConcurrency: 1) { chunk in
            Self.cloudIdentifiersForChunk(chunk)
        }
        var cloudIDs: [String: String] = [:]
        cloudIDs.reserveCapacity(identifiers.count)
        for chunkMap in cloudChunks {
            cloudIDs.merge(chunkMap) { _, latest in latest }
        }
        var resolvedPHAssets: [String: PHAsset] = [:]
        resolvedPHAssets.reserveCapacity(assets.count)
        var missingIDs: [String] = []
        lock.withLock {
            for id in identifiers {
                if let cached = assetCache[id] {
                    resolvedPHAssets[id] = cached
                } else {
                    missingIDs.append(id)
                }
            }
        }
        if !missingIDs.isEmpty {
            let fetchedMissing = try await Self.mapOffCooperativePool(Self.chunks(missingIDs), maxConcurrency: 1) { chunk in
                Self.collect(PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil))
            }
            for batch in fetchedMissing {
                for asset in batch {
                    resolvedPHAssets[asset.localIdentifier] = asset
                }
            }
        }
        let phAssetsSnapshot = resolvedPHAssets
        let filenamePairs: [(String, String?)] = try await Self.mapOffCooperativePool(identifiers, maxConcurrency: 4) { id in
            guard let phAsset = phAssetsSnapshot[id] else { return (id, nil) }
            return (id, Self.originalFilename(for: phAsset))
        }
        var filenames: [String: String] = [:]
        filenames.reserveCapacity(filenamePairs.count)
        for (id, name) in filenamePairs {
            if let name { filenames[id] = name }
        }
        return assets.map { asset in
            PhotosAssetDescriptor(
                localIdentifier: asset.localIdentifier,
                cloudIdentifier: asset.cloudIdentifier ?? cloudIDs[asset.localIdentifier],
                creationDate: asset.creationDate,
                modificationDate: asset.modificationDate,
                location: asset.location,
                mediaType: asset.mediaType,
                mediaSubtypes: asset.mediaSubtypes,
                duration: asset.duration,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                isFavorite: asset.isFavorite,
                albumIdentifiers: asset.albumIdentifiers,
                originalFilename: asset.originalFilename ?? filenames[asset.localIdentifier]
            )
        }
    }

    /// Fast preview count running off the main thread: enumerates PhotoKit fetch results
    /// directly without per-asset `PHAssetResource.assetResources(for:)` or cloud-ID lookups.
    public func previewCount(selection: PhotosImportSelection, includesScreenshots: Bool) async throws -> (count: Int, screenshotCount: Int) {
        guard PhotoKitAccess.isEnabled else { return (0, 0) }
        let worker = Task.detached(priority: .userInitiated) { () throws -> (count: Int, screenshotCount: Int) in
            var count = 0
            var screenshotCount = 0
            var seen = Set<String>()
            switch selection {
            case .all:
                try Self.countAssets(
                    PHAsset.fetchAssets(with: nil as PHFetchOptions?),
                    includesScreenshots: includesScreenshots,
                    deduplicate: false,
                    seen: &seen,
                    count: &count,
                    screenshotCount: &screenshotCount
                )
            case .identifiers(let identifiers):
                for chunk in Self.chunks(identifiers) {
                    try Task.checkCancellation()
                    try Self.countAssets(
                        PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil),
                        includesScreenshots: includesScreenshots,
                        deduplicate: true,
                        seen: &seen,
                        count: &count,
                        screenshotCount: &screenshotCount
                    )
                }
            case .dateRange(let start, let end):
                let options = PHFetchOptions()
                options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", start as NSDate, end as NSDate)
                try Self.countAssets(
                    PHAsset.fetchAssets(with: options),
                    includesScreenshots: includesScreenshots,
                    deduplicate: false,
                    seen: &seen,
                    count: &count,
                    screenshotCount: &screenshotCount
                )
            case .albums(let identifiers):
                let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: identifiers, options: nil)
                var albums: [PHAssetCollection] = []
                collections.enumerateObjects { collection, _, _ in albums.append(collection) }
                for album in albums {
                    try Task.checkCancellation()
                    try Self.countAssets(
                        PHAsset.fetchAssets(in: album, options: nil),
                        includesScreenshots: includesScreenshots,
                        deduplicate: true,
                        seen: &seen,
                        count: &count,
                        screenshotCount: &screenshotCount
                    )
                }
            }
            return (count: count, screenshotCount: screenshotCount)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func countAssets(
        _ result: PHFetchResult<PHAsset>,
        includesScreenshots: Bool,
        deduplicate: Bool,
        seen: inout Set<String>,
        count: inout Int,
        screenshotCount: inout Int
    ) throws {
        var included = 0
        var screenshots = 0
        var localSeen: Set<String> = []
        if deduplicate {
            swap(&localSeen, &seen)
        }
        defer {
            if deduplicate {
                swap(&seen, &localSeen)
            }
        }
        result.enumerateObjects { asset, index, stop in
            if (index & 1023) == 0, Task.isCancelled {
                stop.pointee = true
                return
            }
            let localID = asset.localIdentifier
            if deduplicate, !localSeen.insert(localID).inserted { return }
            guard !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(
                localIdentifier: localID,
                cloudIdentifier: nil
            ) else { return }
            if !includesScreenshots && asset.mediaSubtypes.contains(.photoScreenshot) {
                screenshots += 1
            } else {
                included += 1
            }
        }
        try Task.checkCancellation()
        count += included
        screenshotCount += screenshots
    }

    public func filterLocalIdentifiers(_ identifiers: [String], in selection: PhotosImportSelection) async throws -> [String] {
        guard PhotoKitAccess.isEnabled, !identifiers.isEmpty else { return [] }
        let wanted = Set(identifiers)
        let assets: [PHAsset]
        switch selection {
        case .all:
            // A big iCloud sync can name thousands of new assets.
            assets = Self.chunks(identifiers).flatMap { Self.collect(PHAsset.fetchAssets(withLocalIdentifiers: $0, options: nil)) }
        case .identifiers(let selected):
            let selectedIDs = wanted.intersection(Set(selected))
            assets = Self.chunks(Array(selectedIDs)).flatMap { Self.collect(PHAsset.fetchAssets(withLocalIdentifiers: $0, options: nil)) }
        case .dateRange(let start, let end):
            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "localIdentifier IN %@ AND creationDate >= %@ AND creationDate <= %@",
                identifiers,
                start as NSDate,
                end as NSDate
            )
            assets = Self.collect(PHAsset.fetchAssets(with: options))
        case .albums(let albumIdentifiers):
            var values: [PHAsset] = []
            var seen = Set<String>()
            let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: albumIdentifiers, options: nil)
            collections.enumerateObjects { collection, _, _ in
                let options = PHFetchOptions()
                options.predicate = NSPredicate(format: "localIdentifier IN %@", identifiers)
                let result = PHAsset.fetchAssets(in: collection, options: options)
                result.enumerateObjects { asset, _, _ in
                    if wanted.contains(asset.localIdentifier), seen.insert(asset.localIdentifier).inserted {
                        values.append(asset)
                    }
                }
            }
            assets = values
        }
        lock.lock()
        for asset in assets { assetCache[asset.localIdentifier] = asset }
        lock.unlock()
        // Screenshots are left out unless asked for (`PhotosAssetDescriptor.isSkippedOnImport`).
        let skipsScreenshots = !ScreenshotImportChoice.includesScreenshots()
        let found = Set(assets.filter { !skipsScreenshots || !$0.mediaSubtypes.contains(.photoScreenshot) }.map(\.localIdentifier))
        return identifiers.filter(found.contains)
    }

    /// Identifiers and dates only: no cloud identifiers and nothing cached,
    /// so a library of 50,000 is one quick pass. Runs off the main thread.
    public func importableAssets(in selection: PhotosImportSelection) async throws -> [PhotosLibraryCandidate] {
        guard authorizationStatus.canRead else { return [] }
        var candidates: [PhotosLibraryCandidate] = []
        var seen = Set<String>()
        switch selection {
        case .all:
            Self.collectCandidates(PHAsset.fetchAssets(with: nil as PHFetchOptions?), into: &candidates, seen: &seen)
        case .identifiers(let identifiers):
            for chunk in Self.chunks(identifiers) {
                try Task.checkCancellation()
                Self.collectCandidates(PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil), into: &candidates, seen: &seen)
            }
        case .dateRange(let start, let end):
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", start as NSDate, end as NSDate)
            Self.collectCandidates(PHAsset.fetchAssets(with: options), into: &candidates, seen: &seen)
        case .albums(let identifiers):
            let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: identifiers, options: nil)
            var albums: [PHAssetCollection] = []
            collections.enumerateObjects { collection, _, _ in albums.append(collection) }
            for album in albums {
                try Task.checkCancellation()
                Self.collectCandidates(PHAsset.fetchAssets(in: album, options: nil), into: &candidates, seen: &seen)
            }
        }
        return candidates
    }

    /// Screenshots are left out unless asked for (`PhotosAssetDescriptor.isSkippedOnImport`).
    private static func collectCandidates(
        _ result: PHFetchResult<PHAsset>,
        into candidates: inout [PhotosLibraryCandidate],
        seen: inout Set<String>
    ) {
        var found: [PhotosLibraryCandidate] = []
        found.reserveCapacity(result.count)
        let skipsScreenshots = !ScreenshotImportChoice.includesScreenshots()
        result.enumerateObjects { asset, _, _ in
            guard !skipsScreenshots || !asset.mediaSubtypes.contains(.photoScreenshot) else { return }
            found.append(PhotosLibraryCandidate(localIdentifier: asset.localIdentifier, creationDate: asset.creationDate))
        }
        for candidate in found where seen.insert(candidate.localIdentifier).inserted {
            candidates.append(candidate)
        }
    }

    public func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        let token = PhotoKitChangeObservation(source: self, handler: handler)
        guard PhotoKitAccess.isEnabled else { return token }
        lock.lock()
        changeHandlers[token.id] = handler
        if observedFetchResult == nil {
            observedFetchResult = PHAsset.fetchAssets(with: nil as PHFetchOptions?)
        }
        lock.unlock()
        PHPhotoLibrary.shared().register(self)
        return token
    }

    /// Maximum long edge (in pixels) requested from PhotoKit for aspect-fill
    /// thumbnails so extreme panoramas and tall screenshots decode sharply
    /// without triggering out-of-memory spikes.
    static let maxThumbnailLongEdge: CGFloat = 4096

    /// Computes PhotoKit request parameters that preserve crisp short-edge
    /// pixels for aspect-fill tiles while bounding the long edge at `maxLongEdge`.
    static func clampedThumbnailRequest(
        assetPixelWidth: Int,
        assetPixelHeight: Int,
        targetSize: CGSize,
        maxLongEdge: CGFloat = maxThumbnailLongEdge
    ) -> (targetSize: CGSize, contentMode: PHImageContentMode) {
        let targetW = max(1, targetSize.width)
        let targetH = max(1, targetSize.height)
        let clampedBox = CGSize(width: min(targetW, maxLongEdge), height: min(targetH, maxLongEdge))
        guard assetPixelWidth > 0, assetPixelHeight > 0 else {
            return (clampedBox, .aspectFill)
        }
        let srcW = CGFloat(assetPixelWidth)
        let srcH = CGFloat(assetPixelHeight)
        let fillScale = min(1, max(clampedBox.width / srcW, clampedBox.height / srcH))
        let resultingLongEdge = max(srcW, srcH) * fillScale
        if resultingLongEdge > maxLongEdge {
            // Aspect-fill would exceed the memory cap (e.g. 12000x800 panorama);
            // bounding the long edge via .aspectFit yields ~4096x273 instead of
            // a 44px-tall micro-strip or a 12000px full decode.
            return (CGSize(width: maxLongEdge, height: maxLongEdge), .aspectFit)
        }
        return (clampedBox, .aspectFill)
    }

    public func thumbnailData(
        forLocalIdentifier localIdentifier: String,
        targetSize: CGSize,
        networkAccessAllowed: Bool
    ) async throws -> Data? {
        #if DEBUG && os(macOS)
        // The stress library's made-up assets: asking PhotoKit about them
        // could raise the access prompt on a test Mac.
        if StressLibrary.isSynthetic(localIdentifier) { return nil }
        #endif
        guard let asset = cachedAsset(for: localIdentifier)
            ?? PhotoKitAccess.asset(for: localIdentifier) else { return nil }
        let params = Self.clampedThumbnailRequest(
            assetPixelWidth: asset.pixelWidth,
            assetPixelHeight: asset.pixelHeight,
            targetSize: targetSize
        )
        let image = try await bestImage(for: asset, targetSize: params.targetSize, contentMode: params.contentMode, networkAccessAllowed: networkAccessAllowed)
        #if os(macOS)
        return image?.tiffRepresentation.flatMap {
            NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:])
        }
        #else
        return image.map(Self.upright)?.pngData()
        #endif
    }

    public func thumbnailImage(
        forLocalIdentifier localIdentifier: String,
        targetSize: CGSize,
        networkAccessAllowed: Bool
    ) async -> CGImage? {
        #if DEBUG && os(macOS)
        if StressLibrary.isSynthetic(localIdentifier) { return nil }
        #endif
        guard let asset = cachedAsset(for: localIdentifier)
            ?? PhotoKitAccess.asset(for: localIdentifier) else { return nil }
        let params = Self.clampedThumbnailRequest(
            assetPixelWidth: asset.pixelWidth,
            assetPixelHeight: asset.pixelHeight,
            targetSize: targetSize
        )
        guard let image = try? await bestImage(for: asset, targetSize: params.targetSize, contentMode: params.contentMode, networkAccessAllowed: networkAccessAllowed) else { return nil }
        return Self.cgImage(from: image)
    }

    /// What is on this device, never downloaded. `isCurrent` is false for the
    /// small version Photos keeps of a picture that is in iCloud: it can be
    /// older than the photo's last edit.
    func localPicture(forLocalIdentifier localIdentifier: String, targetSize: CGSize) async -> (image: CGImage, isCurrent: Bool)? {
        #if DEBUG && os(macOS)
        if StressLibrary.isSynthetic(localIdentifier) { return nil }
        #endif
        guard let asset = cachedAsset(for: localIdentifier)
            ?? PhotoKitAccess.asset(for: localIdentifier) else { return nil }
        let params = Self.clampedThumbnailRequest(
            assetPixelWidth: asset.pixelWidth,
            assetPixelHeight: asset.pixelHeight,
            targetSize: targetSize
        )
        let size = CGSize(width: max(1, params.targetSize.width), height: max(1, params.targetSize.height))
        let full = await request(asset, targetSize: size, contentMode: params.contentMode, deliveryMode: .highQualityFormat, networkAccessAllowed: false)
        if let image = full.image { return Self.cgImage(from: image).map { ($0, !full.isInCloud) } }
        guard !Task.isCancelled, full.isInCloud else { return nil }
        let small = await request(asset, targetSize: size, contentMode: params.contentMode, deliveryMode: .fastFormat, networkAccessAllowed: false)
        return small.image.flatMap(Self.cgImage).map { ($0, false) }
    }

    #if os(macOS)
    static func cgImage(from image: NSImage) -> CGImage? {
        if image.size.width > 0, image.size.height > 0 {
            var proposedRect = CGRect(origin: .zero, size: image.size)
            if let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
                return cgImage
            }
        }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    #else
    static func cgImage(from image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cgImage = image.cgImage {
            return cgImage
        }
        guard image.size.width > 0, image.size.height > 0 else { return image.cgImage }
        return Self.upright(image).cgImage
    }

    /// PhotoKit can hand back a `UIImage` that is turned by its
    /// `imageOrientation` (or backed by a `CIImage` without a `cgImage`);
    /// drawing it upright at the same pixel size preserves orientation and
    /// wide-gamut color space.
    private static func upright(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up || image.cgImage == nil else { return image }
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(at: .zero)
        }
    }
    #endif

    /// Like Photos, only a photo someone opens is downloaded from iCloud.
    /// Without network access a photo whose full size is not on this Mac
    /// (Optimize Mac Storage) comes from the smaller copy Photos keeps here.
    private func bestImage(
        for asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode,
        networkAccessAllowed: Bool
    ) async throws -> PlatformImage? {
        let size = CGSize(width: max(1, targetSize.width), height: max(1, targetSize.height))
        let full = await request(asset, targetSize: size, contentMode: contentMode, deliveryMode: .highQualityFormat, networkAccessAllowed: networkAccessAllowed)
        if let image = full.image { return image }
        guard !Task.isCancelled, !networkAccessAllowed, full.isInCloud else {
            if let error = full.error { throw error }
            return nil
        }
        let local = await request(asset, targetSize: size, contentMode: contentMode, deliveryMode: .fastFormat, networkAccessAllowed: false)
        if let error = local.error, local.image == nil { throw error }
        return local.image
    }

    private struct ImageResult: @unchecked Sendable {
        var image: PlatformImage?
        var isInCloud = false
        var error: Error?
    }

    /// Decides whether one `PHImageManager.requestImage` callback is terminal
    /// and whether its image should be handed back.
    ///
    /// When `networkAccessAllowed == true` and an asset is downloading from
    /// iCloud, PhotoKit can invoke the handler first with `isDegraded == true`
    /// and `isInCloud == true` before delivering the downloaded full-quality
    /// image; only when `networkAccessAllowed == false` is `isInCloud`
    /// terminal.
    static func imageCallbackDecision(
        deliveryMode: PHImageRequestOptionsDeliveryMode,
        isDegraded: Bool,
        isCancelled: Bool,
        hasError: Bool,
        isInCloud: Bool,
        networkAccessAllowed: Bool
    ) -> (resume: Bool, usable: Bool) {
        let terminalInCloud = isInCloud && !networkAccessAllowed
        guard deliveryMode == .fastFormat || !isDegraded || isCancelled || hasError || terminalInCloud else {
            return (resume: false, usable: false)
        }
        let usable = !isCancelled && !hasError && !(terminalInCloud && isDegraded && deliveryMode != .fastFormat)
        return (resume: true, usable: usable)
    }

    private func request(
        _ asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode,
        deliveryMode: PHImageRequestOptionsDeliveryMode,
        networkAccessAllowed: Bool
    ) async -> ImageResult {
        guard let requester = imageRequester else { return ImageResult() }
        let pending = PendingPhotoKitImageRequest<ImageResult>(
            cancelledResult: ImageResult()
        ) { requestID in
            requester.cancelImageRequest(requestID)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ImageResult, Never>) in
                guard pending.attach(continuation) else { return }
                let requestID = requester.requestImage(
                    for: asset, targetSize: targetSize, contentMode: contentMode,
                    deliveryMode: deliveryMode, networkAccessAllowed: networkAccessAllowed
                ) { image, info in
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) == true
                    let error = info?[PHImageErrorKey] as? Error
                    let isInCloud = (info?[PHImageResultIsInCloudKey] as? Bool) == true
                    let decision = Self.imageCallbackDecision(
                        deliveryMode: deliveryMode,
                        isDegraded: isDegraded,
                        isCancelled: isCancelled,
                        hasError: error != nil,
                        isInCloud: isInCloud,
                        networkAccessAllowed: networkAccessAllowed
                    )
                    guard decision.resume else { return }
                    let usable = decision.usable ? image : nil
                    pending.finish(ImageResult(image: usable, isInCloud: isInCloud, error: error))
                }
                pending.started(requestID)
            }
        } onCancel: {
            pending.cancel()
        }
    }

    public func currentChangeToken() -> Data? {
        guard authorizationStatus.canRead else { return nil }
        return Self.archive(PHPhotoLibrary.shared().currentChangeToken)
    }

    /// Photos' persistent change history: what changed while Moments was
    /// closed. Runs off the main thread; a long history can take a moment.
    public func history(since token: Data) async throws -> PhotosHistory {
        guard authorizationStatus.canRead,
              let saved = try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: token) else {
            throw PhotosHistoryError.unavailable
        }
        let changes: PHPersistentChangeFetchResult
        do {
            changes = try PHPhotoLibrary.shared().fetchPersistentChanges(since: saved)
        } catch {
            // Expired or unavailable history: the caller compares instead.
            throw PhotosHistoryError.unavailable
        }
        var batches: [PhotosChangeBatch] = []
        var lastToken: PHPersistentChangeToken?
        for change in changes {
            try Task.checkCancellation()
            guard let details = try? change.changeDetails(for: PHObjectType.asset) else {
                throw PhotosHistoryError.unavailable
            }
            batches.append(PhotosChangeBatch(
                inserted: details.insertedLocalIdentifiers.sorted(),
                updated: details.updatedLocalIdentifiers.sorted(),
                deleted: Self.deletedForGood(Array(details.deletedLocalIdentifiers)).sorted()
            ))
            lastToken = change.changeToken
        }
        return PhotosHistory(batches: batches, token: lastToken.flatMap(Self.archive))
    }

    public func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] {
        guard !identifiers.isEmpty, authorizationStatus.canRead else { return [] }
        var facts: [PhotosAssetFacts] = []
        for chunk in Self.chunks(identifiers) {
            try Task.checkCancellation()
            let assets = Self.collect(PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil))
            // Later image requests use the edited asset.
            lock.lock()
            for asset in assets where assetCache[asset.localIdentifier] != nil { assetCache[asset.localIdentifier] = asset }
            lock.unlock()
            for asset in assets {
                facts.append(PhotosAssetFacts(
                    localIdentifier: asset.localIdentifier,
                    creationDate: asset.creationDate,
                    location: asset.location.map { GeoPoint(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) },
                    modificationDate: asset.modificationDate,
                    hasAdjustments: asset.hasAdjustments,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight
                ))
            }
        }
        return facts
    }

    /// Only for imported burst members. Read metadata with existing access,
    /// without requesting a photo, prompting, or persisting a new identifier.
    func burstIdentifiers(for identifiers: [String]) -> [String: String] {
        guard !identifiers.isEmpty, authorizationStatus.canRead else { return [:] }
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        var result: [String: String] = [:]
        for chunk in Self.chunks(identifiers) {
            if Task.isCancelled { break }
            for asset in Self.collect(PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: options)) {
                result[asset.localIdentifier] = asset.burstIdentifier
            }
        }
        return result
    }

    public func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String> {
        guard PhotoKitAccess.isEnabled else { return [] }
        var present = Set<String>()
        for chunk in Self.chunks(identifiers) {
            try Task.checkCancellation()
            let result = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
            result.enumerateObjects { asset, _, _ in present.insert(asset.localIdentifier) }
        }
        return present
    }

    public func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] {
        guard PhotoKitAccess.isEnabled else { return [:] }
        var result: [String: String] = [:]
        for chunk in Self.chunks(identifiers) {
            let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: chunk.map { PHCloudIdentifier(stringValue: $0) })
            for (cloud, mapping) in mappings {
                if case .success(let local) = mapping { result[cloud.stringValue] = local }
            }
        }
        return result
    }

    /// A photo hidden in Photos also leaves the observed fetch: only those
    /// Photos no longer has at all count as deleted.
    private static func deletedForGood(_ identifiers: [String]) -> [String] {
        guard !identifiers.isEmpty else { return [] }
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        var stillThere = Set<String>()
        for chunk in chunks(identifiers) {
            PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: options).enumerateObjects { asset, _, _ in
                stillThere.insert(asset.localIdentifier)
            }
        }
        return identifiers.filter { !stillThere.contains($0) }
    }

    private static func archive(_ token: PHPersistentChangeToken) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    /// PhotoKit lookups in slices, deduplicated so chunked `.identifiers` fetches
    /// never return duplicate `PHAsset`s for the same local identifier.
    static func chunks(_ identifiers: [String], size: Int = 2_000) -> [[String]] {
        var seen = Set<String>()
        let unique = identifiers.filter { seen.insert($0).inserted }
        return stride(from: 0, to: unique.count, by: size).map { Array(unique[$0..<min($0 + size, unique.count)]) }
    }

    static func assetCacheDictionary(from assets: [PHAsset]) -> [String: PHAsset] {
        Dictionary(assets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    public func photoLibraryDidChange(_ changeInstance: PHChange) {
        lock.lock()
        let handlers = Array(changeHandlers.values)
        let previous = observedFetchResult
        lock.unlock()
        guard let previous else { return }
        guard let details = changeInstance.changeDetails(for: previous) else {
            // No photo came, went or changed; something else did, such as
            // which photos an album holds.
            for handler in handlers { handler(PhotosChangeEvent()) }
            return
        }
        let event = PhotosChangeEvent(
            insertedLocalIdentifiers: details.insertedObjects.map(\.localIdentifier),
            changedLocalIdentifiers: details.changedObjects.map(\.localIdentifier),
            // A new picture (an edit, or its revert), not only new details.
            contentChangedLocalIdentifiers: details.changedObjects.compactMap { asset in
                changeInstance.changeDetails(for: asset)?.assetContentChanged == true ? asset.localIdentifier : nil
            },
            deletedLocalIdentifiers: Self.deletedForGood(details.removedObjects.map(\.localIdentifier))
        )
        lock.lock()
        observedFetchResult = details.fetchResultAfterChanges
        lock.unlock()
        for handler in handlers {
            handler(event)
        }
    }

    fileprivate func removeHandler(_ id: UUID) {
        guard PhotoKitAccess.isEnabled else { return }
        lock.lock()
        changeHandlers.removeValue(forKey: id)
        let isEmpty = changeHandlers.isEmpty
        if isEmpty { observedFetchResult = nil }
        lock.unlock()
        if isEmpty { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    private static func collect(_ result: PHFetchResult<PHAsset>) -> [PHAsset] {
        autoreleasepool {
            var assets: [PHAsset] = []
            assets.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in assets.append(asset) }
            return assets
        }
    }

    public func clearAssetCache() {
        lock.withLock { assetCache.removeAll(keepingCapacity: false) }
    }

    public func retainCachedAssets(for localIdentifiers: Set<String>) {
        lock.withLock {
            if localIdentifiers.isEmpty {
                assetCache.removeAll(keepingCapacity: false)
            } else {
                assetCache = assetCache.filter { localIdentifiers.contains($0.key) }
            }
        }
    }

    public func evictCachedAssets(for localIdentifiers: [String]) {
        guard !localIdentifiers.isEmpty else { return }
        lock.withLock {
            for id in localIdentifiers { assetCache.removeValue(forKey: id) }
        }
    }

    /// Runs bounded blocking PhotoKit work off Swift's cooperative thread pool,
    /// draining Obj-C autorelease pools per item and checking cancellation.
    static func mapOffCooperativePool<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        maxConcurrency: Int = 4,
        queue: DispatchQueue = enrichmentQueue,
        transform: @escaping @Sendable (Input) -> Output
    ) async throws -> [Output] {
        guard !inputs.isEmpty else { return [] }
        try Task.checkCancellation()
        let limit = max(1, min(maxConcurrency, inputs.count))
        let flag = EnrichmentCancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    let semaphore = DispatchSemaphore(value: limit)
                    let group = DispatchGroup()
                    let resultsLock = NSLock()
                    var slots = Array<Output?>(repeating: nil, count: inputs.count)
                    for (index, input) in inputs.enumerated() {
                        if flag.isCancelled { break }
                        semaphore.wait()
                        if flag.isCancelled {
                            semaphore.signal()
                            break
                        }
                        group.enter()
                        queue.async {
                            defer {
                                semaphore.signal()
                                group.leave()
                            }
                            if flag.isCancelled { return }
                            let value: Output = autoreleasepool { transform(input) }
                            resultsLock.withLock { slots[index] = value }
                        }
                    }
                    group.wait()
                    if flag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(returning: slots.compactMap { $0 })
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    var cachedAssetCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return assetCache.count
    }

    #if DEBUG
    func storeCachedAssetsForTesting(_ assets: [String: PHAsset]) {
        lock.lock()
        assetCache = assets
        lock.unlock()
    }
    #endif

    private func cachedAsset(for localIdentifier: String) -> PHAsset? {
        lock.lock()
        defer { lock.unlock() }
        return assetCache[localIdentifier]
    }

    private static func descriptor(
        _ asset: PHAsset,
        cloudIdentifier: String?,
        albumIdentifiers: [String],
        includeOriginalFilename: Bool
    ) -> PhotosAssetDescriptor {
        var subtypes: PhotosMediaSubtypes = []
        if asset.mediaSubtypes.contains(.photoLive) { subtypes.insert(.live) }
        if asset.mediaSubtypes.contains(.photoScreenshot) { subtypes.insert(.screenshot) }
        if asset.burstIdentifier != nil { subtypes.insert(.burst) }
        let type: PhotosMediaType
        switch asset.mediaType {
        case .image: type = .image
        case .video: type = .video
        default: type = .unknown
        }
        let location = asset.location.map { GeoPoint(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        let originalFilename = includeOriginalFilename ? Self.originalFilename(for: asset) : nil
        return PhotosAssetDescriptor(
            localIdentifier: asset.localIdentifier,
            cloudIdentifier: cloudIdentifier,
            creationDate: asset.creationDate,
            modificationDate: asset.modificationDate,
            location: location,
            mediaType: type,
            mediaSubtypes: subtypes,
            duration: type == .video ? asset.duration : nil,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            isFavorite: asset.isFavorite,
            albumIdentifiers: albumIdentifiers,
            originalFilename: originalFilename
        )
    }

    private static func originalFilename(for asset: PHAsset) -> String? {
        autoreleasepool {
            let resources = PHAssetResource.assetResources(for: asset)
            let preferredTypes: [PHAssetResourceType] = asset.mediaType == .video
                ? [.video, .fullSizeVideo]
                : [.photo, .fullSizePhoto]
            let chosen = preferredTypes.compactMap { wanted in
                resources.first { $0.type == wanted }
            }.first ?? resources.first
            let trimmed = chosen?.originalFilename.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private static func cloudIdentifiersForChunk(_ chunk: [String]) -> [String: String] {
        guard !chunk.isEmpty else { return [:] }
        return autoreleasepool {
            var result: [String: String] = [:]
            let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: chunk)
            for (local, entry) in mappings {
                if case .success(let identifier) = entry {
                    result[local] = identifier.stringValue
                }
            }
            return result
        }
    }

    private static func cloudIdentifiers(for localIdentifiers: [String]) -> [String: String] {
        guard !localIdentifiers.isEmpty else { return [:] }
        var result: [String: String] = [:]
        result.reserveCapacity(localIdentifiers.count)
        for chunk in chunks(localIdentifiers) {
            result.merge(cloudIdentifiersForChunk(chunk)) { _, latest in latest }
        }
        return result
    }

    private static func mapAuthorization(_ status: PHAuthorizationStatus) -> PhotosAuthorizationStatus {
        switch status {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .limited: return .limited
        case .authorized: return .authorized
        @unknown default: return .denied
        }
    }
}

private final class PhotoKitChangeObservation: PhotosChangeObservation {
    let id = UUID()
    weak var source: PhotoKitAssetSource?
    let handler: @Sendable (PhotosChangeEvent) -> Void

    init(source: PhotoKitAssetSource, handler: @escaping @Sendable (PhotosChangeEvent) -> Void) {
        self.source = source
        self.handler = handler
    }

    func invalidate() {
        source?.removeHandler(id)
    }
}

private final class EnrichmentCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}
