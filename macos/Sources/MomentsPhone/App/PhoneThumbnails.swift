import CoreGraphics
import Foundation
import MomentsCore
import Observation
@preconcurrency import Photos
import SwiftData

/// Read-only thumbnail loader for iPhone pages, backed by the shared
/// `ThumbnailCache` (`ThumbnailImage` is `UIImage` on iOS). Pages ask by
/// photo ID and pixel size without touching `MediaItem` or the store; in
/// demo states (`DemoChapters`) the shared cache renders deterministic
/// pictures at run time.
@MainActor
@Observable
final class PhoneThumbnails {
    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let cache: ThumbnailCache
    @ObservationIgnored private let fetchOwnPreview: (@Sendable (String) async -> URL?)?
    @ObservationIgnored private let resolveCloudIdentifier: (@Sendable (String) async -> String?)?
    /// Positive `photosCloudIdentifier -> photosLocalIdentifier` mappings
    /// resolved on this iPhone. Negative misses are never cached so newly
    /// synced iCloud Photos assets resolve cleanly on retry.
    @ObservationIgnored private var resolvedLocalIDByCloudID: [String: String] = [:]
    /// Photos whose thumbnail was unavailable when requested (for example
    /// before `ownPreviewTransport` finished starting at launch, or while
    /// offline on an Optimize Storage iPhone), retried once sync connects,
    /// finishes a pass, or network returns.
    @ObservationIgnored private var missingSyncedPreviewIDs: Set<String> = []

    init(
        store: LibraryStore,
        context: ModelContext,
        cache: ThumbnailCache,
        fetchOwnPreview: (@Sendable (String) async -> URL?)? = nil,
        resolveCloudIdentifier: (@Sendable (String) async -> String?)? = nil
    ) {
        self.store = store
        self.context = context
        self.cache = cache
        self.fetchOwnPreview = fetchOwnPreview
        self.resolveCloudIdentifier = resolveCloudIdentifier
    }

    /// How many times `photoID` was updated in Apple Photos, for `.task(id:)`.
    func edition(of photoID: String) -> Int {
        cache.editions.count(of: photoID)
    }

    /// A thumbnail already decoded in memory, for drawing on the first frame.
    func cachedImage(for photoID: String, width: Int, height: Int) -> ThumbnailImage? {
        guard width > 0, height > 0 else { return nil }
        return cache.cachedImage(for: photoID, width: width, height: height)
    }

    /// Memory-cache lookup matching `image(for:size:scale:)`.
    func cachedImage(for photoID: String, size: CGSize, scale: CGFloat) -> ThumbnailImage? {
        let pixels: (width: Int, height: Int) = Self.pixelSize(for: size, scale: scale)
        return cachedImage(for: photoID, width: pixels.width, height: pixels.height)
    }

    /// Memory-cache lookup for a quantized full-screen square long-edge bucket.
    func cachedImage(for photoID: String, longEdgePixels: Int) -> ThumbnailImage? {
        guard longEdgePixels > 0 else { return nil }
        return cachedImage(for: photoID, width: longEdgePixels, height: longEdgePixels)
    }

    /// Synchronous O(1) RAM lookup returning the highest-resolution already-
    /// decoded bitmap currently resident in `ThumbnailCache` for `photoID`
    /// regardless of which grid or cover pixel bucket decoded it.
    func bestCachedImage(for photoID: String) -> ThumbnailImage? {
        cache.bestCachedImage(for: photoID)
    }

