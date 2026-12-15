import Foundation

/// Where a bound person's photos are pre-selected (or, for the partner only,
/// eligible for auto-send) when writing a remark in Recent.
public enum PersonRecipientTarget: Hashable, Sendable {
    /// The two-person shared stream (`moments-shared`).
    case partner
    /// A specific friend or group circle (`moments-circle-<uuid>` or circle ID).
    case circle(String)

    /// Deterministic ordering: `.partner` always comes before `.circle`, and
    /// circles sort lexicographically by their identifier.
    public static func sortsBefore(_ lhs: PersonRecipientTarget, _ rhs: PersonRecipientTarget) -> Bool {
        switch (lhs, rhs) {
        case (.partner, .partner):
            return false
        case (.partner, .circle):
            return true
        case (.circle, .partner):
            return false
        case (.circle(let leftID), .circle(let rightID)):
            return leftID < rightID
        }
    }
}

extension PersonRecipientTarget: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case circleID
    }

    private enum Kind: String, Codable {
        case partner
        case circle
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .partner:
            self = .partner
        case .circle:
            let circleID = try container.decode(String.self, forKey: .circleID)
            let trimmed = circleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .circleID,
                    in: container,
                    debugDescription: "circleID must not be empty"
                )
            }
            self = .circle(trimmed)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .partner:
            try container.encode(Kind.partner, forKey: .kind)
        case .circle(let circleID):
            try container.encode(Kind.circle, forKey: .kind)
            try container.encode(circleID, forKey: .circleID)
        }
    }
}

/// A local-only rule binding one opaque `personID` to a recipient target.
///
/// Privacy: this record stores only opaque identifiers and preferences.
/// Face embeddings never enter this model, and `personID` never leaves
/// the user's own device/private encrypted zone.
public struct PersonRecipientBinding: Codable, Equatable, Hashable, Sendable {
    public var personID: String
    public var target: PersonRecipientTarget
    /// Whether the user requested partner auto-send. Effective only when the
    /// person's relation role is `.partner` and `target == .partner`.
    public var autoSend: Bool
    public var updatedAt: Date

    public init(
        personID: String,
        target: PersonRecipientTarget,
        autoSend: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.personID = personID
        self.target = target
        self.autoSend = autoSend
        self.updatedAt = updatedAt
    }
}

/// Validation errors when adding or updating a person-to-recipient binding.
public enum PersonBindingValidationError: Error, Equatable, Sendable {
    /// The person marked as "me" cannot be bound (otherwise every selfie would trigger).
    case cannotBindSelf
    case emptyPersonID
    case emptyCircleID
}

/// How matched bindings should behave when writing a remark on a photo.
public enum PersonBindingDeliveryMode: Equatable, Sendable {
    /// No bound person was matched in the photo.
    case none
    /// Pre-select matched targets; the user taps Send to confirm.
    case preselectConfirm
    /// Only the partner matched (optionally alongside "me"), partner auto-send
    /// is enabled, and no third-party person is present in the photo.
    case partnerAutoSendEligible
}

/// Outcome of evaluating recognized people in one photo against stored bindings.
public struct PersonBindingResolution: Equatable, Sendable {
    /// Matched bound person IDs, partner first then sorted by ID.
    public let matchedPersonIDs: [String]
    /// Deduplicated recipient targets, `.partner` first then circles sorted.
    public let targets: [PersonRecipientTarget]
    /// Delivery mode after applying partner-only auto-send and group-photo degradation.
    public let deliveryMode: PersonBindingDeliveryMode
    /// True when the partner had auto-send enabled, but the presence of a
    /// non-partner person in the same photo forced degradation to manual confirmation.
    public let degradedFromAutoSend: Bool
    /// True when the partner matched with effective auto-send enabled.
    public let partnerAutoSendEligibleAlone: Bool
    /// True when a recognized non-me, non-partner person without a binding also
    /// appeared in the photo.
    public let hasUnboundNonPartnerPerson: Bool

