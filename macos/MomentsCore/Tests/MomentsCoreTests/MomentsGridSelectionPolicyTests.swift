import XCTest
@testable import MomentsCore

final class MomentsGridSelectionPolicyTests: XCTestCase {
    func testSlideSelectStartsOnlyOnHorizontalDragAndYieldsVerticalToScroll() {
        XCTAssertEqual(
            MomentsGridSlideSelectPolicy.classify(translationX: 2, translationY: 1),
            .undecided
        )
        XCTAssertTrue(
            MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
                translationX: 12,
                translationY: 3,
                velocityX: 180,
                velocityY: 20
            )
        )
        XCTAssertTrue(
            MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
                translationX: -10,
                translationY: 4,
                velocityX: -140,
                velocityY: 30
            )
        )
        // Steep vertical pan must yield to UICollectionView vertical scroll.
        XCTAssertEqual(
            MomentsGridSlideSelectPolicy.classify(translationX: 4, translationY: 14, velocityX: 30, velocityY: 220),
            .scroll
        )
        XCTAssertFalse(
            MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
                translationX: 6,
                translationY: 8,
                velocityX: 40,
                velocityY: 90
            )
        )
        // Quick horizontal flick before large displacement still triggers.
        XCTAssertTrue(
            MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
                translationX: 2,
                translationY: 0,
                velocityX: 120,
                velocityY: 10
            )
        )
    }

    func testDragSessionSelectsRangeAndRevertsWhenDraggingBackward() throws {
        let ordered: [String] = (0..<12).map { "p\($0)" }
        let baseline: Set<String> = ["p0", "p10"]
        let session = try XCTUnwrap(
            MomentsGridDragSelectionSession(
                orderedIDs: ordered,
                anchorID: "p2",
                currentSelection: baseline
            )
        )
        XCTAssertTrue(session.targetSelected, "unselected anchor starts a select pass")

        // Sweep forward 2 -> 6.
        let forward: Set<String> = try XCTUnwrap(session.selection(throughID: "p6"))
        XCTAssertEqual(forward, ["p0", "p2", "p3", "p4", "p5", "p6", "p10"])

        // Drag back to 4: tiles 5 and 6 revert to baseline while 0 and 10 stay.
        let backedOff: Set<String> = try XCTUnwrap(session.selection(throughID: "p4"))
        XCTAssertEqual(backedOff, ["p0", "p2", "p3", "p4", "p10"])

        // Cross past anchor backward to 1: range is 1...2, 3 and 4 revert.
        let reversed: Set<String> = try XCTUnwrap(session.selection(throughID: "p1"))
        XCTAssertEqual(reversed, ["p0", "p1", "p2", "p10"])
    }

    func testDragSessionOnAlreadySelectedAnchorDeselectsRangeAndRevertsOnBacktrack() throws {
        let ordered: [String] = (0..<8).map { "p\($0)" }
        let baseline: Set<String> = ["p1", "p2", "p3", "p4", "p6"]
        let session = try XCTUnwrap(
            MomentsGridDragSelectionSession(
                orderedIDs: ordered,
                anchorID: "p2",
                currentSelection: baseline
            )
        )
        XCTAssertFalse(session.targetSelected, "selected anchor starts a deselect pass")

        let cleared: Set<String> = try XCTUnwrap(session.selection(throughID: "p5"))
        XCTAssertEqual(cleared, ["p1", "p6"])

        // Backtracking to p3 restores p4 while keeping p2..p3 deselected.
        let restored: Set<String> = try XCTUnwrap(session.selection(throughID: "p3"))
        XCTAssertEqual(restored, ["p1", "p4", "p6"])
    }

    func testAutoScrollVelocityIsZeroInMiddleAndRampsLinearlyAtEdges() {
        let minY: Double = 100
        let maxY: Double = 700

        XCTAssertEqual(MomentsGridAutoScrollPolicy.velocity(touchY: 400, visibleMinY: minY, visibleMaxY: maxY), 0)
        XCTAssertEqual(MomentsGridAutoScrollPolicy.velocity(touchY: minY + 36, visibleMinY: minY, visibleMaxY: maxY), 0)
        XCTAssertEqual(MomentsGridAutoScrollPolicy.velocity(touchY: maxY - 36, visibleMinY: minY, visibleMaxY: maxY), 0)

        // Just inside bottom edge -> mild positive speed.
        let gentleDown: Double = MomentsGridAutoScrollPolicy.velocity(touchY: maxY - 18, visibleMinY: minY, visibleMaxY: maxY)
        let fastDown: Double = MomentsGridAutoScrollPolicy.velocity(touchY: maxY, visibleMinY: minY, visibleMaxY: maxY)
        let clampedDown: Double = MomentsGridAutoScrollPolicy.velocity(touchY: maxY + 40, visibleMinY: minY, visibleMaxY: maxY)
        XCTAssertGreaterThan(gentleDown, MomentsGridAutoScrollPolicy.minSpeed)
        XCTAssertLessThan(gentleDown, fastDown)
        XCTAssertEqual(fastDown, MomentsGridAutoScrollPolicy.maxSpeed, accuracy: 0.01)
        XCTAssertEqual(clampedDown, MomentsGridAutoScrollPolicy.maxSpeed, accuracy: 0.01)

        // Top edge -> negative speed.
        let fastUp: Double = MomentsGridAutoScrollPolicy.velocity(touchY: minY, visibleMinY: minY, visibleMaxY: maxY)
        XCTAssertEqual(fastUp, -MomentsGridAutoScrollPolicy.maxSpeed, accuracy: 0.01)
    }

    func testAutoScrollNextOffsetClampsBoundsAndFrameStep() {
        let moved: Double = MomentsGridAutoScrollPolicy.nextOffsetY(
            currentOffsetY: 100,
            velocity: 400,
            deltaTime: 0.016,
            minOffsetY: -60,
            maxOffsetY: 500
        )
        XCTAssertEqual(moved, 106.4, accuracy: 0.001)

        // Large dt is capped to maximumStepDuration (0.05s) and clamped to maxOffsetY.
        let clampedTop: Double = MomentsGridAutoScrollPolicy.nextOffsetY(
            currentOffsetY: -50,
            velocity: -680,
            deltaTime: 0.5,
            minOffsetY: -60,
            maxOffsetY: 500
        )
        XCTAssertEqual(clampedTop, -60, accuracy: 0.001)
    }

    func testBatchFavoriteShowSelectedAndToggleAllRules() {
        XCTAssertTrue(
            MomentsGridSelectionBatchPolicy.targetFavoriteState(
                selectedIDs: ["a", "b"],
                favoriteIDs: ["a"]
            ),
            "mixed selection favorites all"
        )
        XCTAssertFalse(
            MomentsGridSelectionBatchPolicy.targetFavoriteState(
                selectedIDs: ["a", "b"],
                favoriteIDs: ["a", "b", "c"]
            ),
            "all-favorited selection unfavorites all"
        )
        XCTAssertFalse(
            MomentsGridSelectionBatchPolicy.resolvedShowSelectedOnly(true, selectedCount: 0)
        )
        XCTAssertTrue(
            MomentsGridSelectionBatchPolicy.resolvedShowSelectedOnly(true, selectedCount: 2)
        )
        XCTAssertEqual(
            MomentsGridSelectionBatchPolicy.toggledSelectAll(currentSelection: ["a"], allVisibleIDs: ["a", "b", "c"]),
            ["a", "b", "c"]
        )
        XCTAssertEqual(
            MomentsGridSelectionBatchPolicy.toggledSelectAll(currentSelection: ["a", "b", "c"], allVisibleIDs: ["a", "b", "c"]),
            []
        )
    }
}
