import CoreGraphics
import Foundation
import MomentsCore

/// How `OnDemandFaceMatcher` arrived at its result for one opened photo.
enum OnDemandFaceMatchSource: Equatable, Sendable {
    /// Resolved in 0 ms from synced Mac observations (`PhonePeople.personIDs(forPhoto:)`).
    case knownPeople
    /// Ran single-photo on-device Vision + SFace on `VisionLane`.
    case onDemandSFace
    /// Cancelled because another photo superseded this match, `cancelCurrent()` was called,
    /// or the enclosing task was cancelled.
    case cancelled
    /// Skipped because `DailyCirclesFlag` is off (default).
    case skippedFeatureDisabled
    /// Skipped because the user already selected recipients manually.
    case skippedManualSelection
    /// Skipped because no person-to-recipient bindings are configured.
    case skippedNoBindings
    /// Skipped because no cached prototypes exist for the bound people.
    case skippedNoPrototypes
    /// Skipped because the on-device SFace embedder is unavailable.
    case skippedEmbedderUnavailable
    /// Vision detection or image loading failed; quietly falls back to default recipient.
    case failed
}

/// Result of on-demand bound-person matching for one photo.
struct OnDemandFaceMatchOutcome: Equatable, Sendable {
    let source: OnDemandFaceMatchSource
    let resolution: PersonBindingResolution?
    let faceMatches: [PersonFaceMatch]
    /// Number of detected faces in the opened photo that were not matched to a bound person
    /// (including unknown/unbound people, low-quality or side-profile faces, or failed crops).
    let unmatchedFaceCount: Int

    init(
        source: OnDemandFaceMatchSource,
        resolution: PersonBindingResolution?,
        faceMatches: [PersonFaceMatch] = [],
        unmatchedFaceCount: Int = 0
    ) {
        self.source = source
        self.resolution = resolution
        self.faceMatches = faceMatches
        self.unmatchedFaceCount = unmatchedFaceCount
    }
}

/// Thread-safe cancellation flag bridged from actor generation superseding and
/// `Task` cancellation into synchronous `VisionLane.run` work.
private final class MatchCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private enum VisionRunOutcome: Sendable {
    case cancelled
    case failure(any Error)
    case success(detectedFaceCount: Int, observations: [FaceMatchObservation])
}

