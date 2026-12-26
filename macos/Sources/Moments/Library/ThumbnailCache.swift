#if os(macOS)
import AppKit
/// What a cached thumbnail is handed out as: `NSImage` on the Mac,
/// `UIImage` on the iPhone.
typealias ThumbnailImage = NSImage
#else
import UIKit
typealias ThumbnailImage = UIImage
#endif
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import MomentsCore
import Observation
import os
import UniformTypeIdentifiers
import SwiftUI
import SwiftData

/// Renders synthetic thumbnails without touching the main thread or a photo file.
private enum DeterministicThumbnailRenderer {
    static func image(id: String, width: Int, height: Int) -> CGImage? {
        let width = max(8, width)
        let height = max(8, height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in id.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let hue = Double(hash % 360) / 360
        let saturation = 0.24 + Double((hash >> 8) % 32) / 100
        let brightness = 0.78 + Double((hash >> 16) % 18) / 100
        let baseRGB = rgb(hue: hue, saturation: saturation, brightness: brightness)
        let accentRGB = rgb(hue: (hue + 0.14).truncatingRemainder(dividingBy: 1), saturation: min(1, saturation + 0.18), brightness: max(0, brightness - 0.16))
        let base = CGColor(red: baseRGB.red, green: baseRGB.green, blue: baseRGB.blue, alpha: 1)
        let accent = CGColor(red: accentRGB.red, green: accentRGB.green, blue: accentRGB.blue, alpha: 1)
        context.drawLinearGradient(
            CGGradient(colorsSpace: colorSpace, colors: [base, accent] as CFArray, locations: [0, 1])!,
            start: CGPoint(x: 0, y: CGFloat(height)),
            end: CGPoint(x: CGFloat(width), y: 0),
            options: []
        )

        let inset = CGFloat(min(width, height)) * 0.14
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.22))
        context.setLineWidth(max(1, CGFloat(min(width, height)) * 0.012))
        context.strokeEllipse(in: CGRect(x: inset, y: inset, width: CGFloat(width) - inset * 2, height: CGFloat(height) - inset * 2))
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.12))
        context.setLineWidth(1)
        let step = max(18, min(width, height) / 4)
        for x in stride(from: 0, through: width, by: step) {
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: height))
        }
        for y in stride(from: 0, through: height, by: step) {
            context.move(to: CGPoint(x: 0, y: y))
            context.addLine(to: CGPoint(x: width, y: y))
        }
        context.strokePath()

        return context.makeImage()
    }

    private static func rgb(hue: Double, saturation: Double, brightness: Double) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        let scaled = hue * 6
        let sector = Int(floor(scaled))
        let fraction = scaled - floor(scaled)
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - saturation * fraction)
        let t = brightness * (1 - saturation * (1 - fraction))
        let values: (Double, Double, Double)
        switch sector % 6 {
        case 0: values = (brightness, t, p)
        case 1: values = (q, brightness, p)
        case 2: values = (p, brightness, t)
        case 3: values = (p, q, brightness)
        case 4: values = (t, p, brightness)
        default: values = (brightness, p, q)
        }
        return (CGFloat(values.0), CGFloat(values.1), CGFloat(values.2))
    }
}

/// What a thumbnail is made from: the Apple Photos asset, the original file,
/// or (for demo items) a generated picture.
struct ThumbnailSource: Sendable, Equatable {
    let id: String
    let photosLocalIdentifier: String?
    let bookmark: Data?
    /// A photo shared from the other person's Mac has no original here,
    /// only the preview that came with it.
    let sharedPreview: URL?
    /// True when this photo arrived from a sync zone (`moments-own` or
    /// `moments-shared`): it is a real photo, never a synthetic demo item,
    /// even while its preview file has not arrived on disk yet.
    let isSyncedPhoto: Bool
    /// Apple Photos cloud identifier for cross-device / post-reinstall
    /// resolution on this device when `photosLocalIdentifier` is missing.
    let photosCloudIdentifier: String?
    /// True when this photo belongs to the signed-in person (as opposed to
    /// the partner's shared photo), so `OwnPreviewTransport` and local
    /// Apple Photos cloud-ID binding apply.
    let isOwnPhoto: Bool

    init(
        id: String,
        photosLocalIdentifier: String? = nil,
        bookmark: Data? = nil,
        sharedPreview: URL? = nil,
        isSyncedPhoto: Bool = false,
        photosCloudIdentifier: String? = nil,
        isOwnPhoto: Bool = true
    ) {
        self.id = id
        self.photosLocalIdentifier = photosLocalIdentifier
        self.bookmark = bookmark
        self.sharedPreview = sharedPreview
        self.isSyncedPhoto = isSyncedPhoto
        self.photosCloudIdentifier = photosCloudIdentifier
        self.isOwnPhoto = isOwnPhoto
    }

    init(item: MediaItem) {
        let isOwn = SyncModelCoding.isOwnPhoto(item)
        let resolvedPhotosLocalIdentifier: String? = item.photosLocalIdentifier
            ?? (isOwn ? nil : PartnerAssetBindingStore.shared.localIdentifier(for: item.id))
        self.init(
            id: item.id,
            photosLocalIdentifier: resolvedPhotosLocalIdentifier,
            bookmark: item.originalBookmarkData,
            sharedPreview: SharedPreviewFiles.previewURL(for: item),
            isSyncedPhoto: SyncModelCoding.isFromZone(item),
            photosCloudIdentifier: isOwn ? item.photosCloudIdentifier : nil,
            isOwnPhoto: isOwn
        )
    }

    /// Items with a real photo behind them never show the generated picture
    /// for good; a failed read is retried next time.
    var hasOriginal: Bool {
        photosLocalIdentifier != nil
            || bookmark != nil
            || sharedPreview != nil
            || isSyncedPhoto
            || (photosCloudIdentifier?.isEmpty == false)
    }
}

/// Bounds concurrent on-demand CloudKit preview fetches while cancelling
/// waiting offscreen cells immediately so 50k-photo scrolling stays locked at 120Hz.
private actor OwnPreviewFetchGate {
    private let limit: Int
    private var inFlight = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int = 6) {
        self.limit = max(1, limit)
    }

    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if inFlight < limit {
            inFlight += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if inFlight < limit {
                    inFlight += 1
                    continuation.resume(returning: true)
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        inFlight = max(0, inFlight - 1)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: index)
        removed.continuation.resume(returning: false)
    }
}

/// Thumbnails for every screen. Reading, scaling and decoding happen off the
/// main thread, so a cell only hands an already decoded bitmap to SwiftUI.
/// Apple Photos items come from PhotoKit, folder items from the original file.
/// The disk cache holds small JPEGs; generated stand-ins for a photo that could
/// not be read are never written there.
@MainActor
final class ThumbnailCache {
    #if os(macOS)
    static let shared = ThumbnailCache(
        directory: ThumbnailCache.defaultDirectory,
        photos: PhotoKitAssetSource.shared,
        fetchOwnPreview: ThumbnailCache.previewFromOwnZone,
        observeMemoryPressure: true
    )
    #else
    static let shared = ThumbnailCache(
        directory: ThumbnailCache.defaultDirectory,
        photos: PhotoKitAssetSource.shared,
        observeMemoryPressure: true
    )
    #endif
    /// The small preview of one's own photo that another of one's devices put
    /// into one's own iCloud.
    nonisolated static let previewFromOwnZone: @Sendable (String) async -> URL? = { mediaID in
        let transport = await MainActor.run { SharingController.current?.ownPreviewTransport }
        return await transport?.fetchPreview(mediaID: mediaID)
    }
    /// Maximum disk budget for cached thumbnails before background LRU eviction
    /// trims the oldest-accessed files.
    nonisolated static let defaultDiskByteLimit: Int64 = 1_024 * 1_024 * 1_024
    nonisolated private static let writeCounter = OSAllocatedUnfairLock(initialState: 0)

    /// Per-directory index of observed `<width>x<height>` disk thumbnail size
    /// suffixes and approximate total disk bytes, avoiding 50k–100k-file
    /// `contentsOfDirectory` scans on every single preview arrival or playback.
    private struct DiskDirectoryIndex {
        var sizeSuffixes: Set<String> = []
        var hasScannedDirectory = false
        var estimatedBytes: Int64?
    }

    nonisolated private static let diskIndex = OSAllocatedUnfairLock(initialState: [String: DiskDirectoryIndex]())

    /// Computes platform-tiered in-memory `NSCache` limits so iPhone stays
    /// safely below Jetsam limits while macOS retains its 200 MB headroom.
    nonisolated static func memoryCacheLimits(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        isMacOS: Bool = {
            #if os(macOS)
            return true
            #else
            return false
            #endif
        }()
    ) -> (countLimit: Int, totalCostLimit: Int) {
        if isMacOS {
            return (countLimit: 600, totalCostLimit: 200 * 1024 * 1024)
        }
        let sixGiB: UInt64 = 6 * 1024 * 1024 * 1024
        if physicalMemoryBytes <= sixGiB {
            return (countLimit: 240, totalCostLimit: 64 * 1024 * 1024)
        }
        return (countLimit: 300, totalCostLimit: 80 * 1024 * 1024)
    }

