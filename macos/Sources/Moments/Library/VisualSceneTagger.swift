// not-high-risk: rebuildable Vision scene-tag cache for search; lost cache reclassifies photos in background
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import Vision

/// On-device zero-download visual scene classifier using Apple's built-in
/// `VNClassifyImageRequest` on `VisionLane`.
///
/// Runs lazily off the main thread at `.utility` priority on local thumbnails
/// already on disk (never downloads originals from iCloud, never stalls launch
/// or typing). Persists top high-confidence identifiers into a small rebuildable
/// JSON cache so `LibrarySearchIndex` can match visual scenes across English,
/// Simplified Chinese, and German (`VisualSceneTags`).
enum VisualSceneSweep {
    typealias Observations = [(identifier: String, confidence: Float)]

    struct PendingPhoto: Sendable {
        let id: String
        let photosLocalIdentifier: String?
        let bookmark: Data?
        let pixelWidth: Int
        let pixelHeight: Int
        let updatedAt: Date

        init(
            id: String,
            photosLocalIdentifier: String?,
            bookmark: Data?,
            pixelWidth: Int = 0,
            pixelHeight: Int = 0,
            updatedAt: Date = .distantPast
        ) {
            self.id = id
            self.photosLocalIdentifier = photosLocalIdentifier
            self.bookmark = bookmark
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.updatedAt = updatedAt
        }

        var stackPhoto: PhotoStackAnalyzer.PendingPhoto {
            PhotoStackAnalyzer.PendingPhoto(
                id: id,
                photosLocalIdentifier: photosLocalIdentifier,
                bookmark: bookmark
            )
        }
    }

    struct Outcome: Equatable, Sendable {
        var classified = 0
        var tagged = 0
    }

    nonisolated static var cacheVersion: String {
        "\(VisualSceneTags.catalogVersion)-\(VNClassifyImageRequest.currentRevision)"
    }

