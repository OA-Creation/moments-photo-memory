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

    func testRemovingAutomaticTargetBlocksLaterAsyncResolution() throws {
        let rels = PersonRelations(["p-partner": .kind(.partner), "p-friend": .kind(.friend)])
        var b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        b = try b.setting(.circle("c-f"), for: "p-friend", relation: .kind(.friend), updatedAt: t0)
        let group = b.resolve(recognizedPersonIDs: ["p-partner", "p-friend"], relations: rels)

        var state = RecipientAutoSelectionState(defaultTargets: [.partner])
        XCTAssertTrue(state.applyAutomaticResolution(group))

        // Removing a target not present is a no-op and does not lock manual selection.
        state.removeAutomaticTarget(.circle("c-missing"))
        XCTAssertFalse(state.hasManualSelection)
        XCTAssertEqual(state.activeTargets, [.partner, .circle("c-f")])

        // Removing a pre-selected chip locks out later async matches, while still allowing further chip removal.
        state.removeAutomaticTarget(.circle("c-f"))
        XCTAssertTrue(state.hasManualSelection)
        XCTAssertEqual(state.activeTargets, [.partner])
        XCTAssertEqual(state.resolution?.deliveryMode, .partnerAutoSendEligible)
        XCTAssertFalse(state.applyAutomaticResolution(group))
        XCTAssertEqual(state.activeTargets, [.partner])

        state.removeAutomaticTarget(.partner)
        XCTAssertEqual(state.activeTargets, [])
        XCTAssertNil(state.resolution)
        XCTAssertFalse(state.applyAutomaticResolution(group))
        XCTAssertEqual(state.activeTargets, [])
    }

    func testAfterRemovingKeepsDegradedWithNonPartnerOnPartnerAndIgnoresMissingTarget() throws {
        let rels = PersonRelations([
            "p-partner": .kind(.partner),
            "p-mom": .kind(.mother),
            "p-friend": .kind(.friend),
            "p-coworker": .kind(.colleague),
        ])
        var b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        b = try b.setting(.partner, autoSend: false, for: "p-mom", relation: .kind(.mother), updatedAt: t0)
        b = try b.setting(.circle("c-f"), for: "p-friend", relation: .kind(.friend), updatedAt: t0)

        let withMomAndFriend = b.resolve(recognizedPersonIDs: ["p-partner", "p-mom", "p-friend"], relations: rels)
        XCTAssertTrue(withMomAndFriend.hasNonPartnerBoundToPartner)
        let afterFriendRemoved = withMomAndFriend.afterRemoving(target: .circle("c-f"))
        XCTAssertEqual(afterFriendRemoved.targets, [.partner])
        XCTAssertEqual(afterFriendRemoved.deliveryMode, .preselectConfirm)
        XCTAssertTrue(afterFriendRemoved.degradedFromAutoSend)

        let withMomOnly = b.resolve(recognizedPersonIDs: ["p-partner", "p-mom"], relations: rels)
        XCTAssertEqual(withMomOnly.deliveryMode, .preselectConfirm)
        XCTAssertEqual(withMomOnly.afterRemoving(target: .circle("c-absent")), withMomOnly)
        XCTAssertEqual(PersonBindingResolution.empty.afterRemoving(target: .partner), .empty)

        let withFriendAndUnbound = b.resolve(recognizedPersonIDs: ["p-partner", "p-friend", "p-coworker"], relations: rels)
        let stillUnbound = withFriendAndUnbound.afterRemoving(target: .circle("c-f"))
        XCTAssertEqual(stillUnbound.targets, [.partner])
        XCTAssertEqual(stillUnbound.deliveryMode, .preselectConfirm)
        XCTAssertTrue(stillUnbound.degradedFromAutoSend)
    }

    func testMergingRemovingPersonAndRemovingCircleCleanUpBindings() throws {
        let rels = PersonRelations([
            "p-me": .kind(.me),
            "p-partner": .kind(.partner),
            "p-friend": .kind(.friend),
            "p-other": .kind(.colleague),
            "p-keep": .kind(.bestFriend),
        ])
        var b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: rels.relation(of: "p-partner"), updatedAt: t0)
        b = try b.setting(.circle("c-1"), for: "p-friend", relation: rels.relation(of: "p-friend"), updatedAt: t0)
        b = try b.setting(.circle("c-1"), for: "p-other", relation: rels.relation(of: "p-other"), updatedAt: t0)
        b = try b.setting(.circle("c-2"), for: "p-keep", relation: rels.relation(of: "p-keep"), updatedAt: t0)

        // Merge partner (autoSend: true) into unbound non-partner clamps autoSend to false.
        let movedToNonPartner = b.merging(sourceID: "p-partner", into: "p-new-friend", relations: PersonRelations(["p-new-friend": .kind(.friend)]))
        XCTAssertNil(movedToNonPartner.binding(for: "p-partner"))
        XCTAssertEqual(movedToNonPartner.binding(for: "p-new-friend")?.target, .partner)
        XCTAssertEqual(movedToNonPartner.binding(for: "p-new-friend")?.autoSend, false)

        // Merge bound person into `.me` drops the binding.
        let movedToMe = b.merging(sourceID: "p-friend", into: "p-me", relations: rels)
        XCTAssertNil(movedToMe.binding(for: "p-friend"))
        XCTAssertNil(movedToMe.binding(for: "p-me"))

        // Merge when both have bindings keeps target's binding and drops source.
        let bothBound = b.merging(sourceID: "p-friend", into: "p-keep", relations: rels)
        XCTAssertNil(bothBound.binding(for: "p-friend"))
        XCTAssertEqual(bothBound.binding(for: "p-keep")?.target, .circle("c-2"))

        // Self-merge reconciles safely.
        let selfMerged = b.merging(sourceID: "p-partner", into: "p-partner", relations: PersonRelations(["p-partner": .kind(.friend)]))
        XCTAssertEqual(selfMerged.binding(for: "p-partner")?.autoSend, false)

        // Removing a single person leaves all others intact.
        let removedOne = b.removing(personID: "p-friend")
        XCTAssertNil(removedOne.binding(for: "p-friend"))
        XCTAssertNotNil(removedOne.binding(for: "p-other"))

        // Removing a circle drops every binding targeting that circle only.
        let removedCircle = b.removingCircle("c-1")
        XCTAssertNil(removedCircle.binding(for: "p-friend"))
        XCTAssertNil(removedCircle.binding(for: "p-other"))
        XCTAssertEqual(removedCircle.binding(for: "p-partner")?.target, .partner)
        XCTAssertEqual(removedCircle.binding(for: "p-keep")?.target, .circle("c-2"))
    }

    func testInitListDeduplicatesByUpdatedAtAndTrimsIDs() {
        let older = PersonRecipientBinding(personID: " p-1 ", target: .circle("c-old"), autoSend: false, updatedAt: t0)
        let newer = PersonRecipientBinding(personID: "p-1", target: .circle("c-new"), autoSend: false, updatedAt: t0.addingTimeInterval(60))
        let blank = PersonRecipientBinding(personID: "   ", target: .partner, autoSend: false, updatedAt: t0.addingTimeInterval(120))

        let forward = PersonRecipientBindings(list: [older, newer, blank])
        let reverse = PersonRecipientBindings(list: [newer, older, blank])
        XCTAssertEqual(forward.boundPersonIDs, ["p-1"])
        XCTAssertEqual(forward.binding(for: "p-1")?.target, .circle("c-new"))
        XCTAssertEqual(reverse.binding(for: "p-1")?.target, .circle("c-new"))
    }

    func testTargetCodableRejectsUnknownKindAndEmptyOrMissingCircleID() throws {
        let decoder = JSONDecoder()
        let invalidPayloads = [
            #"{"kind":"unknown"}"#,
            #"{"kind":"circle","circleID":""}"#,
            #"{"kind":"circle","circleID":"   \n "}"#,
            #"{"kind":"circle"}"#,
        ]
        for json in invalidPayloads {
            XCTAssertThrowsError(try decoder.decode(PersonRecipientTarget.self, from: Data(json.utf8)), "Expected failure for \(json)") { error in
                XCTAssertTrue(error is DecodingError)
            }
        }
        let trimmed = try decoder.decode(PersonRecipientTarget.self, from: Data(#"{"kind":"circle","circleID":" c-trim "}"#.utf8))
        XCTAssertEqual(trimmed, .circle("c-trim"))
    }

    // MARK: - Cross-device sync codec, three-way merge & ignoresKey (S2-6)

    func testSyncedJSONCodecIsDeterministicStrictAndStripsNonConfigFields() throws {
        let injected = """
        [
          {
            "personID": "p-b",
            "target": {"kind": "circle", "circleID": "c-2"},
            "autoSend": false,
            "updatedAt": "2026-12-16T09:00:10Z",
            "embedding": [0.1, 0.2, 0.3],
            "centroid": [0.4, 0.5],
            "prototype": "secret",
            "sfaceOutput": "raw-bytes",
            "cropData": "base64crop"
          },
          {
            "personID": "p-a",
            "target": {"kind": "partner"},
            "autoSend": true,
            "updatedAt": "2026-12-16T09:00:00Z"
          }
        ]
        """
        let decoded = try XCTUnwrap(PersonRecipientBindings.decodeStrictJSON(injected))
        XCTAssertEqual(decoded.boundPersonIDs, ["p-a", "p-b"])
        let encoded = try XCTUnwrap(decoded.encodeJSONString())
        for forbidden in ["embedding", "centroid", "prototype", "sfaceOutput", "cropData"] {
            XCTAssertFalse(encoded.contains(forbidden), "Wire JSON must strip forbidden field \(forbidden)")
        }
        // Sorted deterministically by personID (`p-a` before `p-b`).
        let idxA = try XCTUnwrap(encoded.range(of: "p-a")?.lowerBound)
        let idxB = try XCTUnwrap(encoded.range(of: "p-b")?.lowerBound)
        XCTAssertTrue(idxA < idxB)

        // Strict decoder rejects malformed JSON but accepts empty array.
        XCTAssertNil(PersonRecipientBindings.decodeStrictJSON("{not-an-array"))
        XCTAssertEqual(PersonRecipientBindings.decodeStrictJSON("[]"), PersonRecipientBindings())
    }

    func testSyncMergerThreeWayMergeForPersonRecipientBindings() throws {
        func makeRecord(_ bindings: PersonRecipientBindings, stamp: Date) -> SyncRecord {
            var r = SyncRecord(type: .peopleGroup, id: PersonRecipientBindings.syncedRecordID)
            r["name"] = .string(PersonRecipientBindings.decisionKey)
            r["memberPersonIDs"] = .string(bindings.encodeJSONString() ?? "[]")
            r["sortOrder"] = .int(-1)
            r["ownerAccountID"] = .string(SyncAccountMap.localAlias)
            r["updatedAt"] = .date(stamp)
            return r
        }

        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let t2 = t1.addingTimeInterval(20)
        let t3 = t1.addingTimeInterval(40)

        let baseBindings = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: false, updatedAt: t1),
            "p-2": PersonRecipientBinding(personID: "p-2", target: .circle("c-old"), autoSend: false, updatedAt: t1)
        ])
        let baseRec = makeRecord(baseBindings, stamp: t1)

        // 1. Same person edited on both sides: later updatedAt wins, symmetric both ways.
        let localSame = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: true, updatedAt: t2),
            "p-2": PersonRecipientBinding(personID: "p-2", target: .circle("c-old"), autoSend: false, updatedAt: t1)
        ])
        let serverSame = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .circle("c-new"), autoSend: false, updatedAt: t3),
            "p-2": PersonRecipientBinding(personID: "p-2", target: .circle("c-old"), autoSend: false, updatedAt: t1)
        ])
        let mergedAB = SyncMerger.merge(base: baseRec, local: makeRecord(localSame, stamp: t2), server: makeRecord(serverSame, stamp: t3))
        let mergedBA = SyncMerger.merge(base: baseRec, local: makeRecord(serverSame, stamp: t3), server: makeRecord(localSame, stamp: t2))
        XCTAssertEqual(mergedAB.merged.fields["memberPersonIDs"], mergedBA.merged.fields["memberPersonIDs"])
        let sameResult = PersonRecipientBindings.decodeJSON(mergedAB.merged.fields["memberPersonIDs"]?.stringValue)
        XCTAssertEqual(sameResult.binding(for: "p-1")?.target, .circle("c-new"))
        XCTAssertEqual(sameResult.binding(for: "p-1")?.autoSend, false)
        XCTAssertFalse(mergedAB.needsUpload)

        // 2. Disjoint edits on different people both survive.
        let localDisjoint = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: true, updatedAt: t2),
            "p-2": PersonRecipientBinding(personID: "p-2", target: .circle("c-old"), autoSend: false, updatedAt: t1)
        ])
        let serverDisjoint = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: false, updatedAt: t1),
            "p-2": PersonRecipientBinding(personID: "p-2", target: .circle("c-updated"), autoSend: false, updatedAt: t3)
        ])
        let mergedDisjoint = SyncMerger.merge(base: baseRec, local: makeRecord(localDisjoint, stamp: t2), server: makeRecord(serverDisjoint, stamp: t3))
        let disjointResult = PersonRecipientBindings.decodeJSON(mergedDisjoint.merged.fields["memberPersonIDs"]?.stringValue)
        XCTAssertEqual(disjointResult.binding(for: "p-1")?.autoSend, true)
        XCTAssertEqual(disjointResult.binding(for: "p-2")?.target, .circle("c-updated"))
        XCTAssertTrue(mergedDisjoint.needsUpload)

        // 3. Delete propagation: local deletes p-1 while server edits p-2 -> p-1 stays deleted, p-2 updated.
        let localDeletedP1 = PersonRecipientBindings([
            "p-2": PersonRecipientBinding(personID: "p-2", target: .circle("c-old"), autoSend: false, updatedAt: t1)
        ])
        let mergedDel = SyncMerger.merge(base: baseRec, local: makeRecord(localDeletedP1, stamp: t2), server: makeRecord(serverDisjoint, stamp: t3))
        let delResult = PersonRecipientBindings.decodeJSON(mergedDel.merged.fields["memberPersonIDs"]?.stringValue)
        XCTAssertNil(delResult.binding(for: "p-1"))
        XCTAssertEqual(delResult.binding(for: "p-2")?.target, .circle("c-updated"))

        // 4. Delete vs edit on same person: later wins (delete at t3 beats edit at t2; edit at t3 beats delete at t2).
        let delLater = PersonRecipientBindings.mergeSyncedJSON(
            baseJSON: baseBindings.encodeJSONString(),
            localJSON: localDeletedP1.encodeJSONString(),
            serverJSON: localSame.encodeJSONString(),
            localStamp: t3,
            serverStamp: t2
        )
        XCTAssertNil(PersonRecipientBindings.decodeJSON(delLater).binding(for: "p-1"))

        let editLater = PersonRecipientBindings.mergeSyncedJSON(
            baseJSON: baseBindings.encodeJSONString(),
            localJSON: localDeletedP1.encodeJSONString(),
            serverJSON: serverSame.encodeJSONString(),
            localStamp: t2,
            serverStamp: t3
        )
        XCTAssertEqual(PersonRecipientBindings.decodeJSON(editLater).binding(for: "p-1")?.target, .circle("c-new"))

        // 5. Exact tie on delete vs edit favors delete symmetrically.
        let tieA = PersonRecipientBindings.mergeSyncedJSON(
            baseJSON: baseBindings.encodeJSONString(),
            localJSON: localDeletedP1.encodeJSONString(),
            serverJSON: localSame.encodeJSONString(),
            localStamp: t2,
            serverStamp: t2
        )
        let tieB = PersonRecipientBindings.mergeSyncedJSON(
            baseJSON: baseBindings.encodeJSONString(),
            localJSON: localSame.encodeJSONString(),
            serverJSON: localDeletedP1.encodeJSONString(),
            localStamp: t2,
            serverStamp: t2
        )
        XCTAssertEqual(tieA, tieB)
        XCTAssertNil(PersonRecipientBindings.decodeJSON(tieA).binding(for: "p-1"))

        // 6. Concurrent deletion of both remaining bindings merges to "[]" (empty).
        let serverDeletedP2 = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: false, updatedAt: t1)
        ])
        let mergedBothDeleted = SyncMerger.merge(
            base: baseRec,
            local: makeRecord(localDeletedP1, stamp: t2),
            server: makeRecord(serverDeletedP2, stamp: t3)
        )
        XCTAssertEqual(mergedBothDeleted.merged.fields["memberPersonIDs"]?.stringValue, "[]")
        XCTAssertTrue(PersonRecipientBindings.decodeJSON(mergedBothDeleted.merged.fields["memberPersonIDs"]?.stringValue).isEmpty)
    }

    func testMergeSyncedJSONPreservesValidSideWhenServerLocalOrBaseIsCorrupted() throws {
        func makeRecord(_ rawJSON: String, stamp: Date) -> SyncRecord {
            var r = SyncRecord(type: .peopleGroup, id: PersonRecipientBindings.syncedRecordID)
            r["name"] = .string(PersonRecipientBindings.decisionKey)
            r["memberPersonIDs"] = .string(rawJSON)
            r["sortOrder"] = .int(-1)
            r["ownerAccountID"] = .string(SyncAccountMap.localAlias)
            r["updatedAt"] = .date(stamp)
            return r
        }

        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let t2 = t1.addingTimeInterval(20)
        let t3 = t1.addingTimeInterval(40)

        let baseBindings = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: true, updatedAt: t1),
            "p-2": PersonRecipientBinding(personID: "p-2", target: .circle("c-old"), autoSend: false, updatedAt: t1)
        ])
        let localBindings = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: true, updatedAt: t1),
            "p-2": PersonRecipientBinding(personID: "p-2", target: .circle("c-local"), autoSend: false, updatedAt: t2)
        ])
        let serverBindings = PersonRecipientBindings([
            "p-3": PersonRecipientBinding(personID: "p-3", target: .circle("c-server"), autoSend: false, updatedAt: t3)
        ])
        let baseJSON = try XCTUnwrap(baseBindings.encodeJSONString())
        let localJSON = try XCTUnwrap(localBindings.encodeJSONString())
        let serverJSON = try XCTUnwrap(serverBindings.encodeJSONString())
        let corrupted = "{corrupted-not-an-array"

        // 1. Corrupted serverJSON during SyncMerger conflict must keep local intact and mark needsUpload.
        let serverCorruptMerge = SyncMerger.merge(
            base: makeRecord(baseJSON, stamp: t1),
            local: makeRecord(localJSON, stamp: t2),
            server: makeRecord(corrupted, stamp: t3)
        )
        XCTAssertEqual(
            PersonRecipientBindings.decodeJSON(serverCorruptMerge.merged.fields["memberPersonIDs"]?.stringValue),
            localBindings
        )
        XCTAssertTrue(serverCorruptMerge.needsUpload, "Healthy local bindings should upload to heal corrupted server")

        // 2. Corrupted localJSON with valid serverJSON keeps server intact.
        let localCorrupt = PersonRecipientBindings.mergeSyncedJSON(
            baseJSON: baseJSON,
            localJSON: corrupted,
            serverJSON: serverJSON,
            localStamp: t2,
            serverStamp: t3
        )
        XCTAssertEqual(PersonRecipientBindings.decodeJSON(localCorrupt), serverBindings)

        // 3. Both localJSON and serverJSON corrupted falls back to valid baseJSON; all corrupted returns "[]".
        let bothCorruptWithBase = PersonRecipientBindings.mergeSyncedJSON(
            baseJSON: baseJSON,
            localJSON: corrupted,
            serverJSON: corrupted,
            localStamp: t2,
            serverStamp: t3
        )
        XCTAssertEqual(PersonRecipientBindings.decodeJSON(bothCorruptWithBase), baseBindings)
        let allCorrupt = PersonRecipientBindings.mergeSyncedJSON(
            baseJSON: corrupted,
            localJSON: corrupted,
            serverJSON: corrupted,
            localStamp: t2,
            serverStamp: t3
        )
        XCTAssertEqual(allCorrupt, "[]")

        // 4. Corrupted baseJSON degrades to two-way merge preserving disjoint valid bindings on both sides.
        let baseCorrupt = PersonRecipientBindings.mergeSyncedJSON(
            baseJSON: corrupted,
            localJSON: localJSON,
            serverJSON: serverJSON,
            localStamp: t2,
            serverStamp: t3
        )
        let baseCorruptDecoded = PersonRecipientBindings.decodeJSON(baseCorrupt)
        XCTAssertEqual(baseCorruptDecoded.boundPersonIDs, ["p-1", "p-2", "p-3"])
        XCTAssertEqual(baseCorruptDecoded.binding(for: "p-2")?.target, .circle("c-local"))
        XCTAssertEqual(baseCorruptDecoded.binding(for: "p-3")?.target, .circle("c-server"))
    }

    func testSyncCoordinatorIgnoresKeyBlocksFetchDeleteReconcileAndSend() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-ignores-key-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = try SyncStateStore(folder: dir)
        let store = InMemorySyncLocalStore()
        let accounts = SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_partner")
        let coord = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: store)
        coord.zoneIsComplete = true

        let bindingKey = SyncRecordKey(.peopleGroup, PersonRecipientBindings.syncedRecordID)
        var flagEnabled = false
        coord.ignoresKey = { key in key == bindingKey && !flagEnabled }

        var bindingRec = SyncRecord(type: .peopleGroup, id: PersonRecipientBindings.syncedRecordID)
        bindingRec["name"] = .string(PersonRecipientBindings.decisionKey)
        bindingRec["memberPersonIDs"] = .string("[]")
        bindingRec["sortOrder"] = .int(-1)
        bindingRec["ownerAccountID"] = .string("_me")
        bindingRec["updatedAt"] = .date(t0)

        // Flag off: fetched record is ignored completely (not stored in base or local).
        XCTAssertNil(coord.fetched(bindingRec, recordName: "ok-bindings", systemFields: nil))
        XCTAssertNil(state.base(for: bindingKey))
        XCTAssertNil(store.record(for: bindingKey))

        // Turn flag on -> fetched record lands in base and local.
        flagEnabled = true
        _ = coord.fetched(bindingRec, recordName: "ok-bindings", systemFields: nil)
        XCTAssertNotNil(state.base(for: bindingKey))
        XCTAssertNotNil(store.record(for: bindingKey))

        // Turn flag back off and remove from local view -> reconcile/updateSharedKeys must NOT queue CloudKit delete!
        flagEnabled = false
        store.remove(bindingKey)
        coord.updateSharedKeys([])
        coord.reconcile(localRecords: [])
        XCTAssertEqual(coord.pending.count, 0)
        XCTAssertTrue(coord.outgoingBatch().isEmpty)

        // Fetched deletion while flag is off is also ignored (base stays intact for when flag re-enables).
        coord.fetchedDeletion(type: .peopleGroup, recordName: "ok-bindings")
        XCTAssertNotNil(state.base(for: bindingKey))
    }

    func testSyncCoordinatorIgnoresKeyOnOffOnClearsPendingSaveAndDeleteWithoutTouchingServer() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-ignores-toggle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = try SyncStateStore(folder: dir)
        let store = InMemorySyncLocalStore()
        let accounts = SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_partner")
        let coord = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: store)
        coord.zoneIsComplete = true

        let bindingKey = SyncRecordKey(.peopleGroup, PersonRecipientBindings.syncedRecordID)
        var flagEnabled = true
        coord.ignoresKey = { key in key == bindingKey && !flagEnabled }

        let initialBindings = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .partner, autoSend: true, updatedAt: t0)
        ])
        var serverRec = SyncRecord(type: .peopleGroup, id: PersonRecipientBindings.syncedRecordID)
        serverRec["name"] = .string(PersonRecipientBindings.decisionKey)
        serverRec["memberPersonIDs"] = .string(initialBindings.encodeJSONString() ?? "[]")
        serverRec["sortOrder"] = .int(-1)
        serverRec["ownerAccountID"] = .string("_me")
        serverRec["updatedAt"] = .date(t0)

        // 1. Flag ON: server record synced into base and local, then user deletes locally -> pending `.delete`.
        _ = coord.fetched(serverRec, recordName: "ok-bindings", systemFields: nil)
        store.remove(bindingKey)
        coord.localRecordDeleted(bindingKey)
        XCTAssertEqual(coord.pending.pending(bindingKey)?.operation, .delete)

        // 2. Toggle flag OFF BEFORE sending: `outgoingBatch` must NOT emit `.delete` and must clear `pending`!
        flagEnabled = false
        let batchAfterDeleteOff = coord.outgoingBatch()
        XCTAssertTrue(batchAfterDeleteOff.isEmpty, "Stale queued delete must never go to server when flag flips off")
        XCTAssertEqual(coord.pending.count, 0, "Pending queue must not stay wedged when flag flips off")
        XCTAssertNotNil(state.base(for: bindingKey), "Base entry stays intact so re-enabling flag reconciles cleanly")

        // 3. Flag ON again: edit binding -> pending `.save`, then toggle OFF -> cleared without wedging queue!
        flagEnabled = true
        let editedBindings = PersonRecipientBindings([
            "p-1": PersonRecipientBinding(personID: "p-1", target: .circle("c-new"), autoSend: false, updatedAt: t0.addingTimeInterval(30))
        ])
        var editedRec = serverRec
        editedRec["memberPersonIDs"] = .string(editedBindings.encodeJSONString() ?? "[]")
        editedRec["updatedAt"] = .date(t0.addingTimeInterval(30))
        store.apply(editedRec)
        coord.localRecordChanged(bindingKey)
        XCTAssertEqual(coord.pending.pending(bindingKey)?.operation, .save)

        flagEnabled = false
        XCTAssertTrue(coord.outgoingBatch().isEmpty)
        XCTAssertEqual(coord.pending.count, 0, "Stale queued save must be discarded, never wedged")

        // 4. In-flight save callbacks (`saveConflicted` / `saveFailedBecauseRecordIsGone`) while flag is OFF
        //    must only drop pending without mutating local store or state.base.
        let fakeChange = SyncPendingChange(key: bindingKey, operation: .save, sequence: 99)
        XCTAssertNil(coord.saveConflicted(fakeChange, serverRecord: serverRec, recordName: "ok-bindings", systemFields: nil))
        XCTAssertEqual(store.record(for: bindingKey)?.fields["memberPersonIDs"], editedRec.fields["memberPersonIDs"])
        coord.saveFailedBecauseRecordIsGone(fakeChange)
        XCTAssertNotNil(state.base(for: bindingKey))
        XCTAssertEqual(store.record(for: bindingKey)?.fields["memberPersonIDs"], editedRec.fields["memberPersonIDs"])

        // 5. Toggle flag back ON: reconcile cleanly re-queues the local edit!
        flagEnabled = true
        coord.updateSharedKeys([bindingKey])
        coord.reconcile(localRecords: [editedRec])
        XCTAssertEqual(coord.pending.pending(bindingKey)?.operation, .save)
        let batchBackOn = coord.outgoingBatch()
        XCTAssertEqual(batchBackOn.count, 1)
    }

    func testSyncCoordinatorIgnoresKeyDuringRestoreCatchUpAndIncompleteOwnZone() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-ignores-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = try SyncStateStore(folder: dir)
        let store = InMemorySyncLocalStore()
        let accounts = SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_partner")
        let coord = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: store)
        coord.zoneIsComplete = true

        let bindingKey = SyncRecordKey(.peopleGroup, PersonRecipientBindings.syncedRecordID)
        var flagEnabled = true
        coord.ignoresKey = { key in key == bindingKey && !flagEnabled }

        var serverRec = SyncRecord(type: .peopleGroup, id: PersonRecipientBindings.syncedRecordID)
        serverRec["name"] = .string(PersonRecipientBindings.decisionKey)
        serverRec["memberPersonIDs"] = .string("[]")
        serverRec["sortOrder"] = .int(-1)
        serverRec["ownerAccountID"] = .string("_me")
        serverRec["updatedAt"] = .date(t0)

        // Seed base while flag is ON, then turn flag OFF.
        _ = coord.fetched(serverRec, recordName: "ok-bindings", systemFields: nil)
        store.remove(bindingKey)
        flagEnabled = false

        // Incomplete own zone with only ignored key in base must NOT set waitedForWholeZone.
        coord.zoneIsComplete = false
        coord.waitedForWholeZone = false
        coord.updateSharedKeys([])
        XCTAssertFalse(coord.waitedForWholeZone)

        // Restore catch-up (`noteDeletedHere` + `finishCatchingUpAfterRestore`) must NOT enqueue delete for ignored key.
        let restoreRoot = dir.appendingPathComponent("restore-root", isDirectory: true)
        let acctFolder = SyncStateStore.accountFolder(root: restoreRoot, accountID: "_me")
        let ownFolder = SyncStateStore.engineFolder(accountFolder: acctFolder, space: .own)
        _ = try SyncStateStore(folder: ownFolder)
        try SyncStateStore.forgetProgressAfterRestore(root: restoreRoot, restoredAt: t0.addingTimeInterval(10))
        let restoredState = try SyncStateStore(folder: ownFolder)
        XCTAssertTrue(restoredState.isCatchingUpAfterRestore)
        let restoredStore = InMemorySyncLocalStore()
        let restoredCoord = SyncCoordinator(accounts: accounts, state: restoredState, database: .privateDatabase, space: .own, local: restoredStore)
        // Seed base while flag is ON during catch-up, then flip flag OFF before reconcile/finishCatchingUpAfterRestore.
        flagEnabled = true
        restoredCoord.ignoresKey = { key in key == bindingKey && !flagEnabled }
        _ = restoredCoord.fetched(serverRec, recordName: "ok-bindings", systemFields: nil)
        restoredStore.remove(bindingKey)
        flagEnabled = false
        restoredCoord.updateSharedKeys([])
        restoredCoord.reconcile(localRecords: [])
        restoredCoord.zoneIsComplete = true
        try restoredCoord.finishCatchingUpAfterRestore(localRecords: [], sharedKeys: [])
        XCTAssertEqual(restoredCoord.pending.count, 0)
        XCTAssertTrue(restoredCoord.outgoingBatch().isEmpty)
        XCTAssertNotNil(restoredState.base(for: bindingKey))
    }

    func testRemovingPartnerClearsPartnerBindingsAndPreservesCircles() throws {
        var b = try PersonRecipientBindings()
            .setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        b = try b.setting(.partner, autoSend: false, for: "p-mom", relation: .kind(.mother), updatedAt: t0)
        b = try b.setting(.circle("c-family"), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)

        let after = b.removingPartner()
        XCTAssertNil(after.binding(for: "p-partner"))
        XCTAssertNil(after.binding(for: "p-mom"))
        XCTAssertEqual(after.binding(for: "p-friend")?.target, .circle("c-family"))
        XCTAssertEqual(after.values.count, 1)
    }

    private func unitVector(_ angle: Double, dimension: Int = 128) -> [Float] {
        var v = Array(repeating: Float(0), count: dimension)
        v[0] = Float(cos(angle))
        v[1] = Float(sin(angle))
        return v
    }
}
