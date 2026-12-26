import CoreGraphics
import Foundation
import MomentsCore
import Observation
import PhotosUI
import SwiftUI
import UIKit

/// One recent photo asset supplied by Apple Photos (or a synthetic provider in
/// tests and the release tour), before grouping into days.
struct RecentSystemAsset: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let localIdentifier: String
    let cloudIdentifier: String?
    let creationDate: Date?
    let libraryPhotoID: String?
    let chapterID: String?
    let chapterName: String?
    let writers: RecentPhotoWriter
    let personIDs: Set<String>
    let isVideo: Bool
    let duration: Double?
    let isLivePhoto: Bool

    init(
        id: String? = nil,
        localIdentifier: String,
        cloudIdentifier: String? = nil,
        creationDate: Date?,
        libraryPhotoID: String? = nil,
        chapterID: String? = nil,
        chapterName: String? = nil,
        writers: RecentPhotoWriter = .none,
        personIDs: Set<String> = [],
        isVideo: Bool = false,
        duration: Double? = nil,
        isLivePhoto: Bool = false
    ) {
        self.id = id ?? localIdentifier
        self.localIdentifier = localIdentifier
        self.cloudIdentifier = cloudIdentifier
        self.creationDate = creationDate
        self.libraryPhotoID = libraryPhotoID
        self.chapterID = chapterID
        self.chapterName = chapterName
        self.writers = writers
        self.personIDs = personIDs
        self.isVideo = isVideo
        self.duration = duration
        self.isLivePhoto = isLivePhoto
    }
}

/// Injectable source of the phone's recent photos and its Photos permission
/// state, so the real app reads through the shared `PhotoKitAssetSource` while
/// unit tests and UI tests stay deterministic without system permission sheets.
@MainActor
protocol RecentPhotosProvider: AnyObject {
    var authorizationStatus: RecentPhotoAuthorization { get }
    var syntheticPeople: [RecentPersonItem] { get }

    func requestAuthorization() async -> RecentPhotoAuthorization
    func fetchRecentAssets(limit: Int) async -> [RecentSystemAsset]
    func cachedThumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) -> UIImage?
    func anyCachedThumbnail(forLocalIdentifier localIdentifier: String) -> UIImage?
    func thumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) async -> UIImage?
    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> (any PhotosChangeObservation)?
    func presentLimitedLibraryPicker()
    func openAppSettings()
    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String]
}

extension RecentPhotosProvider {
    var syntheticPeople: [RecentPersonItem] { [] }

    func anyCachedThumbnail(forLocalIdentifier localIdentifier: String) -> UIImage? {
        nil
    }

    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String] {
        [:]
    }

    func cloudIdentifier(forLocalIdentifier localIdentifier: String) async -> String? {
        guard !localIdentifier.isEmpty else { return nil }
        return await cloudIdentifiers(forLocalIdentifiers: [localIdentifier])[localIdentifier]
    }
}

/// Maps the shared `PhotosAuthorizationStatus` into `MomentsCore`'s pure
/// `RecentPhotoAuthorization`.
extension RecentPhotoAuthorization {
    init(_ status: PhotosAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notDetermined
        case .restricted: self = .restricted
        case .denied: self = .denied
        case .limited: self = .limited
        case .authorized: self = .authorized
        }
    }
}

/// Maps `MomentsCore.RecentPhotoWriter` to the iPhone design system's
/// `PhoneWriters` dot.
extension RecentPhotoWriter {
    var phoneWriters: PhoneWriters? {
        switch self {
        case .none: nil
        case .me: .me
        case .partner: .partner
        case .both: .both
        }
    }
}

/// Bounded top-K and early-termination selection helpers for `LiveRecentPhotosProvider`
/// so Recent never enumerates or main-thread-sorts 50,000 assets when only `limit`
/// (default 240) newest assets are needed.
enum RecentAssetSelector {
    /// Walks an already date-descending sequence (such as a `PHFetchResult` sorted by
    /// `creationDate DESC`) and stops immediately once `limit` accepted items (plus
    /// same-timestamp tie-breakers at the cutoff) have been collected.
    nonisolated static func collectFromDescending<Element>(
        totalCount: Int,
        limit: Int,
        dateOf: (Element) -> Date?,
        idOf: (Element) -> String,
        elementAt: (Int) -> Element?,
        shouldAccept: (Element) -> Bool
    ) -> (items: [Element], inspectedCount: Int) {
        guard totalCount > 0, limit > 0 else { return ([], 0) }
        var collected: [Element] = []
        collected.reserveCapacity(min(totalCount, limit + 4))
        var inspected = 0
        var cutoffDate: Date?

        for index in 0..<totalCount {
            inspected += 1
            guard let element = elementAt(index) else { continue }
            guard let date = dateOf(element) else { continue }
            if let cutoffDate, date < cutoffDate {
                break
            }
            guard shouldAccept(element) else { continue }
            collected.append(element)
            if collected.count == limit, cutoffDate == nil {
                cutoffDate = date
            }
        }

        collected.sort { lhs, rhs in
            let leftDate: Date = dateOf(lhs) ?? .distantPast
            let rightDate: Date = dateOf(rhs) ?? .distantPast
            if leftDate != rightDate { return rightDate < leftDate }
            return idOf(lhs) < idOf(rhs)
        }
        if collected.count > limit {
            collected.removeLast(collected.count - limit)
        }
        return (collected, inspected)
    }