/// Single-photo, 100% on-device matcher for bound people when opening a photo in
/// Recent to write a remark. Gated behind `DailyCirclesFlag` (off by default).
///
/// Guarantees:
/// - Never overwrites a manually selected recipient (checks `isManualSelectionActive`
///   both before starting and before returning).
/// - Switching to another photo supersedes and cancels any previous in-flight match
///   so stale results never leak onto the newly opened photo.
/// - 0 ms fast path for photos already known to `PhonePeople`.
/// - Newly captured photos run Vision + SFace on ONLY this one photo via `VisionLane`
///   under strict thresholds (`quality >= 0.55`, `|yaw| <= 1.05`, cosine `<= 0.50`,
///   second-best margin `>= 0.08`). Any additional unrecognized/filtered face in the
///   photo degrades partner auto-send to `.preselectConfirm`.
/// - Privacy: zero embeddings or `personID` ever leave the device or enter logs.
actor OnDemandFaceMatcher {
    typealias FaceDetectClosure = @Sendable (CGImage) throws -> [FaceCandidate]

    private let prototypeCache: BoundPersonPrototypeCache
    private let embedderFactory: @Sendable () -> any FaceEmbedder
    private let detectFaces: FaceDetectClosure
    private let thresholds: PersonBindingMatchThresholds
    private var cachedEmbedder: (any FaceEmbedder)?
    private var activeGeneration: UInt64 = 0
    private var activeCancelFlag: MatchCancellationFlag?

    init(
        prototypeCache: BoundPersonPrototypeCache,
        embedder: (any FaceEmbedder)? = nil,
        embedderFactory: (@Sendable () -> any FaceEmbedder)? = nil,
        detectFaces: @escaping FaceDetectClosure = { image in try FaceDetector.detect(in: image) },
        thresholds: PersonBindingMatchThresholds = .strict
    ) {
        self.prototypeCache = prototypeCache
        self.cachedEmbedder = embedder
        if let embedder {
            self.embedderFactory = { embedder }
        } else if let embedderFactory {
            self.embedderFactory = embedderFactory
        } else {
            self.embedderFactory = { SFaceCoreMLEmbedder() }
        }
        self.detectFaces = detectFaces
        self.thresholds = thresholds
    }

    /// Cancels any currently running match (e.g. when dismissing the remark sheet
    /// or navigating away from the current photo).
    func cancelCurrent() {
        activeGeneration &+= 1
        activeCancelFlag?.cancel()
        activeCancelFlag = nil
    }

    /// Matches bound people for one opened photo, superseding any earlier in-flight match.
    ///
    /// Threading contract: `isManualSelectionActive` is called synchronously from this
    /// background actor. `@MainActor` callers should mirror manual-selection state via a
    /// lock-protected flag for this closure and still guard UI write-back through
    /// `RecipientAutoSelectionState.applyAutomaticResolution`.
    func matchPhoto(
        knownPersonIDs: Set<String>,
        loadImage: @Sendable () async -> CGImage?,
        bindings: PersonRecipientBindings,
        relations: PersonRelations,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        isManualSelectionActive: @Sendable () -> Bool
    ) async -> OnDemandFaceMatchOutcome {
        guard dailyCirclesEnabled else {
            return OnDemandFaceMatchOutcome(source: .skippedFeatureDisabled, resolution: nil)
        }
        if Task.isCancelled {
            return OnDemandFaceMatchOutcome(source: .cancelled, resolution: nil)
        }

        activeGeneration &+= 1
        let generation = activeGeneration
        activeCancelFlag?.cancel()
        let cancelFlag = MatchCancellationFlag()
        activeCancelFlag = cancelFlag

        return await withTaskCancellationHandler {
            await runMatch(
                generation: generation,
                cancelFlag: cancelFlag,
                knownPersonIDs: knownPersonIDs,
                loadImage: loadImage,
                bindings: bindings,
                relations: relations,
                dailyCirclesEnabled: dailyCirclesEnabled,
                isManualSelectionActive: isManualSelectionActive
            )
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    private func runMatch(
        generation: UInt64,
        cancelFlag: MatchCancellationFlag,
        knownPersonIDs: Set<String>,
        loadImage: @Sendable () async -> CGImage?,
        bindings: PersonRecipientBindings,
        relations: PersonRelations,
        dailyCirclesEnabled: Bool,
        isManualSelectionActive: @Sendable () -> Bool
    ) async -> OnDemandFaceMatchOutcome {
        defer {
            if activeGeneration == generation {
                activeCancelFlag = nil
            }
        }

        if isCancelled(generation: generation, cancelFlag: cancelFlag) {
            return OnDemandFaceMatchOutcome(source: .cancelled, resolution: nil)
        }
        if isManualSelectionActive() {
            return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
        }
        guard !bindings.isEmpty else {
            return OnDemandFaceMatchOutcome(source: .skippedNoBindings, resolution: nil)
        }

        // Fast path: 0 ms lookup for Mac-scanned photos (`PhonePeople`).
        if !knownPersonIDs.isEmpty {
            let resolution = bindings.resolve(
                recognizedPersonIDs: knownPersonIDs,
                relations: relations,
                enabled: dailyCirclesEnabled
            )
            if isCancelled(generation: generation, cancelFlag: cancelFlag) {
                return OnDemandFaceMatchOutcome(source: .cancelled, resolution: nil)
            }
            if isManualSelectionActive() {
                return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
            }
            return OnDemandFaceMatchOutcome(
                source: .knownPeople,
                resolution: resolution.isEmpty ? nil : resolution
            )
        }

        // Slow path (60-120 ms): single newly captured photo via VisionLane + SFace.
        let prototypes = await prototypeCache.prototypes(
            for: bindings.boundPersonIDs,
            dailyCirclesEnabled: dailyCirclesEnabled
        )
        if isCancelled(generation: generation, cancelFlag: cancelFlag) {
            return OnDemandFaceMatchOutcome(source: .cancelled, resolution: nil)
        }
        if isManualSelectionActive() {
            return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
        }
        guard !prototypes.isEmpty else {
            return OnDemandFaceMatchOutcome(source: .skippedNoPrototypes, resolution: nil)
        }

        let embedder = resolveEmbedder()
        guard embedder.isAvailable else {
            return OnDemandFaceMatchOutcome(source: .skippedEmbedderUnavailable, resolution: nil)
        }

        let loadedImage = await loadImage()
        if isCancelled(generation: generation, cancelFlag: cancelFlag) {
            return OnDemandFaceMatchOutcome(source: .cancelled, resolution: nil)
        }
        if isManualSelectionActive() {
            return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
        }
        guard let image = loadedImage else {
            return OnDemandFaceMatchOutcome(source: .failed, resolution: nil)
        }

        let detect = detectFaces
        let activeThresholds = thresholds
        let visionOutcome: VisionRunOutcome = await VisionLane.run {
            autoreleasepool {
                if cancelFlag.isCancelled { return .cancelled }
                do {
                    let candidates = try detect(image)
                    if cancelFlag.isCancelled { return .cancelled }
                    var observations: [FaceMatchObservation] = []
                    observations.reserveCapacity(candidates.count)
                    for candidate in candidates {
                        if cancelFlag.isCancelled { return .cancelled }
                        guard BoundPersonMatcherRules.isEligibleFace(
                            quality: candidate.quality,
                            yaw: candidate.yaw,
                            thresholds: activeThresholds
                        ),
                              let crop = FaceAlignment.alignedCrop(image, points: candidate.points)
                        else { continue }
                        if cancelFlag.isCancelled { return .cancelled }
                        guard let vector = try? embedder.embedding(for: crop) else { continue }
                        observations.append(FaceMatchObservation(
                            quality: candidate.quality,
                            yaw: candidate.yaw,
                            embedding: vector
                        ))
                    }
                    if cancelFlag.isCancelled { return .cancelled }
                    return .success(detectedFaceCount: candidates.count, observations: observations)
                } catch {
                    if cancelFlag.isCancelled { return .cancelled }
                    return .failure(error)
                }
            }
        }

        if isCancelled(generation: generation, cancelFlag: cancelFlag) {
            return OnDemandFaceMatchOutcome(source: .cancelled, resolution: nil)
        }
        if isManualSelectionActive() {
            return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
        }

        switch visionOutcome {
        case .cancelled:
            return OnDemandFaceMatchOutcome(source: .cancelled, resolution: nil)
        case .failure(let error):
            // Log error code only; never log personID or face embeddings.
            MomentsLog.error(.people, "ondemand-face-match-failed", error: error)
            return OnDemandFaceMatchOutcome(source: .failed, resolution: nil)
        case .success(let detectedFaceCount, let observations):
            let matches = BoundPersonMatcherRules.matchFaces(
                observations,
                against: prototypes,
                thresholds: activeThresholds
            )
            let unmatchedFaceCount = max(0, detectedFaceCount - matches.count)
            let baseResolution = bindings.resolve(
                recognizedPersonIDs: Set(matches.map(\.personID)),
                relations: relations,
                enabled: dailyCirclesEnabled
            )
            let resolution = Self.applyingUnmatchedFaces(
                baseResolution,
                unmatchedFaceCount: unmatchedFaceCount
            )
            if isCancelled(generation: generation, cancelFlag: cancelFlag) {
                return OnDemandFaceMatchOutcome(source: .cancelled, resolution: nil)
            }
            if isManualSelectionActive() {
                return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
            }
            return OnDemandFaceMatchOutcome(
                source: .onDemandSFace,
                resolution: resolution.isEmpty ? nil : resolution,
                faceMatches: matches,
                unmatchedFaceCount: unmatchedFaceCount
            )
        }
    }

    private func isCancelled(generation: UInt64, cancelFlag: MatchCancellationFlag) -> Bool {
        Task.isCancelled || cancelFlag.isCancelled || activeGeneration != generation
    }

    private static func applyingUnmatchedFaces(
        _ resolution: PersonBindingResolution,
        unmatchedFaceCount: Int
    ) -> PersonBindingResolution {
        guard unmatchedFaceCount > 0, !resolution.isEmpty else { return resolution }
        let degraded = resolution.degradedFromAutoSend || resolution.partnerAutoSendEligibleAlone
        return PersonBindingResolution(
            matchedPersonIDs: resolution.matchedPersonIDs,
            targets: resolution.targets,
            deliveryMode: .preselectConfirm,
            degradedFromAutoSend: degraded,
            partnerAutoSendEligibleAlone: resolution.partnerAutoSendEligibleAlone,
            hasUnboundNonPartnerPerson: true,
            hasNonPartnerBoundToPartner: resolution.hasNonPartnerBoundToPartner
        )
    }

    private func resolveEmbedder() -> any FaceEmbedder {
        if let cachedEmbedder { return cachedEmbedder }
        let created = embedderFactory()
        cachedEmbedder = created
        return created
    }
}
