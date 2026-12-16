import CoreGraphics
import Foundation
import MomentsCore
import Observation
@preconcurrency import Photos
import SwiftData

/// Bounded concurrency, priority-queued, cancellable, and batch-coalescing
/// scheduler for on-demand CloudKit own-zone preview fetches on iPhone.
///
/// Prevents scrolling rapidly past hundreds of cloud-only photos from flooding
/// CloudKit with unbounded single-record RPCs:
/// - caps concurrent single fetches at `maxConcurrency` (default 6);
/// - prioritizes visible tiles (LIFO: where the user stopped scrolling first)
///   ahead of prefetch tiles;
/// - drops queued offscreen requests and cancels unshared in-flight tasks
///   immediately on cancellation;
/// - coalesces requests into batches of up to `maxBatchSize` when a batch
///   fetcher is supplied.
actor PhoneOwnPreviewFetchScheduler {
    enum Priority: Int, Comparable, Sendable {
        case prefetch = 0
        case visible = 1

        static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    static let defaultMaxConcurrency = 6
    static let defaultMaxBatchSize = 24
    static let defaultMaxBatchConcurrency = 3
    static let defaultBatchWindow: Duration = .milliseconds(25)

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<URL?, Never>
    }

    private struct QueuedEntry {
        let mediaID: String
        var priority: Priority
        var sequence: UInt64
        var waiters: [Waiter]
    }

    private struct InFlightEntry {
        let jobID: UUID
        var waiters: [Waiter]
    }

    private struct InFlightJob {
        let task: Task<Void, Never>
        let allMediaIDs: [String]
        var liveMediaIDs: Set<String>
    }

    private let singleFetcher: (@Sendable (String) async -> URL?)?
    private let batchFetcher: (@Sendable ([String]) async -> [String: URL])?
    private let maxConcurrency: Int
    private let maxBatchSize: Int
    private let batchWindow: Duration

    private var queued: [String: QueuedEntry] = [:]
    private var inFlight: [String: InFlightEntry] = [:]
    private var activeJobs: [UUID: InFlightJob] = [:]
    private var activeWorkers = 0
    private var nextSequence: UInt64 = 0
    private var batchTimerTask: Task<Void, Never>?
    private var batchTimerGeneration: UInt64 = 0

    init(
        singleFetcher: (@Sendable (String) async -> URL?)?,
        batchFetcher: (@Sendable ([String]) async -> [String: URL])? = nil,
        maxConcurrency: Int = defaultMaxConcurrency,
        maxBatchSize: Int = defaultMaxBatchSize,
        batchWindow: Duration = defaultBatchWindow
    ) {
        self.singleFetcher = singleFetcher
        self.batchFetcher = batchFetcher
        self.maxConcurrency = max(1, maxConcurrency)
        self.maxBatchSize = max(1, maxBatchSize)
        self.batchWindow = batchWindow
    }

    var isConfigured: Bool {
        batchFetcher != nil || singleFetcher != nil
    }

    func fetch(mediaID: String, priority: Priority = .visible) async -> URL? {
        guard !mediaID.isEmpty, isConfigured, !Task.isCancelled else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
                enqueue(mediaID: mediaID, priority: priority, waiterID: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(mediaID: mediaID, waiterID: waiterID) }
        }
    }

    private func enqueue(
        mediaID: String,
        priority: Priority,
        waiterID: UUID,
        continuation: CheckedContinuation<URL?, Never>
    ) {
        if Task.isCancelled {
            continuation.resume(returning: nil)
            return
        }
        let waiter = Waiter(id: waiterID, continuation: continuation)
        if var running = inFlight[mediaID] {
            running.waiters.append(waiter)
            inFlight[mediaID] = running
            if var job = activeJobs[running.jobID] {
                job.liveMediaIDs.insert(mediaID)
                activeJobs[running.jobID] = job
            }
            return
        }
        nextSequence &+= 1
        if var existing = queued[mediaID] {
            if priority > existing.priority {
                existing.priority = priority
            }
            existing.sequence = nextSequence
            existing.waiters.append(waiter)
            queued[mediaID] = existing
        } else {
            queued[mediaID] = QueuedEntry(
                mediaID: mediaID,
                priority: priority,
                sequence: nextSequence,
                waiters: [waiter]
            )
        }
        scheduleDispatch()
    }

    private func cancelWaiter(mediaID: String, waiterID: UUID) {
        if var entry = queued[mediaID],
           let idx = entry.waiters.firstIndex(where: { $0.id == waiterID }) {
            let removed = entry.waiters.remove(at: idx)
            if entry.waiters.isEmpty {
                queued.removeValue(forKey: mediaID)
                if queued.isEmpty {
                    cancelBatchTimer()
                }
            } else {
                queued[mediaID] = entry
            }
            removed.continuation.resume(returning: nil)
            return
        }
        if var entry = inFlight[mediaID],
           let idx = entry.waiters.firstIndex(where: { $0.id == waiterID }) {
            let removed = entry.waiters.remove(at: idx)
            if entry.waiters.isEmpty {
                inFlight[mediaID] = entry
                if var job = activeJobs[entry.jobID] {
                    job.liveMediaIDs.remove(mediaID)
                    if job.liveMediaIDs.isEmpty {
                        activeJobs.removeValue(forKey: entry.jobID)
                        for id in job.allMediaIDs where inFlight[id]?.jobID == entry.jobID {
                            inFlight.removeValue(forKey: id)
                        }
                        job.task.cancel()
                    } else {
                        activeJobs[entry.jobID] = job
                    }
                } else {
                    inFlight.removeValue(forKey: mediaID)
                }
            } else {
                inFlight[mediaID] = entry
            }
            removed.continuation.resume(returning: nil)
        }
    }

    private func scheduleDispatch() {
        if batchFetcher != nil {
            let batchLimit = min(maxConcurrency, Self.defaultMaxBatchConcurrency)
            guard activeWorkers < batchLimit, !queued.isEmpty else { return }
            if queued.count >= maxBatchSize || batchWindow <= .zero {
                cancelBatchTimer()
                dispatchNextBatch()
            } else if batchTimerTask == nil {
                startBatchTimer()
            }
            return
        }
        while activeWorkers < maxConcurrency, let next = popNextQueued() {
            startSingleWorker(entry: next)
        }
    }

    private func startBatchTimer() {
        guard batchTimerTask == nil else { return }
        batchTimerGeneration &+= 1
        let generation = batchTimerGeneration
        let delay = batchWindow
        batchTimerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.flushBatchTimer(generation: generation)
        }
    }

    private func cancelBatchTimer() {
        batchTimerGeneration &+= 1
        batchTimerTask?.cancel()
        batchTimerTask = nil
    }

    var currentBatchTimerGeneration: UInt64 { batchTimerGeneration }

    func flushBatchTimer(generation: UInt64) {
        guard generation == batchTimerGeneration, batchTimerTask != nil else { return }
        batchTimerGeneration &+= 1
        batchTimerTask = nil
        dispatchNextBatch()
    }

    private func popNextQueued() -> QueuedEntry? {
        guard !queued.isEmpty else { return nil }
        let best = queued.values.max { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            // Within `.visible`, LIFO serves where the user stopped scrolling first;
            // within `.prefetch`, FIFO warms nearest upcoming rows first.
            if lhs.priority == .visible {
                return lhs.sequence < rhs.sequence
            }
            return lhs.sequence > rhs.sequence
        }
        guard let best else { return nil }
        queued.removeValue(forKey: best.mediaID)
        return best
    }

    private func startSingleWorker(entry: QueuedEntry) {
        guard let singleFetcher else {
            for waiter in entry.waiters { waiter.continuation.resume(returning: nil) }
            return
        }
        activeWorkers += 1
        let jobID = UUID()
        let mediaID = entry.mediaID
        let task = Task<Void, Never> {
            let url = await singleFetcher(mediaID)
            await self.finishSingleWorker(jobID: jobID, mediaID: mediaID, url: url)
        }
        activeJobs[jobID] = InFlightJob(task: task, allMediaIDs: [mediaID], liveMediaIDs: [mediaID])
        inFlight[mediaID] = InFlightEntry(jobID: jobID, waiters: entry.waiters)
    }

    private func finishSingleWorker(jobID: UUID, mediaID: String, url: URL?) {
        activeWorkers = max(0, activeWorkers - 1)
        activeJobs.removeValue(forKey: jobID)
        if inFlight[mediaID]?.jobID == jobID,
           let entry = inFlight.removeValue(forKey: mediaID) {
            for waiter in entry.waiters {
                waiter.continuation.resume(returning: url)
            }
        }
        scheduleDispatch()
    }

    private func dispatchNextBatch() {
        guard let batchFetcher else { return }
        let batchLimit = min(maxConcurrency, Self.defaultMaxBatchConcurrency)
        while activeWorkers < batchLimit && !queued.isEmpty {
            var batch: [QueuedEntry] = []
            batch.reserveCapacity(min(maxBatchSize, queued.count))
            while batch.count < maxBatchSize, let next = popNextQueued() {
                batch.append(next)
            }
            guard !batch.isEmpty else { break }
            activeWorkers += 1
            let jobID = UUID()
            let mediaIDs = batch.map(\.mediaID)
            let batchTask = Task<Void, Never> {
                let results = await batchFetcher(mediaIDs)
                await self.finishBatchWorker(jobID: jobID, mediaIDs: mediaIDs, results: results)
            }
            activeJobs[jobID] = InFlightJob(task: batchTask, allMediaIDs: mediaIDs, liveMediaIDs: Set(mediaIDs))
            for entry in batch {
                inFlight[entry.mediaID] = InFlightEntry(jobID: jobID, waiters: entry.waiters)
            }
        }
    }

    private func finishBatchWorker(jobID: UUID, mediaIDs: [String], results: [String: URL]) {
        activeWorkers = max(0, activeWorkers - 1)
        activeJobs.removeValue(forKey: jobID)
        for mediaID in mediaIDs {
            guard inFlight[mediaID]?.jobID == jobID,
                  let entry = inFlight.removeValue(forKey: mediaID) else { continue }
            let url = results[mediaID]
            for waiter in entry.waiters {
                waiter.continuation.resume(returning: url)
            }
        }
        scheduleDispatch()
    }
}

