import Foundation

/// Recipient target bound to a local person (`moments-shared` or a circle).
public enum PersonRecipientTarget: Hashable, Sendable {
    case partner
    case circle(String)

    public static func sortsBefore(_ lhs: PersonRecipientTarget, _ rhs: PersonRecipientTarget) -> Bool {
        switch (lhs, rhs) {
        case (.partner, .partner): return false
        case (.partner, .circle): return true
        case (.circle, .partner): return false
        case (.circle(let a), .circle(let b)): return a < b
        }
    }
}

extension PersonRecipientTarget: Codable {
    private enum CodingKeys: String, CodingKey { case kind, circleID }
    private enum Kind: String, Codable { case partner, circle }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .partner:
            self = .partner
        case .circle:
            let id = try c.decode(String.self, forKey: .circleID).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .circleID, in: c, debugDescription: "circleID must not be empty")
            }
            self = .circle(id)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .partner:
            try c.encode(Kind.partner, forKey: .kind)
        case .circle(let id):
            try c.encode(Kind.circle, forKey: .kind)
            try c.encode(id, forKey: .circleID)
        }
    }
}

/// Local-only rule binding one opaque `personID` to a recipient target.
/// Stores no face embeddings; `personID` never leaves the device/private zone.
public struct PersonRecipientBinding: Codable, Equatable, Hashable, Sendable {
    public var personID: String
    public var target: PersonRecipientTarget
    /// Effective only when the person's relation role is `.partner` and `target == .partner`.
    public var autoSend: Bool
    public var updatedAt: Date

    public init(personID: String, target: PersonRecipientTarget, autoSend: Bool = false, updatedAt: Date = Date()) {
        self.personID = personID
        self.target = target
        self.autoSend = autoSend
        self.updatedAt = updatedAt
    }
}

public enum PersonBindingValidationError: Error, Equatable, Sendable {
    case cannotBindSelf
    case emptyPersonID
    case emptyCircleID
}

public enum PersonBindingDeliveryMode: Equatable, Sendable {
    case none
    case preselectConfirm
    case partnerAutoSendEligible
}

public struct PersonBindingResolution: Equatable, Sendable {
    public let matchedPersonIDs: [String]
    public let targets: [PersonRecipientTarget]
    public let deliveryMode: PersonBindingDeliveryMode
    public let degradedFromAutoSend: Bool
    public let partnerAutoSendEligibleAlone: Bool
    public let hasUnboundNonPartnerPerson: Bool
    public let hasNonPartnerBoundToPartner: Bool

    public init(
        matchedPersonIDs: [String],
        targets: [PersonRecipientTarget],
        deliveryMode: PersonBindingDeliveryMode,
        degradedFromAutoSend: Bool,
        partnerAutoSendEligibleAlone: Bool = false,
        hasUnboundNonPartnerPerson: Bool = false,
        hasNonPartnerBoundToPartner: Bool = false
    ) {
        self.matchedPersonIDs = matchedPersonIDs
        self.targets = targets
        self.deliveryMode = deliveryMode
        self.degradedFromAutoSend = degradedFromAutoSend
        self.partnerAutoSendEligibleAlone = partnerAutoSendEligibleAlone
        self.hasUnboundNonPartnerPerson = hasUnboundNonPartnerPerson
        self.hasNonPartnerBoundToPartner = hasNonPartnerBoundToPartner
    }

    public static let empty = PersonBindingResolution(
        matchedPersonIDs: [],
        targets: [],
        deliveryMode: .none,
        degradedFromAutoSend: false
    )

    public var isEmpty: Bool { targets.isEmpty }

    /// Re-evaluates after removing one pre-selected target chip (e.g. tapping `✕`).
    public func afterRemoving(target: PersonRecipientTarget) -> PersonBindingResolution {
        let remaining = targets.filter { $0 != target }
        guard remaining.count != targets.count else { return self }
        guard !remaining.isEmpty else { return .empty }
        let canAutoSend = remaining == [.partner]
            && partnerAutoSendEligibleAlone
            && !hasUnboundNonPartnerPerson
            && !hasNonPartnerBoundToPartner
        let stillDegraded = !canAutoSend && partnerAutoSendEligibleAlone && remaining.contains(.partner)
        return PersonBindingResolution(
            matchedPersonIDs: matchedPersonIDs,
            targets: remaining,
            deliveryMode: canAutoSend ? .partnerAutoSendEligible : .preselectConfirm,
            degradedFromAutoSend: stillDegraded,
            partnerAutoSendEligibleAlone: partnerAutoSendEligibleAlone,
            hasUnboundNonPartnerPerson: hasUnboundNonPartnerPerson,
            hasNonPartnerBoundToPartner: hasNonPartnerBoundToPartner
        )
    }
}

