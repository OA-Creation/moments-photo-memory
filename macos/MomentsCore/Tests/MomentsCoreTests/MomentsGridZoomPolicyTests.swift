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

    // MARK: Following the fingers (maple 2026-12-12)

    private let width: Double = 402

    func testTileSidesShrinkFromOneToNineColumns() {
        let sides: [Double] = MomentsGridZoomTier.allCases.map { $0.tileSide(gridWidth: width) }
        XCTAssertEqual(sides[0], 370, accuracy: 0.01)
        XCTAssertEqual(sides[1], (402 - 32 - 8) / 3, accuracy: 0.01)
        XCTAssertEqual(sides[2], (402 - 4 - 8) / 5, accuracy: 0.01)
        XCTAssertEqual(sides[3], (402 - 12) / 9, accuracy: 0.01)
        XCTAssertEqual(sides, sides.sorted(by: >))
        XCTAssertEqual(MomentsGridZoomTier.threeColumns.tileSide(gridWidth: 0), 1, "a zero width never divides by zero")
    }

    func testThePhotoUnderTheFingersFollowsThemOneToOne() {
        var pinch = MomentsGridPinch(tier: .threeColumns, gridWidth: width)
        let start: Double = MomentsGridZoomTier.threeColumns.tileSide(gridWidth: width)
        for scale in [1.0, 1.2, 1.6, 2.4, 0.9, 0.7, 0.5] {
            pinch.update(pinchScale: scale)
            XCTAssertEqual(pinch.tileSide, start * scale, accuracy: 0.0001, "scale \(scale)")
        }
    }

    func testPastOneAndNineColumnsTheGridGivesOnlyALittle() {
        let largest: Double = MomentsGridZoomTier.oneColumn.tileSide(gridWidth: width)
        let smallest: Double = MomentsGridZoomTier.nineColumns.tileSide(gridWidth: width)
        var pinch = MomentsGridPinch(tier: .oneColumn, gridWidth: width)
        pinch.update(pinchScale: 1.05)
        XCTAssertGreaterThan(pinch.tileSide, largest)
        XCTAssertLessThan(pinch.tileSide, largest * 1.05)
        pinch.update(pinchScale: 50)
        XCTAssertLessThan(pinch.tileSide, largest * (1 + MomentsGridPinchPolicy.overshoot))

        var dense = MomentsGridPinch(tier: .nineColumns, gridWidth: width)
        dense.update(pinchScale: 0.01)
        XCTAssertGreaterThan(dense.tileSide, smallest / (1 + MomentsGridPinchPolicy.overshoot))
        XCTAssertLessThan(dense.tileSide, smallest)

        let held: Double = dense.tileSide
        for nonsense in [Double.nan, 0, -1] {
            dense.update(pinchScale: nonsense)
            XCTAssertEqual(dense.tileSide, held, "a scale of \(nonsense) changes nothing")
        }
    }

    func testLiftingSettlesOnTheNearestTier() {
        var pinch = MomentsGridPinch(tier: .threeColumns, gridWidth: width)
        pinch.update(pinchScale: 1.1)
        XCTAssertEqual(pinch.settledTier(velocity: 0), .threeColumns, "a small spread falls back")
        pinch.update(pinchScale: 2.2)
        XCTAssertEqual(pinch.settledTier(velocity: 0), .oneColumn, "past the middle goes on")
        pinch.update(pinchScale: 0.85)
        XCTAssertEqual(pinch.settledTier(velocity: 0), .threeColumns)
        pinch.update(pinchScale: 0.75)
        XCTAssertEqual(pinch.settledTier(velocity: 0), .fiveColumns)
        pinch.update(pinchScale: 0.3)
        XCTAssertEqual(pinch.settledTier(velocity: 0), .nineColumns)
        pinch.update(pinchScale: 0.01)
        XCTAssertEqual(pinch.settledTier(velocity: 0), .nineColumns)

        var wide = MomentsGridPinch(tier: .oneColumn, gridWidth: width)
        wide.update(pinchScale: 9)
        XCTAssertEqual(wide.settledTier(velocity: 0), .oneColumn)
    }

    func testAQuickPinchGoesOnToTheNextTierInItsDirection() {
        var pinch = MomentsGridPinch(tier: .threeColumns, gridWidth: width)
        pinch.update(pinchScale: 1.1)
        XCTAssertEqual(pinch.settledTier(velocity: 0.3), .threeColumns, "slow: falls back")
        XCTAssertEqual(pinch.settledTier(velocity: 2), .oneColumn, "quick spread: one column")
        pinch.update(pinchScale: 0.92)
        XCTAssertEqual(pinch.settledTier(velocity: -2), .fiveColumns, "quick close: five columns")
        XCTAssertEqual(pinch.settledTier(velocity: .nan), .threeColumns)
    }

    /// A quick pinch goes on one tier, never two (motion.md 6.4, PR #583
    /// review S6): a quick spread from nine columns stops at five even
    /// when it would carry past it.
    func testAQuickPinchNeverSkipsATier() {
        var dense = MomentsGridPinch(tier: .nineColumns, gridWidth: width)
        dense.update(pinchScale: 1.05)
        XCTAssertEqual(dense.settledTier(velocity: 3), .fiveColumns)
        XCTAssertEqual(dense.settledTier(velocity: -3), .nineColumns, "nothing past nine")
        var wide = MomentsGridPinch(tier: .oneColumn, gridWidth: width)
        wide.update(pinchScale: 0.95)
        XCTAssertEqual(wide.settledTier(velocity: -3), .threeColumns)
        // A slow pinch may still carry a long way: it rests where it is.
        var slow = MomentsGridPinch(tier: .nineColumns, gridWidth: width)
        slow.update(pinchScale: 2.8)
        XCTAssertEqual(slow.settledTier(velocity: 0.3), .threeColumns)
    }

    func testNearestTierIsByRatio() {
        let three: Double = MomentsGridZoomTier.threeColumns.tileSide(gridWidth: width)
        let five: Double = MomentsGridZoomTier.fiveColumns.tileSide(gridWidth: width)
        let middle: Double = (three * five).squareRoot()
        XCTAssertEqual(MomentsGridPinchPolicy.nearestTier(toTileSide: middle * 1.01, gridWidth: width), .threeColumns)
        XCTAssertEqual(MomentsGridPinchPolicy.nearestTier(toTileSide: middle * 0.99, gridWidth: width), .fiveColumns)
        XCTAssertEqual(MomentsGridPinchPolicy.nearestTier(toTileSide: .nan, gridWidth: width), .defaultTier)
        XCTAssertEqual(MomentsGridPinchPolicy.rubberBand(0), 0)
        XCTAssertEqual(MomentsGridPinchPolicy.rubberBand(.infinity), 0)
        XCTAssertLessThan(MomentsGridPinchPolicy.rubberBand(0.01), 0.01)
        XCTAssertLessThan(MomentsGridPinchPolicy.rubberBand(1000), MomentsGridPinchPolicy.overshoot)
    }
}