    public init(
        matchedPersonIDs: [String],
        targets: [PersonRecipientTarget],
        deliveryMode: PersonBindingDeliveryMode,
        degradedFromAutoSend: Bool,
        partnerAutoSendEligibleAlone: Bool = false,
        hasUnboundNonPartnerPerson: Bool = false
    ) {
        self.matchedPersonIDs = matchedPersonIDs
        self.targets = targets
        self.deliveryMode = deliveryMode
        self.degradedFromAutoSend = degradedFromAutoSend
        self.partnerAutoSendEligibleAlone = partnerAutoSendEligibleAlone
        self.hasUnboundNonPartnerPerson = hasUnboundNonPartnerPerson
    }

    public static let empty = PersonBindingResolution(
        matchedPersonIDs: [],
        targets: [],
        deliveryMode: .none,
        degradedFromAutoSend: false,
        partnerAutoSendEligibleAlone: false,
        hasUnboundNonPartnerPerson: false
    )

    public var isEmpty: Bool { targets.isEmpty }

    /// Re-evaluates the resolution after the user removes one pre-selected
    /// target chip (e.g. tapping `✕` on a friend's circle in a group photo).
    ///
    /// If removing non-partner bound targets leaves only `.partner` and no
    /// unbound non-partner person was recognized, partner auto-send eligibility
    /// is restored.
    public func afterRemoving(target: PersonRecipientTarget) -> PersonBindingResolution {
        let remainingTargets = targets.filter { $0 != target }
        guard !remainingTargets.isEmpty else { return .empty }
        let onlyPartnerRemains = remainingTargets == [.partner]
        let canAutoSend = onlyPartnerRemains && partnerAutoSendEligibleAlone && !hasUnboundNonPartnerPerson
        let stillDegraded = !canAutoSend && partnerAutoSendEligibleAlone && remainingTargets.contains(.partner)
        return PersonBindingResolution(
            matchedPersonIDs: matchedPersonIDs,
            targets: remainingTargets,
            deliveryMode: canAutoSend ? .partnerAutoSendEligible : .preselectConfirm,
            degradedFromAutoSend: stillDegraded,
            partnerAutoSendEligibleAlone: partnerAutoSendEligibleAlone,
            hasUnboundNonPartnerPerson: hasUnboundNonPartnerPerson
        )
    }
}

/// All person-to-recipient bindings for the current user's library, keyed by
/// opaque `personID`.
///
/// Safety invariants enforced on write, reconcile, and resolution:
/// 1. `PersonRelation.Role.me` can never be bound.
/// 2. Only `PersonRelation.Role.partner` bound to `.partner` can enable `autoSend`.
/// 3. Everyone else is locked to pre-selection + explicit confirmation.
/// 4. A group photo containing both the partner and any non-partner (non-me)
///    person always degrades to manual confirmation.
public struct PersonRecipientBindings: Equatable, Sendable {
    public private(set) var values: [String: PersonRecipientBinding]

    public init(_ values: [String: PersonRecipientBinding] = [:]) {
        self.values = values
    }

    public init(list: [PersonRecipientBinding]) {
        var map: [String: PersonRecipientBinding] = [:]
        for binding in list {
            let trimmedID = binding.personID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else { continue }
            var normalized = binding
            normalized.personID = trimmedID
            if let existing = map[trimmedID], !(existing.updatedAt < normalized.updatedAt) {
                continue
            }
            map[trimmedID] = normalized
        }
        self.values = map
    }

    public var isEmpty: Bool { values.isEmpty }

    public var boundPersonIDs: Set<String> { Set(values.keys) }

    public func binding(for personID: String) -> PersonRecipientBinding? {
        values[personID]
    }

    /// True unless the person is marked as "me".
    public static func canBind(relation: PersonRelation?) -> Bool {
        relation?.role != .me
    }

    /// True only when the person is marked as the sweetheart/partner and is
    /// bound to the couple's `.partner` target.
    public static func canEnableAutoSend(relation: PersonRelation?, target: PersonRecipientTarget) -> Bool {
        relation?.role == .partner && target == .partner
    }

    /// Whether `personID` effectively has partner auto-send active given current relations.
    public func effectiveAutoSend(for personID: String, relations: PersonRelations) -> Bool {
        guard let binding = values[personID] else { return false }
        return binding.autoSend && Self.canEnableAutoSend(relation: relations.relation(of: personID), target: binding.target)
    }

