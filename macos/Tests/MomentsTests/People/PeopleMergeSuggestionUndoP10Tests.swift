import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies Item 85 Package P10:
/// - `A-07` Option 1: People light merge suggestion bar (`PeopleMergeSuggestion`),
///   lossless `answerSameWithUndoSnapshot` + `restore(_:)` for both person+cluster
///   and cluster+cluster merges, 8-second floating Undo pill duration with true
///   hover-pause countdown (`CorrectionUndoCountdown`), and `⌘Z` (`UndoManager`).
/// - `C-12` Option 1: Unlinked `FilmSettingsSection` hides inline 4-line privacy
///   footer prose and folds it into the `?` help popover while linked keeps it.
@MainActor
final class PeopleMergeSuggestionUndoP10Tests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var container: ModelContainer?

    override func setUp() {
        super.setUp()
        suiteName = "PeopleMergeSuggestionUndoP10Tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        container = nil
        super.tearDown()
    }

    private func makeFace(
        id: String,
        mediaID: String,
        personID: String? = nil,
        clusterID: String? = nil,
        confirmed: Bool = false,
        source: String = "auto",
        rejected: String = "",
        quality: Double = 0.85
    ) -> FaceObservation {
        FaceObservation(
            id: id,
            mediaID: mediaID,
            rect: (0.15, 0.15, 0.25, 0.25),
            embedding: Data(repeating: 0, count: 8 * MemoryLayout<Float>.size),
            cropData: Data([0x01, 0x02, 0x03]),
            quality: quality,
            personID: personID,
            clusterID: clusterID,
            confirmed: confirmed,
            rejectedPersonIDs: rejected,
            assignmentSource: source
        )
    }

    // MARK: - A-07: Lossless answerSameWithUndoSnapshot + restore

    func testAnswerSamePersonClusterUndoRestores100PercentLosslessly() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        let person = Person(id: "p-alice", name: "Synthetic Alice")
        context.insert(person)

        let pFace = makeFace(id: "f-p1", mediaID: "m-p1", personID: person.id, confirmed: true, source: "user", quality: 0.9)
        let cFace1 = makeFace(id: "f-c1", mediaID: "m-c1", clusterID: "cluster-42", rejected: "p-other,\(person.id)", quality: 0.92)
        let cFace2 = makeFace(id: "f-c2", mediaID: "m-c2", clusterID: "cluster-42", quality: 0.80)
        let cFace3 = makeFace(id: "f-c3", mediaID: "m-c3", clusterID: "cluster-42", quality: 0.75)
        let observations = [pFace, cFace1, cFace2, cFace3]
        observations.forEach(context.insert)
        try context.save()

        let pairKey = PeopleAssignmentPlanner.pairKey(.person(person.id), .cluster("cluster-42"))
        PeopleStoreActions.storeQuestions([PeoplePlannerQuestion(first: .person(person.id), second: .cluster("cluster-42"))], defaults: defaults)
        PeopleStoreActions.setKeyFace(cFace1.id, for: PeopleStoreActions.groupKey("cluster-42"), defaults: defaults)
        PeopleRelationStore.set(.kind(.friend), for: person.id, defaults: defaults)

        let snapshot = try XCTUnwrap(PeopleStoreActions.answerSameWithUndoSnapshot(
            pairKey,
            observations: observations,
            context: context,
            defaults: defaults
        ))

        // Post-merge state: cluster faces belong to person, confirmed, self-rejection cleared, key face inherited.
        for face in [cFace1, cFace2, cFace3] {
            XCTAssertEqual(face.personID, person.id)
            XCTAssertNil(face.clusterID)
            XCTAssertTrue(face.confirmed)
            XCTAssertEqual(face.assignmentSource, "user")
            XCTAssertFalse(face.rejectedPersonIDSet.contains(person.id))
        }
        XCTAssertTrue(cFace1.rejectedPersonIDSet.contains("p-other"))
        XCTAssertEqual(PeopleStoreActions.keyFaceID(for: person.id, defaults: defaults), cFace1.id)
        XCTAssertNil(PeopleStoreActions.keyFaceID(for: PeopleStoreActions.groupKey("cluster-42"), defaults: defaults))
        XCTAssertTrue(PeopleStoreActions.storedQuestions(defaults).isEmpty)

        // Undo restore: 100% lossless restoration without creating any spurious Person row.
        PeopleStoreActions.restore(snapshot, context: context, defaults: defaults)
        try context.save()

        let peopleAfter = try context.fetch(FetchDescriptor<Person>())
        XCTAssertEqual(peopleAfter.map(\.id), [person.id], "Undoing a cluster merge must not fabricate a Person row for the cluster")
        for face in [cFace1, cFace2, cFace3] {
            XCTAssertNil(face.personID)
            XCTAssertEqual(face.clusterID, "cluster-42")
            XCTAssertFalse(face.confirmed)
            XCTAssertEqual(face.assignmentSource, "auto")
        }
        XCTAssertEqual(cFace1.rejectedPersonIDSet, Set(["p-other", person.id]))
        XCTAssertNil(PeopleStoreActions.keyFaceID(for: person.id, defaults: defaults))
        XCTAssertEqual(PeopleStoreActions.keyFaceID(for: PeopleStoreActions.groupKey("cluster-42"), defaults: defaults), cFace1.id)
        XCTAssertEqual(PeopleStoreActions.storedQuestions(defaults), [pairKey])
        XCTAssertEqual(PeopleRelationStore.relations(defaults).relation(of: person.id), .kind(.friend))
    }

    func testAnswerSameClusterClusterUndoRestoresFacesKeyFacesAndSameCards() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        let a1 = makeFace(id: "f-a1", mediaID: "m-a1", clusterID: "cluster-a")
        let a2 = makeFace(id: "f-a2", mediaID: "m-a2", clusterID: "cluster-a")
        let a3 = makeFace(id: "f-a3", mediaID: "m-a3", clusterID: "cluster-a")
        let b1 = makeFace(id: "f-b1", mediaID: "m-b1", clusterID: "cluster-b")
        let b2 = makeFace(id: "f-b2", mediaID: "m-b2", clusterID: "cluster-b")
        let b3 = makeFace(id: "f-b3", mediaID: "m-b3", clusterID: "cluster-b")
        let observations = [a1, a2, a3, b1, b2, b3]
        observations.forEach(context.insert)
        try context.save()

        let pairKey = PeopleAssignmentPlanner.pairKey(.cluster("cluster-a"), .cluster("cluster-b"))
        PeopleStoreActions.storeQuestions([PeoplePlannerQuestion(first: .cluster("cluster-a"), second: .cluster("cluster-b"))], defaults: defaults)
        PeopleStoreActions.setKeyFace(b2.id, for: PeopleStoreActions.groupKey("cluster-b"), defaults: defaults)

        let snapshot = try XCTUnwrap(PeopleStoreActions.answerSameWithUndoSnapshot(
            pairKey,
            observations: observations,
            context: context,
            defaults: defaults
        ))

        XCTAssertEqual([b1, b2, b3].map(\.clusterID), ["cluster-a", "cluster-a", "cluster-a"])
        XCTAssertEqual(PeopleStoreActions.sameCardAnswers(defaults).count, 1)
        XCTAssertEqual(PeopleStoreActions.keyFaceID(for: PeopleStoreActions.groupKey("cluster-a"), defaults: defaults), b2.id)
        XCTAssertNil(PeopleStoreActions.keyFaceID(for: PeopleStoreActions.groupKey("cluster-b"), defaults: defaults))

        PeopleStoreActions.restore(snapshot, context: context, defaults: defaults)
        try context.save()

        XCTAssertEqual([b1, b2, b3].map(\.clusterID), ["cluster-b", "cluster-b", "cluster-b"])
        XCTAssertTrue(PeopleStoreActions.sameCardAnswers(defaults).isEmpty)
        XCTAssertNil(PeopleStoreActions.keyFaceID(for: PeopleStoreActions.groupKey("cluster-a"), defaults: defaults))
        XCTAssertEqual(PeopleStoreActions.keyFaceID(for: PeopleStoreActions.groupKey("cluster-b"), defaults: defaults), b2.id)
        XCTAssertEqual(PeopleStoreActions.storedQuestions(defaults), [pairKey])
        XCTAssertTrue(try context.fetch(FetchDescriptor<Person>()).isEmpty)
    }

    // MARK: - A-07: Suggestion Bar Loading, PerformMerge, Floating Undo Bar & ⌘Z

    func testSuggestionLoadAndPerformMergeSupportsCmdZAndIdempotentUndo() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        let person = Person(id: "p-xiaoyu", name: "Synthetic Xiaoyu")
        context.insert(person)
        var faces: [FaceObservation] = []
        for idx in 0..<4 {
            let item = MediaItem(id: "m-\(idx)", captureDate: Date(timeIntervalSince1970: 1_710_000_000 + Double(idx) * 3600))
            context.insert(item)
            if idx == 0 {
                faces.append(makeFace(id: "face-p", mediaID: item.id, personID: person.id, confirmed: true, source: "user", quality: 0.95))
            } else {
                faces.append(makeFace(id: "face-c-\(idx)", mediaID: item.id, clusterID: "cluster-u1", quality: 0.85))
            }
        }
        faces.forEach(context.insert)
        try context.save()

        let pairKey = PeopleAssignmentPlanner.pairKey(.cluster("cluster-u1"), .person(person.id))
        PeopleStoreActions.storeQuestions([PeoplePlannerQuestion(first: .cluster("cluster-u1"), second: .person(person.id))], defaults: defaults)

        let store = LibraryStore()
        store.start(context: context)
        let selection = SelectionModel()
        let undoManager = UndoManager()

        let suggestions = await PeopleMergeSuggestion.load(store: store, people: [person], defaults: defaults)
        XCTAssertEqual(suggestions.count, 1)
        let suggestion = try XCTUnwrap(suggestions.first)
        // Primary side is always the named person regardless of pairKey order.
        XCTAssertEqual(suggestion.primary.name, "Synthetic Xiaoyu")
        XCTAssertEqual(suggestion.primary.plannerSide, .person(person.id))
        XCTAssertEqual(suggestion.secondary.plannerSide, .cluster("cluster-u1"))
        XCTAssertNotNil(suggestion.primary.cover)
        XCTAssertNotNil(suggestion.secondary.cover)
        XCTAssertTrue(suggestion.prompt.contains("Synthetic Xiaoyu"))

        var restoreNotified = 0
        let snapshot = PeopleMergeSuggestion.performMerge(
            suggestion,
            store: store,
            selection: selection,
            context: context,
            defaults: defaults,
            undoManager: undoManager,
            onRestore: { restoreNotified += 1 }
        )
        XCTAssertNotNil(snapshot)

        // Floating Undo pill is active with >= 8s lifetime and registered on UndoManager (⌘Z).
        let correction = try XCTUnwrap(selection.lastCorrection)
        XCTAssertTrue(correction.message.contains("Synthetic Xiaoyu"))
        XCTAssertGreaterThanOrEqual(CorrectionUndoBar.effectiveLifetime(for: correction), .seconds(8))
        XCTAssertTrue(undoManager.canUndo)

        // All 3 cluster faces are now confirmed on `person`.
        XCTAssertEqual(faces.dropFirst().map(\.personID), [person.id, person.id, person.id])

        // Press ⌘Z (UndoManager.undo()) -> restores losslessly & clears floating Undo bar.
        undoManager.undo()
        XCTAssertNil(selection.lastCorrection)
        XCTAssertEqual(restoreNotified, 1)
        XCTAssertEqual(faces.dropFirst().map(\.personID), [nil, nil, nil])
        XCTAssertEqual(faces.dropFirst().map(\.clusterID), ["cluster-u1", "cluster-u1", "cluster-u1"])
        XCTAssertEqual(PeopleStoreActions.storedQuestions(defaults), [pairKey])

        // Calling perform again after ⌘Z is a strict no-op (idempotent).
        correction.perform(in: context)
        XCTAssertEqual(restoreNotified, 1)
    }

    // MARK: - A-07: 8-Second Duration & True Hover-Pause Countdown

    func testCorrectionUndoLifetimeAndHoverPauseCountdown() {
        let standard = CorrectionUndo(message: "Standard", actionName: "Edit") { _ in }
        let merge = CorrectionUndo(
            message: "Merged",
            actionName: "Merge",
            lifetime: CorrectionUndoBar.peopleMergeLifetime
        ) { _ in }

        XCTAssertEqual(CorrectionUndoBar.effectiveLifetime(for: standard), CorrectionUndoBar.lifetime)
        XCTAssertGreaterThanOrEqual(CorrectionUndoBar.effectiveLifetime(for: merge), .seconds(8))

        // Hover pause: ticking 10s while hovered must consume 0s; unhovering resumes the full 8s.
        var countdown = CorrectionUndoCountdown(duration: .seconds(8))
        countdown.advance(by: .seconds(3), isHovering: false)
        XCTAssertEqual(countdown.remaining, .seconds(5))
        XCTAssertFalse(countdown.isExpired)

        for _ in 0..<100 {
            countdown.advance(by: .milliseconds(100), isHovering: true)
        }
        XCTAssertEqual(countdown.remaining, .seconds(5), "Hovering over the Undo pill must freeze remaining time")
        XCTAssertFalse(countdown.isExpired)

        countdown.advance(by: .seconds(4), isHovering: false)
        XCTAssertEqual(countdown.remaining, .seconds(1))
        XCTAssertFalse(countdown.isExpired)

        countdown.advance(by: .seconds(1), isHovering: false)
        XCTAssertEqual(countdown.remaining, .zero)
        XCTAssertTrue(countdown.isExpired)
    }

    // MARK: - C-12: Unlinked FilmSettingsSection Privacy Footer Slimming

    func testFilmSettingsSectionFoldsPrivacyFooterOnlyWhenUnlinked() {
        XCTAssertFalse(
            FilmSettingsSection.showsInlinePrivacyFooter(isLinked: false),
            "Unlinked Chapter Films row must hide the 4-line inline footer and fold it into the `?` popover"
        )
        XCTAssertTrue(
            FilmSettingsSection.showsInlinePrivacyFooter(isLinked: true),
            "Linked Chapter Films section keeps its inline privacy footer"
        )
        XCTAssertFalse(FilmSettingsSection.relayPrivacyExplanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}