/// Library-wide person-to-recipient bindings with strict safety invariants:
/// `.me` cannot be bound; only `.partner` -> `.partner` can enable `autoSend`;
/// group photos with partner + any non-partner (non-me) degrade to manual confirmation.
public struct PersonRecipientBindings: Equatable, Sendable {
    public private(set) var values: [String: PersonRecipientBinding]

    public init(_ values: [String: PersonRecipientBinding] = [:]) { self.values = values }

    public init(list: [PersonRecipientBinding]) {
        var map: [String: PersonRecipientBinding] = [:]
        for item in list {
            let id = item.personID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            var normalized = item
            normalized.personID = id
            if let existing = map[id], !(existing.updatedAt < normalized.updatedAt) { continue }
            map[id] = normalized
        }
        self.values = map
    }

    public var isEmpty: Bool { values.isEmpty }
    public var boundPersonIDs: Set<String> { Set(values.keys) }
    public func binding(for personID: String) -> PersonRecipientBinding? { values[personID] }

    public static func canBind(relation: PersonRelation?) -> Bool { relation?.role != .me }

    public static func canEnableAutoSend(relation: PersonRelation?, target: PersonRecipientTarget) -> Bool {
        relation?.role == .partner && target == .partner
    }

    public func effectiveAutoSend(for personID: String, relations: PersonRelations) -> Bool {
        guard let b = values[personID] else { return false }
        return b.autoSend && Self.canEnableAutoSend(relation: relations.relation(of: personID), target: b.target)
    }