    /// Live non-screenshot, non-video photos that have not been classified yet.
    nonisolated static func pending(
        container: ModelContainer,
        cache: VisualSceneTagCache
    ) -> [PendingPhoto] {
        let context = ModelContext(container)
        let videoKind = MediaKind.video.rawValue
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> {
                $0.isScreenshot == false && $0.deletedAt == nil && $0.kindRaw != videoKind
            },
            sortBy: [SortDescriptor(\.id)]
        )
        guard let items = try? context.fetch(descriptor) else { return [] }
        return items.compactMap { (item: MediaItem) -> PendingPhoto? in
            guard !cache.hasClassified(item.id),
                  item.photosLocalIdentifier != nil || item.originalBookmarkData != nil
            else { return nil }
            return PendingPhoto(
                id: item.id,
                photosLocalIdentifier: item.photosLocalIdentifier,
                bookmark: item.originalBookmarkData,
                pixelWidth: item.width,
                pixelHeight: item.height,
                updatedAt: item.updatedAt
            )
        }
    }

    /// Runs Apple's built-in zero-download `VNClassifyImageRequest` on `image`.
    /// Must be called on `VisionLane`.
    nonisolated static func observations(for image: CGImage) -> Observations? {
        let request = VNClassifyImageRequest()
        request.revision = VNClassifyImageRequest.currentRevision
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        return (request.results ?? []).map { (observation: VNClassificationObservation) -> (identifier: String, confidence: Float) in
            (identifier: observation.identifier, confidence: observation.confidence)
        }
    }

    /// Classifies unclassified photos in throttled off-main batches through
    /// `VisionLane`, updating `cache` and notifying `onBatchUpdated` with IDs
    /// whose scene tags changed.
    nonisolated static func run(
        container: ModelContainer,
        cache: VisualSceneTagCache,
        batchSize: Int = 20,
        saveInterval: TimeInterval = 45,
        throttleNanoseconds: UInt64 = 15_000_000,
        gate: BackgroundWorkGate = .alwaysOpen,
        classificationCache: VisionClassificationCache? = nil,
        load: @escaping @Sendable (PhotoStackAnalyzer.PendingPhoto) async -> CGImage? = { await PhotoStackAnalyzer.loadImage($0) },
        classify: @escaping @Sendable (CGImage) -> Observations? = { observations(for: $0) },
        onBatchUpdated: (@Sendable ([String: [String]]) -> Void)? = nil
    ) async -> Outcome {
        let queue = pending(container: container, cache: cache)
        var outcome = Outcome()
        var pendingBatch: [String: [String]] = [:]
        var hasUnsavedCache = false
        var lastSave = Date()
        var processedSinceThrottle = 0

        func flush(forceSave: Bool) {
            if !pendingBatch.isEmpty {
                let updated = pendingBatch
                pendingBatch = [:]
                onBatchUpdated?(updated)
            }
            if forceSave || (hasUnsavedCache && Date().timeIntervalSince(lastSave) >= saveInterval) {
                try? cache.save()
                hasUnsavedCache = false
                lastSave = Date()
            }
        }

        for photo in queue {
            if Task.isCancelled { break }
            if gate.isPaused {
                if !pendingBatch.isEmpty || hasUnsavedCache {
                    flush(forceSave: hasUnsavedCache)
                }
                guard await gate.waitIfPaused() else { break }
            }
            let classified: VisionClassificationOutcome
            if let classificationCache {
                let stackPhoto = photo.stackPhoto
                let version = ScreenImageSweep.contentVersion(
                    photosLocalIdentifier: photo.photosLocalIdentifier,
                    bookmark: photo.bookmark,
                    pixelWidth: photo.pixelWidth,
                    pixelHeight: photo.pixelHeight,
                    updatedAt: photo.updatedAt
                )
                classified = await classificationCache.classifyImage(
                    mediaID: photo.id,
                    revision: VNClassifyImageRequest.currentRevision,
                    contentVersion: version,
                    load: { await load(stackPhoto) },
                    classify: classify
                )
            } else if let image = await load(photo.stackPhoto) {
                classified = (await VisionLane.run { classify(image) }).map {
                    .classified($0.map { VisionClassificationObservation(identifier: $0.identifier, confidence: $0.confidence) })
                } ?? .failed
            } else {
                classified = .imageUnavailable
            }
            switch classified {
            case .imageUnavailable:
                continue
            case .classified(let cached):
                let raw = cached.map { (identifier: $0.identifier, confidence: $0.confidence) }
                let identifiers = VisualSceneTags.selectIdentifiers(from: raw)
                cache.record(id: photo.id, identifiers: identifiers)
                hasUnsavedCache = true
                outcome.classified += 1
                if !identifiers.isEmpty {
                    outcome.tagged += 1
                    pendingBatch[photo.id] = VisualSceneTags.searchTerms(for: identifiers)
                }
            case .failed:
                hasUnsavedCache = true
                if cache.noteFailure(photo.id) {
                    cache.record(id: photo.id, identifiers: [])
                }
            }
            if pendingBatch.count >= batchSize {
                flush(forceSave: false)
            }
            processedSinceThrottle += 1
            if processedSinceThrottle >= 10 {
                processedSinceThrottle = 0
                if throttleNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: throttleNanoseconds)
                } else {
                    await Task.yield()
                }
            }
        }
        flush(forceSave: hasUnsavedCache)
        return outcome
    }
}

/// Rebuildable JSON cache of `VNClassifyImageRequest` identifiers per photo ID,
/// stored alongside the other analysis caches.
final class VisualSceneTagCache: @unchecked Sendable {
    private struct Stored: Codable {
        var version: String
        var checked: [String]
        var tagsByID: [String: [String]]
        var failed: [String: Int]?
    }

    private let lock = NSLock()
    private var checked: Set<String>
    private var tagsByID: [String: [String]]
    private var failed: [String: Int]
    let fileURL: URL
    let version: String

    init(fileURL: URL, version: String = VisualSceneSweep.cacheVersion) {
        self.fileURL = fileURL
        self.version = version
        if let stored = Self.read(from: fileURL), stored.version == version {
            checked = Set(stored.checked)
            tagsByID = stored.tagsByID
            failed = stored.failed ?? [:]
        } else {
            checked = []
            tagsByID = [:]
            failed = [:]
        }
    }

    func hasClassified(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return checked.contains(id)
    }

    func identifiers(for id: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return tagsByID[id] ?? []
    }

    func allSearchTerms() -> [String: [String]] {
        lock.lock()
        let copy = tagsByID
        lock.unlock()
        var result: [String: [String]] = [:]
        result.reserveCapacity(copy.count)
        for (id, ids) in copy {
            let terms = VisualSceneTags.searchTerms(for: ids)
            if !terms.isEmpty { result[id] = terms }
        }
        return result
    }

