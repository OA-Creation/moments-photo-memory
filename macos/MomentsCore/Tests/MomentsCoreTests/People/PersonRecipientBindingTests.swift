import Foundation
import XCTest
@testable import MomentsCore

final class PersonRecipientBindingTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 100_000)

    // MARK: - Binding validation & role locks

    func testMeIsForbiddenToBind() {
        XCTAssertFalse(PersonRecipientBindings.canBind(relation: .kind(.me)))
        XCTAssertFalse(PersonRecipientBindings.canBind(relation: .custom("本人")))
        XCTAssertTrue(PersonRecipientBindings.canBind(relation: .kind(.partner)))
        XCTAssertTrue(PersonRecipientBindings.canBind(relation: .kind(.friend)))
        XCTAssertTrue(PersonRecipientBindings.canBind(relation: nil))

        let bindings = PersonRecipientBindings()
        XCTAssertThrowsError(
            try bindings.setting(.partner, autoSend: false, for: "p-me", relation: .kind(.me), updatedAt: t0)
        ) { error in
            XCTAssertEqual(error as? PersonBindingValidationError, .cannotBindSelf)
        }
        XCTAssertThrowsError(
            try bindings.setting(.circle("c-friends"), autoSend: false, for: "p-me", relation: .custom("myself"), updatedAt: t0)
        ) { error in
            XCTAssertEqual(error as? PersonBindingValidationError, .cannotBindSelf)
        }
    }

    func testEmptyPersonIDOrCircleIDIsRejected() {
        let bindings = PersonRecipientBindings()
        XCTAssertThrowsError(
            try bindings.setting(.partner, autoSend: false, for: "   ", relation: .kind(.partner), updatedAt: t0)
        ) { error in
            XCTAssertEqual(error as? PersonBindingValidationError, .emptyPersonID)
        }
        XCTAssertThrowsError(
            try bindings.setting(.circle("  "), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        ) { error in
            XCTAssertEqual(error as? PersonBindingValidationError, .emptyCircleID)
        }
    }

    func testOnlyPartnerBoundToPartnerCanEnableAutoSend() throws {
        var bindings = PersonRecipientBindings()

        // Partner bound to .partner -> autoSend allowed
        bindings = try bindings.setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        XCTAssertEqual(bindings.binding(for: "p-partner")?.autoSend, true)

        // Custom partner synonym ("老婆") bound to .partner -> autoSend allowed
        let customPartnerBindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner-custom", relation: .custom("老婆"), updatedAt: t0)
        XCTAssertEqual(customPartnerBindings.binding(for: "p-partner-custom")?.autoSend, true)

        // Partner bound to a circle -> autoSend forced false
        let partnerToCircle = try PersonRecipientBindings()
            .setting(.circle("c-friends"), autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        XCTAssertEqual(partnerToCircle.binding(for: "p-partner")?.autoSend, false)

        // Friend bound to circle -> autoSend forced false
        bindings = try bindings.setting(.circle("c-friends"), autoSend: true, for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        XCTAssertEqual(bindings.binding(for: "p-friend")?.autoSend, false)

        // Mother bound to .partner or circle -> autoSend forced false
        bindings = try bindings.setting(.partner, autoSend: true, for: "p-mom", relation: .kind(.mother), updatedAt: t0)
        XCTAssertEqual(bindings.binding(for: "p-mom")?.autoSend, false)

        // Person with nil relation -> autoSend forced false
        bindings = try bindings.setting(.circle("c-work"), autoSend: true, for: "p-unknown", relation: nil, updatedAt: t0)
        XCTAssertEqual(bindings.binding(for: "p-unknown")?.autoSend, false)
    }

    func testReconcilingDropsMeAndDeletedPeopleAndClampsAutoSendWhenRoleChanges() throws {
        var relations = PersonRelations([
            "p-partner": .kind(.partner),
            "p-friend": .kind(.friend),
            "p-deleted": .kind(.bestFriend),
        ])
        var bindings = PersonRecipientBindings()
        bindings = try bindings.setting(.partner, autoSend: true, for: "p-partner", relation: relations.relation(of: "p-partner"), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: false, for: "p-friend", relation: relations.relation(of: "p-friend"), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-best"), autoSend: false, for: "p-deleted", relation: relations.relation(of: "p-deleted"), updatedAt: t0)

        // Later, user changes p-friend to .me and demotes p-partner to .friend, and deletes p-deleted.
        relations = relations
            .setting(.kind(.me), for: "p-friend")
            .setting(.kind(.friend), for: "p-partner")

        let reconciled = bindings.reconciling(relations: relations, existingPersonIDs: ["p-partner", "p-friend"])
        XCTAssertNil(reconciled.binding(for: "p-friend"), "Person reclassified as .me must lose binding")
        XCTAssertNil(reconciled.binding(for: "p-deleted"), "Deleted person must lose binding")
        XCTAssertEqual(reconciled.binding(for: "p-partner")?.autoSend, false, "Demoted partner must lose autoSend")
    }

    // MARK: - Resolution & group photo degradation

    func testPartnerAloneWithAutoSendIsEligible() throws {
        let relations = PersonRelations([
            "p-me": .kind(.me),
            "p-partner": .kind(.partner),
        ])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)

        let solo = bindings.resolve(recognizedPersonIDs: ["p-partner"], relations: relations)
        XCTAssertEqual(solo.matchedPersonIDs, ["p-partner"])
        XCTAssertEqual(solo.targets, [.partner])
        XCTAssertEqual(solo.deliveryMode, .partnerAutoSendEligible)
        XCTAssertFalse(solo.degradedFromAutoSend)

        // Couple selfie ("me" + "partner") stays eligible for partner auto-send.
        let selfie = bindings.resolve(recognizedPersonIDs: ["p-me", "p-partner"], relations: relations)
        XCTAssertEqual(selfie.matchedPersonIDs, ["p-partner"])
        XCTAssertEqual(selfie.targets, [.partner])
        XCTAssertEqual(selfie.deliveryMode, .partnerAutoSendEligible)
        XCTAssertFalse(selfie.degradedFromAutoSend)
    }

    func testPartnerWithAutoSendOffOnlyPreselectsAndConfirms() throws {
        let relations = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: false, for: "p-partner", relation: .kind(.partner), updatedAt: t0)

        let resolution = bindings.resolve(recognizedPersonIDs: ["p-partner"], relations: relations)
        XCTAssertEqual(resolution.targets, [.partner])
        XCTAssertEqual(resolution.deliveryMode, .preselectConfirm)
        XCTAssertFalse(resolution.degradedFromAutoSend)
    }

    func testGroupPhotoWithPartnerAndBoundFriendDegradesToManualConfirmAndRestoresWhenChipRemoved() throws {
        let relations = PersonRelations([
            "p-me": .kind(.me),
            "p-partner": .kind(.partner),
            "p-friend": .kind(.friend),
        ])
        var bindings = PersonRecipientBindings()
        bindings = try bindings.setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: true, for: "p-friend", relation: .kind(.friend), updatedAt: t0)

        let group = bindings.resolve(recognizedPersonIDs: ["p-partner", "p-friend"], relations: relations)
        XCTAssertEqual(group.matchedPersonIDs, ["p-partner", "p-friend"])
        XCTAssertEqual(group.targets, [.partner, .circle("c-friends")])
        XCTAssertEqual(group.deliveryMode, .preselectConfirm)
        XCTAssertTrue(group.degradedFromAutoSend)

        // Removing the friend's chip leaves only .partner -> partner auto-send eligibility restores.
        let afterRemovingFriend = group.afterRemoving(target: .circle("c-friends"))
        XCTAssertEqual(afterRemovingFriend.targets, [.partner])
        XCTAssertEqual(afterRemovingFriend.deliveryMode, .partnerAutoSendEligible)
        XCTAssertFalse(afterRemovingFriend.degradedFromAutoSend)

        // Removing .partner instead leaves only the friend's circle -> remains manual confirm.
        let afterRemovingPartner = group.afterRemoving(target: .partner)
        XCTAssertEqual(afterRemovingPartner.targets, [.circle("c-friends")])
        XCTAssertEqual(afterRemovingPartner.deliveryMode, .preselectConfirm)
        XCTAssertFalse(afterRemovingPartner.degradedFromAutoSend)
    }

    func testGroupPhotoWithPartnerAndUnboundThirdPartyDegradesToManualConfirm() throws {
        let relations = PersonRelations([
            "p-partner": .kind(.partner),
            "p-coworker": .kind(.colleague),
        ])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)

        let resolution = bindings.resolve(recognizedPersonIDs: ["p-partner", "p-coworker"], relations: relations)
        XCTAssertEqual(resolution.targets, [.partner])
        XCTAssertEqual(resolution.deliveryMode, .preselectConfirm)
        XCTAssertTrue(resolution.degradedFromAutoSend)
        XCTAssertTrue(resolution.hasUnboundNonPartnerPerson)
    }

    func testMultipleFriendsInSameCircleDeduplicateTargets() throws {
        let relations = PersonRelations([
            "p-a": .kind(.friend),
            "p-b": .kind(.bestFriend),
        ])
        var bindings = PersonRecipientBindings()
        bindings = try bindings.setting(.circle("c-squad"), autoSend: false, for: "p-a", relation: .kind(.friend), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-squad"), autoSend: false, for: "p-b", relation: .kind(.bestFriend), updatedAt: t0)

        let resolution = bindings.resolve(recognizedPersonIDs: ["p-b", "p-a"], relations: relations)
        XCTAssertEqual(resolution.matchedPersonIDs, ["p-a", "p-b"])
        XCTAssertEqual(resolution.targets, [.circle("c-squad")])
        XCTAssertEqual(resolution.deliveryMode, .preselectConfirm)
        XCTAssertFalse(resolution.degradedFromAutoSend)
    }

    func testManualRecipientSelectionIsNeverOverwrittenByAutomaticMatch() throws {
        let relations = PersonRelations(["p-partner": .kind(.partner)])
        let bindings = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        let match = bindings.resolve(recognizedPersonIDs: ["p-partner"], relations: relations)

        var state = RecipientAutoSelectionState(defaultTargets: [.partner])
        state.setManualTargets([.circle("c-custom")])

        XCTAssertFalse(state.applyAutomaticResolution(match))
        XCTAssertEqual(state.activeTargets, [.circle("c-custom")])
        XCTAssertNil(state.resolution)
        XCTAssertTrue(state.hasManualSelection)
    }

    // MARK: - Strict face matching thresholds & prototype building

    func testStrictQualityAndYawGates() {
        XCTAssertEqual(PersonBindingMatchThresholds.strict.minimumQuality, 0.55)
        XCTAssertEqual(PersonBindingMatchThresholds.strict.maximumYawRadians, 1.05)
        XCTAssertEqual(PersonBindingMatchThresholds.strict.maximumCosineDistance, 0.50)
        XCTAssertEqual(PersonBindingMatchThresholds.strict.minimumSecondBestMargin, 0.08)

        // Quality boundary: 0.55 passes, 0.549 fails
        XCTAssertTrue(BoundPersonMatcherRules.isEligibleFace(quality: 0.55, yaw: 0.0))
        XCTAssertFalse(BoundPersonMatcherRules.isEligibleFace(quality: 0.549, yaw: 0.0))
        XCTAssertFalse(BoundPersonMatcherRules.isEligibleFace(quality: .nan, yaw: 0.0))

        // Yaw boundary: |yaw| <= 1.05 passes, 1.06 fails, nil allowed
        XCTAssertTrue(BoundPersonMatcherRules.isEligibleFace(quality: 0.80, yaw: 1.05))
        XCTAssertTrue(BoundPersonMatcherRules.isEligibleFace(quality: 0.80, yaw: -1.05))
        XCTAssertTrue(BoundPersonMatcherRules.isEligibleFace(quality: 0.80, yaw: nil))
        XCTAssertFalse(BoundPersonMatcherRules.isEligibleFace(quality: 0.80, yaw: 1.051))
        XCTAssertFalse(BoundPersonMatcherRules.isEligibleFace(quality: 0.80, yaw: -1.20))
    }

    func testCosineDistanceAndSecondBestMarginThresholds() throws {
        // Build two 128-d unit vectors separated by a controlled angle.
        let protoA = try XCTUnwrap(BoundPersonMatcherRules.buildPrototype(
            personID: "p-a",
            embeddings: [unitVector(angle: 0.0)],
            source: .confirmedPhotos
        ))
        let protoB = try XCTUnwrap(BoundPersonMatcherRules.buildPrototype(
            personID: "p-b",
            embeddings: [unitVector(angle: .pi / 2)],
            source: .confirmedPhotos
        ))

        // Cosine distance for angle theta is 1 - cos(theta).
        // Exact boundary distance = 0.50 -> cos(theta) = 0.50 -> theta = pi / 3 (60 deg).
        // Single prototype at distance ~0.49 passes; at distance ~0.51 fails.
        let justUnderMax = FaceMatchObservation(quality: 0.70, yaw: 0.1, embedding: unitVector(angle: acos(0.51)))
        let justOverMax = FaceMatchObservation(quality: 0.70, yaw: 0.1, embedding: unitVector(angle: acos(0.49)))

        let hitSingle = BoundPersonMatcherRules.matchFace(justUnderMax, against: [protoA])
        XCTAssertEqual(hitSingle?.personID, "p-a")
        XCTAssertNil(hitSingle?.secondBestMargin)
        XCTAssertNil(BoundPersonMatcherRules.matchFace(justOverMax, against: [protoA]))

        // Ambiguous between A and B: midpoint theta = pi / 4 -> equal distance (~0.293), margin = 0 < 0.08 -> rejected!
        let midpoint = FaceMatchObservation(quality: 0.90, yaw: 0.0, embedding: unitVector(angle: .pi / 4))
        XCTAssertNil(BoundPersonMatcherRules.matchFace(midpoint, against: [protoA, protoB]))

        // Margin slightly below 0.08 -> rejected.
        // d(A) = 1 - cos(theta), d(B) = 1 - sin(theta); margin = cos(theta) - sin(theta).
        // At theta = 0.735 rad: cos = 0.7418, sin = 0.6706 -> margin = 0.071 < 0.08.
        let smallMargin = FaceMatchObservation(quality: 0.90, yaw: 0.0, embedding: unitVector(angle: 0.735))
        XCTAssertNil(BoundPersonMatcherRules.matchFace(smallMargin, against: [protoA, protoB]))

        // Margin clearly >= 0.08 -> accepted.
        // At theta = 0.65 rad: cos = 0.796, sin = 0.605 -> d(A) = 0.204 <= 0.50, margin = 0.191 >= 0.08.
        let clearHit = FaceMatchObservation(quality: 0.90, yaw: 0.0, embedding: unitVector(angle: 0.65))
        let matched = try XCTUnwrap(BoundPersonMatcherRules.matchFace(clearHit, against: [protoA, protoB]))
        XCTAssertEqual(matched.personID, "p-a")
        XCTAssertLessThanOrEqual(matched.distance, 0.50)
        XCTAssertGreaterThanOrEqual(matched.secondBestMargin ?? 0, 0.08)
    }

    func testBuildPrototypeAveragesMultipleSamplesAndRejectsInvalidVectors() throws {
        let samples = [
            unitVector(angle: -0.05),
            unitVector(angle: 0.0),
            unitVector(angle: 0.05),
        ]
        let proto = try XCTUnwrap(BoundPersonMatcherRules.buildPrototype(
            personID: "p-partner",
            embeddings: samples,
            source: .confirmedPhotos
        ))
        XCTAssertEqual(proto.personID, "p-partner")
        XCTAssertEqual(proto.sampleCount, 3)
        XCTAssertEqual(proto.source, .confirmedPhotos)
        XCTAssertEqual(proto.centroid.count, 128)
        let norm = sqrt(proto.centroid.reduce(0.0) { $0 + Double($1) * Double($1) })
        XCTAssertEqual(norm, 1.0, accuracy: 1e-5)

        // Wrong dimension or zero vector returns nil.
        XCTAssertNil(BoundPersonMatcherRules.buildPrototype(personID: "p-bad", embeddings: [[1, 0]], source: .avatarFallback))
        XCTAssertNil(BoundPersonMatcherRules.buildPrototype(
            personID: "p-zero",
            embeddings: [Array(repeating: Float(0), count: 128)],
            source: .avatarFallback
        ))
    }

    func testCodableRoundTripOfBindings() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let bindingA = PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: true, updatedAt: t0)
        let bindingB = PersonRecipientBinding(personID: "p-2", target: .circle("c-friends"), autoSend: false, updatedAt: t0)
        let data = try encoder.encode([bindingA, bindingB])
        let decoded = try decoder.decode([PersonRecipientBinding].self, from: data)
        XCTAssertEqual(decoded, [bindingA, bindingB])
    }

    private func unitVector(angle: Double, dimension: Int = 128) -> [Float] {
        var values = Array(repeating: Float(0), count: dimension)
        values[0] = Float(cos(angle))
        values[1] = Float(sin(angle))
        return values
    }
}