    /// Thread-safe O(1) estimate of disk bytes currently stored in `directory`,
    /// or `nil` when that directory has not been indexed yet.
    nonisolated static func estimatedDiskBytes(in directory: URL) -> Int64? {
        let key = directory.standardizedFileURL.path
        return diskIndex.withLock { $0[key]?.estimatedBytes }
    }

    /// Updates the cached disk-bytes estimate after an external budget scan.
    nonisolated static func recordEstimatedDiskBytes(_ bytes: Int64, in directory: URL) {
        let key = directory.standardizedFileURL.path
        diskIndex.withLock { map in
            var entry = map[key] ?? DiskDirectoryIndex()
            entry.estimatedBytes = max(0, bytes)
            map[key] = entry
        }
    }

    private nonisolated(unsafe) var mediaInsertObserver: NSObjectProtocol?
    private let directory: URL?
    private let photos: (any PhotosAssetSource)?
    /// On-demand fetcher for encrypted own-zone previews (`moments-own-previews`).
    /// Wired to `SharingController.current?.ownPreviewTransport` on Mac; injectable in tests.
    var fetchOwnPreview: (@Sendable (String) async -> URL?)?
    /// Optional cloud-identifier resolver override for tests; nil uses `photos.localIdentifiers(forCloudIdentifiers:)`.
    var resolveCloudIdentifier: (@Sendable (String) async -> String?)?
    /// Positive `photosCloudIdentifier -> photosLocalIdentifier` mappings resolved
    /// on this device. Negative misses are never cached so newly synced iCloud
    /// Photos assets resolve cleanly on retry.
    private var resolvedLocalIDByCloudID: [String: String] = [:]
    /// Photos whose thumbnail or synced preview was unavailable when requested
    /// (e.g. before `ownPreviewTransport` connected at launch or while offline),
    /// retried automatically once sync connects, finishes a pass, or network returns.
    private var missingSyncedPreviewIDs: Set<String> = []
    private let ownPreviewGate: OwnPreviewFetchGate
    /// Bounds concurrent local thumbnail decode/render jobs so a zoom tier
    /// switch never spawns dozens of CPU-heavy tasks fighting the main thread.
    private let decodeGate: OwnPreviewFetchGate
    private nonisolated let cache: NSCache<NSString, ThumbnailImage> = {
        let cache = NSCache<NSString, ThumbnailImage>()
        let limits = ThumbnailCache.memoryCacheLimits()
        cache.countLimit = limits.countLimit
        cache.totalCostLimit = limits.totalCostLimit
        return cache
    }()

    /// Active memory limits on the underlying `NSCache` (exposed for tests).
    var memoryCacheCountLimit: Int { cache.countLimit }
    var memoryCacheTotalCostLimit: Int { cache.totalCostLimit }

    #if os(macOS)
    private nonisolated(unsafe) var memoryPressureSource: DispatchSourceMemoryPressure?
    #else
    private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?
    #endif

    /// Lightweight side-index mapping each photo ID to the highest-resolution
    /// `NSCache` key recorded at the current edition. Holds no strong bitmap
    /// reference so `NSCache` stays sole owner of eviction and memory pressure.
    private struct CachedVariant: Equatable, @unchecked Sendable {
        let key: NSString
        let longEdge: Int
        let edition: Int
    }

    private nonisolated static let bestVariantPruneThreshold = 1_200
    private nonisolated let bestVariantByID = OSAllocatedUnfairLock(initialState: [String: CachedVariant]())