    /// Sets or updates a binding, enforcing the `.me` ban and partner-only `autoSend` lock.
    public func setting(
        _ target: PersonRecipientTarget,
        autoSend: Bool = false,
        for personID: String,
        relation: PersonRelation?,
        updatedAt: Date = Date()
    ) throws -> PersonRecipientBindings {
        let trimmedID = personID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { throw PersonBindingValidationError.emptyPersonID }
        let normalizedTarget: PersonRecipientTarget
        switch target {
        case .partner:
            normalizedTarget = .partner
        case .circle(let circleID):
            let trimmedCircle = circleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCircle.isEmpty else { throw PersonBindingValidationError.emptyCircleID }
            normalizedTarget = .circle(trimmedCircle)
        }
        guard Self.canBind(relation: relation) else {
            throw PersonBindingValidationError.cannotBindSelf
        }
        let allowedAutoSend = autoSend && Self.canEnableAutoSend(relation: relation, target: normalizedTarget)
        var copy = values
        copy[trimmedID] = PersonRecipientBinding(
            personID: trimmedID,
            target: normalizedTarget,
            autoSend: allowedAutoSend,
            updatedAt: updatedAt
        )
        return PersonRecipientBindings(copy)
    }

    /// Removes the binding for `personID`.
    public func removing(personID: String) -> PersonRecipientBindings {
        var copy = values
        copy.removeValue(forKey: personID)
        return PersonRecipientBindings(copy)
    }

    /// Removes every binding pointing to `circleID` (for example after leaving a circle).
    public func removingCircle(_ circleID: String) -> PersonRecipientBindings {
        let target = PersonRecipientTarget.circle(circleID)
        return PersonRecipientBindings(values.filter { $0.value.target != target })
    }

    /// Moves a binding when `sourceID` is merged into `targetID`, keeping
    /// `targetID`'s own binding if it already had one and re-enforcing rules.
    public func merging(
        sourceID: String,
        into targetID: String,
        relations: PersonRelations
    ) -> PersonRecipientBindings {
        guard sourceID != targetID else { return reconciling(relations: relations) }
        var copy = values
        let moved = copy.removeValue(forKey: sourceID)
        if copy[targetID] == nil, var moved {
            let targetRelation = relations.relation(of: targetID)
            if Self.canBind(relation: targetRelation) {
                moved.personID = targetID
                moved.autoSend = moved.autoSend && Self.canEnableAutoSend(relation: targetRelation, target: moved.target)
                copy[targetID] = moved
            }
        }
        return PersonRecipientBindings(copy).reconciling(relations: relations)
    }

    /// Drops bindings for people who were marked as "me" or deleted, and forces
    /// `autoSend = false` for anyone who is no longer the partner bound to `.partner`.
    public func reconciling(
        relations: PersonRelations,
        existingPersonIDs: Set<String>? = nil
    ) -> PersonRecipientBindings {
        var cleaned: [String: PersonRecipientBinding] = [:]
        for (personID, var binding) in values {
            if let existingPersonIDs, !existingPersonIDs.contains(personID) { continue }
            let relation = relations.relation(of: personID)
            guard Self.canBind(relation: relation) else { continue }
            if !Self.canEnableAutoSend(relation: relation, target: binding.target) {
                binding.autoSend = false
            }
            binding.personID = personID
            cleaned[personID] = binding
        }
        return PersonRecipientBindings(cleaned)
    }

    /// Bindings sorted deterministically: partner first, then by `personID`.
    public func sortedBindings(relations: PersonRelations) -> [PersonRecipientBinding] {
        values.values.sorted { lhs, rhs in
            let leftRank = relations.rank(of: lhs.personID)
            let rightRank = relations.rank(of: rhs.personID)
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.personID < rhs.personID
        }
    }

