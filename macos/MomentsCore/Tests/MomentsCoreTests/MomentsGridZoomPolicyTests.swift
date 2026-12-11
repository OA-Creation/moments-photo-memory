import Foundation
import MomentsCore
import XCTest

final class MomentsGridZoomPolicyTests: XCTestCase {
    func testFourTierMetricsAndApplePhotosDecodeTargets() {
        XCTAssertEqual(MomentsGridZoomTier.allCases.map(\.columnCount), [1, 3, 5, 9])
        XCTAssertEqual(MomentsGridZoomTier.defaultTier, .threeColumns)
        XCTAssertEqual(MomentsGridZoomTier.storageKey, "moments.phone.momentsGridZoomTier")

        // 1-column featured hero card
        XCTAssertEqual(MomentsGridZoomTier.oneColumn.gridSpacing, 12)
        XCTAssertEqual(MomentsGridZoomTier.oneColumn.horizontalInset, 16)
        XCTAssertEqual(MomentsGridZoomTier.oneColumn.cornerRadius, 22)
        XCTAssertEqual(MomentsGridZoomTier.oneColumn.thumbnailTargetSidePoints * 3, 1080)
        XCTAssertTrue(MomentsGridZoomTier.oneColumn.showsWriterDot)
        XCTAssertTrue(MomentsGridZoomTier.oneColumn.showsFavoriteHeart)
        XCTAssertTrue(MomentsGridZoomTier.oneColumn.showsMediaBadge)
        XCTAssertTrue(MomentsGridZoomTier.oneColumn.showsMediaDurationText)

        // 3-column everyday default (matches legacy layout)
        XCTAssertEqual(MomentsGridZoomTier.threeColumns.gridSpacing, 4)
        XCTAssertEqual(MomentsGridZoomTier.threeColumns.horizontalInset, 16)
        XCTAssertEqual(MomentsGridZoomTier.threeColumns.cornerRadius, 12)
        XCTAssertEqual(MomentsGridZoomTier.threeColumns.thumbnailTargetSidePoints * 3, 480)
        XCTAssertTrue(MomentsGridZoomTier.threeColumns.showsWriterDot)
        XCTAssertTrue(MomentsGridZoomTier.threeColumns.showsFavoriteHeart)
        XCTAssertTrue(MomentsGridZoomTier.threeColumns.showsMediaBadge)
        XCTAssertTrue(MomentsGridZoomTier.threeColumns.showsMediaDurationText)

        // 5-column compact overview (~240x240 px at 3x)
        XCTAssertEqual(MomentsGridZoomTier.fiveColumns.gridSpacing, 2)
        XCTAssertEqual(MomentsGridZoomTier.fiveColumns.cornerRadius, 4)
        XCTAssertEqual(MomentsGridZoomTier.fiveColumns.thumbnailTargetSidePoints * 3, 240)
        XCTAssertTrue(MomentsGridZoomTier.fiveColumns.showsWriterDot)
        XCTAssertTrue(MomentsGridZoomTier.fiveColumns.showsFavoriteHeart)
        XCTAssertTrue(MomentsGridZoomTier.fiveColumns.showsMediaBadge)
        XCTAssertFalse(MomentsGridZoomTier.fiveColumns.showsMediaDurationText)

        // 9-column edge-to-edge mosaic (~132x132 px at 3x, zero corner chrome)
        XCTAssertEqual(MomentsGridZoomTier.nineColumns.gridSpacing, 1.5)
        XCTAssertEqual(MomentsGridZoomTier.nineColumns.horizontalInset, 0)
        XCTAssertEqual(MomentsGridZoomTier.nineColumns.cornerRadius, 0)
        XCTAssertEqual(MomentsGridZoomTier.nineColumns.thumbnailTargetSidePoints * 3, 132)
        XCTAssertFalse(MomentsGridZoomTier.nineColumns.showsWriterDot)
        XCTAssertFalse(MomentsGridZoomTier.nineColumns.showsFavoriteHeart)
        XCTAssertFalse(MomentsGridZoomTier.nineColumns.showsMediaBadge)
        XCTAssertFalse(MomentsGridZoomTier.nineColumns.showsMediaDurationText)
    }

    func testStrictApplePhotosTapBehaviorNineStepsToFiveAndOthersOpenPhoto() {
        XCTAssertEqual(
            MomentsGridZoomTier.nineColumns.tapAction(for: "photo-42"),
            .stepDownToFiveColumns(anchorPhotoID: "photo-42")
        )
        XCTAssertEqual(
            MomentsGridZoomTier.fiveColumns.tapAction(for: "photo-42"),
            .openPhoto(photoID: "photo-42")
        )
        XCTAssertEqual(
            MomentsGridZoomTier.threeColumns.tapAction(for: "photo-42"),
            .openPhoto(photoID: "photo-42")
        )
        XCTAssertEqual(
            MomentsGridZoomTier.oneColumn.tapAction(for: "photo-42"),
            .openPhoto(photoID: "photo-42")
        )
    }

