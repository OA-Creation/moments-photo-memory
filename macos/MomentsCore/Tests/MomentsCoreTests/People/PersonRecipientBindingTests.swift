import Foundation
import XCTest
@testable import MomentsCore

final class PersonRecipientBindingTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 100_000)

    func testMeIsForbiddenAndEmptyIDsRejected() {
        XCTAssertFalse(PersonRecipientBindings.canBind(relation: .kind(.me)))
        XCTAssertFalse(PersonRecipientBindings.canBind(relation: .custom("本人")))
        XCTAssertTrue(PersonRecipientBindings.canBind(relation: .kind(.partner)))
        XCTAssertTrue(PersonRecipientBindings.canBind(relation: nil))

        let bindings = PersonRecipientBindings()
        for rel in [PersonRelation.kind(.me), .custom("myself")] {
            XCTAssertThrowsError(try bindings.setting(.partner, autoSend: false, for: "p-me", relation: rel, updatedAt: t0)) {
                XCTAssertEqual($0 as? PersonBindingValidationError, .cannotBindSelf)
            }
        }
        XCTAssertThrowsError(try bindings.setting(.partner, for: "  ", relation: .kind(.partner), updatedAt: t0)) {
            XCTAssertEqual($0 as? PersonBindingValidationError, .emptyPersonID)
        }
        XCTAssertThrowsError(try bindings.setting(.circle(" "), for: "p-f", relation: .kind(.friend), updatedAt: t0)) {
            XCTAssertEqual($0 as? PersonBindingValidationError, .emptyCircleID)
        }
    }

    func testOnlyPartnerBoundToPartnerCanEnableAutoSend() throws {
        var b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        XCTAssertEqual(b.binding(for: "p-partner")?.autoSend, true)

        let custom = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-custom", relation: .custom("老婆"), updatedAt: t0)
        XCTAssertEqual(custom.binding(for: "p-custom")?.autoSend, true)

        let partnerToCircle = try PersonRecipientBindings()
            .setting(.circle("c-1"), autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        XCTAssertEqual(partnerToCircle.binding(for: "p-partner")?.autoSend, false)

        b = try b.setting(.circle("c-f"), autoSend: true, for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        b = try b.setting(.partner, autoSend: true, for: "p-mom", relation: .kind(.mother), updatedAt: t0)
        b = try b.setting(.circle("c-w"), autoSend: true, for: "p-nil", relation: nil, updatedAt: t0)
        XCTAssertEqual(b.binding(for: "p-friend")?.autoSend, false)
        XCTAssertEqual(b.binding(for: "p-mom")?.autoSend, false)
        XCTAssertEqual(b.binding(for: "p-nil")?.autoSend, false)
    }

    func testReconcilingDropsMeAndDeletedPeopleAndClampsAutoSend() throws {
        var rels = PersonRelations(["p-partner": .kind(.partner), "p-friend": .kind(.friend), "p-gone": .kind(.bestFriend)])
        var b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: rels.relation(of: "p-partner"), updatedAt: t0)
        b = try b.setting(.circle("c-f"), for: "p-friend", relation: rels.relation(of: "p-friend"), updatedAt: t0)
        b = try b.setting(.circle("c-g"), for: "p-gone", relation: rels.relation(of: "p-gone"), updatedAt: t0)

        rels = rels.setting(.kind(.me), for: "p-friend").setting(.kind(.friend), for: "p-partner")
        let clean = b.reconciling(relations: rels, existingPersonIDs: ["p-partner", "p-friend"])
        XCTAssertNil(clean.binding(for: "p-friend"))
        XCTAssertNil(clean.binding(for: "p-gone"))
        XCTAssertEqual(clean.binding(for: "p-partner")?.autoSend, false)
    }

    func testPartnerSoloAndCoupleSelfieKeepAutoSendWhileFlagOffReturnsEmpty() throws {
        let rels = PersonRelations(["p-me": .kind(.me), "p-partner": .kind(.partner)])
        let b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)

        XCTAssertEqual(b.resolve(recognizedPersonIDs: ["p-partner"], relations: rels, enabled: false), .empty)

        for ids in [Set(["p-partner"]), Set(["p-me", "p-partner"])] {
            let r = b.resolve(recognizedPersonIDs: ids, relations: rels)
            XCTAssertEqual(r.targets, [.partner])
            XCTAssertEqual(r.deliveryMode, .partnerAutoSendEligible)
            XCTAssertFalse(r.degradedFromAutoSend)
        }
    }

    func testGroupPhotoWithPartnerAndNonPartnerDegradesAndChipRemovalRestores() throws {
        let rels = PersonRelations(["p-partner": .kind(.partner), "p-friend": .kind(.friend), "p-coworker": .kind(.colleague)])
        var b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        b = try b.setting(.circle("c-f"), autoSend: true, for: "p-friend", relation: .kind(.friend), updatedAt: t0)

        let group = b.resolve(recognizedPersonIDs: ["p-partner", "p-friend"], relations: rels)
        XCTAssertEqual(group.targets, [.partner, .circle("c-f")])
        XCTAssertEqual(group.deliveryMode, .preselectConfirm)
        XCTAssertTrue(group.degradedFromAutoSend)

        let restored = group.afterRemoving(target: .circle("c-f"))
        XCTAssertEqual(restored.targets, [.partner])
        XCTAssertEqual(restored.deliveryMode, .partnerAutoSendEligible)
        XCTAssertFalse(restored.degradedFromAutoSend)

        let unboundGroup = b.resolve(recognizedPersonIDs: ["p-partner", "p-coworker"], relations: rels)
        XCTAssertEqual(unboundGroup.targets, [.partner])
        XCTAssertEqual(unboundGroup.deliveryMode, .preselectConfirm)
        XCTAssertTrue(unboundGroup.degradedFromAutoSend)
    }

    func testManualRecipientSelectionIsNeverOverwritten() throws {
        let rels = PersonRelations(["p-partner": .kind(.partner)])
        let b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        let match = b.resolve(recognizedPersonIDs: ["p-partner"], relations: rels)

        var state = RecipientAutoSelectionState(defaultTargets: [.partner])
        state.setManualTargets([.circle("c-manual")])
        XCTAssertFalse(state.applyAutomaticResolution(match))
        XCTAssertEqual(state.activeTargets, [.circle("c-manual")])
        XCTAssertNil(state.resolution)
    }

    func testStrictQualityYawDistanceAndMarginThresholds() throws {
        XCTAssertEqual(PersonBindingMatchThresholds.strict, PersonBindingMatchThresholds(
            minimumQuality: 0.55, maximumYawRadians: 1.05, maximumCosineDistance: 0.50, minimumSecondBestMargin: 0.08
        ))
        XCTAssertTrue(BoundPersonMatcherRules.isEligibleFace(quality: 0.55, yaw: 1.05))
        XCTAssertTrue(BoundPersonMatcherRules.isEligibleFace(quality: 0.80, yaw: nil))
        XCTAssertFalse(BoundPersonMatcherRules.isEligibleFace(quality: 0.549, yaw: 0.0))
        XCTAssertFalse(BoundPersonMatcherRules.isEligibleFace(quality: 0.80, yaw: -1.06))

        let pA = try XCTUnwrap(BoundPersonMatcherRules.buildPrototype(personID: "p-a", embeddings: [unitVector(0.0)], source: .confirmedPhotos))
        let pB = try XCTUnwrap(BoundPersonMatcherRules.buildPrototype(personID: "p-b", embeddings: [unitVector(.pi / 2)], source: .confirmedPhotos))

        // Distance boundary 0.50: cos(theta) = 0.51 -> d=0.49 passes; cos(theta) = 0.49 -> d=0.51 fails
        XCTAssertEqual(BoundPersonMatcherRules.matchFace(.init(quality: 0.7, yaw: 0.1, embedding: unitVector(acos(0.51))), against: [pA])?.personID, "p-a")
        XCTAssertNil(BoundPersonMatcherRules.matchFace(.init(quality: 0.7, yaw: 0.1, embedding: unitVector(acos(0.49))), against: [pA]))

        // Second-best margin boundary 0.08: theta=0.735 -> margin 0.071 fails; theta=0.65 -> margin 0.191 passes
        XCTAssertNil(BoundPersonMatcherRules.matchFace(.init(quality: 0.9, yaw: 0.0, embedding: unitVector(.pi / 4)), against: [pA, pB]))
        XCTAssertNil(BoundPersonMatcherRules.matchFace(.init(quality: 0.9, yaw: 0.0, embedding: unitVector(0.735)), against: [pA, pB]))
        let hit = try XCTUnwrap(BoundPersonMatcherRules.matchFace(.init(quality: 0.9, yaw: 0.0, embedding: unitVector(0.65)), against: [pA, pB]))
        XCTAssertEqual(hit.personID, "p-a")
        XCTAssertGreaterThanOrEqual(hit.secondBestMargin ?? 0, 0.08)
    }

    func testBuildPrototypeAndCodableRoundTrip() throws {
        let proto = try XCTUnwrap(BoundPersonMatcherRules.buildPrototype(
            personID: "p-1",
            embeddings: [unitVector(-0.05), unitVector(0.0), unitVector(0.05)],
            source: .confirmedPhotos
        ))
        XCTAssertEqual(proto.sampleCount, 3)
        XCTAssertEqual(proto.centroid.count, 128)
        XCTAssertEqual(sqrt(proto.centroid.reduce(0.0) { $0 + Double($1) * Double($1) }), 1.0, accuracy: 1e-5)
        XCTAssertNil(BoundPersonMatcherRules.buildPrototype(personID: "p-bad", embeddings: [[1, 0]], source: .avatarFallback))

        let list = [
            PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: true, updatedAt: t0),
            PersonRecipientBinding(personID: "p-2", target: .circle("c-f"), autoSend: false, updatedAt: t0),
        ]
        let decoded = try JSONDecoder().decode([PersonRecipientBinding].self, from: JSONEncoder().encode(list))
        XCTAssertEqual(decoded, list)
    }

    private func unitVector(_ angle: Double, dimension: Int = 128) -> [Float] {
        var v = Array(repeating: Float(0), count: dimension)
        v[0] = Float(cos(angle))
        v[1] = Float(sin(angle))
        return v
    }
}
