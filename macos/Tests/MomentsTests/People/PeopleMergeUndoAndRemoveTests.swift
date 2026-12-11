import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies B-F6 (merge self-rejection hygiene, full MergePeopleSnapshot Undo
/// round-trip, remove(face:) limbo fix, pose gating & rotated landmark alignment,
/// and excluding recently-deleted/orphan faces from PeopleScanStore.assignmentSnapshot).
@MainActor
final class PeopleMergeUndoAndRemoveTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = "PeopleMergeUndoAndRemoveTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PeopleMergeUndoAndRemoveTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
        super.tearDown()
    }

    private func embeddingData(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * MemoryLayout<Float>.size)
        values.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    // MARK: - B-F6a: Merge clears target self-rejection & full Undo round-trip

    func testMergeClearsTargetSelfRejectionAndUndoRestoresAllState() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let avatars = PersonAvatarFiles(folder: tempDir.appendingPathComponent("Avatars", isDirectory: true))

        let source = Person(id: "person-src", name: "SourceName", createdAt: Date(timeIntervalSince1970: 200))
        let target = Person(id: "person-dst", name: "TargetName", createdAt: Date(timeIntervalSince1970: 100))
        context.insert(source)
        context.insert(target)

        // A face currently on `source` that previously had "Not Target" recorded.
        let migratedFace = FaceObservation(
            id: "face-migrated",
            mediaID: "photo-1",
            rect: (0.1, 0.1, 0.2, 0.2),
            embedding: embeddingData([1, 0, 0, 0]),
            cropData: Data([1, 2, 3]),
            quality: 0.9,
            personID: source.id,
            clusterID: nil,
            confirmed: false,
            rejectedPersonIDs: target.id,
            assignmentSource: "auto"
        )
        let bystanderFace = FaceObservation(
            id: "face-bystander",
            mediaID: "photo-2",
            rect: (0.2, 0.2, 0.2, 0.2),
            embedding: embeddingData([0, 1, 0, 0]),
            cropData: Data([4, 5, 6]),
            quality: 0.85,
            personID: nil,
            clusterID: "cluster-x",
            confirmed: false,
            rejectedPersonIDs: source.id,
            assignmentSource: "auto"
        )
        let targetAnchor = FaceObservation(
            id: "face-anchor",
            mediaID: "photo-3",
            rect: (0.3, 0.3, 0.2, 0.2),
            embedding: embeddingData([0.99, 0.01, 0, 0]),
            cropData: Data([7, 8, 9]),
            quality: 0.95,
            personID: target.id,
            clusterID: nil,
            confirmed: true,
            rejectedPersonIDs: "",
            assignmentSource: "user"
        )
        [migratedFace, bystanderFace, targetAnchor].forEach(context.insert)

        let smartGroup = UserGroup(
            id: "group-1",
            name: "Smart",
            kind: .smart,
            rules: UserGroupRuleSet(rules: [UserGroupRule(field: .person, value: source.id)])
        )
        context.insert(smartGroup)
        try context.save()

        // Pre-merge metadata: keyFace, relation, group membership, questions, declined, avatar, filter.
        PeopleStoreActions.setKeyFace(migratedFace.id, for: source.id, defaults: defaults)
        PeopleRelationStore.set(.kind(.partner), for: source.id, defaults: defaults)
        let pGroup = PeopleGroupStore.create(name: "Close", defaults: defaults)
        PeopleGroupStore.toggle(personID: source.id, in: pGroup.id, defaults: defaults)
        let qKey = PeopleAssignmentPlanner.pairKey(.person(source.id), .cluster("cluster-x"))
        defaults.set([qKey], forKey: PeopleStoreActions.questionsKey)
        defaults.set([qKey], forKey: PeopleStoreActions.declinedPairsKey)
        defaults.set(source.id, forKey: "moments.library.person")
        let avatarBytes = Data([0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9])
        try avatars.write(avatarBytes, personID: source.id)

        // 1. Merge with Undo snapshot.
        let snapshot = try XCTUnwrap(PeopleStoreActions.mergeWithUndoSnapshot(
            sourceID: source.id,
            into: target.id,
            people: [source, target],
            observations: [migratedFace, bystanderFace, targetAnchor],
            context: context,
            defaults: defaults,
            avatars: avatars
        ))
        try context.save()

        // Verify post-merge invariants:
        // - ZERO self-rejection on migrated face
        XCTAssertEqual(migratedFace.personID, target.id)
        XCTAssertFalse(migratedFace.rejectedPersonIDSet.contains(target.id), "Merged face must NOT self-reject target")
        // - Bystander remaps rejection from source to target
        XCTAssertEqual(bystanderFace.rejectedPersonIDSet, [target.id])
        // - Target inherited source's keyFace since target had none; source keyFace cleared
        XCTAssertEqual(PeopleStoreActions.keyFaceID(for: target.id, defaults: defaults), migratedFace.id)
        XCTAssertNil(PeopleStoreActions.keyFaceID(for: source.id, defaults: defaults))
        // - Relation, PeopleGroupStore, questions, declined, avatar, smart group all migrated
        XCTAssertEqual(PeopleRelationStore.relations(defaults).relation(of: target.id), .kind(.partner))
        XCTAssertTrue(PeopleGroupStore.members(of: pGroup.id, defaults: defaults).contains(target.id))
        XCTAssertFalse(PeopleGroupStore.members(of: pGroup.id, defaults: defaults).contains(source.id))
        XCTAssertEqual(smartGroup.rules.rules.first?.value, target.id)
        XCTAssertEqual(defaults.string(forKey: "moments.library.person"), target.id)
        XCTAssertNil(avatars.data(personID: source.id))
        let expectedRemappedKey = PeopleAssignmentPlanner.pairKey(.person(target.id), .cluster("cluster-x"))
        XCTAssertEqual(PeopleStoreActions.storedQuestions(defaults), [expectedRemappedKey])
        XCTAssertTrue(PeopleStoreActions.declinedPairs(defaults).contains(expectedRemappedKey))

        // Verify next planner run keeps `migratedFace` on `target` (never evicted!).
        let plannerFaces: [PeoplePlannerFace] = [
            PeoplePlannerFace(id: targetAnchor.id, embedding: [0.99, 0.01, 0, 0], quality: 0.95, photoID: "photo-3", day: 1, personID: target.id, isUserConfirmed: true, rejectedPersonIDs: []),
            PeoplePlannerFace(id: migratedFace.id, embedding: [1, 0, 0, 0], quality: 0.9, photoID: "photo-1", day: 1, personID: migratedFace.personID, isUserConfirmed: false, rejectedPersonIDs: migratedFace.rejectedPersonIDSet),
        ]
        var params = PeopleGroupingParameters()
        params.minSize = 2
        let plan = try XCTUnwrap(PeopleAssignmentPlanner.plan(plannerFaces, parameters: params))
        XCTAssertEqual(plan.assignments.first { $0.faceID == migratedFace.id }?.personID, target.id)

        // 2. Undo merge and verify 100% state restoration.
        PeopleStoreActions.restore(snapshot, context: context, defaults: defaults, avatars: avatars)
        try context.save()

        let peopleAfterUndo = try context.fetch(FetchDescriptor<Person>())
        let restoredSource = try XCTUnwrap(peopleAfterUndo.first { $0.id == source.id })
        XCTAssertEqual(restoredSource.name, "SourceName")
        XCTAssertEqual(migratedFace.personID, source.id)
        XCTAssertEqual(migratedFace.rejectedPersonIDSet, [target.id])
        XCTAssertEqual(bystanderFace.rejectedPersonIDSet, [source.id])
        XCTAssertEqual(smartGroup.rules.rules.first?.value, source.id)
        XCTAssertEqual(defaults.string(forKey: "moments.library.person"), source.id)
        XCTAssertEqual(PeopleStoreActions.keyFaceID(for: source.id, defaults: defaults), migratedFace.id)
        XCTAssertNil(PeopleStoreActions.keyFaceID(for: target.id, defaults: defaults))
        XCTAssertEqual(PeopleRelationStore.relations(defaults).relation(of: source.id), .kind(.partner))
        XCTAssertNil(PeopleRelationStore.relations(defaults).relation(of: target.id))
        XCTAssertTrue(PeopleGroupStore.members(of: pGroup.id, defaults: defaults).contains(source.id))
        XCTAssertFalse(PeopleGroupStore.members(of: pGroup.id, defaults: defaults).contains(target.id))
        XCTAssertEqual(PeopleStoreActions.storedQuestions(defaults), [qKey])
        XCTAssertEqual(avatars.data(personID: source.id), avatarBytes)
    }

    // MARK: - B-F6b: remove(face:) releases face back to planner (no limbo freeze)

    func testRemoveFaceReleasesBackToPlannerAndFindsTruePerson() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let wrongPerson = Person(id: "p-wrong", name: "Wrong")
        let truePerson = Person(id: "p-true", name: "True")
        context.insert(wrongPerson)
        context.insert(truePerson)

        let misplaced = FaceObservation(
            id: "face-misplaced",
            mediaID: "photo-m",
            rect: (0.1, 0.1, 0.2, 0.2),
            embedding: embeddingData([0.85, 0.52, 0, 0]),
            cropData: Data([1]),
            quality: 0.9,
            personID: wrongPerson.id,
            clusterID: nil,
            confirmed: true,
            assignmentSource: "user"
        )
        context.insert(misplaced)
        try context.save()

        let undoSnapshot = try XCTUnwrap(FaceCorrection.remove(misplaced))
        try context.save()

        // Must be released to auto/pending, NOT frozen as assignmentSource == "user"!
        XCTAssertNil(misplaced.personID)
        XCTAssertFalse(misplaced.confirmed)
        XCTAssertEqual(misplaced.assignmentSource, "auto")
        XCTAssertEqual(misplaced.clusterID, "pending-\(misplaced.id)")
        XCTAssertTrue(misplaced.rejectedPersonIDSet.contains(wrongPerson.id))
        XCTAssertTrue(wrongPerson.hidden, "Removing the last face auto-hides the empty person")

        // Next planner run must reassign the released face to `truePerson`.
        let snapshots: [PeopleFaceSnapshot] = [
            PeopleFaceSnapshot(id: "w-anchor", personID: wrongPerson.id, clusterID: nil, confirmed: true, assignmentSource: "user", rejectedPersonIDs: "", embedding: embeddingData([1, 0, 0, 0]), mediaID: "photo-w"),
            PeopleFaceSnapshot(id: "t-anchor", personID: truePerson.id, clusterID: nil, confirmed: true, assignmentSource: "user", rejectedPersonIDs: "", embedding: embeddingData([0.75, 0.66, 0, 0]), mediaID: "photo-t"),
            PeopleFaceSnapshot(id: misplaced.id, personID: misplaced.personID, clusterID: misplaced.clusterID, confirmed: misplaced.confirmed, assignmentSource: misplaced.assignmentSource, rejectedPersonIDs: misplaced.rejectedPersonIDs, embedding: misplaced.embedding, mediaID: misplaced.mediaID),
        ]
        let assignmentResult = PeopleScanController.makeAssignmentsResult(
            faces: snapshots,
            people: [PeoplePersonSnapshot(id: wrongPerson.id), PeoplePersonSnapshot(id: truePerson.id)],
            shouldStop: { false }
        )
        let reassigned = assignmentResult.assignments.first { $0.id == misplaced.id }
        XCTAssertEqual(reassigned?.personID, truePerson.id, "Removed face must re-enter clustering and match its true person")

        // Undo restores the face and unhides `wrongPerson`.
        FaceCorrection.restore(undoSnapshot, context: context)
        XCTAssertEqual(misplaced.personID, wrongPerson.id)
        XCTAssertEqual(misplaced.assignmentSource, "user")
        XCTAssertFalse(wrongPerson.hidden)
    }

    // MARK: - V2-A3: Yaw Pose Gating & Rotation-Invariant 5-Point Landmarks

    func testPoseAdjustedQualityDemotesAndDiscardsExtremeProfiles() {
        // Frontal face keeps full quality
        XCTAssertEqual(FaceDetector.poseAdjustedQuality(captureQuality: 0.80, yaw: 0.1), 0.80)
        // Moderate profile (~65° = 1.13 rad) is demoted below qGood (0.45) so it cannot anchor clusters
        let demoted = FaceDetector.poseAdjustedQuality(captureQuality: 0.80, yaw: 1.13)
        XCTAssertEqual(demoted, 0.40)
        XCTAssertLessThan(demoted ?? 1.0, PeopleGroupingParameters().qGood)
        // Low-quality moderate profile falls below minimumQuality -> discarded
        XCTAssertNil(FaceDetector.poseAdjustedQuality(captureQuality: 0.36, yaw: -1.15))
        // Extreme profile (> 75° = 1.31 rad) is always discarded
        XCTAssertNil(FaceDetector.poseAdjustedQuality(captureQuality: 0.95, yaw: 1.40))
        XCTAssertNil(FaceDetector.poseAdjustedQuality(captureQuality: 0.95, yaw: -1.50))
    }

    func testLandmarkPointsAreInvariantUnderHeadRollRotations() {
        let box = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        // Upright canonical points in [0, 1]^2 (y-up)
        let uprightLeftEye = [CGPoint(x: 0.32, y: 0.68)]
        let uprightRightEye = [CGPoint(x: 0.68, y: 0.68)]
        let uprightNose = [CGPoint(x: 0.45, y: 0.48), CGPoint(x: 0.55, y: 0.48), CGPoint(x: 0.50, y: 0.42)]
        let uprightCrest = [CGPoint(x: 0.50, y: 0.60), CGPoint(x: 0.50, y: 0.45)]
        let uprightLips = [
            CGPoint(x: 0.35, y: 0.28), // left corner
            CGPoint(x: 0.50, y: 0.31), // top lip
            CGPoint(x: 0.65, y: 0.28), // right corner
            CGPoint(x: 0.50, y: 0.25)  // bottom lip
        ]

        func rotate(_ p: CGPoint, by radians: Double) -> CGPoint {
            let dx = p.x - 0.5
            let dy = p.y - 0.5
            let c = CGFloat(cos(radians))
            let s = CGFloat(sin(radians))
            return CGPoint(x: dx * c - dy * s + 0.5, y: dx * s + dy * c + 0.5)
        }

        for degrees in [0.0, 45.0, 90.0, 180.0] {
            let rad = degrees * .pi / 180.0
            let pts = LandmarkPoints.make(
                boundingBox: box,
                roll: rad,
                leftEye: uprightLeftEye.map { rotate($0, by: rad) },
                rightEye: uprightRightEye.map { rotate($0, by: rad) },
                nose: uprightNose.map { rotate($0, by: rad) },
                noseCrest: uprightCrest.map { rotate($0, by: rad) },
                outerLips: uprightLips.map { rotate($0, by: rad) }
            )
            XCTAssertEqual(pts.count, 5)
            // Expected image-space rotated positions of [leftEye, rightEye, crestTip, mouthLeft, mouthRight]
            let expectedLocal = [
                rotate(uprightLeftEye[0], by: rad),
                rotate(uprightRightEye[0], by: rad),
                rotate(uprightCrest[1], by: rad),
                rotate(uprightLips[0], by: rad),
                rotate(uprightLips[2], by: rad)
            ]
            for (actual, expLocal) in zip(pts, expectedLocal) {
                let expImg = CGPoint(x: box.minX + expLocal.x * box.width, y: box.minY + expLocal.y * box.height)
                XCTAssertEqual(actual.x, expImg.x, accuracy: 1e-4, "roll=\(degrees)° x mismatch")
                XCTAssertEqual(actual.y, expImg.y, accuracy: 1e-4, "roll=\(degrees)° y mismatch")
            }
        }
    }

    // MARK: - V2-A2: assignmentSnapshot excludes recently deleted and orphan faces

    func testAssignmentSnapshotExcludesDeletedAndOrphanFaces() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let liveItem = MediaItem(id: "live-photo")
        let deletedItem = MediaItem(id: "trashed-photo")
        deletedItem.deletedAt = .now
        context.insert(liveItem)
        context.insert(deletedItem)

        let liveFace = FaceObservation(id: "f-live", mediaID: liveItem.id, rect: (0, 0, 1, 1), embedding: embeddingData([1, 0]), cropData: Data([1]), quality: 0.9)
        let deletedFace = FaceObservation(id: "f-deleted", mediaID: deletedItem.id, rect: (0, 0, 1, 1), embedding: embeddingData([1, 0]), cropData: Data([1]), quality: 0.9)
        let orphanFace = FaceObservation(id: "f-orphan", mediaID: "non-existent-media", rect: (0, 0, 1, 1), embedding: embeddingData([1, 0]), cropData: Data([1]), quality: 0.9)
        [liveFace, deletedFace, orphanFace].forEach(context.insert)
        try context.save()

        let store = PeopleScanStore(modelContainer: container)
        let snapshot = try await store.assignmentSnapshot()
        XCTAssertEqual(snapshot.faces.map(\.id), ["f-live"])
    }
}