    func testTierSteppingAndBounds() {
        XCTAssertNil(MomentsGridZoomTier.oneColumn.zoomedIn)
        XCTAssertEqual(MomentsGridZoomTier.oneColumn.zoomedOut, .threeColumns)
        XCTAssertEqual(MomentsGridZoomTier.threeColumns.zoomedIn, .oneColumn)
        XCTAssertEqual(MomentsGridZoomTier.threeColumns.zoomedOut, .fiveColumns)
        XCTAssertEqual(MomentsGridZoomTier.fiveColumns.zoomedIn, .threeColumns)
        XCTAssertEqual(MomentsGridZoomTier.fiveColumns.zoomedOut, .nineColumns)
        XCTAssertEqual(MomentsGridZoomTier.nineColumns.zoomedIn, .fiveColumns)
        XCTAssertNil(MomentsGridZoomTier.nineColumns.zoomedOut)

        XCTAssertEqual(MomentsGridZoomTier.oneColumn.stepped(zoomingIn: true), .oneColumn)
        XCTAssertEqual(MomentsGridZoomTier.nineColumns.stepped(zoomingIn: false), .nineColumns)
    }

    func testPinchOutSingleAndMultiTierStepsWithBaselineReset() {
        var session = MomentsPinchSession(tier: .nineColumns)
        session.begin(tier: .nineColumns, anchorPhotoID: "p-12")
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.anchorPhotoID, "p-12")

        // Below threshold: no step, gentle interactive scale > 1.
        let smallOut = session.update(scale: 1.15)
        XCTAssertEqual(smallOut.tier, .nineColumns)
        XCTAssertTrue(smallOut.steppedTiers.isEmpty)
        XCTAssertGreaterThan(smallOut.interactiveScale, 1.0)
        XCTAssertLessThanOrEqual(smallOut.interactiveScale, MomentsGridZoomPolicy.maxInteractiveScale)

        // Crossing 1.28 steps 9 -> 5 and resets baseline.
        let firstStep = session.update(scale: 1.29)
        XCTAssertEqual(firstStep.tier, .fiveColumns)
        XCTAssertEqual(firstStep.steppedTiers, [.fiveColumns])

        // Continuing wide to 1.75 steps 5 -> 3 smoothly.
        let secondStep = session.update(scale: 1.75)
        XCTAssertEqual(secondStep.tier, .threeColumns)
        XCTAssertEqual(secondStep.steppedTiers, [.threeColumns])

        // Continuing further to 2.20 steps 3 -> 1.
        let thirdStep = session.update(scale: 2.20)
        XCTAssertEqual(thirdStep.tier, .oneColumn)
        XCTAssertEqual(thirdStep.steppedTiers, [.oneColumn])

        // Further pinch out at 1-column clamps tier and rubber-bands scale safely.
        let overBoundary = session.update(scale: 3.5)
        XCTAssertEqual(overBoundary.tier, .oneColumn)
        XCTAssertTrue(overBoundary.steppedTiers.isEmpty)
        XCTAssertEqual(overBoundary.interactiveScale, MomentsGridZoomPolicy.maxInteractiveScale, accuracy: 0.0001)

