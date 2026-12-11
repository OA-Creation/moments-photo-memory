import CoreGraphics
import Foundation
import Observation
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
    /// Synced photos whose preview was unavailable when requested (for example
    /// before `ownPreviewTransport` finished starting at launch), retried once
    /// sync connects or completes a pass.
    @ObservationIgnored private var missingSyncedPreviewIDs: Set<String> = []

    init(
        store: LibraryStore,
        context: ModelContext,
        cache: ThumbnailCache,
        fetchOwnPreview: (@Sendable (String) async -> URL?)? = nil
    ) {
        self.store = store
        self.context = context
        self.cache = cache
        self.fetchOwnPreview = fetchOwnPreview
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

    /// Loads or decodes a thumbnail off the main thread for `photoID` at
    /// `width` × `height` pixels. When an own-zone photo has no local original
    /// and no cached preview yet, fetches its single preview on demand through
    /// `fetchOwnPreview` (`OwnPreviewTransport.fetchPreview(mediaID:)`).
    func image(for photoID: String, width: Int, height: Int) async -> ThumbnailImage? {
        guard width > 0, height > 0, let item: MediaItem = liveItem(id: photoID) else { return nil }
        if let decoded = cache.cachedImage(for: photoID, width: width, height: height) {
            if missingSyncedPreviewIDs.remove(photoID) != nil {
                cache.editions.bump([photoID])
            }
            return decoded
        }
        var resolved = ThumbnailSource(item: item)
        if resolved.photosLocalIdentifier == nil,
           !SyncModelCoding.isOwnPhoto(item),
           let boundLocalID = PartnerAssetBindingStore.shared.localIdentifier(for: photoID) {
            resolved = ThumbnailSource(
                id: resolved.id,
                photosLocalIdentifier: boundLocalID,
                bookmark: resolved.bookmark,
                sharedPreview: resolved.sharedPreview,
                isSyncedPhoto: resolved.isSyncedPhoto
            )
        }
        let isSyncedWithoutLocalOriginal: Bool = resolved.photosLocalIdentifier == nil
            && resolved.bookmark == nil
            && SyncModelCoding.isFromZone(item)
        var fetchedOwnPreviewNow = false
        if resolved.sharedPreview == nil, isSyncedWithoutLocalOriginal {
            if SyncModelCoding.isOwnPhoto(item),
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
                // Keep showing the quiet Paper.well placeholder until the real
                // preview is ready, and remember this photo so cells retry once
                // own-zone transport connects or sync finishes.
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
        var decoded: ThumbnailImage? = await cache.image(for: resolved, width: width, height: height)
        if decoded == nil,
           isSyncedWithoutLocalOriginal,
           !fetchedOwnPreviewNow,
           let previousPreview = resolved.sharedPreview,
           !FileManager.default.fileExists(atPath: previousPreview.path),
           SyncModelCoding.isOwnPhoto(item),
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
            decoded = await cache.image(for: resolved, width: width, height: height)
        }
        if let decoded {
            let wasMissing: Bool = missingSyncedPreviewIDs.remove(photoID) != nil
            if !bumpedBeforeDecode && (wasMissing || fetchedOwnPreviewNow) {
                cache.editions.bump([photoID])
            }
            return decoded
        }
        if isSyncedWithoutLocalOriginal {
            missingSyncedPreviewIDs.insert(photoID)
        }
        return nil
    }

    /// Wakes visible tiles that previously missed their synced preview (for
    /// example while `ownPreviewTransport` was still starting at cold launch)
    /// so they retry fetching from disk or iCloud.
    func retryMissingSyncedPreviews() {
        guard !missingSyncedPreviewIDs.isEmpty else { return }
        let ids = missingSyncedPreviewIDs
        missingSyncedPreviewIDs.removeAll()
        cache.editions.bump(ids)
    }

    /// Loads a thumbnail sized for a view's point `size` and display `scale`.
    func image(for photoID: String, size: CGSize, scale: CGFloat) async -> ThumbnailImage? {
        let pixels: (width: Int, height: Int) = Self.pixelSize(for: size, scale: scale)
        return await image(for: photoID, width: pixels.width, height: pixels.height)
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

    private func liveItem(id: String) -> MediaItem? {
        if let item: MediaItem = store.liveItem(id: id) {
            return item.deletedAt == nil ? item : nil
        }
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id && $0.deletedAt == nil })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