    /// Resolves recognized people in a single photo into pre-selected targets
    /// and delivery mode.
    ///
    /// - A person marked `.me` is never bound and does not count as a third
    ///   party in a couple selfie with the partner.
    /// - Only `.partner` bound to `.partner` with `autoSend == true` qualifies
    ///   for `.partnerAutoSendEligible`.
    /// - If the partner appears alongside any recognized non-partner (non-me)
    ///   person — bound or unbound — auto-send degrades to `.preselectConfirm`
    ///   with `degradedFromAutoSend == true`.
    public func resolve(
        recognizedPersonIDs: Set<String>,
        relations: PersonRelations
    ) -> PersonBindingResolution {
        guard !recognizedPersonIDs.isEmpty else { return .empty }

        var matchedBindings: [PersonRecipientBinding] = []
        var hasNonPartnerBound = false
        var hasUnboundNonPartner = false
        var partnerAutoSend = false

        let sortedIDs = recognizedPersonIDs.sorted()
        for personID in sortedIDs {
            let relation = relations.relation(of: personID)
            if relation?.role == .me {
                // "Me" is forbidden to bind and never degrades a couple selfie.
                continue
            }
            if let binding = values[personID] {
                matchedBindings.append(binding)
                if relation?.role == .partner {
                    if binding.autoSend && Self.canEnableAutoSend(relation: relation, target: binding.target) {
                        partnerAutoSend = true
                    }
                    if binding.target != .partner {
                        hasNonPartnerBound = true
                    }
                } else {
                    hasNonPartnerBound = true
                }
            } else if relation?.role != .partner {
                hasUnboundNonPartner = true
            }
        }

        guard !matchedBindings.isEmpty else { return .empty }

        matchedBindings.sort { lhs, rhs in
            let leftRank = relations.rank(of: lhs.personID)
            let rightRank = relations.rank(of: rhs.personID)
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.personID < rhs.personID
        }

        var uniqueTargets: [PersonRecipientTarget] = []
        var seenTargets = Set<PersonRecipientTarget>()
        for binding in matchedBindings {
            if seenTargets.insert(binding.target).inserted {
                uniqueTargets.append(binding.target)
            }
        }
        uniqueTargets.sort(by: PersonRecipientTarget.sortsBefore)

        let hasOtherParty = hasNonPartnerBound || hasUnboundNonPartner || uniqueTargets != [.partner]
        let canAutoSend = partnerAutoSend && !hasOtherParty
        let degraded = partnerAutoSend && hasOtherParty

        return PersonBindingResolution(
            matchedPersonIDs: matchedBindings.map(\.personID),
            targets: uniqueTargets,
            deliveryMode: canAutoSend ? .partnerAutoSendEligible : .preselectConfirm,
            degradedFromAutoSend: degraded,
            partnerAutoSendEligibleAlone: partnerAutoSend,
            hasUnboundNonPartnerPerson: hasUnboundNonPartner
        )
    }
}

/// Guards a photo composer's active recipient selection so asynchronous
/// on-demand face matching NEVER overwrites a recipient the user picked by hand.
public struct RecipientAutoSelectionState: Equatable, Sendable {
    public private(set) var activeTargets: [PersonRecipientTarget]
    public private(set) var resolution: PersonBindingResolution?
    public private(set) var hasManualSelection: Bool

    public init(defaultTargets: [PersonRecipientTarget] = []) {
        self.activeTargets = defaultTargets
        self.resolution = nil
        self.hasManualSelection = false
    }

    /// Records a manual recipient choice from the user. Any pending or future
    /// automatic face-match resolution for this photo will be ignored.
    public mutating func setManualTargets(_ targets: [PersonRecipientTarget]) {
        hasManualSelection = true
        activeTargets = targets
        resolution = nil
    }

    /// Applies an automatic face-match resolution unless the user has already
    /// chosen recipients manually or the resolution is empty.
    @discardableResult
    public mutating func applyAutomaticResolution(_ candidate: PersonBindingResolution) -> Bool {
        guard !hasManualSelection, !candidate.isEmpty else { return false }
        resolution = candidate
        activeTargets = candidate.targets
        return true
    }

    /// Removes a pre-selected target chip (e.g. tapping `✕` on a friend's chip).
    public mutating func removeAutomaticTarget(_ target: PersonRecipientTarget) {
        guard !hasManualSelection, let current = resolution else { return }
        let updated = current.afterRemoving(target: target)
        if updated.isEmpty {
            resolution = nil
            activeTargets = []
        } else {
            resolution = updated
            activeTargets = updated.targets
        }
    }
}