    /// Selects the newest `limit` candidates from an unsorted stream in O(N log K)
    /// time and O(K) memory using a min-heap of size `limit`, avoiding sorting all
    /// 50,000 candidates when only `limit` are kept.
    nonisolated static func selectTopRecent(
        from candidates: [PhotosLibraryCandidate],
        limit: Int,
        shouldSkip: (PhotosLibraryCandidate) -> Bool
    ) -> [PhotosLibraryCandidate] {
        guard limit > 0, !candidates.isEmpty else { return [] }

        // Returns true if `a` is older (worse) than `b` — i.e., `a` should sit closer
        // to the top of the min-heap so it gets evicted first.
        @inline(__always)
        func isOlder(_ a: PhotosLibraryCandidate, than b: PhotosLibraryCandidate) -> Bool {
            let da: Date = a.creationDate ?? .distantPast
            let db: Date = b.creationDate ?? .distantPast
            if da != db { return da < db }
            return a.localIdentifier > b.localIdentifier
        }

        var heap: [PhotosLibraryCandidate] = []
        heap.reserveCapacity(min(limit, candidates.count))

        func siftUp(_ startIndex: Int) {
            var child = startIndex
            while child > 0 {
                let parent = (child - 1) >> 1
                if isOlder(heap[child], than: heap[parent]) {
                    heap.swapAt(child, parent)
                    child = parent
                } else {
                    break
                }
            }
        }

        func siftDown(_ startIndex: Int) {
            var parent = startIndex
            let count = heap.count
            while true {
                let left = (parent << 1) + 1
                if left >= count { break }
                let right = left + 1
                var smallest = left
                if right < count && isOlder(heap[right], than: heap[left]) {
                    smallest = right
                }
                if isOlder(heap[smallest], than: heap[parent]) {
                    heap.swapAt(parent, smallest)
                    parent = smallest
                } else {
                    break
                }
            }
        }

        for candidate in candidates {
            guard candidate.creationDate != nil, !shouldSkip(candidate) else { continue }
            if heap.count < limit {
                heap.append(candidate)
                siftUp(heap.count - 1)
            } else if isOlder(heap[0], than: candidate) {
                heap[0] = candidate
                siftDown(0)
            }
        }

        heap.sort { lhs, rhs in
            let leftDate: Date = lhs.creationDate ?? .distantPast
            let rightDate: Date = rhs.creationDate ?? .distantPast
            if leftDate != rightDate { return rightDate < leftDate }
            return lhs.localIdentifier < rhs.localIdentifier
        }
        return heap
    }
}

/// Live provider backed by the shared `PhotoKitAssetSource` (in
/// `macos/Sources/Moments/Import/Photos/PhotoKitAssetSource.swift`) and an
/// in-memory `NSCache` for smooth scrolling.
@MainActor
final class LiveRecentPhotosProvider: RecentPhotosProvider {
    /// Bounded iOS memory budget for Recent thumbnails (16 MB; lowered from 48 MB
    /// to protect 20k–50k photo libraries from Jetsam OOM).
    static let thumbnailCacheCostLimit = 16 * 1024 * 1024
    static let thumbnailCacheCountLimit = 160
    /// Pixel long-edge threshold above which requests use the dedicated
    /// full-screen cache so 2048 px pager images never thrash the 16 MB grid cache.
    static let fullScreenThresholdPixels: CGFloat = 600
    /// Bounded cache for full-screen local paging (active photo + 2 neighbors).
    static let fullScreenCacheCostLimit = 48 * 1024 * 1024
    static let fullScreenCacheCountLimit = 4