    public func setting(
        _ target: PersonRecipientTarget,
        autoSend: Bool = false,
        for personID: String,
        relation: PersonRelation?,
        updatedAt: Date = Date()
    ) throws -> PersonRecipientBindings {
        let id = personID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw PersonBindingValidationError.emptyPersonID }
        let normalizedTarget: PersonRecipientTarget
        switch target {
        case .partner:
            normalizedTarget = .partner
        case .circle(let circleID):
            let trimmed = circleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw PersonBindingValidationError.emptyCircleID }
            normalizedTarget = .circle(trimmed)
        }
        guard Self.canBind(relation: relation) else { throw PersonBindingValidationError.cannotBindSelf }
        var copy = values
        copy[id] = PersonRecipientBinding(
            personID: id,
            target: normalizedTarget,
            autoSend: autoSend && Self.canEnableAutoSend(relation: relation, target: normalizedTarget),
            updatedAt: updatedAt
        )
        return PersonRecipientBindings(copy)
    }

    public func removing(personID: String) -> PersonRecipientBindings {
        var copy = values
        copy.removeValue(forKey: personID)
        return PersonRecipientBindings(copy)
    }

    public func removingCircle(_ circleID: String) -> PersonRecipientBindings {
        let target = PersonRecipientTarget.circle(circleID)
        return PersonRecipientBindings(values.filter { $0.value.target != target })
    }

    public func merging(sourceID: String, into targetID: String, relations: PersonRelations) -> PersonRecipientBindings {
        guard sourceID != targetID else { return reconciling(relations: relations) }
        var copy = values
        let moved = copy.removeValue(forKey: sourceID)
        if copy[targetID] == nil, var moved {
            let rel = relations.relation(of: targetID)
            if Self.canBind(relation: rel) {
                moved.personID = targetID
                moved.autoSend = moved.autoSend && Self.canEnableAutoSend(relation: rel, target: moved.target)
                copy[targetID] = moved
            }
        }
        return PersonRecipientBindings(copy).reconciling(relations: relations)
    }

    public func reconciling(relations: PersonRelations, existingPersonIDs: Set<String>? = nil) -> PersonRecipientBindings {
        var cleaned: [String: PersonRecipientBinding] = [:]
        for (id, var binding) in values {
            if let existingPersonIDs, !existingPersonIDs.contains(id) { continue }
            let rel = relations.relation(of: id)
            guard Self.canBind(relation: rel) else { continue }
            if !Self.canEnableAutoSend(relation: rel, target: binding.target) { binding.autoSend = false }
            binding.personID = id
            cleaned[id] = binding
        }
        return PersonRecipientBindings(cleaned)
    }

    public func sortedBindings(relations: PersonRelations) -> [PersonRecipientBinding] {
        values.values.sorted { lhs, rhs in
            let lRank = relations.rank(of: lhs.personID), rRank = relations.rank(of: rhs.personID)
            return lRank != rRank ? lRank < rRank : lhs.personID < rhs.personID
        }
    }

    /// Resolves recognized people in one photo. When `enabled` is `false`
    /// (behind `DailyCirclesFlag`), returns `.empty`.
    public func resolve(
        recognizedPersonIDs: Set<String>,
        relations: PersonRelations,
        enabled: Bool = true
    ) -> PersonBindingResolution {
        guard enabled, !recognizedPersonIDs.isEmpty else { return .empty }

        var matched: [PersonRecipientBinding] = []
        var hasNonPartnerBound = false
        var hasNonPartnerBoundToPartner = false
        var hasUnboundNonPartner = false
        var partnerAutoSend = false

        for id in recognizedPersonIDs.sorted() {
            let rel = relations.relation(of: id)
            if rel?.role == .me { continue }
            if let binding = values[id] {
                matched.append(binding)
                if rel?.role == .partner {
                    if binding.autoSend && Self.canEnableAutoSend(relation: rel, target: binding.target) {
                        partnerAutoSend = true
                    }
                    if binding.target != .partner { hasNonPartnerBound = true }
                } else {
                    hasNonPartnerBound = true
                    if binding.target == .partner { hasNonPartnerBoundToPartner = true }
                }
            } else if rel?.role != .partner {
                hasUnboundNonPartner = true
            }
        }
        guard !matched.isEmpty else { return .empty }

        matched.sort { lhs, rhs in
            let lRank = relations.rank(of: lhs.personID), rRank = relations.rank(of: rhs.personID)
            return lRank != rRank ? lRank < rRank : lhs.personID < rhs.personID
        }
        var seen = Set<PersonRecipientTarget>()
        let targets = matched.compactMap { seen.insert($0.target).inserted ? $0.target : nil }
            .sorted(by: PersonRecipientTarget.sortsBefore)

        let hasOtherParty = hasNonPartnerBound || hasUnboundNonPartner || targets != [.partner]
        return PersonBindingResolution(
            matchedPersonIDs: matched.map(\.personID),
            targets: targets,
            deliveryMode: (partnerAutoSend && !hasOtherParty) ? .partnerAutoSendEligible : .preselectConfirm,
            degradedFromAutoSend: partnerAutoSend && hasOtherParty,
            partnerAutoSendEligibleAlone: partnerAutoSend,
            hasUnboundNonPartnerPerson: hasUnboundNonPartner,
            hasNonPartnerBoundToPartner: hasNonPartnerBoundToPartner
        )
    }
}

/// Ensures async face matching never overwrites a recipient chosen by hand.
public struct RecipientAutoSelectionState: Equatable, Sendable {
    public private(set) var activeTargets: [PersonRecipientTarget]
    public private(set) var resolution: PersonBindingResolution?
    public private(set) var hasManualSelection = false

    public init(defaultTargets: [PersonRecipientTarget] = []) {
        self.activeTargets = defaultTargets
    }

    public mutating func setManualTargets(_ targets: [PersonRecipientTarget]) {
        hasManualSelection = true
        activeTargets = targets
        resolution = nil
    }

    @discardableResult
    public mutating func applyAutomaticResolution(_ candidate: PersonBindingResolution) -> Bool {
        guard !hasManualSelection, !candidate.isEmpty else { return false }
        resolution = candidate
        activeTargets = candidate.targets
        return true
    }

    public mutating func removeAutomaticTarget(_ target: PersonRecipientTarget) {
        guard let current = resolution else { return }
        let updated = current.afterRemoving(target: target)
        guard updated != current else { return }
        hasManualSelection = true
        resolution = updated.isEmpty ? nil : updated
        activeTargets = updated.targets
    }
}

// MARK: - Strict on-device prototype matching rules

public enum PersonPrototypeSource: String, Codable, Equatable, Sendable {
    case confirmedPhotos
    case avatarFallback
}