// MARK: - On-device prototype matching rules

/// Where a bound person's 128-d face prototype was derived from on this device.
public enum PersonPrototypeSource: String, Codable, Equatable, Sendable {
    /// Averaged from 1...10 local confirmed photos of the person.
    case confirmedPhotos
    /// Fallback from the person's single synced <=256px avatar when no local
    /// confirmed photo sample was available.
    case avatarFallback
}

/// One bound person's unit-normalized on-device face prototype.
///
/// Privacy: never synced, never logged, never included in diagnostics.
public struct BoundPersonPrototype: Codable, Equatable, Sendable {
    public let personID: String
    public let centroid: [Float]
    public let sampleCount: Int
    public let source: PersonPrototypeSource

    public init(
        personID: String,
        centroid: [Float],
        sampleCount: Int,
        source: PersonPrototypeSource
    ) {
        self.personID = personID
        self.centroid = centroid
        self.sampleCount = sampleCount
        self.source = source
    }
}

/// Strict thresholds for on-demand single-photo bound-person matching.
///
/// Intentionally more conservative than Mac face clustering (`auto = 0.62`,
/// `attach = 0.55`): better to fall back quietly to the normal default
/// recipient than to misidentify someone and suggest the wrong person.
public struct PersonBindingMatchThresholds: Equatable, Sendable {
    public let minimumQuality: Double
    public let maximumYawRadians: Double
    public let maximumCosineDistance: Double
    public let minimumSecondBestMargin: Double

    public init(
        minimumQuality: Double = 0.55,
        maximumYawRadians: Double = 1.05,
        maximumCosineDistance: Double = 0.50,
        minimumSecondBestMargin: Double = 0.08
    ) {
        self.minimumQuality = minimumQuality
        self.maximumYawRadians = maximumYawRadians
        self.maximumCosineDistance = maximumCosineDistance
        self.minimumSecondBestMargin = minimumSecondBestMargin
    }

    public static let strict = PersonBindingMatchThresholds()
}

/// A single detected face's quality, pose yaw (radians), and SFace embedding.
public struct FaceMatchObservation: Equatable, Sendable {
    public let quality: Double
    public let yaw: Double?
    public let embedding: [Float]

    public init(quality: Double, yaw: Double? = nil, embedding: [Float]) {
        self.quality = quality
        self.yaw = yaw
        self.embedding = embedding
    }
}

/// A high-confidence match between one detected face and one bound person.
public struct PersonFaceMatch: Equatable, Sendable {
    public let personID: String
    public let distance: Double
    /// Gap `secondBestDistance - bestDistance` when >= 2 prototypes were compared.
    public let secondBestMargin: Double?

    public init(personID: String, distance: Double, secondBestMargin: Double?) {
        self.personID = personID
        self.distance = distance
        self.secondBestMargin = secondBestMargin
    }
}

/// Pure vector and threshold rules for building bound-person prototypes and
/// matching faces on-device. Lives in `MomentsCore` so Linux CI tests every
/// boundary condition.
public enum BoundPersonMatcherRules {
    /// SFace produces 128-dimensional L2-normalized embeddings.
    public static let embeddingDimension = 128
    /// Target confirmed-photo sample count when building a prototype.
    public static let preferredConfirmedSampleRange = 5...10
    /// Hard upper cap on confirmed samples per bound person.
    public static let maxConfirmedSamples = 10

    /// Whether a detected face meets strict quality and yaw pose gates.
    public static func isEligibleFace(
        quality: Double,
        yaw: Double?,
        thresholds: PersonBindingMatchThresholds = .strict
    ) -> Bool {
        guard quality.isFinite, quality >= thresholds.minimumQuality else { return false }
        if let yaw {
            guard yaw.isFinite, abs(yaw) <= thresholds.maximumYawRadians else { return false }
        }
        return true
    }

