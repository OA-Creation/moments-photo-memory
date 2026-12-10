import Foundation
import MomentsCore
import XCTest

final class WritingAIStateTests: XCTestCase {
    // MARK: Place state & AI badge (B2 / B3)

    func testPlaceStateShowsNewNameAndCorrectedOriginWhenAIFixesPlace() {
        let description = WritingPlaceDescription(text: "  Quiet steps by the water.  ", undoNoteID: "note-1")
        let state = WritingAIStateLayout.placeState(
            photoID: "D0017",
            basePlace: "Sanjo Bridge",
            placeFixNoteID: "note-1",
            placeFixWrittenName: "Kamo River",
            description: description
        )

        XCTAssertEqual(state.displayedPlace, "Kamo River")
        XCTAssertEqual(state.correctedFrom, "Sanjo Bridge")
        XCTAssertEqual(state.fixNoteID, "note-1")
        XCTAssertEqual(state.revealKey, "place.note-1.D0017")
        XCTAssertTrue(state.isAICorrected)
        XCTAssertEqual(state.description?.text, "Quiet steps by the water.")
        XCTAssertEqual(state.description?.undoNoteID, "note-1")
    }

    func testPlaceStatePrefersExplicitOriginOverrideAndHidesDuplicateName() {
        let overridden = WritingAIStateLayout.placeState(
            photoID: "D0017",
            basePlace: "Fallback Spot",
            placeFixNoteID: "note-1",
            placeFixWrittenName: "Kamo River",
            correctedFromOverride: "Sanjo Bridge"
        )
        XCTAssertEqual(overridden.correctedFrom, "Sanjo Bridge")

        let sameCaseInsensitive = WritingAIStateLayout.placeState(
            photoID: "D0017",
            basePlace: "  kamo river ",
            placeFixNoteID: "note-1",
            placeFixWrittenName: "Kamo River"
        )
        XCTAssertEqual(sameCaseInsensitive.displayedPlace, "Kamo River")
        XCTAssertNil(sameCaseInsensitive.correctedFrom)
        XCTAssertEqual(sameCaseInsensitive.fixNoteID, "note-1")
    }

    func testPlaceStateReturnsToBasePlaceAfterUndo() {
        let undone = WritingAIStateLayout.placeState(
            photoID: "D0017",
            basePlace: "Sanjo Bridge",
            placeFixNoteID: nil,
            placeFixWrittenName: nil
        )
        XCTAssertEqual(undone.displayedPlace, "Sanjo Bridge")
        XCTAssertNil(undone.correctedFrom)
        XCTAssertNil(undone.fixNoteID)
        XCTAssertNil(undone.revealKey)
        XCTAssertFalse(undone.isAICorrected)
    }

    func testStatusBadgeTransitionsFromOrganizingToSettledAndRespectsAIDisabled() {
        let basePlace = WritingAIStateLayout.placeState(
            photoID: "D0017",
            basePlace: "Sanjo Bridge",
            placeFixNoteID: nil,
            placeFixWrittenName: nil
        )
        XCTAssertEqual(
            WritingAIStateLayout.statusBadge(aiEnabled: true, isOrganizing: true, placeState: basePlace),
            .organizing
        )
        XCTAssertEqual(
            WritingAIStateLayout.statusBadge(aiEnabled: false, isOrganizing: true, placeState: basePlace),
            .hidden
        )
        XCTAssertEqual(
            WritingAIStateLayout.statusBadge(aiEnabled: true, isOrganizing: false, placeState: basePlace),
            .hidden
        )

        let fixedPlace = WritingAIStateLayout.placeState(
            photoID: "D0017",
            basePlace: "Sanjo Bridge",
            placeFixNoteID: "note-1",
            placeFixWrittenName: "Kamo River"
        )
        XCTAssertEqual(
            WritingAIStateLayout.statusBadge(aiEnabled: true, isOrganizing: false, placeState: fixedPlace),
            .settled(noteID: "note-1", correctedFrom: "Sanjo Bridge")
        )
        // An existing AI place fix remains marked and undoable even if AI is turned off later.
        XCTAssertEqual(
            WritingAIStateLayout.statusBadge(aiEnabled: false, isOrganizing: false, placeState: fixedPlace),
            .settled(noteID: "note-1", correctedFrom: "Sanjo Bridge")
        )
    }