    init(
        directory: URL?,
        photos: (any PhotosAssetSource)?,
        fetchOwnPreview: (@Sendable (String) async -> URL?)? = nil,
        resolveCloudIdentifier: (@Sendable (String) async -> String?)? = nil,
        maxConcurrentOwnPreviewFetches: Int = 6,
        observeMemoryPressure: Bool = false
    ) {
        self.directory = directory
        self.photos = photos
        self.fetchOwnPreview = fetchOwnPreview
        self.resolveCloudIdentifier = resolveCloudIdentifier
        self.ownPreviewGate = OwnPreviewFetchGate(limit: maxConcurrentOwnPreviewFetches)
        self.decodeGate = OwnPreviewFetchGate(limit: max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)))
        self.editions = ThumbnailEditions()
        if let directory {
            TestDataIsolationGuard.assertSafeFileURL(directory, purpose: "ThumbnailCache")
            Self.prepare(directory)
        }
        if observeMemoryPressure {
            installMemoryPressureObserver()
        }
        // Read models on the saving context's queue. A new row cannot own
        // any previously cached pixels, even if it is now the only row.
        mediaInsertObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.willSave, object: nil, queue: nil
        ) { [weak self] notification in
            guard let context = notification.object as? ModelContext else { return }
            let ids = Set(context.insertedModelsArray.compactMap { ($0 as? MediaItem)?.id })
            guard !ids.isEmpty else { return }
            if Thread.isMainThread { MainActor.assumeIsolated { self?.removeFiles(for: ids) } }
            else { Task { @MainActor in self?.removeFiles(for: ids) } }
        }
    }

    deinit {
        if let mediaInsertObserver { NotificationCenter.default.removeObserver(mediaInsertObserver) }
        #if os(macOS)
        memoryPressureSource?.cancel()
        #else
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        #endif
    }

    private func installMemoryPressureObserver() {
        #if os(macOS)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleMemoryPressure()
            }
        }
        source.resume()
        self.memoryPressureSource = source
        #else
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMemoryPressure()
            }
        }
        #endif
    }

    /// Actively releases decoded thumbnail bitmaps and rebuildable side caches
    /// when the system reports memory pressure (iOS memory warning or macOS
    /// warning/critical pressure). Disk cache stays intact.
    func handleMemoryPressure() {
        cache.removeAllObjects()
        bestVariantByID.withLock { $0.removeAll(keepingCapacity: false) }
        SharedPreviewProducer.clearDegradedFileCache()
        SharedPreviewFiles.presence.clearCache()
        SharingController.current?.handleMemoryPressure()
    }

    #if DEBUG
    /// The page probe weighs the bitmaps held in memory by dropping them;
    /// the disk cache stays.
    func dropMemoryForProbe() {
        cache.removeAllObjects()
        bestVariantByID.withLock { $0.removeAll() }
    }
    #endif

    /// Default disk directory for cached thumbnails (nil only if unavailable).
    nonisolated static var diskCacheDirectory: URL? { defaultDirectory }

    nonisolated private static var defaultDirectory: URL? {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return TestDataIsolationGuard.testTempURL("MomentsTestThumbnails") }
        #endif
        return MomentsPersistence.appDataFolder
            .appending(path: "Thumbnails", directoryHint: .isDirectory)
    }

    /// Photos whose look changed in Apple Photos since their thumbnails
    /// were made; a cell showing one loads it again.
    nonisolated let editions: ThumbnailEditions

    private nonisolated static func cacheKey(id: String, edition: Int, width: Int, height: Int) -> NSString {
        (edition == 0 ? "\(id)-\(width)x\(height)" : "\(id)#\(edition)-\(width)x\(height)") as NSString
    }

    /// Held in memory under the photo's edition, so one from before an
    /// edit in Photos is never found again.
    private func key(_ id: String, _ width: Int, _ height: Int) -> NSString {
        Self.cacheKey(id: id, edition: editions.count(of: id), width: width, height: height)
    }

    /// A thumbnail that is already in memory, for drawing it in the first frame.
    func cachedImage(for id: String, width: Int, height: Int) -> ThumbnailImage? {
        let edition = editions.count(of: id)
        let cacheKey = Self.cacheKey(id: id, edition: edition, width: width, height: height)
        guard let image = cache.object(forKey: cacheKey) else { return nil }
        recordBestVariant(id: id, key: cacheKey, longEdge: max(width, height), edition: edition)
        return image
    }

    /// Returns the highest-resolution currently-resident `NSCache` bitmap for
    /// `id` matching its current edition in O(1), with zero disk I/O and zero
    /// actor hop. Safe to call directly inside SwiftUI `View.body` or off the
    /// main actor.
    nonisolated func bestCachedImage(for id: String) -> ThumbnailImage? {
        guard let entry = bestVariantByID.withLock({ $0[id] }) else { return nil }
        let currentEdition = editions.currentCount(of: id)
        guard entry.edition == currentEdition else {
            bestVariantByID.withLock { map in
                if map[id] == entry {
                    map.removeValue(forKey: id)
                }
            }
            return nil
        }
        if let image = cache.object(forKey: entry.key) {
            return image
        }
        bestVariantByID.withLock { map in
            if map[id] == entry {
                map.removeValue(forKey: id)
            }
        }
        return nil
    }

    /// Inserts or refreshes a live decoded bitmap in `NSCache` and updates
    /// `bestVariantByID` immediately when a user taps a tile, guaranteeing a
    /// Frame-0 RAM hit on the destination screen.
    nonisolated func registerHotTexture(
        id: String,
        image: ThumbnailImage,
        pixelWidth: Int,
        pixelHeight: Int
    ) {
        let resolvedWidth: Int
        let resolvedHeight: Int
        if pixelWidth > 0, pixelHeight > 0 {
            resolvedWidth = pixelWidth
            resolvedHeight = pixelHeight
        } else {
            let inferred = Self.inferredPixelSize(of: image)
            resolvedWidth = max(1, pixelWidth > 0 ? pixelWidth : inferred.width)
            resolvedHeight = max(1, pixelHeight > 0 ? pixelHeight : inferred.height)
        }
        let edition = editions.currentCount(of: id)
        let cacheKey = Self.cacheKey(id: id, edition: edition, width: resolvedWidth, height: resolvedHeight)
        let cost = min(resolvedWidth, 16_384) * min(resolvedHeight, 16_384) * 4
        cache.setObject(image, forKey: cacheKey, cost: cost)
        recordBestVariant(
            id: id,
            key: cacheKey,
            longEdge: max(resolvedWidth, resolvedHeight),
            edition: edition
        )
    }

    private nonisolated static func inferredPixelSize(of image: ThumbnailImage) -> (width: Int, height: Int) {
        #if os(macOS)
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        return (max(1, Int(image.size.width.rounded())), max(1, Int(image.size.height.rounded())))
        #else
        if let cgImage = image.cgImage {
            return (max(1, cgImage.width), max(1, cgImage.height))
        }
        let scale = max(1, image.scale)
        return (max(1, Int((image.size.width * scale).rounded())), max(1, Int((image.size.height * scale).rounded())))
        #endif
    }

    private nonisolated func recordBestVariant(id: String, key: NSString, longEdge: Int, edition: Int) {
        let candidate = CachedVariant(key: key, longEdge: longEdge, edition: edition)
        let existing = bestVariantByID.withLock { map -> CachedVariant? in
            guard let current = map[id] else {
                map[id] = candidate
                return nil
            }
            if current.edition != edition || longEdge >= current.longEdge {
                map[id] = candidate
                return nil
            }
            return current
        }
        if let existing, cache.object(forKey: existing.key) == nil {
            bestVariantByID.withLock { map in
                if map[id] == existing {
                    map[id] = candidate
                }
            }
        }
        pruneEvictedVariantsIfNeeded()
    }

    private nonisolated func pruneEvictedVariantsIfNeeded() {
        let snapshot: [String: CachedVariant]? = bestVariantByID.withLock { map in
            guard map.count > Self.bestVariantPruneThreshold else { return nil }
            return map
        }
        guard let snapshot else { return }
        var stale: [(String, CachedVariant)] = []
        stale.reserveCapacity(snapshot.count / 2)
        for (id, variant) in snapshot {
            if variant.edition != editions.currentCount(of: id) || cache.object(forKey: variant.key) == nil {
                stale.append((id, variant))
            }
        }
        guard !stale.isEmpty else { return }
        bestVariantByID.withLock { map in
            for (id, variant) in stale where map[id] == variant {
                map.removeValue(forKey: id)
            }
        }
    }

    /// True when PhotoKit access is available for reading local or iCloud Photos assets.
    var canReadPhotos: Bool {
        photos?.authorizationStatus.canRead == true
    }

    /// Resolves a synced photo's `photosCloudIdentifier` to this device's
    /// `photosLocalIdentifier` when Apple Photos access has already been granted.
    /// Only positive hits are cached so newly synced iCloud Photos assets resolve
    /// cleanly on retry.
    func resolveLocalIdentifier(forCloudIdentifier cloudID: String) async -> String? {
        let trimmed = cloudID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canReadPhotos else { return nil }
        if let cached = resolvedLocalIDByCloudID[trimmed] {
            return cached
        }
        let resolved: String?
        if let customResolver = resolveCloudIdentifier {
            resolved = await customResolver(trimmed)
        } else if let photos {
            let mappings = await photos.localIdentifiers(forCloudIdentifiers: [trimmed])
            resolved = mappings[trimmed]
        } else {
            resolved = nil
        }
        if let resolved, !resolved.isEmpty {
            resolvedLocalIDByCloudID[trimmed] = resolved
            return resolved
        }
        return nil
    }

    /// Evicts a cached `cloudID -> localID` mapping when PhotoKit fails to read it.
    func invalidateResolvedLocalIdentifier(forCloudIdentifier cloudID: String) {
        let trimmed = cloudID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        resolvedLocalIDByCloudID.removeValue(forKey: trimmed)
    }

    /// Wakes visible tiles and face avatars that previously missed their synced
    /// preview (for example before `ownPreviewTransport` connected at launch or
    /// while offline) so they retry fetching from disk or iCloud.
    func retryMissingSyncedPreviews() {
        guard !missingSyncedPreviewIDs.isEmpty else { return }
        let ids = missingSyncedPreviewIDs
        missingSyncedPreviewIDs.removeAll()
        for id in ids {
            SharedPreviewFiles.presence.forget(mediaID: id)
        }
        editions.bump(ids)
    }

    /// Minimum long edge (in pixels) for a local PhotoKit thumbnail to count as
    /// sharp enough without requesting an iCloud Photos network derivative when
    /// `allowNetworkAccess` is enabled.
    nonisolated static let minimumSharpPhotoKitLongEdge = 300

    /// Duplicate public IDs invalidate every shared-ID cache entry. Otherwise a
    /// later unique row could inherit the pixels left by the other row.
    func invalidateAmbiguousMediaIDs(_ ids: Set<String>) async {
        removeFiles(for: ids)
    }

    /// For a non-unique media ID, neither the cache nor a preview or binding
    /// looked up by ID can establish which row supplied the pixels.
    func uncachedOriginal(localIdentifier: String?, bookmark: Data?, width: Int, height: Int) async -> CGImage? {
        guard localIdentifier != nil || bookmark != nil else { return nil }
        let photoKit = localIdentifier != nil && photos?.authorizationStatus.canRead == true ? photos : nil
        let original = ThumbnailSource(id: "", photosLocalIdentifier: localIdentifier, bookmark: bookmark)
        return await Self.load(source: original, photos: photoKit, diskURL: nil,
                               width: width, height: height)?.image
    }

    func image(for item: MediaItem, width: Int, height: Int) async -> ThumbnailImage? {
        await image(for: ThumbnailSource(item: item), width: width, height: height)
    }

    func image(
        for source: ThumbnailSource,
        width: Int,
        height: Int,
        allowNetworkAccess: Bool = false,
        priority: TaskPriority = .userInitiated,
        onOpportunisticPreview: (@MainActor @Sendable (ThumbnailImage) -> Void)? = nil
    ) async -> ThumbnailImage? {
        let edition = editions.count(of: source.id)
        let cacheKey = Self.cacheKey(id: source.id, edition: edition, width: width, height: height)
        #if DEBUG
        ScrollProbe.count("thumbnail.request")
        PageProbe.tally("thumbnail request")
        #endif
        if let cached = cache.object(forKey: cacheKey) {
            missingSyncedPreviewIDs.remove(source.id)
            recordBestVariant(id: source.id, key: cacheKey, longEdge: max(width, height), edition: edition)
            return cached
        }
        #if DEBUG
        PageProbe.tally("thumbnail request not in memory")
        #endif

        var resolved = source
        if resolved.sharedPreview == nil,
           resolved.isSyncedPhoto,
           let diskPreview = SharedPreviewFiles.presence.validatedURL(mediaID: resolved.id, in: .standard) {
            resolved = ThumbnailSource(
                id: resolved.id,
                photosLocalIdentifier: resolved.photosLocalIdentifier,
                bookmark: resolved.bookmark,
                sharedPreview: diskPreview,
                isSyncedPhoto: resolved.isSyncedPhoto,
                photosCloudIdentifier: resolved.photosCloudIdentifier,
                isOwnPhoto: resolved.isOwnPhoto
            )
        }
        var resolvedCloudKey: String?
        if resolved.photosLocalIdentifier == nil,
           resolved.isOwnPhoto,
           canReadPhotos,
           let cloudID = resolved.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cloudID.isEmpty,
           let mappedLocalID = await resolveLocalIdentifier(forCloudIdentifier: cloudID) {
            guard !Task.isCancelled else { return nil }
            resolvedCloudKey = cloudID
            resolved = ThumbnailSource(
                id: resolved.id,
                photosLocalIdentifier: mappedLocalID,
                bookmark: resolved.bookmark,
                sharedPreview: resolved.sharedPreview,
                isSyncedPhoto: resolved.isSyncedPhoto,
                photosCloudIdentifier: resolved.photosCloudIdentifier,
                isOwnPhoto: resolved.isOwnPhoto
            )
        }

        // Asking PhotoKit before access was granted could raise the system prompt.
        let photoKit = resolved.photosLocalIdentifier != nil && photos?.authorizationStatus.canRead == true ? photos : nil
        let diskURL = directory?.appending(path: "\(Self.fileName(for: resolved.id))-\(width)x\(height).jpg")
        let deliverPreview: (@Sendable (CGImage) -> Void)? = onOpportunisticPreview.map { handler in
            let sourceID = resolved.id
            let targetLongEdge = max(width, height)
            return { @Sendable [weak self] cgImage in
                Task { @MainActor in
                    #if os(macOS)
                    let preview = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    #else
                    let preview = UIImage(cgImage: cgImage)
                    #endif
                    guard let self, self.editions.count(of: sourceID) == edition else { return }
                    if max(cgImage.width, cgImage.height) < targetLongEdge {
                        self.registerHotTexture(
                            id: sourceID,
                            image: preview,
                            pixelWidth: cgImage.width,
                            pixelHeight: cgImage.height
                        )
                    }
                    handler(preview)
                }
            }
        }
        let resolvedForLoad = resolved
        let versions = self.editions
        let writeIfCurrent: @Sendable (URL, Data) -> Bool = { url, bytes in
            versions.writeIfCurrent(bytes, to: url, id: resolvedForLoad.id, edition: edition)
        }
        let decodeGate = self.decodeGate
        let work = Task.detached(priority: priority) { () async -> (image: CGImage, isFinal: Bool)? in
            guard await decodeGate.acquire() else { return nil }
            let loaded = await Self.load(
                source: resolvedForLoad,
                photos: photoKit,
                diskURL: diskURL,
                width: width,
                height: height,
                allowNetworkAccess: allowNetworkAccess,
                writeIfCurrent: writeIfCurrent,
                onOpportunisticPreview: deliverPreview
            )
            await decodeGate.release()
            return loaded
        }
        var result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }

        guard editions.count(of: resolved.id) == edition else { return nil }

        // On-demand encrypted preview fallback for own-zone synced photos (e.g.
        // fresh reinstall before Apple Photos permission or a second Mac without
        // local originals). Bounded by `ownPreviewGate` with cancellation support.
        var fetchedOwnPreviewNow = false
        if result == nil,
           !Task.isCancelled,
           resolved.isOwnPhoto,
           resolved.hasOriginal,
           let fetcher = fetchOwnPreview {
            if let resolvedCloudKey {
                resolvedLocalIDByCloudID.removeValue(forKey: resolvedCloudKey)
            }
            let gate = ownPreviewGate
            let acquired = await gate.acquire()
            if acquired {
                let fetchedURL: URL?
                if Task.isCancelled {
                    fetchedURL = nil
                } else {
                    fetchedURL = await fetcher(resolved.id)
                }
                await gate.release()
                if let fetchedURL, !Task.isCancelled {
                    fetchedOwnPreviewNow = true
                    SharedPreviewFiles.presence.forget(mediaID: resolved.id)
                    let previewSource = ThumbnailSource(
                        id: resolved.id,
                        photosLocalIdentifier: nil,
                        bookmark: nil,
                        sharedPreview: fetchedURL,
                        isSyncedPhoto: true,
                        photosCloudIdentifier: resolved.photosCloudIdentifier,
                        isOwnPhoto: true
                    )
                    let previewWork = Task.detached(priority: .userInitiated) { () async -> (image: CGImage, isFinal: Bool)? in
                        await Self.load(
                            source: previewSource,
                            photos: nil,
                            diskURL: diskURL,
                            width: width,
                            height: height,
                            allowNetworkAccess: false,
                            writeIfCurrent: writeIfCurrent
                        )
                    }
                    result = await withTaskCancellationHandler {
                        await previewWork.value
                    } onCancel: {
                        previewWork.cancel()
                    }
                }
            }
        }

        guard let result else {
            if !Task.isCancelled, resolved.hasOriginal || resolved.isSyncedPhoto {
                missingSyncedPreviewIDs.insert(resolved.id)
            }
            return nil
        }

        guard editions.count(of: resolved.id) == edition else { return nil }
        let wasMissing = missingSyncedPreviewIDs.remove(resolved.id) != nil
        if fetchedOwnPreviewNow, editions.count(of: resolved.id) == edition {
            // Notify sibling views mounted at other dimensions (such as chapter
            // covers or face avatars) that a readable preview just arrived.
            editions.bump([resolved.id])
        } else if wasMissing, editions.count(of: resolved.id) == edition {
            editions.bump([resolved.id])
        }

        #if os(macOS)
        let image = NSImage(cgImage: result.image, size: NSSize(width: result.image.width, height: result.image.height))
        #else
        let image = UIImage(cgImage: result.image)
        #endif
        if result.isFinal {
            let finalEdition = editions.count(of: resolved.id)
            let finalKey = Self.cacheKey(id: resolved.id, edition: finalEdition, width: width, height: height)
            cache.setObject(image, forKey: finalKey, cost: result.image.bytesPerRow * result.image.height)
            recordBestVariant(id: resolved.id, key: finalKey, longEdge: max(width, height), edition: finalEdition)
        }
        return image
    }

    /// Pre-decodes upcoming thumbnails at low priority without starving active
    /// gesture or layout frames. Cancelling the returned task stops remaining
    /// items cleanly; `onDecoded` notifies callers (such as the CALayer pinch
    /// canvas) as each bitmap becomes ready in RAM.
    func prewarm(
        _ sources: [ThumbnailSource],
        width: Int,
        height: Int,
        onDecoded: ((_ id: String, _ image: ThumbnailImage) -> Void)? = nil
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let syncBudget = onDecoded == nil ? 4 : 2
            var syncHits = 0
            for source in sources {
                guard !Task.isCancelled else { return }
                if let cached = self.cachedImage(for: source.id, width: width, height: height) {
                    onDecoded?(source.id, cached)
                    syncHits += 1
                    if syncHits >= syncBudget {
                        syncHits = 0
                        await Task.yield()
                    }
                    continue
                }
                syncHits = 0
                if let loaded = await self.image(for: source, width: width, height: height, priority: .utility) {
                    guard !Task.isCancelled else { return }
                    onDecoded?(source.id, loaded)
                }
            }
        }
    }

    /// A thumbnail to look at rather than show (the cover picker): from the
    /// disk cache when it is there, otherwise read the way a cell's is,
    /// from images already on this Mac (never iCloud). Neither kept in
    /// memory nor written to disk, so a pass over many photos pushes no
    /// cell's thumbnail out. Nil when no real picture could be read.
    func lookImage(for source: ThumbnailSource, width: Int, height: Int) async -> CGImage? {
        await look(at: source, width: width, height: height, allowNetworkAccess: false)
    }

    /// The same for a chapter film the person opened, which needs a picture of
    /// every photo its chapter shows. A photo that came from another of their
    /// devices is found in Apple Photos by its iCloud identifier, as a cell
    /// finds it. What is not on this device is fetched small, for at most
    /// `patience`: from iCloud Photos, or the preview in the person's own
    /// iCloud. Never the partner's: their previews arrive by themselves.
    func filmImage(for photo: ThumbnailSource, width: Int, height: Int, patience: Duration) async -> CGImage? {
        var source: ThumbnailSource = photo
        var cloudID: String?
        if photo.photosLocalIdentifier == nil, photo.sharedPreview == nil, photo.isOwnPhoto,
           let identifier = photo.photosCloudIdentifier, let local = await resolveLocalIdentifier(forCloudIdentifier: identifier) {
            cloudID = identifier
            source = ThumbnailSource(
                id: photo.id, photosLocalIdentifier: local, bookmark: photo.bookmark, isSyncedPhoto: photo.isSyncedPhoto,
                photosCloudIdentifier: identifier, isOwnPhoto: true
            )
        }
        let here: CGImage? = await lookImage(for: source, width: width, height: height)
        if let here, max(here.width, here.height) >= Self.minimumSharpPhotoKitLongEdge { return here }
        guard patience > .zero, source.isOwnPhoto, source.hasOriginal, !Task.isCancelled else { return here }
        let known: ThumbnailSource = source
        let gone: String? = cloudID
        let fetched: CGImage? = await Self.within(patience) { [self] () async -> CGImage? in
            if known.photosLocalIdentifier != nil,
               let image = await look(at: known, width: width, height: height, allowNetworkAccess: true) { return image }
            // Photos no longer has it under that identifier.
            if let gone { await invalidateResolvedLocalIdentifier(forCloudIdentifier: gone) }
            guard here == nil, !Task.isCancelled,
                  let preview = await (fetchOwnPreview ?? Self.previewFromOwnZone)(known.id) else { return nil }
            let own = ThumbnailSource(id: known.id, sharedPreview: preview, isSyncedPhoto: true)
            return await look(at: own, width: width, height: height, allowNetworkAccess: false)
        }
        return fetched ?? here
    }

    /// Nil when `work` takes longer than `time`; it is then cancelled and not waited for.
    private nonisolated static func within(_ time: Duration, _ work: @escaping @Sendable () async -> CGImage?) async -> CGImage? {
        let first = AsyncStream<CGImage?> { (continuation: AsyncStream<CGImage?>.Continuation) in
            let working = Task {
                continuation.yield(await work())
                continuation.finish()
            }
            let waiting = Task {
                try? await Task.sleep(for: time)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                working.cancel()
                waiting.cancel()
            }
        }
        for await image in first { return image }
        return nil
    }

    private func look(at source: ThumbnailSource, width: Int, height: Int, allowNetworkAccess: Bool) async -> CGImage? {
        let edition = editions.count(of: source.id)
        let photoKit = source.photosLocalIdentifier != nil && photos?.authorizationStatus.canRead == true ? photos : nil
        let diskURL = directory?.appending(path: "\(Self.fileName(for: source.id))-\(width)x\(height).jpg")
        let work = Task.detached(priority: .utility) { () async -> (image: CGImage, isFinal: Bool)? in
            await Self.load(
                source: source, photos: photoKit, diskURL: diskURL, width: width, height: height, allowNetworkAccess: allowNetworkAccess
            )
        }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard let result, result.isFinal, editions.count(of: source.id) == edition else { return nil }
        return result.image
    }

    /// Maximum long edge (in pixels) decoded for aspect-fill cover thumbnails,
    /// keeping extreme panoramas and tall screenshots sharp without OOM spikes.
    nonisolated static let maxCoverDecodePixelSize = 4096

    /// Computes the `kCGImageSourceThumbnailMaxPixelSize` needed so an image of
    /// `sourceWidth × sourceHeight` fills a `targetWidth × targetHeight` box
    /// without excessive short-edge downscaling, bounded by `limit`.
    nonisolated static func coverMaxPixelSize(
        sourceWidth: Int,
        sourceHeight: Int,
        targetWidth: Int,
        targetHeight: Int,
        limit: Int = maxCoverDecodePixelSize
    ) -> Int {
        let fallback = max(1, max(targetWidth, targetHeight))
        guard sourceWidth > 0, sourceHeight > 0, targetWidth > 0, targetHeight > 0 else {
            return min(limit, fallback)
        }
        let coverScale = max(Double(targetWidth) / Double(sourceWidth), Double(targetHeight) / Double(sourceHeight))
        let neededLongEdge = Int(ceil(coverScale * Double(max(sourceWidth, sourceHeight))))
        return min(limit, max(fallback, neededLongEdge))
    }

    nonisolated private static func orientedPixelSize(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return nil
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? Int) ?? 1
        // EXIF orientations 5..8 rotate by 90°/270°, swapping display width and height.
        if (5...8).contains(orientation) {
            return (height, width)
        }
        return (width, height)
    }

    /// True when an upgraded preview file on disk is newer than the cached
    /// thumbnail JPEG so callers never stay stuck on a degraded cached copy.
    nonisolated private static func isDiskCacheStale(diskURL: URL, sharedPreview: URL?) -> Bool {
        guard let sharedPreview else { return false }
        var disk = diskURL
        var preview = sharedPreview
        disk.removeAllCachedResourceValues()
        preview.removeAllCachedResourceValues()
        guard let diskDate = (try? disk.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              let previewDate = (try? preview.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            return false
        }
        return previewDate > diskDate
    }

    nonisolated private static func load(
        source: ThumbnailSource,
        photos: (any PhotosAssetSource)?,
        diskURL: URL?,
        width: Int,
        height: Int,
        allowNetworkAccess: Bool = false,
        writeIfCurrent: (@Sendable (URL, Data) -> Bool)? = nil,
        onOpportunisticPreview: (@Sendable (CGImage) -> Void)? = nil
    ) async -> (image: CGImage, isFinal: Bool)? {
        if let diskURL,
           !isDiskCacheStale(diskURL: diskURL, sharedPreview: source.sharedPreview),
           let cached = decodedImage(at: diskURL) {
            return (cached, true)
        }
        // A cell that scrolled away before the work started needs nothing.
        guard !Task.isCancelled else { return nil }
        var made: CGImage?
        var opportunisticLocal: CGImage?
        // Always try local PhotoKit first (never hits network for locally stored
        // photos). When `allowNetworkAccess` is enabled (iPhone Optimize Storage
        // tiles), a small degraded local micro-thumbnail surfaces immediately
        // while a network request fetches the sharp grid derivative from iCloud,
        // and cloud-offloaded assets with no local copy fall through to network.
        if let identifier = source.photosLocalIdentifier, let photos {
            let localImage = await photoKitThumbnail(
                photos: photos,
                identifier: identifier,
                width: width,
                height: height,
                networkAccessAllowed: false
            )
            if allowNetworkAccess {
                let sharpThreshold = min(max(width, height), minimumSharpPhotoKitLongEdge)
                if let localImage, max(localImage.width, localImage.height) >= sharpThreshold {
                    made = localImage
                } else {
                    if let localImage {
                        opportunisticLocal = localImage
                        onOpportunisticPreview?(localImage)
                    }
                    if !Task.isCancelled,
                       let cloudImage = await photoKitThumbnail(
                        photos: photos,
                        identifier: identifier,
                        width: width,
                        height: height,
                        networkAccessAllowed: true
                       ) {
                        made = cloudImage
                    }
                }
            } else {
                made = localImage
            }
        }
        if made == nil, let bookmark = source.bookmark {
            made = await fileThumbnail(bookmark: bookmark, targetWidth: width, targetHeight: height)
        }
        if made == nil, let preview = source.sharedPreview {
            if let data = try? Data(contentsOf: preview), !data.isEmpty,
               let decoded = decodedImage(data: data, targetWidth: width, targetHeight: height) {
                made = decoded
            } else if FileManager.default.fileExists(atPath: preview.path) {
                // Evict corrupt/unreadable preview files at decode time so the
                // next on-demand fetch or retry pulls fresh bytes from CloudKit.
                try? FileManager.default.removeItem(at: preview)
                SharedPreviewFiles.presence.forget(mediaID: source.id)
                SharedPreviewProducer.forgetDegradedCache(at: preview)
            }
        }
        if let made {
            if let writeIfCurrent, let diskURL { writeJPEG(made, to: diskURL, writeIfCurrent: writeIfCurrent) }
            return (made, true)
        }
        // If iCloud Photos timed out or is offline, keep showing the local
        // micro-preview without freezing it to disk so a later appear or retry
        // can upgrade it to crisp pixels.
        if let opportunisticLocal {
            return (opportunisticLocal, false)
        }
        // Real photos (local or synced) whose source cannot be read yet never fall
        // back to the synthetic demo stand-in and never write a placeholder to disk.
        if source.hasOriginal || source.isSyncedPhoto { return nil }
        guard let generated = DeterministicThumbnailRenderer.image(id: source.id, width: width, height: height) else { return nil }
        // Demo items have nothing else to show.
        if let writeIfCurrent, let diskURL { writeJPEG(generated, to: diskURL, writeIfCurrent: writeIfCurrent) }
        return (generated, true)
    }

    nonisolated private static func fileThumbnail(bookmark: Data, targetWidth: Int, targetHeight: Int) async -> CGImage? {
        guard let resolved = try? OriginalMediaBookmark.resolve(bookmark) else { return nil }
        // Outside the sandbox this returns false for plain paths; the file is
        // still readable, so it only decides whether to stop access again.
        let scoped = resolved.url.startAccessingSecurityScopedResource()
        defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
        let fallbackMax = max(1, max(targetWidth, targetHeight))
        if let source = CGImageSourceCreateWithURL(resolved.url as CFURL, nil) {
            let maxPixelSize: Int
            if let size = orientedPixelSize(of: source) {
                maxPixelSize = coverMaxPixelSize(
                    sourceWidth: size.width,
                    sourceHeight: size.height,
                    targetWidth: targetWidth,
                    targetHeight: targetHeight
                )
            } else {
                maxPixelSize = fallbackMax
            }
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ] as CFDictionary) {
                return image
            }
        }
        // ImageIO cannot read videos: their thumbnail is a frame near the start.
        return await videoFrame(url: resolved.url, maxPixelSize: fallbackMax)
    }

    nonisolated static func videoFrame(url: URL, maxPixelSize: Int) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        // The very first frame of a phone video is often black or blurred.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        if let frame = try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image {
            return frame
        }
        return try? await generator.image(at: .zero).image
    }

    nonisolated private static func decodedImage(at url: URL) -> CGImage? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// Fetches a PhotoKit thumbnail directly as a `CGImage` (avoiding the
    /// TIFF -> PNG encode -> PNG decode round trip), downscaling only when
    /// PhotoKit returns a larger copy than `coverMaxPixelSize`. Falls back to
    /// `thumbnailData` only for legacy test doubles that do not conform to
    /// `DirectThumbnailImageSource`.
    nonisolated private static func photoKitThumbnail(
        photos: any PhotosAssetSource,
        identifier: String,
        width: Int,
        height: Int,
        networkAccessAllowed: Bool
    ) async -> CGImage? {
        let targetSize = CGSize(width: width, height: height)
        if let direct = await photos.thumbnailImage(
            forLocalIdentifier: identifier,
            targetSize: targetSize,
            networkAccessAllowed: networkAccessAllowed
        ) {
            return scaledThumbnail(direct, targetWidth: width, targetHeight: height)
        }
        guard !(photos is DirectThumbnailImageSource) else { return nil }
        if let data = try? await photos.thumbnailData(
            forLocalIdentifier: identifier,
            targetSize: targetSize,
            networkAccessAllowed: networkAccessAllowed
        ) {
            return decodedImage(data: data, targetWidth: width, targetHeight: height)
        }
        return nil
    }

    /// Downscales `image` proportionally to fit within `coverMaxPixelSize` on
    /// its long edge while preserving wide-gamut RGB color spaces (such as
    /// Display P3). Images already within budget are returned untouched.
    nonisolated static func scaledThumbnail(_ image: CGImage, targetWidth: Int, targetHeight: Int) -> CGImage {
        let srcWidth = image.width
        let srcHeight = image.height
        guard srcWidth > 0, srcHeight > 0 else { return image }
        let maxPixelSize = coverMaxPixelSize(
            sourceWidth: srcWidth,
            sourceHeight: srcHeight,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        )
        let longEdge = max(srcWidth, srcHeight)
        guard longEdge > maxPixelSize else { return image }

        let scale = Double(maxPixelSize) / Double(longEdge)
        let dstWidth = max(1, Int((Double(srcWidth) * scale).rounded()))
        let dstHeight = max(1, Int((Double(srcHeight) * scale).rounded()))
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            hasAlpha = false
        default:
            hasAlpha = true
        }
        let bitmapInfo: UInt32 = (hasAlpha ? CGImageAlphaInfo.premultipliedFirst.rawValue : CGImageAlphaInfo.noneSkipFirst.rawValue)
            | CGBitmapInfo.byteOrder32Little.rawValue

        var candidateSpaces: [CGColorSpace] = []
        if let cs = image.colorSpace, cs.supportsOutput, cs.model == .rgb {
            candidateSpaces.append(cs)
        }
        if image.colorSpace?.isWideGamutRGB == true, let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            candidateSpaces.append(p3)
        }
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            candidateSpaces.append(srgb)
        }
        for space in candidateSpaces {
            if let context = CGContext(
                data: nil,
                width: dstWidth,
                height: dstHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: bitmapInfo
            ) {
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: dstWidth, height: dstHeight))
                if let scaled = context.makeImage() {
                    return scaled
                }
            }
        }
        return image
    }

    nonisolated private static func decodedImage(data: Data, targetWidth: Int, targetHeight: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let maxPixelSize: Int
        if let size = orientedPixelSize(of: source) {
            maxPixelSize = coverMaxPixelSize(
                sourceWidth: size.width,
                sourceHeight: size.height,
                targetWidth: targetWidth,
                targetHeight: targetHeight
            )
        } else {
            maxPixelSize = max(1, max(targetWidth, targetHeight))
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }

    nonisolated private static func writeJPEG(_ image: CGImage, to url: URL, writeIfCurrent: (URL, Data) -> Bool) {
        // Encoded in memory and written atomically: a reader never sees a
        // half-written file, and a killed app leaves none behind.
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        let bytes = data as Data
        let directory = url.deletingLastPathComponent()
        // Register the size suffix BEFORE writing atomically so a concurrent
        // `removeFiles` / `invalidatePreviews` can never miss a brand-new size tier.
        registerSizeSuffix(fromFileName: url.lastPathComponent, in: directory)
        guard writeIfCurrent(url, bytes) else { return }
        recordWrittenBytes(Int64(bytes.count), in: directory)
        let shouldEvict = writeCounter.withLock { count -> Bool in
            count += 1
            if count >= 200 {
                count = 0
                return true
            }
            return false
        }
        if shouldEvict {
            Task.detached(priority: .background) {
                _ = Self.evictDiskCacheIfNeeded(in: directory, budget: MediaCacheBudget.current())
            }
        }
    }

    nonisolated private static func sizeSuffix(fromFileName name: String) -> String? {
        guard name.hasSuffix(".jpg") else { return nil }
        let stem = name.dropLast(4)
        guard let dash = stem.lastIndex(of: "-") else { return nil }
        let suffix = stem[stem.index(after: dash)...]
        guard !suffix.isEmpty else { return nil }
        return String(suffix)
    }

    nonisolated private static func registerSizeSuffix(fromFileName name: String, in directory: URL) {
        guard let suffix = sizeSuffix(fromFileName: name) else { return }
        let key = directory.standardizedFileURL.path
        diskIndex.withLock { map in
            var entry = map[key] ?? DiskDirectoryIndex()
            entry.sizeSuffixes.insert(suffix)
            map[key] = entry
        }
    }

    nonisolated private static func recordWrittenBytes(_ byteCount: Int64, in directory: URL) {
        guard byteCount > 0 else { return }
        let key = directory.standardizedFileURL.path
        diskIndex.withLock { map in
            var entry = map[key] ?? DiskDirectoryIndex()
            if let existing = entry.estimatedBytes {
                entry.estimatedBytes = existing + byteCount
            }
            map[key] = entry
        }
    }

    nonisolated private static func recordRemovedBytes(_ byteCount: Int64, in directory: URL) {
        guard byteCount > 0 else { return }
        let key = directory.standardizedFileURL.path
        diskIndex.withLock { map in
            guard var entry = map[key], let existing = entry.estimatedBytes else { return }
            entry.estimatedBytes = max(0, existing - byteCount)
            map[key] = entry
        }
    }

    /// Drops the saved thumbnails of photos purged from Moments, at every size.
    func removeFiles(for ids: Set<String>) {
        guard !ids.isEmpty else { return }
        // Fence old loads before unlinking. Complete the indexed removal
        // before a new request can read the same public-ID filename.
        editions.bump(ids)
        bestVariantByID.withLock { map in
            for id in ids { map.removeValue(forKey: id) }
        }
        #if os(macOS)
        PhotoViewerImageCache.shared.forget(ids)
        #endif
        if let directory {
            _ = Self.removeFiles(in: directory, redo: ids, ifSavedBefore: [:])
        }
    }

    /// Evicts stale disk thumbnails and bumps editions when a shared or own
    /// preview file is written or upgraded so every mounted tile reloads sharp pixels.
    func invalidatePreviews(for mediaIDs: Set<String>) async {
        await followPhotosEdits(redo: mediaIDs, ifSavedBefore: [:])
    }

    /// Makes the thumbnails of photos edited in Apple Photos (cropped,
    /// colors adjusted, or the edit reverted) again: every one of `redo`,
    /// and those of `ifSavedBefore` saved before the given time. Saved files
    /// go first, then the copies in memory, so a cell that loads again gets
    /// the new look.
    func followPhotosEdits(redo: Set<String>, ifSavedBefore: [String: Date]) async {
        guard !redo.isEmpty || !ifSavedBefore.isEmpty else { return }
        var changed = redo
        if let directory {
            let removed = await Task.detached(priority: .utility) {
                Self.removeFiles(in: directory, redo: redo, ifSavedBefore: ifSavedBefore)
            }.value
            changed.formUnion(removed)
        }
        guard !changed.isEmpty else { return }
        editions.bump(changed)
        bestVariantByID.withLock { map in
            for id in changed { map.removeValue(forKey: id) }
        }
        #if os(macOS)
        // The Mac's photo viewer keeps its own few full-size copies.
        PhotoViewerImageCache.shared.forget(changed)
        #endif
        await VisionClassificationCache.shared.invalidate(mediaIDs: changed)
    }

    /// Removes disk thumbnails for `redo` and `ifSavedBefore`. Uses O(1) direct
    /// path unlinking against the directory's indexed size buckets instead of
    /// scanning 50k–100k filenames with `contentsOfDirectory`, falling back to a
    /// single directory scan only to bootstrap an unindexed folder or handle
    /// giant bulk purges.
    nonisolated static func removeFiles(in directory: URL, redo: Set<String>, ifSavedBefore: [String: Date]) -> Set<String> {
        let allIDs = redo.union(ifSavedBefore.keys)
        guard !allIDs.isEmpty else { return [] }

        let dirKey = directory.standardizedFileURL.path
        let indexSnapshot = diskIndex.withLock { $0[dirKey] }
        let manager = FileManager.default

        if let indexSnapshot, indexSnapshot.hasScannedDirectory {
            let suffixes = indexSnapshot.sizeSuffixes
            if suffixes.isEmpty {
                return []
            }
            if allIDs.count * suffixes.count <= 20_000 {
                var removed = Set<String>()
                var removedBytes: Int64 = 0
                let dirPath = directory.path
                for id in allIDs {
                    let prefix = fileName(for: id)
                    let isRedo = redo.contains(id)
                    let editedAt = isRedo ? nil : ifSavedBefore[id]
                    for suffix in suffixes {
                        let fullPath = "\(dirPath)/\(prefix)-\(suffix).jpg"
                        var st = Darwin.stat()
                        guard Darwin.lstat(fullPath, &st) == 0 else { continue }
                        if !isRedo {
                            guard let editedAt else { continue }
                            let savedAt = Date(
                                timeIntervalSince1970: Double(st.st_mtimespec.tv_sec)
                                    + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                            )
                            guard savedAt < editedAt else { continue }
                        }
                        if Darwin.unlink(fullPath) == 0 {
                            removed.insert(id)
                            removedBytes += max(0, Int64(st.st_size))
                        }
                    }
                }
                if removedBytes > 0 {
                    recordRemovedBytes(removedBytes, in: directory)
                }
                return removed
            }
        }

        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return [] }
        var idsByFileName: [String: String] = [:]
        idsByFileName.reserveCapacity(allIDs.count)
        for id in allIDs { idsByFileName[fileName(for: id)] = id }
        var discoveredSuffixes = Set<String>()
        var removed = Set<String>()
        var removedBytes: Int64 = 0
        for name in names {
            if let suffix = sizeSuffix(fromFileName: name) {
                discoveredSuffixes.insert(suffix)
            }
            // "<file name>-<width>x<height>.jpg"; the size has no dash.
            guard let dash = name.lastIndex(of: "-"), let id = idsByFileName[String(name[..<dash])] else { continue }
            let url = directory.appending(path: name)
            var st = Darwin.stat()
            let hasStat = Darwin.lstat(url.path, &st) == 0
            if !redo.contains(id) {
                guard let editedAt = ifSavedBefore[id], hasStat else { continue }
                let savedAt = Date(
                    timeIntervalSince1970: Double(st.st_mtimespec.tv_sec)
                        + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                )
                guard savedAt < editedAt else { continue }
            }
            if Darwin.unlink(url.path) == 0 {
                removed.insert(id)
                if hasStat {
                    removedBytes += max(0, Int64(st.st_size))
                }
            }
        }
        diskIndex.withLock { map in
            var entry = map[dirKey] ?? DiskDirectoryIndex()
            entry.sizeSuffixes.formUnion(discoveredSuffixes)
            entry.hasScannedDirectory = true
            if let existing = entry.estimatedBytes, removedBytes > 0 {
                entry.estimatedBytes = max(0, existing - removedBytes)
            }
            map[dirKey] = entry
        }
        return removed
    }

    /// Photos identifiers contain "/", which cannot be in a file name.
    nonisolated private static func fileName(for id: String) -> String {
        id.replacingOccurrences(of: "/", with: "_")
    }

    /// Marks a thumbnail cache directory as excluded from Time Machine and
    /// device backups.
    nonisolated static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    /// Evicts oldest-accessed cached thumbnail files in `directory` according
    /// to `budget`. Skips eviction completely when `budget` is `.unlimited`.
    @discardableResult
    nonisolated static func evictDiskCacheIfNeeded(
        in directory: URL,
        budget: MediaCacheBudget
    ) -> Int {
        guard let maxBytes = budget.byteLimit else { return 0 }
        return evictDiskCacheIfNeeded(in: directory, maxBytes: maxBytes)
    }

    /// Evicts the oldest-accessed cached thumbnail files in `directory` when
    /// total disk usage exceeds `maxBytes`. Returns the number of evicted files.
    @discardableResult
    nonisolated static func evictDiskCacheIfNeeded(
        in directory: URL,
        maxBytes: Int64 = defaultDiskByteLimit
    ) -> Int {
        guard maxBytes >= 0 else { return 0 }
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentAccessDateKey, .contentModificationDateKey]
        guard let urls = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        struct Entry {
            let url: URL
            let bytes: Int64
            let lastUsed: Date
        }
        var entries: [Entry] = []
        entries.reserveCapacity(urls.count)
        var totalBytes: Int64 = 0
        var discoveredSuffixes = Set<String>()
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            if let suffix = sizeSuffix(fromFileName: url.lastPathComponent) {
                discoveredSuffixes.insert(suffix)
            }
            let size = Int64(values.fileSize ?? 0)
            let lastUsed = values.contentAccessDate ?? values.contentModificationDate ?? .distantPast
            entries.append(Entry(url: url, bytes: size, lastUsed: lastUsed))
            totalBytes += size
        }
        var evicted = 0
        if totalBytes > maxBytes {
            entries.sort { lhs, rhs in
                if lhs.lastUsed != rhs.lastUsed { return lhs.lastUsed < rhs.lastUsed }
                return lhs.url.lastPathComponent < rhs.url.lastPathComponent
            }
            for entry in entries where totalBytes > maxBytes {
                if (try? manager.removeItem(at: entry.url)) != nil {
                    totalBytes -= entry.bytes
                    evicted += 1
                }
            }
        }
        let dirKey = directory.standardizedFileURL.path
        diskIndex.withLock { map in
            var entry = map[dirKey] ?? DiskDirectoryIndex()
            entry.sizeSuffixes.formUnion(discoveredSuffixes)
            entry.hasScannedDirectory = true
            entry.estimatedBytes = max(0, totalBytes)
            map[dirKey] = entry
        }
        return evicted
    }

    /// Creates the folder, marks it excluded from backups, removes legacy PNG
    /// thumbnails (and stale iOS stand-ins once), and enforces the 1 GB disk
    /// LRU cap in the background.
    private static func prepare(_ directory: URL) {
        let existedBefore = FileManager.default.fileExists(atPath: directory.path)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.excludeFromBackup(directory)
        let dirKey = directory.standardizedFileURL.path
        if !existedBefore {
            diskIndex.withLock { map in
                var entry = map[dirKey] ?? DiskDirectoryIndex()
                entry.hasScannedDirectory = true
                entry.estimatedBytes = 0
                map[dirKey] = entry
            }
            return
        }
        #if os(iOS)
        let purgeSyncedStandIns: Bool = {
            guard directory == defaultDirectory else { return false }
            let key = "moments.thumbnails.purgedSyncedStandIns.v1"
            guard !UserDefaults.standard.bool(forKey: key) else { return false }
            UserDefaults.standard.set(true, forKey: key)
            return true
        }()
        #else
        let purgeSyncedStandIns = false
        #endif
        Task.detached(priority: .utility) {
            let manager = FileManager.default
            var discoveredSuffixes = Set<String>()
            if let names = try? manager.contentsOfDirectory(atPath: directory.path) {
                for name in names {
                    if name.hasSuffix(".png") || (purgeSyncedStandIns && name.hasSuffix(".jpg")) {
                        try? manager.removeItem(at: directory.appending(path: name))
                    } else if let suffix = Self.sizeSuffix(fromFileName: name) {
                        discoveredSuffixes.insert(suffix)
                    }
                }
            }
            Self.diskIndex.withLock { map in
                var entry = map[dirKey] ?? DiskDirectoryIndex()
                entry.sizeSuffixes.formUnion(discoveredSuffixes)
                entry.hasScannedDirectory = true
                map[dirKey] = entry
            }
            Self.evictDiskCacheIfNeeded(in: directory, budget: MediaCacheBudget.current())
        }
    }
}