    /// Computes a unit-normalized centroid prototype for `personID` from one or
    /// more embeddings of `expectedDimension`. Returns `nil` when no valid
    /// non-zero embedding is supplied.
    public static func buildPrototype(
        personID: String,
        embeddings: [[Float]],
        source: PersonPrototypeSource,
        expectedDimension: Int = embeddingDimension
    ) -> BoundPersonPrototype? {
        let trimmedID = personID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, expectedDimension > 0 else { return nil }
        let valid: [[Float]] = embeddings.filter { vector in
            guard vector.count == expectedDimension else { return false }
            var squaredNorm = 0.0
            for value in vector {
                guard value.isFinite else { return false }
                let d = Double(value)
                squaredNorm += d * d
            }
            return squaredNorm > 0
        }
        guard !valid.isEmpty else { return nil }
        let unit = FaceGroupingMath.unitVectors(valid)
        let centre = FaceGroupingMath.centre(of: Array(unit.indices), in: unit)
        guard centre.count == expectedDimension else { return nil }
        let squaredNorm = centre.reduce(0.0) { $0 + $1 * $1 }
        guard squaredNorm > 0 else { return nil }
        return BoundPersonPrototype(
            personID: trimmedID,
            centroid: centre.map(Float.init),
            sampleCount: valid.count,
            source: source
        )
    }

    /// Matches one detected face against `prototypes` under strict thresholds.
    ///
    /// Returns `nil` if quality/yaw fails, the embedding is invalid, the best
    /// cosine distance exceeds `thresholds.maximumCosineDistance` (`0.50`), or
    /// the gap to the second-closest prototype is below
    /// `thresholds.minimumSecondBestMargin` (`0.08`).
    public static func matchFace(
        _ face: FaceMatchObservation,
        against prototypes: [BoundPersonPrototype],
        thresholds: PersonBindingMatchThresholds = .strict
    ) -> PersonFaceMatch? {
        guard isEligibleFace(quality: face.quality, yaw: face.yaw, thresholds: thresholds),
              !face.embedding.isEmpty,
              face.embedding.allSatisfy(\.isFinite),
              !prototypes.isEmpty
        else { return nil }

        let faceNormSquared = face.embedding.reduce(0.0) { $0 + Double($1) * Double($1) }
        guard faceNormSquared > 0,
              let faceUnit = FaceGroupingMath.unitVectors([face.embedding]).first
        else { return nil }

        var scored: [(personID: String, distance: Double)] = []
        scored.reserveCapacity(prototypes.count)

        for prototype in prototypes where prototype.centroid.count == faceUnit.count {
            guard prototype.centroid.allSatisfy(\.isFinite) else { continue }
            let protoNormSquared = prototype.centroid.reduce(0.0) { $0 + Double($1) * Double($1) }
            guard protoNormSquared > 0,
                  let protoUnit = FaceGroupingMath.unitVectors([prototype.centroid]).first
            else { continue }
            let distance = FaceGroupingMath.cosineDistance(faceUnit, protoUnit)
            guard distance.isFinite else { continue }
            scored.append((personID: prototype.personID, distance: distance))
        }

        guard !scored.isEmpty else { return nil }
        scored.sort { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            return lhs.personID < rhs.personID
        }

        let best = scored[0]
        guard best.distance <= thresholds.maximumCosineDistance else { return nil }

        let margin: Double?
        if scored.count >= 2 {
            let gap = scored[1].distance - best.distance
            guard gap >= thresholds.minimumSecondBestMargin else { return nil }
            margin = gap
        } else {
            margin = nil
        }

        return PersonFaceMatch(
            personID: best.personID,
            distance: best.distance,
            secondBestMargin: margin
        )
    }

    /// Matches all faces in a photo, deduplicating by `personID` (keeping the
    /// closest match per person) and returning results sorted by `personID`.
    public static func matchFaces(
        _ faces: [FaceMatchObservation],
        against prototypes: [BoundPersonPrototype],
        thresholds: PersonBindingMatchThresholds = .strict
    ) -> [PersonFaceMatch] {
        var bestByPerson: [String: PersonFaceMatch] = [:]
        for face in faces {
            guard let match = matchFace(face, against: prototypes, thresholds: thresholds) else { continue }
            if let existing = bestByPerson[match.personID], existing.distance <= match.distance {
                continue
            }
            bestByPerson[match.personID] = match
        }
        return bestByPerson.values.sorted { $0.personID < $1.personID }
    }
}