    private let source: any PhotosAssetSource
    nonisolated(unsafe) private let notificationCenter: NotificationCenter
    private let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = LiveRecentPhotosProvider.thumbnailCacheCountLimit
        cache.totalCostLimit = LiveRecentPhotosProvider.thumbnailCacheCostLimit
        return cache
    }()
    private let fullScreenCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = LiveRecentPhotosProvider.fullScreenCacheCountLimit
        cache.totalCostLimit = LiveRecentPhotosProvider.fullScreenCacheCostLimit
        return cache
    }()
    private var cachedKeysByLocalID: [String: Set<NSString>] = [:]
    private var cachedFullScreenKeysByLocalID: [String: Set<NSString>] = [:]
    private var inFlightImageTasks: [NSString: Task<UIImage?, Never>] = [:]
    private var imageGenerations: [String: UInt64] = [:]
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    init(
        source: any PhotosAssetSource = PhotoKitAssetSource.shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.source = source
        self.notificationCenter = notificationCenter
        memoryWarningObserver = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evictAllCachedThumbnails()
            }
        }
    }

    deinit {
        if let observer = memoryWarningObserver {
            notificationCenter.removeObserver(observer)
        }
    }

    var thumbnailCacheTotalCostLimit: Int {
        thumbnailCache.totalCostLimit
    }

    var fullScreenCacheTotalCostLimit: Int {
        fullScreenCache.totalCostLimit
    }

    var authorizationStatus: RecentPhotoAuthorization {
        RecentPhotoAuthorization(source.authorizationStatus)
    }

    func requestAuthorization() async -> RecentPhotoAuthorization {
        let granted: PhotosAuthorizationStatus = await source.requestAuthorization()
        return RecentPhotoAuthorization(granted)
    }

    func fetchRecentAssets(limit: Int) async -> [RecentSystemAsset] {
        guard authorizationStatus.canShowPhotos, limit > 0 else { return [] }
        let photoSource: any PhotosAssetSource = source

        // Fast path for live Apple Photos: query creationDate DESC and stop
        // enumerating as soon as `limit` valid assets are collected — reading
        // ~240 assets off-main instead of pulling and sorting 50,000 PHAssets.
        if photoSource is PhotoKitAssetSource {
            return await Self.fetchRecentFromPhotoKit(limit: limit)
        }

        // Fallback path for injected/mock `PhotosAssetSource`: select top-K off
        // the main thread so `@MainActor` never filters or sorts a full library.
        let top: [PhotosLibraryCandidate] = await Task.detached(priority: .userInitiated) {
            let candidates: [PhotosLibraryCandidate] = (try? await photoSource.importableAssets(in: .all)) ?? []
            return RecentAssetSelector.selectTopRecent(from: candidates, limit: limit) { candidate in
                PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(localIdentifier: candidate.localIdentifier)
            }
        }.value
        let topIDs: [String] = top.map(\.localIdentifier)
        let metadataByID: [String: AssetMediaMetadata] = await Self.resolveMediaMetadata(for: topIDs, source: photoSource)
        let cloudIDs: [String: String] = await cloudIdentifiers(forLocalIdentifiers: topIDs)
        return top.compactMap { (candidate: PhotosLibraryCandidate) -> RecentSystemAsset? in
            let meta: AssetMediaMetadata? = metadataByID[candidate.localIdentifier]
            let resolvedCloudID: String? = cloudIDs[candidate.localIdentifier] ?? meta?.cloudIdentifier
            if PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(
                localIdentifier: candidate.localIdentifier,
                cloudIdentifier: resolvedCloudID
            ) {
                return nil
            }
            return RecentSystemAsset(
                localIdentifier: candidate.localIdentifier,
                cloudIdentifier: resolvedCloudID,
                creationDate: candidate.creationDate,
                isVideo: meta?.isVideo ?? false,
                duration: meta?.duration,
                isLivePhoto: meta?.isLivePhoto ?? false
            )
        }
    }

    private struct RawPhotoKitCandidate: Sendable {
        let localIdentifier: String
        let creationDate: Date
        let isVideo: Bool
        let duration: Double?
        let isLivePhoto: Bool
    }

    private static func fetchRecentFromPhotoKit(limit: Int) async -> [RecentSystemAsset] {
        await Task.detached(priority: .userInitiated) { () -> [RecentSystemAsset] in
            let skipsScreenshots: Bool = !ScreenshotImportChoice.includesScreenshots()
            // design-allow: phone-data 按拍摄时间倒序查询近期照片并提前截断，避免 5 万张图库全量枚举
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.predicate = NSPredicate(format: "creationDate != nil")
            // design-allow: phone-data 按时间倒序读取只读近期照片句柄
            let fetched = PHAsset.fetchAssets(with: options)
            let totalCount: Int = fetched.count
            guard totalCount > 0 else { return [] }

            var results: [RecentSystemAsset] = []
            results.reserveCapacity(min(limit, totalCount))
            var cursor = 0

            while results.count < limit && cursor < totalCount && !Task.isCancelled {
                let needed: Int = limit - results.count
                var batch: [RawPhotoKitCandidate] = []
                batch.reserveCapacity(min(needed + 8, totalCount - cursor))
                var cutoffDate: Date?

                while cursor < totalCount {
                    if Task.isCancelled { return [] }
                    let asset = fetched.object(at: cursor)
                    guard let creationDate = asset.creationDate else {
                        cursor += 1
                        continue
                    }
                    if let cutoffDate, creationDate < cutoffDate {
                        break
                    }
                    cursor += 1
                    if skipsScreenshots && asset.mediaSubtypes.contains(.photoScreenshot) {
                        continue
                    }
                    let localID: String = asset.localIdentifier
                    if PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(localIdentifier: localID) {
                        continue
                    }
                    let isVideo: Bool = asset.mediaType == .video
                    let isLive: Bool = asset.mediaSubtypes.contains(.photoLive)
                    batch.append(RawPhotoKitCandidate(
                        localIdentifier: localID,
                        creationDate: creationDate,
                        isVideo: isVideo,
                        duration: isVideo && asset.duration > 0 ? asset.duration : nil,
                        isLivePhoto: isLive
                    ))
                    if batch.count == needed, cutoffDate == nil {
                        cutoffDate = creationDate
                    }
                }

                guard !batch.isEmpty else { break }

                batch.sort { lhs, rhs in
                    if lhs.creationDate != rhs.creationDate { return rhs.creationDate < lhs.creationDate }
                    return lhs.localIdentifier < rhs.localIdentifier
                }

                let batchIDs: [String] = batch.map(\.localIdentifier)
                // design-allow: phone-data 仅对截断后的近期小批量照片查询 iCloud 标识
                let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: batchIDs)
                var cloudByLocal: [String: String] = [:]
                cloudByLocal.reserveCapacity(batchIDs.count)
                for (localID, outcome) in mappings {
                    if case .success(let cloudID) = outcome {
                        cloudByLocal[localID] = cloudID.stringValue
                    }
                }

                for item in batch {
                    let cloudID: String? = cloudByLocal[item.localIdentifier]
                    if PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(
                        localIdentifier: item.localIdentifier,
                        cloudIdentifier: cloudID
                    ) {
                        continue
                    }
                    results.append(RecentSystemAsset(
                        localIdentifier: item.localIdentifier,
                        cloudIdentifier: cloudID,
                        creationDate: item.creationDate,
                        isVideo: item.isVideo,
                        duration: item.duration,
                        isLivePhoto: item.isLivePhoto
                    ))
                    if results.count >= limit { break }
                }
            }

            return results
        }.value
    }

    private struct AssetMediaMetadata: Sendable {
        let isVideo: Bool
        let duration: Double?
        let isLivePhoto: Bool
        let cloudIdentifier: String?
    }

    private static func resolveMediaMetadata(
        for localIdentifiers: [String],
        source: any PhotosAssetSource
    ) async -> [String: AssetMediaMetadata] {
        guard !localIdentifiers.isEmpty else { return [:] }
        if source is PhotoKitAssetSource {
            return await Task.detached(priority: .userInitiated) { () -> [String: AssetMediaMetadata] in
                var result: [String: AssetMediaMetadata] = [:]
                // design-allow: phone-data 仅按局部标识批量查询媒体类型、视频时长与 Live 标记，不修改相册数据
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
                fetched.enumerateObjects { (asset, _, _) in
                    let isVideo: Bool = asset.mediaType == .video
                    let isLive: Bool = asset.mediaSubtypes.contains(.photoLive)
                    result[asset.localIdentifier] = AssetMediaMetadata(
                        isVideo: isVideo,
                        duration: isVideo && asset.duration > 0 ? asset.duration : nil,
                        isLivePhoto: isLive,
                        cloudIdentifier: nil
                    )
                }
                return result
            }.value
        }
        let descriptors: [PhotosAssetDescriptor] = (try? await source.fetchAssets(selection: .identifiers(localIdentifiers))) ?? []
        var result: [String: AssetMediaMetadata] = [:]
        for descriptor in descriptors {
            result[descriptor.localIdentifier] = AssetMediaMetadata(
                isVideo: descriptor.mediaType == .video,
                duration: descriptor.mediaType == .video ? descriptor.duration : nil,
                isLivePhoto: descriptor.mediaSubtypes.contains(.live),
                cloudIdentifier: descriptor.cloudIdentifier
            )
        }
        return result
    }

    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String] {
        guard !localIdentifiers.isEmpty else { return [:] }
        if source is PhotoKitAssetSource {
            return await Task.detached(priority: .userInitiated) { () -> [String: String] in
                // design-allow: phone-data 仅查询本地照片对应的 iCloud 标识以打通先写后同步闭环
                let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: localIdentifiers)
                var resolved: [String: String] = [:]
                for (localID, outcome) in mappings {
                    if case .success(let cloudID) = outcome {
                        resolved[localID] = cloudID.stringValue
                    }
                }
                return resolved
            }.value
        }
        let descriptors: [PhotosAssetDescriptor] = (try? await source.fetchAssets(selection: .identifiers(localIdentifiers))) ?? []
        var resolved: [String: String] = [:]
        for descriptor in descriptors {
            if let cloudID = descriptor.cloudIdentifier, !cloudID.isEmpty {
                resolved[descriptor.localIdentifier] = cloudID
            }
        }
        return resolved
    }

    func cachedThumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) -> UIImage? {
        let key: NSString = cacheKey(for: localIdentifier, pixelSize: pixelSize)
        if Self.isFullScreenRequest(pixelSize) {
            return fullScreenCache.object(forKey: key)
        }
        return thumbnailCache.object(forKey: key)
    }

    func anyCachedThumbnail(forLocalIdentifier localIdentifier: String) -> UIImage? {
        var best: UIImage?
        var bestArea: CGFloat = 0
        if let fullKeys = cachedFullScreenKeysByLocalID[localIdentifier] {
            for key in fullKeys {
                guard let image = fullScreenCache.object(forKey: key) else { continue }
                let area: CGFloat = Self.pixelArea(of: image)
                if best == nil || area > bestArea {
                    best = image
                    bestArea = area
                }
            }
        }
        if let keys = cachedKeysByLocalID[localIdentifier] {
            for key in keys {
                guard let image = thumbnailCache.object(forKey: key) else { continue }
                let area: CGFloat = Self.pixelArea(of: image)
                if best == nil || area > bestArea {
                    best = image
                    bestArea = area
                }
            }
        }
        return best
    }

    func thumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) async -> UIImage? {
        let key: NSString = cacheKey(for: localIdentifier, pixelSize: pixelSize)
        let generation = imageGenerations[localIdentifier, default: 0]
        let isFullScreen: Bool = Self.isFullScreenRequest(pixelSize)
        let targetCache: NSCache<NSString, UIImage> = isFullScreen ? fullScreenCache : thumbnailCache
        if let cached: UIImage = targetCache.object(forKey: key) {
            return cached
        }
        if let existingTask = inFlightImageTasks[key] {
            let image = await existingTask.value
            guard imageGenerations[localIdentifier, default: 0] == generation else { return nil }
            return image
        }
        let photoSource: any PhotosAssetSource = source
        let task = Task<UIImage?, Never> {
            guard let cgImage: CGImage = await photoSource.thumbnailImage(
                forLocalIdentifier: localIdentifier,
                targetSize: pixelSize,
                networkAccessAllowed: true
            ) else {
                return nil
            }
            if isFullScreen {
                return await Task.detached(priority: .userInitiated) {
                    let raw = UIImage(cgImage: cgImage)
                    return await raw.byPreparingForDisplay() ?? raw
                }.value
            }
            return UIImage(cgImage: cgImage)
        }
        inFlightImageTasks[key] = task
        let image: UIImage? = await task.value
        if inFlightImageTasks[key] == task {
            inFlightImageTasks.removeValue(forKey: key)
        }
        guard imageGenerations[localIdentifier, default: 0] == generation, let image else { return nil }
        let cost: Int = Self.byteCost(of: image)
        targetCache.setObject(image, forKey: key, cost: cost)
        if isFullScreen {
            cachedFullScreenKeysByLocalID[localIdentifier, default: []].insert(key)
        } else {
            cachedKeysByLocalID[localIdentifier, default: []].insert(key)
        }
        return image
    }

    func evictCachedThumbnails(forLocalIdentifiers localIdentifiers: some Sequence<String>) {
        for localID in localIdentifiers {
            imageGenerations[localID, default: 0] &+= 1
            let prefix = "\(localID)|"
            let obsoleteKeys = inFlightImageTasks.keys.filter { String($0).hasPrefix(prefix) }
            for key in obsoleteKeys {
                inFlightImageTasks[key]?.cancel()
                inFlightImageTasks.removeValue(forKey: key)
            }
            if let keys = cachedKeysByLocalID.removeValue(forKey: localID) {
                for key in keys {
                    thumbnailCache.removeObject(forKey: key)
                }
            }
            if let fullKeys = cachedFullScreenKeysByLocalID.removeValue(forKey: localID) {
                for key in fullKeys {
                    fullScreenCache.removeObject(forKey: key)
                }
            }
        }
    }

    func evictAllCachedThumbnails() {
        for task in inFlightImageTasks.values { task.cancel() }
        for localID in inFlightImageTasks.keys.compactMap({ String($0).split(separator: "|", maxSplits: 1).first.map(String.init) }) {
            imageGenerations[localID, default: 0] &+= 1
        }
        inFlightImageTasks.removeAll()
        thumbnailCache.removeAllObjects()
        cachedKeysByLocalID.removeAll()
        fullScreenCache.removeAllObjects()
        cachedFullScreenKeysByLocalID.removeAll()
    }

    private static func isFullScreenRequest(_ pixelSize: CGSize) -> Bool {
        max(pixelSize.width, pixelSize.height) > fullScreenThresholdPixels
    }

    private static func pixelArea(of image: UIImage) -> CGFloat {
        if let cgImage = image.cgImage {
            return CGFloat(cgImage.width * cgImage.height)
        }
        return image.size.width * image.scale * image.size.height * image.scale
    }

    private static func byteCost(of image: UIImage) -> Int {
        max(1, Int(pixelArea(of: image) * 4))
    }

    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> (any PhotosChangeObservation)? {
        source.observeChanges { [weak self] (event: PhotosChangeEvent) in
            let staleIDs: [String] = event.contentChangedLocalIdentifiers + event.deletedLocalIdentifiers
            if !staleIDs.isEmpty {
                Task { @MainActor [weak self] in
                    self?.evictCachedThumbnails(forLocalIdentifiers: staleIDs)
                }
            }
            handler()
        }
    }

    func presentLimitedLibraryPicker() {
        guard let presenter: UIViewController = Self.topViewController() else { return }
        // design-allow: phone-data 系统相册限权再选弹窗仅能通过 PHPhotoLibrary 呈现
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func cacheKey(for localIdentifier: String, pixelSize: CGSize) -> NSString {
        let w: Int = max(1, Int(pixelSize.width.rounded()))
        let h: Int = max(1, Int(pixelSize.height.rounded()))
        return "\(localIdentifier)|\(w)x\(h)" as NSString
    }

    private static func topViewController() -> UIViewController? {
        let scenes: [UIWindowScene] = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene: UIWindowScene? = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard var top: UIViewController = activeScene?.windows.first(where: \.isKeyWindow)?.rootViewController
            ?? activeScene?.windows.first?.rootViewController else {
            return nil
        }
        while let presented: UIViewController = top.presentedViewController {
            top = presented
        }
        return top
    }
}

