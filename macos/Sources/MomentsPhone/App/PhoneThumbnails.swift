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

    init(store: LibraryStore, context: ModelContext, cache: ThumbnailCache) {
        self.store = store
        self.context = context
        self.cache = cache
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
    /// `width` × `height` pixels. Returns nil when the photo is not in the
    /// library (or is in Recently Deleted) or the size is not positive.
    func image(for photoID: String, width: Int, height: Int) async -> ThumbnailImage? {
        guard width > 0, height > 0, let source: ThumbnailSource = source(for: photoID) else { return nil }
        return await cache.image(for: source, width: width, height: height)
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
        if let item: MediaItem = store.liveItem(id: id) { return item }
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id && $0.deletedAt == nil })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