    /// Inserts or refreshes a live decoded tile bitmap in RAM when a user taps
    /// a grid tile or cover so the destination screen hits Frame-0 RAM at 0 ms.
    func registerHotTexture(
        for photoID: String,
        image: ThumbnailImage,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0
    ) {
        cache.registerHotTexture(
            id: photoID,
            image: image,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
    }

    /// Constant quantized pixel long edge for an iPhone full-screen photo,
    /// invariant to keyboard, toolbar, and floating overlay height changes.
    nonisolated static func quantizedScreenLongEdge(for screenSize: CGSize, scale: CGFloat) -> Int {
        TextureSizeBucket.phoneFullScreenLongEdge(
            screenWidthPoints: Double(screenSize.width),
            screenHeightPoints: Double(screenSize.height),
            scale: Double(scale)
        )
    }

    /// True when `photoID` is a synthetic demo item (`source == .demo`) whose
    /// generated bitmap fills the requested square bounding box rather than
    /// encoding the item's declared `width / height` aspect ratio.
    func isSyntheticDemo(photoID: String) -> Bool {
        guard let item: MediaItem = liveItem(id: photoID) else { return false }
        let source = ThumbnailSource(item: item)
        return !source.hasOriginal && !source.isSyncedPhoto
    }

    /// Resolves the display aspect ratio (`width / height`) shared by both the
    /// full-screen zoom container and UIKit's `.zoom` `alignmentRectProvider`.
    /// Real photos always use their true natural ratio; synthetic demo items
    /// apply their declared landscape ratio (e.g. 4:3 `D0028`/`D0030`/`D0032`)
    /// while keeping non-landscape demo items at their rendered 1:1 square
    /// bitmap aspect.
    func displayAspectRatio(for photoID: String, shelfAspectRatio: Double?) -> Double? {
        if isSyntheticDemo(photoID: photoID) {
            if let shelfAspectRatio, shelfAspectRatio.isFinite, shelfAspectRatio > 1.01 {
                return shelfAspectRatio
            }
            return 1.0
        }
        if let shelfAspectRatio, shelfAspectRatio.isFinite, shelfAspectRatio > 0 {
            return shelfAspectRatio
        }
        if let cached = bestCachedImage(for: photoID),
           cached.size.width > 0, cached.size.height > 0 {
            let ratio = Double(cached.size.width / cached.size.height)
            if ratio.isFinite, ratio > 0 {
                return ratio
            }
        }
        return nil
    }

    /// True when loading `photoID` may fetch over iCloud (either via CloudKit
    /// preview transport or iCloud Photos on an Optimize Storage iPhone).
    func mayLoadFromCloud(for photoID: String) -> Bool {
        guard let item: MediaItem = liveItem(id: photoID) else { return false }
        if SyncModelCoding.isFromZone(item) {
            return SharedPreviewFiles.previewURL(for: item) == nil
        }
        return item.photosLocalIdentifier != nil || item.photosCloudIdentifier != nil
    }

    /// Loads or decodes a thumbnail off the main thread for `photoID` at
    /// `width` × `height` pixels.
    ///
    /// Resolution order on iPhone:
    /// 1. In-memory / disk cache hit.
    /// 2. Local Apple Photos asset (direct `photosLocalIdentifier`, partner
    ///    binding, or own-photo `photosCloudIdentifier -> localIdentifier`
    ///    mapping on this device), surfacing any fast local micro-thumbnail via
    ///    `onOpportunisticPreview` while upgrading with iCloud Photos
    ///    (`allowNetworkAccess: true`) when Optimize Storage offloaded it.
    /// 3. On-demand CloudKit own-zone preview (`OwnPreviewTransport`) or
    ///    synced partner preview file, bumping `edition(of:)` on arrival so
    ///    sibling views at other dimensions refresh immediately.
    ///
    /// Transient failures never poison the cache and are queued for automatic
    /// retry once sync connects, completes a pass, or network returns.
    func image(
        for photoID: String,
        width: Int,
        height: Int,
        onOpportunisticPreview: (@MainActor @Sendable (ThumbnailImage) -> Void)? = nil
    ) async -> ThumbnailImage? {
        guard width > 0, height > 0, let item: MediaItem = liveItem(id: photoID) else { return nil }
        if let decoded = cache.cachedImage(for: photoID, width: width, height: height) {
            if missingSyncedPreviewIDs.remove(photoID) != nil {
                cache.editions.bump([photoID])
            }
            return decoded
        }
        var resolved = ThumbnailSource(item: item)
        let isOwnPhoto: Bool = SyncModelCoding.isOwnPhoto(item)
        if resolved.photosLocalIdentifier == nil,
           !isOwnPhoto,
           let boundLocalID = PartnerAssetBindingStore.shared.localIdentifier(for: photoID) {
            resolved = ThumbnailSource(
                id: resolved.id,
                photosLocalIdentifier: boundLocalID,
                bookmark: resolved.bookmark,
                sharedPreview: resolved.sharedPreview,
                isSyncedPhoto: resolved.isSyncedPhoto
            )
        }
        var resolvedCloudKey: String?
        if resolved.photosLocalIdentifier == nil,
           resolved.sharedPreview == nil,
           isOwnPhoto,
           cache.canReadPhotos,
           let cloudID = item.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cloudID.isEmpty {
            let mappedLocalID: String?
            if let cachedLocalID = resolvedLocalIDByCloudID[cloudID] {
                mappedLocalID = cachedLocalID
            } else {
                let lookup = resolveCloudIdentifier ?? Self.defaultResolveCloudIdentifier
                let resolvedID = await lookup(cloudID)
                if let resolvedID, !resolvedID.isEmpty {
                    resolvedLocalIDByCloudID[cloudID] = resolvedID
                    mappedLocalID = resolvedID
                } else {
                    mappedLocalID = nil
                }
            }
            if let mappedLocalID {
                resolvedCloudKey = cloudID
                resolved = ThumbnailSource(
                    id: resolved.id,
                    photosLocalIdentifier: mappedLocalID,
                    bookmark: resolved.bookmark,
                    sharedPreview: resolved.sharedPreview,
                    isSyncedPhoto: resolved.isSyncedPhoto
                )
            }
        }
        let isSyncedPhoto: Bool = SyncModelCoding.isFromZone(item)
        let isSyncedWithoutLocalOriginal: Bool = resolved.photosLocalIdentifier == nil
            && resolved.bookmark == nil
            && isSyncedPhoto
        var fetchedOwnPreviewNow = false
        if resolved.sharedPreview == nil, isSyncedWithoutLocalOriginal {
            if isOwnPhoto,
               let fetchedURL = await fetchOwnPreview?(photoID) {
                fetchedOwnPreviewNow = true
                resolved = ThumbnailSource(
                    id: resolved.id,
                    photosLocalIdentifier: resolved.photosLocalIdentifier,
                    bookmark: resolved.bookmark,
                    sharedPreview: fetchedURL,
                    isSyncedPhoto: true
                )
            } else {
                // Keep showing tile loading/retry feedback until the real
                // preview is ready, and remember this photo so cells retry once
                // own-zone transport connects, sync finishes, or network returns.
                missingSyncedPreviewIDs.insert(photoID)
                return nil
            }
        }
        // Bump edition BEFORE decoding into `ThumbnailCache` when resolving a
        // previously missing or newly fetched readable preview so the newly
        // decoded bitmap is cached under the new edition AND mounted views at
        // other dimensions refresh immediately.
        let previewIsReadable: Bool = resolved.sharedPreview.map(SharedPreviewFiles.isReadableImageFile(at:)) ?? false
        var bumpedBeforeDecode = false
        if isSyncedWithoutLocalOriginal, previewIsReadable {
            let wasMissing: Bool = missingSyncedPreviewIDs.remove(photoID) != nil
            if wasMissing || fetchedOwnPreviewNow {
                cache.editions.bump([photoID])
                bumpedBeforeDecode = true
            }
        }
        var decoded: ThumbnailImage? = await cache.image(
            for: resolved,
            width: width,
            height: height,
            allowNetworkAccess: true,
            onOpportunisticPreview: onOpportunisticPreview
        )
        if decoded == nil,
           isSyncedWithoutLocalOriginal,
           !fetchedOwnPreviewNow,
           let previousPreview = resolved.sharedPreview,
           !FileManager.default.fileExists(atPath: previousPreview.path),
           isOwnPhoto,
           let refetchedURL = await fetchOwnPreview?(photoID) {
            fetchedOwnPreviewNow = true
            resolved = ThumbnailSource(
                id: resolved.id,
                photosLocalIdentifier: resolved.photosLocalIdentifier,
                bookmark: resolved.bookmark,
                sharedPreview: refetchedURL,
                isSyncedPhoto: true
            )
            if SharedPreviewFiles.isReadableImageFile(at: refetchedURL) {
                missingSyncedPreviewIDs.remove(photoID)
                cache.editions.bump([photoID])
                bumpedBeforeDecode = true
            }
            decoded = await cache.image(
                for: resolved,
                width: width,
                height: height,
                allowNetworkAccess: false
            )
        }
        // If local/iCloud PhotoKit returned nil for a synced own photo (for
        // example deleted from this iPhone's Photos or Optimize Storage failure),
        // fall back cleanly to on-demand CloudKit OwnPreviewTransport.
        if decoded == nil,
           !fetchedOwnPreviewNow,
           isSyncedPhoto,
           isOwnPhoto,
           resolved.photosLocalIdentifier != nil {
            if let resolvedCloudKey {
                resolvedLocalIDByCloudID.removeValue(forKey: resolvedCloudKey)
            }
            if let fallbackURL = await fetchOwnPreview?(photoID) {
                fetchedOwnPreviewNow = true
                let previewOnly = ThumbnailSource(
                    id: resolved.id,
                    photosLocalIdentifier: nil,
                    bookmark: nil,
                    sharedPreview: fallbackURL,
                    isSyncedPhoto: true
                )
                if SharedPreviewFiles.isReadableImageFile(at: fallbackURL) {
                    missingSyncedPreviewIDs.remove(photoID)
                    cache.editions.bump([photoID])
                    bumpedBeforeDecode = true
                }
                decoded = await cache.image(
                    for: previewOnly,
                    width: width,
                    height: height,
                    allowNetworkAccess: false
                )
            }
        }
        if let decoded {
            let wasMissing: Bool = missingSyncedPreviewIDs.remove(photoID) != nil
            if !bumpedBeforeDecode && (wasMissing || fetchedOwnPreviewNow) {
                cache.editions.bump([photoID])
            }
            return decoded
        }
        if resolved.hasOriginal || isSyncedPhoto {
            missingSyncedPreviewIDs.insert(photoID)
        }
        return nil
    }

    /// Retries loading a single photo immediately (for example after a user
    /// taps Retry on a failed tile), clearing any cached missing-preview state
    /// and bumping its edition so mounted tiles re-run their load task.
    func retry(photoID: String) {
        missingSyncedPreviewIDs.remove(photoID)
        SharedPreviewFiles.presence.forget(mediaID: photoID)
        cache.editions.bump([photoID])
    }

    /// Wakes visible tiles that previously missed their thumbnail or synced
    /// preview (for example while `ownPreviewTransport` was still starting at
    /// cold launch or while offline) so they retry fetching from disk or iCloud.
    func retryMissingSyncedPreviews() {
        guard !missingSyncedPreviewIDs.isEmpty else { return }
        let ids = missingSyncedPreviewIDs
        missingSyncedPreviewIDs.removeAll()
        for id in ids {
            SharedPreviewFiles.presence.forget(mediaID: id)
        }
        cache.editions.bump(ids)
    }

    /// Loads a thumbnail sized for a view's point `size` and display `scale`.
    func image(
        for photoID: String,
        size: CGSize,
        scale: CGFloat,
        onOpportunisticPreview: (@MainActor @Sendable (ThumbnailImage) -> Void)? = nil
    ) async -> ThumbnailImage? {
        let pixels: (width: Int, height: Int) = Self.pixelSize(for: size, scale: scale)
        return await image(
            for: photoID,
            width: pixels.width,
            height: pixels.height,
            onOpportunisticPreview: onOpportunisticPreview
        )
    }

    /// How long a grid tile that got no picture waits before asking again:
    /// an iCloud download that failed or timed out is tried once more after
    /// each wait while the tile stays on screen, instead of leaving it gray
    /// until the next sync pass or network change.
    nonisolated static let tileRetryDelays: [Duration] = [.seconds(1), .seconds(4)]

    /// Loads a grid tile's thumbnail like `image(for:size:scale:)`, and
    /// tries again after each of `retryDelays` while nothing came back and
    /// the tile's task is still running (cancelled once it scrolls away).
    /// `onOpportunisticPreview` gets the smaller copy already on this phone
    /// while the sharp one comes from iCloud.
    func tileImage(
        for photoID: String,
        size: CGSize,
        scale: CGFloat,
        retryDelays: [Duration] = PhoneThumbnails.tileRetryDelays,
        onOpportunisticPreview: (@MainActor @Sendable (ThumbnailImage) -> Void)? = nil
    ) async -> ThumbnailImage? {
        var delays = retryDelays[...]
        while true {
            let loaded: ThumbnailImage? = await image(
                for: photoID,
                size: size,
                scale: scale,
                onOpportunisticPreview: onOpportunisticPreview
            )
            if let loaded { return loaded }
            guard !Task.isCancelled, liveItem(id: photoID) != nil, let delay = delays.popFirst() else { return nil }
            do {
                try await Task.sleep(for: delay)
            } catch {
                return nil
            }
        }
    }

    /// Loads a high-resolution photo keyed by its quantized screen long edge
    /// so bar/panel/keyboard height changes never re-key or cancel the decode.
    func image(for photoID: String, longEdgePixels: Int) async -> ThumbnailImage? {
        guard longEdgePixels > 0 else { return nil }
        return await image(for: photoID, width: longEdgePixels, height: longEdgePixels)
    }

    /// Pre-warms `photoIDs` into RAM at `pixelSize` with bounded concurrency
    /// (`2...4`, default 3), skipping duplicates and entries already cached at
    /// that dimension, and stopping promptly on cancellation. Does not enable
    /// PhotoKit preheating.
    func prefetch(
        photoIDs: [String],
        pixelSize: (width: Int, height: Int),
        maxConcurrency: Int = MomentsGridPrefetchPolicy.defaultConcurrency
    ) async {
        guard pixelSize.width > 0, pixelSize.height > 0, !photoIDs.isEmpty else { return }
        guard !Task.isCancelled else { return }

        var pending: [String] = []
        pending.reserveCapacity(photoIDs.count)
        var seen = Set<String>()
        seen.reserveCapacity(photoIDs.count)
        for photoID in photoIDs where seen.insert(photoID).inserted {
            if cachedImage(for: photoID, width: pixelSize.width, height: pixelSize.height) == nil {
                pending.append(photoID)
            }
        }
        guard !pending.isEmpty, !Task.isCancelled else { return }

        let limit: Int = min(MomentsGridPrefetchPolicy.clampedConcurrency(maxConcurrency), pending.count)
        let width: Int = pixelSize.width
        let height: Int = pixelSize.height

        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            while nextIndex < limit {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                let photoID: String = pending[nextIndex]
                nextIndex += 1
                group.addTask { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    _ = await self.image(for: photoID, width: width, height: height)
                }
            }

            while await group.next() != nil {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                if nextIndex < pending.count {
                    let photoID: String = pending[nextIndex]
                    nextIndex += 1
                    group.addTask { @MainActor [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        _ = await self.image(for: photoID, width: width, height: height)
                    }
                }
            }
        }
    }

    /// Pre-warms `photoIDs` into RAM sized for a view's point `size` and display `scale`.
    func prefetch(
        photoIDs: [String],
        size: CGSize,
        scale: CGFloat,
        maxConcurrency: Int = MomentsGridPrefetchPolicy.defaultConcurrency
    ) async {
        let pixels: (width: Int, height: Int) = Self.pixelSize(for: size, scale: scale)
        await prefetch(photoIDs: photoIDs, pixelSize: pixels, maxConcurrency: maxConcurrency)
    }

    /// Pre-warms adjacent full-screen photos into RAM at `longEdgePixels`.
    func prefetch(
        photoIDs: [String],
        longEdgePixels: Int,
        maxConcurrency: Int = MomentsGridPrefetchPolicy.defaultConcurrency
    ) async {
        await prefetch(
            photoIDs: photoIDs,
            pixelSize: (width: longEdgePixels, height: longEdgePixels),
            maxConcurrency: maxConcurrency
        )
    }

    /// Resolves `photoID` to its shared `ThumbnailSource`, or nil when the
    /// photo is missing or deleted.
    func source(for photoID: String) -> ThumbnailSource? {
        guard let item: MediaItem = liveItem(id: photoID) else { return nil }
        return ThumbnailSource(item: item)
    }

    nonisolated static func pixelSize(for size: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        guard size.width.isFinite, size.height.isFinite, scale.isFinite,
              size.width > 0, size.height > 0, scale > 0 else {
            return (0, 0)
        }
        return (
            width: max(1, Int((size.width * scale).rounded())),
            height: max(1, Int((size.height * scale).rounded()))
        )
    }

    private static func defaultResolveCloudIdentifier(_ cloudID: String) async -> String? {
        let status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let identifier = PHCloudIdentifier(stringValue: cloudID)
            let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: [identifier])
            if case .success(let localID) = mappings[identifier], !localID.isEmpty {
                return localID
            }
            return nil
        }.value
    }

    private func liveItem(id: String) -> MediaItem? {
        if let item: MediaItem = store.liveItem(id: id) {
            return item.deletedAt == nil ? item : nil
        }
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id && $0.deletedAt == nil })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