/// How many times each photo's look changed in Apple Photos while Moments
/// was open. Cells read it, so the ones showing an edited photo load again.
///
/// Observation is sharded across 512 independent `@Observable` buckets rather
/// than a single dictionary so bumping one arriving preview invalidates only
/// the views matching that photo's bucket (~99.8% isolated) with zero heap
/// allocations inside SwiftUI `View.body`.
@MainActor
final class ThumbnailEditions {
    @MainActor
    @Observable
    fileprivate final class Bucket {
        var version = 0
    }

    private static let bucketCount = 512
    private let buckets: [Bucket] = (0..<ThumbnailEditions.bucketCount).map { _ in Bucket() }
    private var counts: [String: Int] = [:]
    private nonisolated let snapshot = OSAllocatedUnfairLock(initialState: [String: Int]())

    func count(of id: String) -> Int {
        _ = buckets[Self.bucketIndex(for: id)].version
        return counts[id] ?? 0
    }

    /// Thread-safe O(1) read of the current edition for nonisolated cache lookups.
    nonisolated func currentCount(of id: String) -> Int {
        snapshot.withLock { $0[id] ?? 0 }
    }

    // Encoding happens outside the lock. Only commit the finished JPEG
    // while its edition is current, serialized with bump's publication.
    nonisolated func writeIfCurrent(_ bytes: Data, to url: URL, id: String, edition: Int) -> Bool {
        snapshot.withLock { counts in
            guard (counts[id] ?? 0) == edition else { return false }
            return (try? bytes.write(to: url, options: .atomic)) != nil
        }
    }