/// How this launch configures stage-2 local Photos access on Recent.
enum RecentPhotosLaunchMode: Equatable {
    /// Real device launch: connects directly to the iPhone's Photos library.
    case live
    /// Synthetic demo/UI-test state with an explicit Photos permission state.
    case synthetic(RecentPhotoAuthorization, limitedCount: Int, includePeople: Bool)
    /// Stage-1 demo or unit-test host without stage-2 Photos override: keeps
    /// stage-1 scenarios (`empty`, `notShared`, `threeChapters`) untouched and
    /// never triggers a system permission alert.
    case inactive

    static var current: RecentPhotosLaunchMode {
        reading(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)
    }

    static func reading(arguments: [String], environment: [String: String]) -> RecentPhotosLaunchMode {
        #if DEBUG
        if let index = arguments.firstIndex(of: "-MomentsPhonePhotosAccess"),
           index + 1 < arguments.count,
           let status = RecentPhotoAuthorization(rawValue: arguments[index + 1]) {
            var limitedCount = 4
            if let countIndex = arguments.firstIndex(of: "-MomentsPhoneLimitedCount"),
               countIndex + 1 < arguments.count,
               let parsed = Int(arguments[countIndex + 1]), parsed > 0 {
                limitedCount = parsed
            }
            let includePeople: Bool = !arguments.contains("-MomentsPhoneNoRecentPeople")
            return .synthetic(status, limitedCount: limitedCount, includePeople: includePeople)
        }
        let launch: PhoneLaunch = PhoneLaunch.reading(arguments: arguments, environment: environment)
        if launch.library == .inMemory {
            return .inactive
        }
        return .live
        #else
        return .live
        #endif
    }
}

