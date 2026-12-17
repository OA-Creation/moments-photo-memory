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

    func testAutoScrollSoftStartRampsSmoothlyOver120msInBothDirections() {
        let minY: Double = 100
        let maxY: Double = 700
        XCTAssertEqual(MomentsGridAutoScrollPolicy.maxSpeed, 560, accuracy: 0.01)
        XCTAssertEqual(MomentsGridAutoScrollPolicy.softStartDuration, 0.12, accuracy: 0.001)

        // Outside the hot zone always returns 0 regardless of elapsed time.
        XCTAssertEqual(
            MomentsGridAutoScrollPolicy.velocity(touchY: 400, visibleMinY: minY, visibleMaxY: maxY, elapsedInHotZone: 0.2),
            0
        )

        // Bottom edge starts gently at minSpeed (90 pt/s) and reaches maxSpeed (560 pt/s) at 120 ms.
        let startDown: Double = MomentsGridAutoScrollPolicy.velocity(touchY: maxY, visibleMinY: minY, visibleMaxY: maxY, elapsedInHotZone: 0)
        let midDown: Double = MomentsGridAutoScrollPolicy.velocity(touchY: maxY, visibleMinY: minY, visibleMaxY: maxY, elapsedInHotZone: 0.06)
        let fullDown: Double = MomentsGridAutoScrollPolicy.velocity(touchY: maxY, visibleMinY: minY, visibleMaxY: maxY, elapsedInHotZone: 0.12)
        let clampedDown: Double = MomentsGridAutoScrollPolicy.velocity(touchY: maxY, visibleMinY: minY, visibleMaxY: maxY, elapsedInHotZone: 0.5)
        XCTAssertEqual(startDown, MomentsGridAutoScrollPolicy.minSpeed, accuracy: 0.01)
        XCTAssertGreaterThan(midDown, startDown)
        XCTAssertLessThan(midDown, fullDown)
        XCTAssertEqual(fullDown, MomentsGridAutoScrollPolicy.maxSpeed, accuracy: 0.01)
        XCTAssertEqual(clampedDown, MomentsGridAutoScrollPolicy.maxSpeed, accuracy: 0.01)

        // Top edge mirrors the soft-start curve with negative sign; negative/NaN elapsed clamp safely to 0.
        let startUp: Double = MomentsGridAutoScrollPolicy.velocity(touchY: minY, visibleMinY: minY, visibleMaxY: maxY, elapsedInHotZone: -0.5)
        let nanUp: Double = MomentsGridAutoScrollPolicy.velocity(touchY: minY, visibleMinY: minY, visibleMaxY: maxY, elapsedInHotZone: .nan)
        let fullUp: Double = MomentsGridAutoScrollPolicy.velocity(touchY: minY, visibleMinY: minY, visibleMaxY: maxY, elapsedInHotZone: 0.12)
        XCTAssertEqual(startUp, -MomentsGridAutoScrollPolicy.minSpeed, accuracy: 0.01)
        XCTAssertEqual(nanUp, -MomentsGridAutoScrollPolicy.minSpeed, accuracy: 0.01)
        XCTAssertEqual(fullUp, -MomentsGridAutoScrollPolicy.maxSpeed, accuracy: 0.01)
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

    func testNoPauseHorizontalTouchDeltaBeginsSlideSelectWithoutWaitingForDeadzone() {
        // M1 regression: a fast no-pause horizontal drag can be queried by UIKit
        // before pan translation crosses 6 pt or velocity stabilizes; touchDelta
        // since touchesBegan immediately unlocks horizontal slide-select while
        // vertical motion still yields to vertical scrolling.
        XCTAssertTrue(
            MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
                touchDeltaX: 3.0,
                touchDeltaY: 0.5,
                translationX: 2.0,
                translationY: 0.5,
                velocityX: 25,
                velocityY: 4
            )
        )
        XCTAssertFalse(
            MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
                touchDeltaX: 1.0,
                touchDeltaY: 3.5,
                translationX: 1.0,
                translationY: 3.5,
                velocityX: 8,
                velocityY: 35
            )
        )
        XCTAssertFalse(
            MomentsGridSlideSelectPolicy.shouldBeginSlideSelect(
                touchDeltaX: 0.0,
                touchDeltaY: 0.0,
                translationX: 0.0,
                translationY: 0.0,
                velocityX: 0.0,
                velocityY: 0.0
            )
        )
    }

    func testDragSessionRebaseIncludesSyncedPhotosAndPrunesDeletedBaselineIDs() throws {
        // M5 regression: mid-drag sync inserts new-sync-0 at index 0 and deletes p8.
        let initialOrder: [String] = (0..<9).map { "p\($0)" }
        let session = try XCTUnwrap(
            MomentsGridDragSelectionSession(
                orderedIDs: initialOrder,
                anchorID: "p0",
                currentSelection: ["p8"]
            )
        )
        let updatedOrder: [String] = ["new-sync-0", "p0", "p1", "p2", "p3"]
        let rebased: MomentsGridDragSelectionSession = try XCTUnwrap(
            session.rebased(orderedIDs: updatedOrder)
        )

        XCTAssertEqual(rebased.anchorID, "p0")
        XCTAssertEqual(rebased.anchorIndex, 1)
        XCTAssertEqual(rebased.baselineSelection, [], "deleted ID p8 must be pruned from baseline")
        XCTAssertEqual(
            rebased.selection(throughID: "new-sync-0"),
            ["new-sync-0", "p0"],
            "newly synced photo must be selectable without gaps"
        )
        XCTAssertEqual(
            rebased.selection(throughID: "p2"),
            ["p0", "p1", "p2"],
            "deleted ID p8 must never resurrect when sweeping onward"
        )

        // When the anchor photo itself is deleted mid-drag, rebase returns nil.
        XCTAssertNil(session.rebased(orderedIDs: ["p1", "p2"]))
    }
}