    func bump(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        var touchedBuckets = Set<Int>()
        touchedBuckets.reserveCapacity(min(ids.count, Self.bucketCount))
        var updates: [(String, Int)] = []
        updates.reserveCapacity(ids.count)
        for id in ids {
            let next = (counts[id] ?? 0) + 1
            counts[id] = next
            updates.append((id, next))
            touchedBuckets.insert(Self.bucketIndex(for: id))
        }
        snapshot.withLock { map in
            for (id, value) in updates {
                map[id] = value
            }
        }
        for idx in touchedBuckets {
            buckets[idx].version &+= 1
        }
    }

    private nonisolated static func bucketIndex(for id: String) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in id.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Int(hash & UInt64(bucketCount - 1))
    }
}

/// Which picture a thumbnail cell shows while it loads (pure, so it is
/// unit-tested without a window).
///
/// A cell keeps the last picture it loaded for its photo, tagged with that
/// photo's id. When the cell's size or the photo's edition changes, that
/// picture stays until the new one fades in, instead of the cell going back
/// to its grey tint; only a different photo clears it, and a failed load
/// keeps it.
struct ThumbnailSlot<Picture> {
    private(set) var photoID: String?
    private(set) var picture: Picture?

    init(photoID: String? = nil, picture: Picture? = nil) {
        self.photoID = photoID
        self.picture = picture
    }

