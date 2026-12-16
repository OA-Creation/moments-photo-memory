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
public actor VisionClassificationCache {
    public static let shared = VisionClassificationCache()
    public static let defaultCapacity = 2_048
    public static let defaultMinimumCachedConfidence: Float = 0.05

    private struct Key: Hashable, Sendable { let mediaID: String; let revision: Int }

    private let capacity: Int
    private let minimumCachedConfidence: Float
    private var cached: [Key: [VisionClassificationObservation]] = [:]
    private var order: [Key] = []
    private var orderHead = 0
    private var inFlight: [Key: Task<VisionClassificationOutcome, Never>] = [:]
    private var epoch: UInt64 = 0

    public init(capacity: Int = defaultCapacity, minimumCachedConfidence: Float = defaultMinimumCachedConfidence) {
        self.capacity = max(1, capacity)
        self.minimumCachedConfidence = minimumCachedConfidence
    }

    public var cachedCount: Int { cached.count }

    public func classify(
        mediaID: String,
        revision: Int,
        compute: @escaping @Sendable () async -> VisionClassificationOutcome
    ) async -> VisionClassificationOutcome {
        let key = Key(mediaID: mediaID, revision: revision)
        if let hit = cached[key] { return .classified(hit) }
        if let running = inFlight[key] { return await running.value }
        let startEpoch = epoch
        let minConfidence = minimumCachedConfidence
        let task = Task<VisionClassificationOutcome, Never> {
            let outcome = await compute()
            if case .classified(let raw) = outcome, minConfidence > 0 {
                return .classified(raw.filter { $0.confidence >= minConfidence })
            }
            return outcome
        }
        inFlight[key] = task
        let outcome = await task.value
        inFlight.removeValue(forKey: key)
        if case .classified(let trimmed) = outcome, epoch == startEpoch {
            store(trimmed, for: key)
        }
        return outcome
    }

    /// Convenience for callers that load a local image and classify it on `VisionLane`.
    public func classifyImage<Image: Sendable>(
        mediaID: String,
        revision: Int,
        load: @escaping @Sendable () async -> Image?,
        classify: @escaping @Sendable (Image) -> [(identifier: String, confidence: Float)]?
    ) async -> VisionClassificationOutcome {
        await self.classify(mediaID: mediaID, revision: revision) {
            guard let image = await load() else { return .imageUnavailable }
            guard let found = await VisionLane.run({ classify(image) }) else { return .failed }
            return .classified(found.map { VisionClassificationObservation(identifier: $0.identifier, confidence: $0.confidence) })
        }
    }

    public func removeAll() {
        epoch &+= 1
        cached.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        orderHead = 0
    }

    private func store(_ observations: [VisionClassificationObservation], for key: Key) {
        if cached[key] == nil { order.append(key) }
        cached[key] = observations
        while cached.count > capacity, orderHead < order.count {
            cached.removeValue(forKey: order[orderHead])
            orderHead += 1
        }
        if orderHead > 256 && orderHead * 2 >= order.count {
            order.removeFirst(orderHead)
            orderHead = 0
        }
    }
}