#if DEBUG
/// Deterministic synthetic Photos provider for stage-2 UI tests and the
/// release tour (mock-ups A1, B4, C4, C5). Draws warm palette scenes at run
/// time; contains zero real photos, names, or paths.
@MainActor
final class SyntheticRecentPhotosProvider: RecentPhotosProvider {
    var authorizationStatus: RecentPhotoAuthorization
    let limitedCount: Int
    let includePeople: Bool
    let requestResult: RecentPhotoAuthorization?
    private(set) var requestCount = 0
    private(set) var openSettingsCallCount = 0
    private(set) var limitedPickerCallCount = 0
    private var renderedCache: [String: UIImage] = [:]

    init(
        authorizationStatus: RecentPhotoAuthorization,
        limitedCount: Int = 4,
        includePeople: Bool = true,
        requestResult: RecentPhotoAuthorization? = nil
    ) {
        self.authorizationStatus = authorizationStatus
        self.limitedCount = max(1, limitedCount)
        self.includePeople = includePeople
        self.requestResult = requestResult
    }

    var syntheticPeople: [RecentPersonItem] {
        guard includePeople else { return [] }
        return [
            RecentPersonItem(id: "synth-person-1", name: "Alex", photoCount: 18, avatarLocalAssetID: "synth-face-1"),
            RecentPersonItem(id: "synth-person-2", name: "Sam", photoCount: 14, avatarLocalAssetID: "synth-face-2"),
            RecentPersonItem(id: "synth-person-3", name: "Robin", photoCount: 7, avatarLocalAssetID: "synth-face-3"),
        ]
    }