    /// What to draw for `photoID`: the picture this cell loaded for it, else
    /// the exact size in memory, else any size of the same photo in memory.
    func shown(for photoID: String, exact: Picture?, best: Picture?) -> Picture? {
        if self.photoID == photoID, let picture { return picture }
        return exact ?? best
    }

    /// Whether a quick preview may stand in: only while nothing of this
    /// photo is shown yet.
    func acceptsPreview(for photoID: String) -> Bool {
        self.photoID != photoID || picture == nil
    }

    /// A load for `photoID` starts. A different photo clears the picture;
    /// the same photo at another size or edition keeps it.
    mutating func begin(_ photoID: String) {
        guard self.photoID != photoID else { return }
        self.photoID = photoID
        picture = nil
    }

    /// A load for `photoID` ended. A picture replaces the old one; a failure
    /// keeps what is shown.
    mutating func finish(_ photoID: String, loaded: Picture?) {
        guard let loaded else { return }
        self.photoID = photoID
        picture = loaded
    }
}

struct ThumbnailView: View {
    let photoID: String
    private let explicitSource: ThumbnailSource?
    private let item: MediaItem?
    let width: Int
    let height: Int
    /// Only the page that owns the visible batch may opt into probe timing.
    /// Generic thumbnail cells otherwise outlive a page switch and can report
    /// a delayed result into the next phase.
    let probeToken: UInt64?
    /// When true (print mode while a pinch keeps the compact task key stable),
    /// prefer the highest-resolution cached bitmap in memory so pre-warmed
    /// 560×420 bitmaps appear on frame 0 without restarting `.task` during
    /// the pinch.
    let preferBestCached: Bool