public struct BoundPersonPrototype: Codable, Equatable, Sendable {
    public let personID: String
    public let centroid: [Float]
    public let sampleCount: Int
    public let source: PersonPrototypeSource

    public init(personID: String, centroid: [Float], sampleCount: Int, source: PersonPrototypeSource) {
        self.personID = personID
        self.centroid = centroid
        self.sampleCount = sampleCount
        self.source = source
    }
}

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

public struct PersonFaceMatch: Equatable, Sendable {
    public let personID: String
    public let distance: Double
    public let secondBestMargin: Double?

    public init(personID: String, distance: Double, secondBestMargin: Double?) {
        self.personID = personID
        self.distance = distance
        self.secondBestMargin = secondBestMargin
    }
}

public enum BoundPersonMatcherRules {
    public static let embeddingDimension = 128
    public static let preferredConfirmedSampleRange = 5...10
    public static let maxConfirmedSamples = 10

    public static func isEligibleFace(
        quality: Double,
        yaw: Double?,
        thresholds: PersonBindingMatchThresholds = .strict
    ) -> Bool {
        guard quality.isFinite, quality >= thresholds.minimumQuality else { return false }
        if let yaw { guard yaw.isFinite, abs(yaw) <= thresholds.maximumYawRadians else { return false } }
        return true
    }

    public static func buildPrototype(
        personID: String,
        embeddings: [[Float]],
        source: PersonPrototypeSource,
        expectedDimension: Int = embeddingDimension
    ) -> BoundPersonPrototype? {
        let id = personID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, expectedDimension > 0 else { return nil }
        let valid = embeddings.filter { vec in
            vec.count == expectedDimension && vec.allSatisfy(\.isFinite)
                && vec.reduce(0.0) { $0 + Double($1) * Double($1) } > 0
        }
        guard !valid.isEmpty else { return nil }
        let unit = FaceGroupingMath.unitVectors(valid)
        let centre = FaceGroupingMath.centre(of: Array(unit.indices), in: unit)
        guard centre.count == expectedDimension,
              centre.reduce(0.0, { $0 + $1 * $1 }) > 0
        else { return nil }
        return BoundPersonPrototype(personID: id, centroid: centre.map(Float.init), sampleCount: valid.count, source: source)
    }

    public static func matchFace(
        _ face: FaceMatchObservation,
        against prototypes: [BoundPersonPrototype],
        thresholds: PersonBindingMatchThresholds = .strict
    ) -> PersonFaceMatch? {
        guard isEligibleFace(quality: face.quality, yaw: face.yaw, thresholds: thresholds),
              !face.embedding.isEmpty, face.embedding.allSatisfy(\.isFinite),
              face.embedding.reduce(0.0, { $0 + Double($1) * Double($1) }) > 0,
              let faceUnit = FaceGroupingMath.unitVectors([face.embedding]).first
        else { return nil }

        var scored: [(personID: String, distance: Double)] = []
        for proto in prototypes where proto.centroid.count == faceUnit.count && proto.centroid.allSatisfy(\.isFinite) {
            guard proto.centroid.reduce(0.0, { $0 + Double($1) * Double($1) }) > 0,
                  let protoUnit = FaceGroupingMath.unitVectors([proto.centroid]).first
            else { continue }
            let d = FaceGroupingMath.cosineDistance(faceUnit, protoUnit)
            if d.isFinite { scored.append((proto.personID, d)) }
        }
        guard !scored.isEmpty else { return nil }
        scored.sort { $0.distance != $1.distance ? $0.distance < $1.distance : $0.personID < $1.personID }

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
        return PersonFaceMatch(personID: best.personID, distance: best.distance, secondBestMargin: margin)
    }

    public static func matchFaces(
        _ faces: [FaceMatchObservation],
        against prototypes: [BoundPersonPrototype],
        thresholds: PersonBindingMatchThresholds = .strict
    ) -> [PersonFaceMatch] {
        var best: [String: PersonFaceMatch] = [:]
        for face in faces {
            guard let m = matchFace(face, against: prototypes, thresholds: thresholds) else { continue }
            if let existing = best[m.personID], existing.distance <= m.distance { continue }
            best[m.personID] = m
        }
        return best.values.sorted { $0.personID < $1.personID }
    }
}