    func requestAuthorization() async -> RecentPhotoAuthorization {
        requestCount += 1
        if authorizationStatus == .notDetermined {
            authorizationStatus = requestResult ?? .authorized
        }
        return authorizationStatus
    }

    func fetchRecentAssets(limit: Int) async -> [RecentSystemAsset] {
        guard authorizationStatus.canShowPhotos, limit > 0 else { return [] }
        let now = Date()
        let calendar = Calendar.autoupdatingCurrent
        let todayStart: Date = calendar.startOfDay(for: now)
        let yesterdayStart: Date = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart.addingTimeInterval(-86_400)

        var assets: [RecentSystemAsset] = []
        // Today: 6 photos (1 big + 2 small + "+3") with terracotta, plum, and half-and-half writer dots.
        for index in 0..<6 {
            let writers: RecentPhotoWriter = switch index {
            case 5: .both
            case 4: .me
            case 3: .partner
            default: .none
            }
            let people: Set<String> = index % 2 == 0 ? ["synth-person-1", "synth-person-2"] : ["synth-person-2", "synth-person-3"]
            assets.append(RecentSystemAsset(
                localIdentifier: "synth-today-\(index + 1)",
                creationDate: todayStart.addingTimeInterval(Double(9 + index) * 3_600),
                writers: writers,
                personIDs: people
            ))
        }
        // Yesterday: 3 photos belonging to the first demo chapter (journeyC) so tapping the chip opens the chapter.
        for index in 0..<3 {
            assets.append(RecentSystemAsset(
                localIdentifier: "synth-yesterday-\(index + 1)",
                creationDate: yesterdayStart.addingTimeInterval(Double(10 + index) * 3_600),
                libraryPhotoID: String(format: "D%04d", 28 + index),
                chapterID: DemoSeeder.thirdDemoTripID,
                chapterName: DemoSeeder.thirdDemoTripID,
                writers: index == 2 ? .me : .none,
                personIDs: ["synth-person-1"]
            ))
        }

        let capped: [RecentSystemAsset] = authorizationStatus == .limited
            ? Array(assets.prefix(limitedCount))
            : assets
        return Array(capped.prefix(limit))
    }

    func cachedThumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) -> UIImage? {
        renderedCache[localIdentifier]
    }

    func anyCachedThumbnail(forLocalIdentifier localIdentifier: String) -> UIImage? {
        renderedCache[localIdentifier]
    }

    func thumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) async -> UIImage? {
        if let existing = renderedCache[localIdentifier] { return existing }
        let width: CGFloat = max(48, min(pixelSize.width, 480))
        let height: CGFloat = max(48, min(pixelSize.height, 480))
        let hash: Int = abs(localIdentifier.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
        let palette: [Color] = [Paper.accent, Paper.partner, Paper.positive, Paper.muted]
        let primary: Color = palette[hash % palette.count]
        let secondary: Color = palette[(hash + 1) % palette.count]
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        let image: UIImage = renderer.image { (ctx: UIGraphicsImageRendererContext) in
            UIColor(Paper.well).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            UIColor(primary).withAlphaComponent(0.45).setFill()
            ctx.fill(CGRect(x: 0, y: height * 0.45, width: width, height: height * 0.55))
            UIColor(secondary).withAlphaComponent(0.35).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: width * 0.52, y: height * 0.14, width: width * 0.34, height: width * 0.34))
        }
        renderedCache[localIdentifier] = image
        return image
    }

    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> (any PhotosChangeObservation)? {
        nil
    }

    func presentLimitedLibraryPicker() {
        limitedPickerCallCount += 1
    }

    func openAppSettings() {
        openSettingsCallCount += 1
    }
}
#endif

/// Stores single-day memories ("Write about this day…") and local-only iPhone
/// photo memories so writing works immediately even for phone photos that have
/// not been imported into a shared chapter yet.
@MainActor
@Observable
final class RecentDayMemoryStore {
    static let dayMemoriesDefaultsKey = "moments.phone.recent.dayMemories.v1"
    static let dayMemorySourcesDefaultsKey = "moments.phone.recent.dayMemorySources.v1"
    static let localPhotoMemoriesDefaultsKey = "moments.phone.recent.localPhotoMemories.v1"
    static let readIDsDefaultsKey = "moments.phone.recent.readIDs.v1"

    /// A day's words that could not be saved to the library.
    private(set) var dayMemories: [String: String]
    /// Where each of them came from (`SourceNotes`); empty when typed. A copy
    /// of an earlier version has none here, so its source is not known.
    private var dayMemorySources: [String: String]
    private(set) var localPhotoMemories: [String: String]
    private(set) var readIDs: Set<String>
    private(set) var revision = 0

    @ObservationIgnored private let defaults: UserDefaults?

    init(persistsIn defaults: UserDefaults? = nil) {
        self.defaults = defaults
        self.dayMemories = (defaults?.dictionary(forKey: Self.dayMemoriesDefaultsKey) as? [String: String]) ?? [:]
        self.dayMemorySources = (defaults?.dictionary(forKey: Self.dayMemorySourcesDefaultsKey) as? [String: String]) ?? [:]
        self.localPhotoMemories = (defaults?.dictionary(forKey: Self.localPhotoMemoriesDefaultsKey) as? [String: String]) ?? [:]
        self.readIDs = Set(defaults?.stringArray(forKey: Self.readIDsDefaultsKey) ?? [])
    }