    func record(id: String, identifiers: [String]) {
        lock.lock()
        checked.insert(id)
        if identifiers.isEmpty {
            tagsByID.removeValue(forKey: id)
        } else {
            tagsByID[id] = identifiers
        }
        failed.removeValue(forKey: id)
        lock.unlock()
    }

    func noteFailure(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let next = ScanRetry.failuresToKeep(after: failed[id] ?? 0) else { return true }
        failed[id] = next
        return false
    }

    func save() throws {
        lock.lock()
        let stored = Stored(
            version: version,
            checked: checked.sorted(),
            tagsByID: tagsByID,
            failed: failed.isEmpty ? nil : failed
        )
        lock.unlock()
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(stored).write(to: fileURL, options: .atomic)
    }

    private static func read(from url: URL) -> Stored? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Stored.self, from: data)
    }

    nonisolated static var defaultFileURL: URL {
        MomentsPersistence.appDataFolder
            .appending(path: "Analysis", directoryHint: .isDirectory)
            .appending(path: "visual-scene-tags-v1.json")
    }
}

/// Coordinates background visual scene indexing and exposes an in-memory map of
/// trilingual scene search terms for `LibrarySearchIndex` without adding any
/// main-thread launch work.
@MainActor
final class VisualSceneTagger {
    static let shared = VisualSceneTagger()

    private var task: Task<Void, Never>?
    private var runAgain = false
    private var cache: VisualSceneTagCache?
    /// Photo ID -> trilingual scene search terms (populated off-main or by tests).
    private(set) var termsByPhoto: [String: [String]] = [:]

    func searchTerms(for photoID: String) -> [String] {
        termsByPhoto[photoID] ?? []
    }

    func start(container: ModelContainer) {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if UnitTestHostDelegate.isUnitTestHost
            || arguments.contains("-MomentsUITesting")
            || arguments.contains("-MomentsUITestStoreDirectory") {
            return
        }
        #endif
        guard task == nil else {
            runAgain = true
            return
        }
        let existingCache = self.cache
        task = Task { [weak self] in
            let loadTask = Task.detached(priority: .utility) {
                let cache = existingCache ?? VisualSceneTagCache(fileURL: VisualSceneTagCache.defaultFileURL)
                return (cache, cache.allSearchTerms())
            }
            let loaded: (cache: VisualSceneTagCache, initialTerms: [String: [String]]) = await withTaskCancellationHandler(operation: {
                await loadTask.value
            }, onCancel: {
                loadTask.cancel()
            })
            guard !Task.isCancelled, let self else { return }
            self.cache = loaded.cache
            if !loaded.initialTerms.isEmpty {
                self.apply(loaded.initialTerms)
            }
            let sweepTask = Task.detached(priority: .utility) {
                await VisualSceneSweep.run(
                    container: container,
                    cache: loaded.cache,
                    gate: .shared,
                    classificationCache: .shared,
                    onBatchUpdated: { batch in
                        Task { @MainActor in
                            VisualSceneTagger.shared.apply(batch)
                        }
                    }
                )
            }
            _ = await withTaskCancellationHandler(operation: {
                await sweepTask.value
            }, onCancel: {
                sweepTask.cancel()
            })
            guard !Task.isCancelled else { return }
            self.task = nil
            if self.runAgain {
                self.runAgain = false
                self.start(container: container)
            }
        }
    }

    private func apply(_ updates: [String: [String]]) {
        var changed: [String: [String]] = [:]
        for (id, terms) in updates where termsByPhoto[id] != terms {
            if terms.isEmpty {
                termsByPhoto.removeValue(forKey: id)
            } else {
                termsByPhoto[id] = terms
            }
            changed[id] = terms
        }
        if !changed.isEmpty {
            LibrarySearchIndex.applySceneTerms(changed)
        }
    }

    #if DEBUG
    func setIdentifiersForTests(_ identifiersByID: [String: [String]]) {
        var mapped: [String: [String]] = [:]
        for (id, identifiers) in identifiersByID {
            let terms = VisualSceneTags.searchTerms(for: identifiers)
            if !terms.isEmpty { mapped[id] = terms }
        }
        termsByPhoto = mapped
        LibrarySearchIndex.applySceneTerms(mapped)
    }

    func resetForTests() {
        task?.cancel()
        task = nil
        runAgain = false
        cache = nil
        termsByPhoto = [:]
    }
    #endif
}