    func testPlaceDescriptionTrimsAndRejectsBlankText() {
        XCTAssertNil(WritingPlaceDescription(text: "   \n\t  "))
        let valid = WritingPlaceDescription(text: "  Cedar path uphill. ", undoNoteID: nil)
        XCTAssertEqual(valid?.text, "Cedar path uphill.")
        XCTAssertNil(valid?.undoNoteID)
    }

    // MARK: AI reminders (not set up / failure, matching Mac wording)

    func testReminderMapsFailureKindsToMacShortReasonAndRespectsAIDisabled() {
        let notSetUp = AIFailure(.notSetUp)
        let presentation = WritingAIStateLayout.reminder(aiEnabled: true, failure: notSetUp)
        XCTAssertEqual(presentation?.kind, .notSetUp)
        XCTAssertEqual(presentation?.shortReasonKey, "not set up yet")
        XCTAssertEqual(presentation?.fixesItself, false)

        let badKey = AIFailure(.badKey, status: 401)
        let badKeyPresentation = WritingAIStateLayout.reminder(aiEnabled: true, failure: badKey)
        XCTAssertEqual(badKeyPresentation?.shortReasonKey, "wrong API key")
        XCTAssertEqual(badKeyPresentation?.fixesItself, false)

        let offline = AIFailure(.offline)
        let offlinePresentation = WritingAIStateLayout.reminder(aiEnabled: true, failure: offline)
        XCTAssertEqual(offlinePresentation?.shortReasonKey, "this Mac is offline")
        XCTAssertEqual(offlinePresentation?.fixesItself, true)

        XCTAssertNil(WritingAIStateLayout.reminder(aiEnabled: false, failure: badKey))
        XCTAssertNil(WritingAIStateLayout.reminder(aiEnabled: true, failure: nil))
    }

    // MARK: Earlier versions (C10)

    func testEarlierVersionHistorySortsNewestFirstDropsBlankAndMarksConflicts() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let revisions: [WritingEarlierVersion] = [
            WritingEarlierVersion(id: "rev-old", text: "Older draft.", editedAt: base.addingTimeInterval(-300), reason: "edit"),
            WritingEarlierVersion(id: "rev-blank", text: "  \n ", editedAt: base.addingTimeInterval(-60), reason: "conflict"),
            WritingEarlierVersion(id: "rev-conflict-a", text: "Device A text.", editedAt: base.addingTimeInterval(-120), reason: "conflict"),
            WritingEarlierVersion(id: "rev-conflict-b", text: "Device B text.", editedAt: base.addingTimeInterval(-120), reason: "conflict"),
        ]

        let history = WritingEarlierVersionLayout.history(
            memoryID: "mem-1",
            isOwn: true,
            authorName: "Me",
            currentText: "Latest memory.",
            currentUpdatedAt: base,
            revisions: revisions
        )

        XCTAssertEqual(history?.earlier.map(\.id), ["rev-conflict-b", "rev-conflict-a", "rev-old"])
        XCTAssertEqual(history?.earlier.map(\.isConflict), [true, true, false])
        XCTAssertEqual(history?.hasEarlierVersions, true)

        let empty = WritingEarlierVersionLayout.history(
            memoryID: "mem-2",
            isOwn: false,
            authorName: "Partner",
            currentText: "Only version.",
            currentUpdatedAt: base,
            revisions: [WritingEarlierVersion(id: "rev-blank", text: "   ", editedAt: base, reason: "edit")]
        )
        XCTAssertNil(empty)
    }

    // MARK: E4 motion & Reduce Motion

    func testAIMotionReplacesDisplacementWithCrossfadeUnderReduceMotionAndSkipsUndoAnimation() {
        XCTAssertEqual(WritingAIMotion.badgeTransition(reduceMotion: false), .morphAndFade)
        XCTAssertEqual(WritingAIMotion.badgeTransition(reduceMotion: true), .crossfadeOnly)

        XCTAssertEqual(WritingAIMotion.placeNameTransition(isUndo: false, reduceMotion: false), .inkReveal)
        XCTAssertEqual(WritingAIMotion.placeNameTransition(isUndo: false, reduceMotion: true), .crossfadeOnly)
        XCTAssertEqual(WritingAIMotion.placeNameTransition(isUndo: true, reduceMotion: false), .immediate)
        XCTAssertEqual(WritingAIMotion.placeNameTransition(isUndo: true, reduceMotion: true), .immediate)
    }
}