    static func liveOrInMemory(mode: RecentPhotosLaunchMode = .current) -> RecentDayMemoryStore {
        switch mode {
        case .live:
            return RecentDayMemoryStore(persistsIn: .standard)
        case .synthetic, .inactive:
            return RecentDayMemoryStore(persistsIn: nil)
        }
    }

    func dayMemory(for dayKey: String) -> String {
        dayMemories[dayKey] ?? ""
    }

    /// What an editor of this day opens on: the saved text shown for it, or
    /// the copy here, which keeps its source.
    func edited(for dayKey: String, saved: EditedCollectionMemory) -> EditedCollectionMemory {
        guard saved.id == nil, dayMemories[dayKey] != nil else { return saved }
        let source: String = dayMemorySources[dayKey] ?? SourceNotes.unknown
        return EditedCollectionMemory(id: nil, sourceNoteID: source.isEmpty ? nil : source)
    }

    /// Forgets copies (every save of an earlier version left one) of words
    /// that are saved: once those are deleted, the copy must not come back.
    func forgetCopies(of saved: [String: String]) {
        for (dayKey, text) in dayMemories where saved[dayKey] == text { saveDayMemory("", for: dayKey, source: nil) }
    }

    func saveDayMemory(_ text: String, for dayKey: String, source: String?) {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            dayMemories.removeValue(forKey: dayKey)
            dayMemorySources.removeValue(forKey: dayKey)
        } else {
            dayMemories[dayKey] = trimmed
            dayMemorySources[dayKey] = source ?? ""
        }
        // The source first: a copy is never here without it.
        defaults?.set(dayMemorySources, forKey: Self.dayMemorySourcesDefaultsKey)
        defaults?.set(dayMemories, forKey: Self.dayMemoriesDefaultsKey)
        revision &+= 1
    }

    func localPhotoMemory(for photoID: String) -> String {
        localPhotoMemories[photoID] ?? ""
    }

    func saveLocalPhotoMemory(_ text: String, for photoID: String) {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            localPhotoMemories.removeValue(forKey: photoID)
        } else {
            localPhotoMemories[photoID] = trimmed
        }
        defaults?.set(localPhotoMemories, forKey: Self.localPhotoMemoriesDefaultsKey)
        revision &+= 1
    }

    func markRead(_ ids: some Sequence<String>) {
        var changed = false
        for id in ids where !id.isEmpty {
            if readIDs.insert(id).inserted {
                changed = true
            }
        }
        guard changed else { return }
        defaults?.set(Array(readIDs).sorted(), forKey: Self.readIDsDefaultsKey)
        revision &+= 1
    }
}

/// Drives stage-2 photo library access, change observation, and thumbnail
/// loading for `RecentPage`.
@MainActor
@Observable
final class RecentPhotosController {
    static let defaultRecentAssetLimit = 240

    private(set) var authorization: RecentPhotoAuthorization = .notDetermined
    private(set) var assets: [RecentSystemAsset] = []
    private(set) var isLoading = false
    private(set) var isRequestingAuthorization = false
    private(set) var hasLoadedOnce = false
    let isActive: Bool

    var syntheticPeople: [RecentPersonItem] {
        provider?.syntheticPeople ?? []
    }

    @ObservationIgnored private let provider: (any RecentPhotosProvider)?
    @ObservationIgnored private var changeObservation: (any PhotosChangeObservation)?
    @ObservationIgnored private var loadTask: Task<[RecentSystemAsset], Never>?
    @ObservationIgnored private var reloadGeneration: UInt64 = 0

    init(mode: RecentPhotosLaunchMode = .current) {
        switch mode {
        case .live:
            let live = LiveRecentPhotosProvider()
            self.provider = live
            self.authorization = live.authorizationStatus
            self.isActive = true
        case .synthetic(let status, let limitedCount, let includePeople):
            #if DEBUG
            let synthetic = SyntheticRecentPhotosProvider(
                authorizationStatus: status,
                limitedCount: limitedCount,
                includePeople: includePeople
            )
            self.provider = synthetic
            self.authorization = status
            self.isActive = true
            #else
            let live = LiveRecentPhotosProvider()
            self.provider = live
            self.authorization = live.authorizationStatus
            self.isActive = true
            #endif
        case .inactive:
            self.provider = nil
            self.authorization = .notDetermined
            self.isActive = false
        }
    }

    /// Injectable initializer for unit tests.
    init(provider: any RecentPhotosProvider) {
        self.provider = provider
        self.authorization = provider.authorizationStatus
        self.isActive = true
    }

    deinit {
        changeObservation?.invalidate()
        loadTask?.cancel()
    }

    func startIfNeeded() async {
        guard isActive, let provider else { return }
        var current: RecentPhotoAuthorization = provider.authorizationStatus
        if current.needsRequest {
            current = await provider.requestAuthorization()
        }
        authorization = current
        registerObserverIfNeeded()
        await reloadAssets()
    }

    /// Reads the current Photos authorization without triggering the system
    /// permission sheet when `.notDetermined`, so `RecentPage` can show its
    /// gentle explanation card before the user chooses to allow access.
    func prepareIfNeeded() async {
        guard isActive, let provider else { return }
        let current: RecentPhotoAuthorization = provider.authorizationStatus
        authorization = current
        guard current.canShowPhotos else {
            invalidateObserver()
            assets = []
            isLoading = false
            hasLoadedOnce = !current.showsSoftPrompt
            return
        }
        registerObserverIfNeeded()
        await reloadAssets()
    }