/// Coalesces concurrent `photosCloudIdentifier -> photosLocalIdentifier`
/// lookups into window-level batch PhotoKit IPC calls instead of 1 IPC per tile.
actor PhoneCloudIdentifierBatcher {
    static let defaultCoalesceWindow: Duration = .milliseconds(12)
    static let chunkSize = 256

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<String?, Never>
    }

    private let batchResolver: @Sendable ([String]) async -> [String: String]
    private let coalesceWindow: Duration
    private let chunkSize: Int
    private var pending: [String: [Waiter]] = [:]
    private var flushTask: Task<Void, Never>?
    private var flushGeneration: UInt64 = 0

    init(
        batchResolver: @escaping @Sendable ([String]) async -> [String: String],
        coalesceWindow: Duration = defaultCoalesceWindow,
        chunkSize: Int = PhoneCloudIdentifierBatcher.chunkSize
    ) {
        self.batchResolver = batchResolver
        self.coalesceWindow = coalesceWindow
        self.chunkSize = max(1, chunkSize)
    }

    /// Resolves a batch of `cloudIDs` immediately (used by viewport prefetch).
    func resolveBatch(_ cloudIDs: [String]) async -> [String: String] {
        guard !cloudIDs.isEmpty, !Task.isCancelled else { return [:] }
        return await batchResolver(cloudIDs)
    }

    /// Resolves a single `cloudID`, coalescing concurrent tile lookups that
    /// arrive within `coalesceWindow` into one batch IPC call.
    func resolve(_ cloudID: String) async -> String? {
        guard !cloudID.isEmpty, !Task.isCancelled else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                pending[cloudID, default: []].append(Waiter(id: waiterID, continuation: continuation))
                scheduleFlush()
            }
        } onCancel: {
            Task { await self.cancelWaiter(cloudID: cloudID, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(cloudID: String, waiterID: UUID) {
        guard var waiters = pending[cloudID],
              let idx = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let removed = waiters.remove(at: idx)
        if waiters.isEmpty {
            pending.removeValue(forKey: cloudID)
            if pending.isEmpty {
                cancelFlushTimer()
            }
        } else {
            pending[cloudID] = waiters
        }
        removed.continuation.resume(returning: nil)
    }

    private func scheduleFlush() {
        if pending.count >= chunkSize || coalesceWindow <= .zero {
            cancelFlushTimer()
            let snapshot = drainPending()
            runFlush(snapshot)
            return
        }
        guard flushTask == nil else { return }
        flushGeneration &+= 1
        let generation = flushGeneration
        let delay = coalesceWindow
        flushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.timerFired(generation: generation)
        }
    }

    private func cancelFlushTimer() {
        flushGeneration &+= 1
        flushTask?.cancel()
        flushTask = nil
    }

    var currentFlushGeneration: UInt64 { flushGeneration }

    func timerFired(generation: UInt64) {
        guard generation == flushGeneration, flushTask != nil else { return }
        flushGeneration &+= 1
        flushTask = nil
        let snapshot = drainPending()
        runFlush(snapshot)
    }

    private func drainPending() -> [String: [Waiter]] {
        let snapshot = pending
        pending.removeAll(keepingCapacity: true)
        return snapshot
    }

    private func runFlush(_ snapshot: [String: [Waiter]]) {
        guard !snapshot.isEmpty else { return }
        let cloudIDs = Array(snapshot.keys)
        let resolver = batchResolver
        Task {
            let resolved = await resolver(cloudIDs)
            for (cloudID, waiters) in snapshot {
                let localID = resolved[cloudID]
                for waiter in waiters {
                    waiter.continuation.resume(returning: localID)
                }
            }
        }
    }
}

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
    @ObservationIgnored private let ownPreviewScheduler: PhoneOwnPreviewFetchScheduler
    @ObservationIgnored private let cloudIdentifierBatcher: PhoneCloudIdentifierBatcher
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
        fetchOwnPreviewsBatch: (@Sendable ([String]) async -> [String: URL])? = nil,
        resolveCloudIdentifier: (@Sendable (String) async -> String?)? = nil,
        resolveCloudIdentifiers: (@Sendable ([String]) async -> [String: String])? = nil,
        maxOwnPreviewConcurrency: Int = PhoneOwnPreviewFetchScheduler.defaultMaxConcurrency,
        ownPreviewBatchWindow: Duration = PhoneOwnPreviewFetchScheduler.defaultBatchWindow,
        cloudIdentifierBatchWindow: Duration = PhoneCloudIdentifierBatcher.defaultCoalesceWindow
    ) {
        self.store = store
        self.context = context
        self.cache = cache
        self.ownPreviewScheduler = PhoneOwnPreviewFetchScheduler(
            singleFetcher: fetchOwnPreview,
            batchFetcher: fetchOwnPreviewsBatch,
            maxConcurrency: maxOwnPreviewConcurrency,
            batchWindow: ownPreviewBatchWindow
        )
        let batchResolver: @Sendable ([String]) async -> [String: String]
        if let resolveCloudIdentifiers {
            batchResolver = resolveCloudIdentifiers
        } else if let resolveCloudIdentifier {
            batchResolver = { cloudIDs in
                var mapped: [String: String] = [:]
                for cloudID in cloudIDs {
                    if Task.isCancelled { break }
                    if let localID = await resolveCloudIdentifier(cloudID), !localID.isEmpty {
                        mapped[cloudID] = localID
                    }
                }
                return mapped
            }
        } else {
            batchResolver = Self.defaultResolveCloudIdentifiers
        }
        self.cloudIdentifierBatcher = PhoneCloudIdentifierBatcher(
            batchResolver: batchResolver,
            coalesceWindow: resolveCloudIdentifier != nil && resolveCloudIdentifiers == nil ? .zero : cloudIdentifierBatchWindow
        )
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
        await loadImage(
            for: photoID,
            width: width,
            height: height,
            priority: .visible,
            onOpportunisticPreview: onOpportunisticPreview
        )
    }

    private func loadImage(
        for photoID: String,
        width: Int,
        height: Int,
        priority: PhoneOwnPreviewFetchScheduler.Priority,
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
                let resolvedID = await cloudIdentifierBatcher.resolve(cloudID)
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
        guard !Task.isCancelled else { return nil }
        let isSyncedPhoto: Bool = SyncModelCoding.isFromZone(item)
        let isSyncedWithoutLocalOriginal: Bool = resolved.photosLocalIdentifier == nil
            && resolved.bookmark == nil
            && isSyncedPhoto
        var fetchedOwnPreviewNow = false
        if resolved.sharedPreview == nil, isSyncedWithoutLocalOriginal {
            if isOwnPhoto,
               let fetchedURL = await ownPreviewScheduler.fetch(mediaID: photoID, priority: priority) {
                fetchedOwnPreviewNow = true
                resolved = ThumbnailSource(
                    id: resolved.id,
                    photosLocalIdentifier: resolved.photosLocalIdentifier,
                    bookmark: resolved.bookmark,
                    sharedPreview: fetchedURL,
                    isSyncedPhoto: true
                )
            } else {
                if !Task.isCancelled {
                    // Keep showing tile loading/retry feedback until the real
                    // preview is ready, and remember this photo so cells retry once
                    // own-zone transport connects, sync finishes, or network returns.
                    missingSyncedPreviewIDs.insert(photoID)
                }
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
           !Task.isCancelled,
           isSyncedWithoutLocalOriginal,
           !fetchedOwnPreviewNow,
           let previousPreview = resolved.sharedPreview,
           !FileManager.default.fileExists(atPath: previousPreview.path),
           isOwnPhoto,
           let refetchedURL = await ownPreviewScheduler.fetch(mediaID: photoID, priority: priority) {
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
           !Task.isCancelled,
           !fetchedOwnPreviewNow,
           isSyncedPhoto,
           isOwnPhoto,
           resolved.photosLocalIdentifier != nil {
            if let resolvedCloudKey {
                resolvedLocalIDByCloudID.removeValue(forKey: resolvedCloudKey)
            }
            if let fallbackURL = await ownPreviewScheduler.fetch(mediaID: photoID, priority: priority) {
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
        if !Task.isCancelled, (resolved.hasOriginal || isSyncedPhoto) {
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

        // Batch-resolve unresolved `photosCloudIdentifier`s across the entire
        // prefetch window in one PhotoKit IPC before launching tile tasks.
        await preResolveCloudIdentifiers(for: pending)
        guard !Task.isCancelled else { return }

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
                    _ = await self.loadImage(for: photoID, width: width, height: height, priority: .prefetch)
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
                        _ = await self.loadImage(for: photoID, width: width, height: height, priority: .prefetch)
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

    /// Resolves `photosCloudIdentifier -> photosLocalIdentifier` in one batch
    /// for every own synced photo in `photoIDs` that lacks a local identifier
    /// and is not yet cached, eliminating per-tile PhotoKit IPC storms.
    func preResolveCloudIdentifiers(for photoIDs: [String]) async {
        guard cache.canReadPhotos, !photoIDs.isEmpty, !Task.isCancelled else { return }
        var unresolvedCloudIDs: [String] = []
        var seen = Set<String>()
        for photoID in photoIDs {
            guard let item: MediaItem = liveItem(id: photoID) else { continue }
            guard SyncModelCoding.isOwnPhoto(item),
                  item.photosLocalIdentifier == nil,
                  SharedPreviewFiles.previewURL(for: item) == nil,
                  let cloudID = item.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cloudID.isEmpty,
                  resolvedLocalIDByCloudID[cloudID] == nil,
                  seen.insert(cloudID).inserted else {
                continue
            }
            unresolvedCloudIDs.append(cloudID)
        }
        guard !unresolvedCloudIDs.isEmpty, !Task.isCancelled else { return }
        let resolved = await cloudIdentifierBatcher.resolveBatch(unresolvedCloudIDs)
        guard !Task.isCancelled else { return }
        for (cloudID, localID) in resolved where !localID.isEmpty {
            resolvedLocalIDByCloudID[cloudID] = localID
        }
    }

    private static func defaultResolveCloudIdentifiers(_ cloudIDs: [String]) async -> [String: String] {
        guard !cloudIDs.isEmpty else { return [:] }
        let status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            var resolved: [String: String] = [:]
            resolved.reserveCapacity(cloudIDs.count)
            let chunkSize = PhoneCloudIdentifierBatcher.chunkSize
            var offset = 0
            while offset < cloudIDs.count {
                if Task.isCancelled { break }
                let end = min(offset + chunkSize, cloudIDs.count)
                let slice = cloudIDs[offset..<end]
                let identifiers = slice.map { PHCloudIdentifier(stringValue: $0) }
                let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: identifiers)
                for (cloudID, identifier) in zip(slice, identifiers) {
                    if case .success(let localID) = mappings[identifier], !localID.isEmpty {
                        resolved[cloudID] = localID
                    }
                }
                offset = end
            }
            return resolved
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