        session.end()
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.interactiveScale, 1.0)
    }

    func testWideSingleSamplePinchOutTraversesNineToFiveToThree() {
        var session = MomentsPinchSession(tier: .nineColumns)
        session.begin(tier: .nineColumns, anchorPhotoID: "p-8")

        let wide = session.update(scale: 1.75)
        XCTAssertEqual(wide.tier, .threeColumns)
        XCTAssertEqual(wide.steppedTiers, [.fiveColumns, .threeColumns])
    }

    func testPinchInStepsFromOneThroughThreeFiveNine() {
        var session = MomentsPinchSession(tier: .oneColumn)
        session.begin(tier: .oneColumn, anchorPhotoID: "p-1")

        let s1 = session.update(scale: 0.76)
        XCTAssertEqual(s1.tier, .threeColumns)
        XCTAssertEqual(s1.steppedTiers, [.threeColumns])

        let s2 = session.update(scale: 0.57)
        XCTAssertEqual(s2.tier, .fiveColumns)
        XCTAssertEqual(s2.steppedTiers, [.fiveColumns])

        let s3 = session.update(scale: 0.43)
        XCTAssertEqual(s3.tier, .nineColumns)
        XCTAssertEqual(s3.steppedTiers, [.nineColumns])

        // Boundary rubber-band at 9 columns.
        let over = session.update(scale: 0.15)
        XCTAssertEqual(over.tier, .nineColumns)
        XCTAssertTrue(over.steppedTiers.isEmpty)
        XCTAssertEqual(over.interactiveScale, MomentsGridZoomPolicy.minInteractiveScale, accuracy: 0.0001)
    }

    func testDirectionReversalMidPinchAndNonFiniteScaleSafety() {
        var session = MomentsPinchSession(tier: .threeColumns)
        session.begin(tier: .threeColumns, anchorPhotoID: "p-5")

        // Pinch in 3 -> 5 (baseline becomes 0.76).
        let zoomedOut = session.update(scale: 0.75)
        XCTAssertEqual(zoomedOut.tier, .fiveColumns)

        // Reverse fingers back out to 1.0 (1.0 / 0.76 = 1.315 >= 1.28) -> steps back 5 -> 3.
        let reversed = session.update(scale: 1.0)
        XCTAssertEqual(reversed.tier, .threeColumns)
        XCTAssertEqual(reversed.steppedTiers, [.threeColumns])

        // Non-finite or zero scale never crashes or mutates tier.
        let nanResult = session.update(scale: .nan)
        XCTAssertEqual(nanResult.tier, .threeColumns)
        XCTAssertTrue(nanResult.steppedTiers.isEmpty)

        let zeroResult = session.update(scale: 0)
        XCTAssertEqual(zeroResult.tier, .threeColumns)
        XCTAssertTrue(zeroResult.steppedTiers.isEmpty)
    }

    func testInitialTierResolutionAndUITestingReset() {
        XCTAssertEqual(
            MomentsGridZoomTier.resolveInitialTier(storedRawValue: nil, launchArguments: []),
            .threeColumns
        )
        XCTAssertEqual(
            MomentsGridZoomTier.resolveInitialTier(storedRawValue: 9, launchArguments: []),
            .nineColumns
        )
        XCTAssertEqual(
            MomentsGridZoomTier.resolveInitialTier(storedRawValue: 1, launchArguments: []),
            .oneColumn
        )
        XCTAssertEqual(
            MomentsGridZoomTier.resolveInitialTier(storedRawValue: 7, launchArguments: []),
            .threeColumns
        )
        // UI tests always start cleanly at 3 columns even if UserDefaults held 9.
        XCTAssertEqual(
            MomentsGridZoomTier.resolveInitialTier(
                storedRawValue: 9,
                launchArguments: ["-MomentsUITesting"]
            ),
            .threeColumns
        )
    }

    func testAnchorPhotoResolutionTracksCentroidAcrossVisibleSlice() {
        let ordered = (0..<15).map { "p\($0)" }
        let visible = Set(["p3", "p4", "p5", "p6", "p7", "p8", "p9", "p10", "p11"])

        // Top-left of visible 3x3 window -> p3
        XCTAssertEqual(
            MomentsGridZoomPolicy.anchorPhotoID(
                orderedPhotoIDs: ordered,
                visiblePhotoIDs: visible,
                columnCount: 3,
                normalizedCentroidX: 0.0,
                normalizedCentroidY: 0.0
            ),
            "p3"
        )
        // Center of visible 3x3 window -> p7
        XCTAssertEqual(
            MomentsGridZoomPolicy.anchorPhotoID(
                orderedPhotoIDs: ordered,
                visiblePhotoIDs: visible,
                columnCount: 3,
                normalizedCentroidX: 0.5,
                normalizedCentroidY: 0.5
            ),
            "p7"
        )
        // Bottom-right of visible 3x3 window -> p11
        XCTAssertEqual(
            MomentsGridZoomPolicy.anchorPhotoID(
                orderedPhotoIDs: ordered,
                visiblePhotoIDs: visible,
                columnCount: 3,
                normalizedCentroidX: 1.0,
                normalizedCentroidY: 1.0
            ),
            "p11"
        )
        // Fallback when visible set is empty -> first ordered photo
        XCTAssertEqual(
            MomentsGridZoomPolicy.anchorPhotoID(
                orderedPhotoIDs: ordered,
                visiblePhotoIDs: [],
                columnCount: 3,
                normalizedCentroidX: 0.5,
                normalizedCentroidY: 0.5
            ),
            "p0"
        )
        // Empty library -> nil
        XCTAssertNil(
            MomentsGridZoomPolicy.anchorPhotoID(
                orderedPhotoIDs: [],
                visiblePhotoIDs: [],
                columnCount: 3,
                normalizedCentroidX: 0.5,
                normalizedCentroidY: 0.5
            )
        )
    }
}