    /// Requests Photos authorization after the user taps the soft-prompt card,
    /// then loads recent photos when granted.
    func requestAuthorizationAndLoad() async {
        guard isActive, let provider, !isRequestingAuthorization else { return }
        isRequestingAuthorization = true
        defer { isRequestingAuthorization = false }
        let previous: RecentPhotoAuthorization = authorization
        var current: RecentPhotoAuthorization = provider.authorizationStatus
        if current.needsRequest {
            current = await provider.requestAuthorization()
        }
        authorization = current
        if current.canShowPhotos {
            if !previous.canShowPhotos && assets.isEmpty {
                hasLoadedOnce = false
            }
            registerObserverIfNeeded()
            await reloadAssets()
        } else {
            invalidateObserver()
            assets = []
            isLoading = false
            hasLoadedOnce = !current.showsSoftPrompt
        }
    }

    func refreshFromForeground() async {
        guard isActive, let provider else { return }
        let updated: RecentPhotoAuthorization = provider.authorizationStatus
        let statusChanged: Bool = updated != authorization
        authorization = updated
        if updated.canShowPhotos {
            registerObserverIfNeeded()
            await reloadAssets()
        } else {
            invalidateObserver()
            loadTask?.cancel()
            loadTask = nil
            reloadGeneration &+= 1
            isLoading = false
            if statusChanged || !assets.isEmpty {
                assets = []
                hasLoadedOnce = true
            }
        }
    }

    func reloadAssets(limit: Int = RecentPhotosController.defaultRecentAssetLimit) async {
        guard isActive, let provider else { return }
        reloadGeneration &+= 1
        let generation: UInt64 = reloadGeneration
        loadTask?.cancel()
        loadTask = nil
        guard authorization.canShowPhotos else {
            invalidateObserver()
            assets = []
            isLoading = false
            hasLoadedOnce = true
            return
        }
        isLoading = true
        let task = Task { @MainActor () -> [RecentSystemAsset] in
            await provider.fetchRecentAssets(limit: limit)
        }
        loadTask = task
        let fetched: [RecentSystemAsset] = await task.value
        guard generation == reloadGeneration, !task.isCancelled, !Task.isCancelled else {
            return
        }
        loadTask = nil
        assets = fetched
        isLoading = false
        hasLoadedOnce = true
    }

    func presentLimitedLibraryPicker() {
        provider?.presentLimitedLibraryPicker()
    }

    func openAppSettings() {
        provider?.openAppSettings()
    }

    var localToCloudIdentifiers: [String: String] {
        var map: [String: String] = [:]
        for asset in assets {
            if let cloudID = asset.cloudIdentifier, !cloudID.isEmpty {
                map[asset.localIdentifier] = cloudID
            }
        }
        return map
    }

    func cachedCloudIdentifier(forLocalIdentifier localIdentifier: String) -> String? {
        guard let cached = assets.first(where: { $0.localIdentifier == localIdentifier })?.cloudIdentifier,
              !cached.isEmpty else {
            return nil
        }
        return cached
    }

    func cloudIdentifier(forLocalIdentifier localIdentifier: String) async -> String? {
        if let cached = cachedCloudIdentifier(forLocalIdentifier: localIdentifier) {
            return cached
        }
        return await provider?.cloudIdentifier(forLocalIdentifier: localIdentifier)
    }

    func cachedThumbnail(forLocalIdentifier localIdentifier: String, size: CGSize, scale: CGFloat) -> UIImage? {
        guard let provider else { return nil }
        let pixels = PhoneThumbnails.pixelSize(for: size, scale: scale)
        return provider.cachedThumbnail(
            forLocalIdentifier: localIdentifier,
            pixelSize: CGSize(width: pixels.width, height: pixels.height)
        )
    }

    func anyCachedThumbnail(forLocalIdentifier localIdentifier: String) -> UIImage? {
        provider?.anyCachedThumbnail(forLocalIdentifier: localIdentifier)
    }

    func cachedImage(forLocalIdentifier localIdentifier: String, longEdgePixels: Int) -> UIImage? {
        guard let provider, longEdgePixels > 0 else { return nil }
        let side = CGFloat(longEdgePixels)
        return provider.cachedThumbnail(
            forLocalIdentifier: localIdentifier,
            pixelSize: CGSize(width: side, height: side)
        )
    }

    func image(forLocalIdentifier localIdentifier: String, longEdgePixels: Int) async -> UIImage? {
        guard let provider, longEdgePixels > 0 else { return nil }
        let side = CGFloat(longEdgePixels)
        return await provider.thumbnail(
            forLocalIdentifier: localIdentifier,
            pixelSize: CGSize(width: side, height: side)
        )
    }

    func thumbnail(forLocalIdentifier localIdentifier: String, size: CGSize, scale: CGFloat) async -> UIImage? {
        guard let provider else { return nil }
        let pixels = PhoneThumbnails.pixelSize(for: size, scale: scale)
        return await provider.thumbnail(
            forLocalIdentifier: localIdentifier,
            pixelSize: CGSize(width: pixels.width, height: pixels.height)
        )
    }

    private func registerObserverIfNeeded() {
        guard changeObservation == nil, authorization.canShowPhotos, let provider else { return }
        changeObservation = provider.observeChanges { [weak self] in
            Task { @MainActor [weak self] in
                await self?.reloadAssets()
            }
        }
    }

    private func invalidateObserver() {
        changeObservation?.invalidate()
        changeObservation = nil
    }
}

/// Optional people list injected from `MomentsPhone/App/` once synced/local
/// `Person` records are wired into the environment; empty by default so the
/// people strip hides cleanly without leaving a blank container.
private struct RecentPeopleEnvironmentKey: EnvironmentKey {
    static let defaultValue: [RecentPersonItem] = []
}

extension EnvironmentValues {
    var recentPeople: [RecentPersonItem] {
        get { self[RecentPeopleEnvironmentKey.self] }
        set { self[RecentPeopleEnvironmentKey.self] = newValue }
    }
}
