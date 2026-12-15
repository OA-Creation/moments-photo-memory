import CoreGraphics
import Foundation
import MomentsCore

/// How `OnDemandFaceMatcher` arrived at its result for one photo.
enum OnDemandFaceMatchSource: Equatable, Sendable {
    /// Resolved in 0 ms from already-known people (e.g. `PhonePeople.personIDs(forPhoto:)`).
    case knownPeople
    /// Ran single-photo on-device Vision + SFace matching on `VisionLane`.
    case onDemandSFace
    /// Skipped because the user had already selected recipients manually.
    case skippedManualSelection
    /// Skipped because no person-to-recipient bindings are configured.
    case skippedNoBindings
    /// Skipped because no prototypes exist yet for the bound people.
    case skippedNoPrototypes
    /// Skipped because the on-device SFace embedder is unavailable.
    case skippedEmbedderUnavailable
    /// Vision detection threw an error; quietly falls back to default recipient.
    case failed
}

/// Result of on-demand bound-person matching for one opened photo.
struct OnDemandFaceMatchOutcome: Equatable, Sendable {
    let source: OnDemandFaceMatchSource
    /// Non-nil only when matching ran without manual override and found at
    /// least one bound person target.
    let resolution: PersonBindingResolution?
    /// Individual face matches when `.onDemandSFace` ran (empty on 0 ms fast path).
    let faceMatches: [PersonFaceMatch]

    init(
        source: OnDemandFaceMatchSource,
        resolution: PersonBindingResolution?,
        faceMatches: [PersonFaceMatch] = []
    ) {
        self.source = source
        self.resolution = resolution
        self.faceMatches = faceMatches
    }
}

/// Single-photo, 100% on-device matcher that identifies bound people when the
/// user opens a photo in Recent to write a remark.
///
/// Flow:
/// 1. If the user has already chosen recipients manually, immediately returns
///    `.skippedManualSelection` with `resolution == nil` (never overwrites).
/// 2. Checks `knownPersonIDs` (0 ms fast path for Mac-scanned photos via
///    `PhonePeople.personIDs(forPhoto:)`).
/// 3. For newly captured photos (`knownPersonIDs` empty), runs Vision face
///    detection + `SFaceCoreMLEmbedder` on ONLY this one photo via `VisionLane`
///    against cached bound-person prototypes under strict thresholds
///    (`quality >= 0.55`, `|yaw| <= 1.05`, cosine distance `<= 0.50`,
///    second-best margin `>= 0.08`).
/// 4. Re-checks manual selection before returning, guarding against the user
///    picking a recipient while the 60-120 ms Vision pass was in flight.
///
/// Privacy: never scans the library, never uploads embeddings or `personID`,
/// and never logs `personID` or feature vectors.
actor OnDemandFaceMatcher {
    typealias FaceDetectClosure = @Sendable (CGImage) throws -> [FaceCandidate]

    private let prototypeCache: BoundPersonPrototypeCache
    private let embedderFactory: @Sendable () -> any FaceEmbedder
    private let detectFaces: FaceDetectClosure
    private let thresholds: PersonBindingMatchThresholds
    private var cachedEmbedder: (any FaceEmbedder)?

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

    /// Evaluates one photo for bound-person recipient pre-selection.
    ///
    /// - Parameters:
    ///   - knownPersonIDs: Already-known person IDs for this photo (e.g. from
    ///     `PhonePeople.personIDs(forPhoto:)`). Non-empty short-circuits in 0 ms.
    ///   - loadImage: Lazy loader for the single photo's `CGImage`; invoked
    ///     only when `knownPersonIDs` is empty and prototypes are available.
    ///   - bindings: Current `PersonRecipientBindings`.
    ///   - relations: Current `PersonRelations`.
    ///   - isManualSelectionActive: Checked both before starting and before
    ///     returning; when `true`, matching never overwrites the manual choice.
    func matchPhoto(
        knownPersonIDs: Set<String>,
        loadImage: @Sendable () async -> CGImage?,
        bindings: PersonRecipientBindings,
        relations: PersonRelations,
        isManualSelectionActive: @Sendable () -> Bool
    ) async -> OnDemandFaceMatchOutcome {
        if isManualSelectionActive() {
            return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
        }
        guard !bindings.isEmpty else {
            return OnDemandFaceMatchOutcome(source: .skippedNoBindings, resolution: nil)
        }

        // Fast path: 0 ms resolution from synced Mac face observations (`PhonePeople`).
        if !knownPersonIDs.isEmpty {
            let resolution = bindings.resolve(recognizedPersonIDs: knownPersonIDs, relations: relations)
            if isManualSelectionActive() {
                return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
            }
            return OnDemandFaceMatchOutcome(
                source: .knownPeople,
                resolution: resolution.isEmpty ? nil : resolution
            )
        }

        // Slow path (60-120 ms): newly captured photo not yet scanned by Mac.
        let prototypes = await prototypeCache.prototypes(for: bindings.boundPersonIDs)
        guard !prototypes.isEmpty else {
            return OnDemandFaceMatchOutcome(source: .skippedNoPrototypes, resolution: nil)
        }

        let embedder = resolveEmbedder()
        guard embedder.isAvailable else {
            return OnDemandFaceMatchOutcome(source: .skippedEmbedderUnavailable, resolution: nil)
        }

        if Task.isCancelled || isManualSelectionActive() {
            return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
        }

        guard let image = await loadImage() else {
            return OnDemandFaceMatchOutcome(source: .failed, resolution: nil)
        }

        if Task.isCancelled || isManualSelectionActive() {
            return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
        }

        let detect = detectFaces
        let activeThresholds = thresholds
        let detectionResult: Result<[FaceMatchObservation], Error> = await VisionLane.run {
            autoreleasepool {
                do {
                    let candidates = try detect(image)
                    var observations: [FaceMatchObservation] = []
                    observations.reserveCapacity(candidates.count)
                    for candidate in candidates {
                        guard BoundPersonMatcherRules.isEligibleFace(
                            quality: candidate.quality,
                            yaw: candidate.yaw,
                            thresholds: activeThresholds
                        ) else { continue }
                        guard let crop = FaceAlignment.alignedCrop(image, points: candidate.points) else { continue }
                        guard let vector = try? embedder.embedding(for: crop) else { continue }
                        observations.append(FaceMatchObservation(
                            quality: candidate.quality,
                            yaw: candidate.yaw,
                            embedding: vector
                        ))
                    }
                    return .success(observations)
                } catch {
                    return .failure(error)
                }
            }
        }

        if Task.isCancelled || isManualSelectionActive() {
            return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
        }

        switch detectionResult {
        case .failure(let error):
            MomentsLog.error(.people, "ondemand-face-match-failed", error: error)
            return OnDemandFaceMatchOutcome(source: .failed, resolution: nil)
        case .success(let observations):
            let matches = BoundPersonMatcherRules.matchFaces(
                observations,
                against: prototypes,
                thresholds: activeThresholds
            )
            let matchedIDs = Set(matches.map(\.personID))
            let resolution = bindings.resolve(recognizedPersonIDs: matchedIDs, relations: relations)
            if isManualSelectionActive() {
                return OnDemandFaceMatchOutcome(source: .skippedManualSelection, resolution: nil)
            }
            return OnDemandFaceMatchOutcome(
                source: .onDemandSFace,
                resolution: resolution.isEmpty ? nil : resolution,
                faceMatches: matches
            )
        }
    }

    private func resolveEmbedder() -> any FaceEmbedder {
        if let cachedEmbedder { return cachedEmbedder }
        let created = embedderFactory()
        cachedEmbedder = created
        return created
    }
}