    /// Non-observed fallback holder keeping the last shown bitmap for `photoID`
    /// across cache evictions or edits without causing a second SwiftUI body
    /// evaluation on initial RAM cache hit.
    private final class FallbackBox {
        var photoID: String?
        var picture: ThumbnailImage?

        func store(_ id: String, image: ThumbnailImage) {
            photoID = id
            picture = image
        }

        func picture(for id: String) -> ThumbnailImage? {
            photoID == id ? picture : nil
        }
    }

    @State private var slot = ThumbnailSlot<ThumbnailImage>()
    @State private var fallback = FallbackBox()

    init(item: MediaItem, width: Int, height: Int, probeToken: UInt64? = nil, preferBestCached: Bool = false) {
        self.photoID = item.id
        self.explicitSource = nil
        self.item = item
        self.width = width
        self.height = height
        self.probeToken = probeToken
        self.preferBestCached = preferBestCached
    }

    init(source: ThumbnailSource, width: Int, height: Int, probeToken: UInt64? = nil, preferBestCached: Bool = false) {
        self.photoID = source.id
        self.explicitSource = source
        self.item = nil
        self.width = width
        self.height = height
        self.probeToken = probeToken
        self.preferBestCached = preferBestCached
    }

    var body: some View {
        // A thumbnail already in memory is drawn in the first frame, so cells
        // that scroll back into view do not blink through the placeholder;
        // after a size change or an edit, the same photo's picture at any
        // size stands in until the sharp one takes its place.
        let cache = ThumbnailCache.shared
        let best = preferBestCached ? cache.bestCachedImage(for: photoID) : nil
        let exact = best == nil ? cache.cachedImage(for: photoID, width: width, height: height) : nil
        let _ = {
            if let hit = best ?? exact, fallback.photoID != photoID || fallback.picture !== hit {
                fallback.store(photoID, image: hit)
            }
        }()
        let fallbackBest = (best == nil && exact == nil)
            ? (cache.bestCachedImage(for: photoID) ?? fallback.picture(for: photoID))
            : nil
        let shown = slot.shown(
            for: photoID,
            exact: best ?? exact,
            best: fallbackBest
        )
        // A still tint, not a spinner per cell: spinners animate every frame
        // and make fast scrolling heavier. The image sits in an overlay so a
        // wide or tall photo fills the frame it is given instead of growing
        // the cell around it.
        RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
            .fill(.quaternary)
            .overlay {
                if let shown {
                    shownImage(shown)
                        .resizable()
                        .scaledToFill()
                        // In place, with no fade: a screenful of cells each
                        // fading in on its own reads as flicker.
                        .transition(.identity)
                }
            }
            .clipped()
            // Clipping hides the overflow but not its clicks.
            .contentShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
            .task(id: "\(photoID)#\(cache.editions.count(of: photoID))-\(width)x\(height)") {
                let id = photoID
                if let cached = ThumbnailCache.shared.cachedImage(for: id, width: width, height: height) {
                    // Remember `cached` in the non-observed fallback box so a
                    // later edit or cache eviction keeps showing it without
                    // triggering a redundant frame-2 body evaluation on mount.
                    fallback.store(id, image: cached)
                    if slot.picture != nil && (slot.photoID != id || slot.picture !== cached) {
                        slot.finish(id, loaded: cached)
                    }
                    #if DEBUG
                    if let probeToken { PageProbe.thumbnailReady(token: probeToken) }
                    #endif
                    return
                }
                let hadFallback = fallback.picture(for: id) != nil
                slot.begin(id)
                guard let resolvedSource = explicitSource ?? item.map(ThumbnailSource.init(item:)) else { return }
                let loaded = await ThumbnailCache.shared.image(
                    for: resolvedSource,
                    width: width,
                    height: height,
                    allowNetworkAccess: true,
                    onOpportunisticPreview: { preview in
                        if slot.acceptsPreview(for: id) && !hadFallback {
                            fallback.store(id, image: preview)
                            slot.finish(id, loaded: preview)
                        }
                    }
                )
                // A newer task may already have set this view's image.
                guard !Task.isCancelled else { return }
                if let loaded {
                    fallback.store(id, image: loaded)
                    slot.finish(id, loaded: loaded)
                }
                #if DEBUG
                if loaded != nil, let probeToken { PageProbe.thumbnailReady(token: probeToken) }
                #endif
            }
    }
}

/// A SwiftUI image of a cached thumbnail.
private func shownImage(_ image: ThumbnailImage) -> Image {
    #if os(macOS)
    Image(nsImage: image)
    #else
    Image(uiImage: image)
    #endif
}

/// The page probe's current phase (DEBUG builds with the probe on), so a page
/// can tag the cells it builds; nil otherwise.
@MainActor
var pageProbePhaseToken: UInt64? {
    #if DEBUG
    PageProbe.phaseToken
    #else
    nil
    #endif
}
