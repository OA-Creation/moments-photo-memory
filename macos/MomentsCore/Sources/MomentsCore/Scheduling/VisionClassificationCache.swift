import Foundation

/// A single label and confidence from `VNClassifyImageRequest`.
public struct VisionClassificationObservation: Sendable, Equatable {
    public let identifier: String
    public let confidence: Float
    public init(identifier: String, confidence: Float) {
        self.identifier = identifier
        self.confidence = confidence
    }
}

/// Outcome of a deduplicated on-device image classification pass.
public enum VisionClassificationOutcome: Sendable, Equatable {
    case imageUnavailable
    case failed
    case classified([VisionClassificationObservation])
}

/// Shares `VNClassifyImageRequest` results across `ScreenImageSweep` and
/// `VisualSceneSweep` so each photo is decoded and classified at most once.
///
/// Entries are keyed by `(mediaID, revision, contentVersion)` so edits to an
/// Apple Photos asset or an in-place folder file automatically miss the cache,
/// and `invalidate(mediaIDs:)` / `removeAll()` drop both cached and in-flight
/// pre-invalidation tasks without letting stale completions overwrite newer ones.
public actor VisionClassificationCache {
    public static let shared = VisionClassificationCache()
    public static let defaultCapacity = 2_048
    public static let defaultMinimumCachedConfidence: Float = 0.05

    private struct Key: Hashable, Sendable {
        let mediaID: String
        let revision: Int
        let contentVersion: String
    }

    private struct CachedEntry: Sendable {
        let observations: [VisionClassificationObservation]
        let generation: UInt64
    }

    private struct InFlightEntry {
        let token: UInt64
        let task: Task<VisionClassificationOutcome, Never>
    }

    private let capacity: Int
    private let minimumCachedConfidence: Float
    private var cached: [Key: CachedEntry] = [:]
    private var order: [(key: Key, generation: UInt64)] = []
    private var orderHead = 0
    private var inFlight: [Key: InFlightEntry] = [:]
    private var nextToken: UInt64 = 0
    private var nextGeneration: UInt64 = 0

    public init(capacity: Int = defaultCapacity, minimumCachedConfidence: Float = defaultMinimumCachedConfidence) {
        self.capacity = max(1, capacity)
        self.minimumCachedConfidence = minimumCachedConfidence
    }

    public var cachedCount: Int { cached.count }

    public func classify(
        mediaID: String,
        revision: Int,
        contentVersion: String = "",
        compute: @escaping @Sendable () async -> VisionClassificationOutcome
    ) async -> VisionClassificationOutcome {
        let key = Key(mediaID: mediaID, revision: revision, contentVersion: contentVersion)
        if let hit = cached[key] { return .classified(hit.observations) }
        if let running = inFlight[key] { return await running.task.value }

        nextToken &+= 1
        let token = nextToken
        let minConfidence = minimumCachedConfidence
        let task = Task<VisionClassificationOutcome, Never> {
            let outcome = await compute()
            if case .classified(let raw) = outcome, minConfidence > 0 {
                return .classified(raw.filter { $0.confidence >= minConfidence })
            }
            return outcome
        }
        inFlight[key] = InFlightEntry(token: token, task: task)
        let outcome = await task.value

        let stillCurrent = inFlight[key]?.token == token
        if stillCurrent {
            inFlight.removeValue(forKey: key)
        }
        if stillCurrent, case .classified(let trimmed) = outcome {
            store(trimmed, for: key)
        }
        return outcome
    }

    /// Convenience for callers that load a local image and classify it on `VisionLane`.
    public func classifyImage<Image: Sendable>(
        mediaID: String,
        revision: Int,
        contentVersion: String = "",
        load: @escaping @Sendable () async -> Image?,
        classify: @escaping @Sendable (Image) -> [(identifier: String, confidence: Float)]?
    ) async -> VisionClassificationOutcome {
        await self.classify(mediaID: mediaID, revision: revision, contentVersion: contentVersion) {
            guard let image = await load() else { return .imageUnavailable }
            guard let found = await VisionLane.run({ classify(image) }) else { return .failed }
            return .classified(found.map { VisionClassificationObservation(identifier: $0.identifier, confidence: $0.confidence) })
        }
    }

    /// Invalidates all cached and in-flight entries for the given photo IDs
    /// (for example after an Apple Photos edit).
    public func invalidate(mediaIDs: Set<String>) {
        guard !mediaIDs.isEmpty else { return }
        cached = cached.filter { !mediaIDs.contains($0.key.mediaID) }
        inFlight = inFlight.filter { !mediaIDs.contains($0.key.mediaID) }
    }

    public func removeAll() {
        cached.removeAll(keepingCapacity: false)
        inFlight.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        orderHead = 0
    }

    private func store(_ observations: [VisionClassificationObservation], for key: Key) {
        nextGeneration &+= 1
        let generation = nextGeneration
        cached[key] = CachedEntry(observations: observations, generation: generation)
        order.append((key, generation))
        while cached.count > capacity, orderHead < order.count {
            let oldest = order[orderHead]
            orderHead += 1
            if cached[oldest.key]?.generation == oldest.generation {
                cached.removeValue(forKey: oldest.key)
            }
        }
        if orderHead > 256 && orderHead * 2 >= order.count {
            order.removeFirst(orderHead)
            orderHead = 0
        }
    }
}
