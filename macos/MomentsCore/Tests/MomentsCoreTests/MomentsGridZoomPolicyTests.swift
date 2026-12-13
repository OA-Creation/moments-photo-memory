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
            XCTAssertEqual(
                pinch.tileSide,
                pinch.displayedTier.tileSide(gridWidth: width) * pinch.displayScale,
                accuracy: 0.0001
            )
        }
    }

    func testTheGridIsLaidOutInTheDenserTierAndOnlyScaledUp() {
        var pinch = MomentsGridPinch(tier: .threeColumns, gridWidth: width)
        XCTAssertFalse(pinch.update(pinchScale: 1.5), "spreading keeps three columns, scaled up")
        XCTAssertEqual(pinch.displayedTier, .threeColumns)
        XCTAssertEqual(pinch.displayScale, 1.5, accuracy: 0.0001)

        XCTAssertTrue(pinch.update(pinchScale: 0.9), "closing at all shows five columns, scaled up")
        XCTAssertEqual(pinch.displayedTier, .fiveColumns)
        XCTAssertGreaterThan(pinch.displayScale, 1)

        XCTAssertTrue(pinch.update(pinchScale: 0.5))
        XCTAssertEqual(pinch.displayedTier, .nineColumns)
        XCTAssertGreaterThanOrEqual(pinch.displayScale, 1)

        XCTAssertTrue(pinch.update(pinchScale: 3.07), "spreading back all the way reaches one column")
        XCTAssertEqual(pinch.displayedTier, .oneColumn)
        XCTAssertGreaterThanOrEqual(pinch.displayScale, 1)

        for scale in stride(from: 0.2, through: 4.0, by: 0.05) {
            pinch.update(pinchScale: scale)
            if pinch.displayedTier != .nineColumns {
                XCTAssertGreaterThanOrEqual(
                    pinch.displayScale,
                    1 - MomentsGridPinchPolicy.denserLayoutDamping - 1e-9,
                    "at most a sliver of empty edge at \(scale)"
                )
            }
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
        XCTAssertEqual(pinch.displayedTier, .oneColumn)

        var dense = MomentsGridPinch(tier: .nineColumns, gridWidth: width)
        dense.update(pinchScale: 0.01)
        XCTAssertGreaterThan(dense.tileSide, smallest / (1 + MomentsGridPinchPolicy.overshoot))
        XCTAssertEqual(dense.displayedTier, .nineColumns)
        XCTAssertGreaterThan(dense.displayScale, 1 / (1 + MomentsGridPinchPolicy.overshoot))

        XCTAssertFalse(dense.update(pinchScale: .nan))
        XCTAssertFalse(dense.update(pinchScale: 0))
        XCTAssertFalse(dense.update(pinchScale: -1))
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

    /// Closing barely, or wavering about a tier, only draws the current
    /// layout a little smaller; the denser layout comes past the damping.
    func testClosingBarelyKeepsTheLayout() {
        var pinch = MomentsGridPinch(tier: .threeColumns, gridWidth: width)
        XCTAssertFalse(pinch.update(pinchScale: 0.98))
        XCTAssertEqual(pinch.displayedTier, .threeColumns)
        XCTAssertEqual(pinch.displayScale, 0.98, accuracy: 0.0001)
        XCTAssertTrue(pinch.update(pinchScale: 0.96))
        XCTAssertEqual(pinch.displayedTier, .fiveColumns)
        XCTAssertFalse(pinch.update(pinchScale: 0.99), "back within the damping keeps five, scaled up")
        XCTAssertGreaterThan(pinch.displayScale, 1)
        XCTAssertTrue(pinch.update(pinchScale: 1.0))
        XCTAssertEqual(pinch.displayedTier, .threeColumns)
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

    // MARK: Keeping the photo under the fingers

    func testTheAnchorIsThePhotoUnderTheFingers() {
        let frames: [String: CGRect] = [
            "a": CGRect(x: 16, y: 100, width: 120, height: 120),
            "b": CGRect(x: 140, y: 100, width: 120, height: 120),
            "c": CGRect(x: 16, y: 224, width: 120, height: 120)
        ]
        let hit = MomentsGridPinchGeometry.anchor(at: CGPoint(x: 170, y: 160), frames: frames)
        XCTAssertEqual(hit?.id, "b")
        XCTAssertEqual(hit?.fraction.x ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertEqual(hit?.fraction.y ?? 0, 0.5, accuracy: 0.0001)

        // In a gap or beside the grid: the nearest photo, the point kept exactly.
        let gap = MomentsGridPinchGeometry.anchor(at: CGPoint(x: 70, y: 222), frames: frames)
        XCTAssertNotNil(gap)
        if let gap, let frame = frames[gap.id] {
            let back: CGPoint = MomentsGridPinchGeometry.point(at: gap.fraction, in: frame)
            XCTAssertEqual(back.x, 70, accuracy: 0.0001)
            XCTAssertEqual(back.y, 222, accuracy: 0.0001)
        }
        XCTAssertNil(MomentsGridPinchGeometry.anchor(at: .zero, frames: [:]))
        XCTAssertNil(MomentsGridPinchGeometry.anchor(at: .zero, frames: ["z": .zero]))
    }

    func testTheSameShareOfTheAnchorIsKeptWhenTheLayoutChanges() {
        let fraction = CGPoint(x: 0.25, y: 0.75)
        let five = CGRect(x: 200, y: 400, width: 78, height: 78)
        let point: CGPoint = MomentsGridPinchGeometry.point(at: fraction, in: five)
        XCTAssertEqual(point.x, 219.5, accuracy: 0.0001)
        XCTAssertEqual(point.y, 458.5, accuracy: 0.0001)
    }

    func testScrollingBringsTheAnchorBackWithinTheScrollRange() {
        // Free: scroll by exactly the difference.
        XCTAssertEqual(
            MomentsGridPinchGeometry.scrollAdjustment(focusY: 900, targetY: 400, offset: 1000, minOffset: -100, maxOffset: 9000),
            500
        )
        // Near the top: stops at the top.
        XCTAssertEqual(
            MomentsGridPinchGeometry.scrollAdjustment(focusY: 100, targetY: 400, offset: 50, minOffset: -100, maxOffset: 9000),
            -150
        )
        // Near the bottom: stops at the bottom; a page shorter than the screen never scrolls past its top.
        XCTAssertEqual(
            MomentsGridPinchGeometry.scrollAdjustment(focusY: 900, targetY: 100, offset: 8800, minOffset: -100, maxOffset: 9000),
            200
        )
        XCTAssertEqual(
            MomentsGridPinchGeometry.scrollAdjustment(focusY: 900, targetY: 100, offset: -100, minOffset: -100, maxOffset: -300),
            0
        )
        XCTAssertEqual(
            MomentsGridPinchGeometry.scrollAdjustment(focusY: .nan, targetY: 100, offset: 0, minOffset: 0, maxOffset: 10),
            0
        )
    }

    func testTheTransformDrawsTheFocusUnderTheFingers() {
        let center = CGPoint(x: 201, y: 437)
        let focus = CGPoint(x: 120, y: 300)
        let target = CGPoint(x: 140, y: 330)
        let scale: CGFloat = 1.7
        let t = MomentsGridPinchGeometry.transform(focus: focus, target: target, scale: scale, center: center)
        func drawn(_ q: CGPoint) -> CGPoint {
            CGPoint(
                x: center.x + t.scale * (q.x - center.x) + t.translation.x,
                y: center.y + t.scale * (q.y - center.y) + t.translation.y
            )
        }
        XCTAssertEqual(drawn(focus).x, target.x, accuracy: 0.0001)
        XCTAssertEqual(drawn(focus).y, target.y, accuracy: 0.0001)
        let neighbour: CGPoint = drawn(CGPoint(x: focus.x + 10, y: focus.y - 4))
        XCTAssertEqual(neighbour.x - target.x, 17, accuracy: 0.0001)
        XCTAssertEqual(neighbour.y - target.y, -6.8, accuracy: 0.0001)

        let identity = MomentsGridPinchGeometry.transform(focus: focus, target: focus, scale: 1, center: center)
        XCTAssertEqual(identity.scale, 1)
        XCTAssertEqual(identity.translation, .zero)
        XCTAssertEqual(MomentsGridPinchGeometry.transform(focus: focus, target: target, scale: .nan, center: center).scale, 1)
    }

    // MARK: Warming the photos a pinch brings on screen

    func testAPinchWarmsThePhotosAroundTheVisibleOnesNearestFirst() {
        let sections: [[String]] = [(0..<30).map { "a\($0)" }, (0..<300).map { "b\($0)" }]
        let visible: Set<String> = Set((0..<6).map { "b\(10 + $0)" })
        let warmed: [String] = MomentsGridPrefetchPolicy.pinchCandidatePhotoIDs(
            sectionPhotoIDs: sections,
            visiblePhotoIDs: visible,
            startColumns: 3
        )
        XCTAssertEqual(Array(warmed.prefix(4)), ["b16", "b9", "b17", "b8"])
        XCTAssertTrue(visible.isDisjoint(with: warmed))
        XCTAssertEqual(Set(warmed).count, warmed.count)
        XCTAssertGreaterThanOrEqual(warmed.count, 6 * 8, "nine columns show about nine times as many")
        XCTAssertLessThanOrEqual(warmed.count, MomentsGridPrefetchPolicy.pinchPrefetchLimit)
        XCTAssertTrue(warmed.contains("a29"), "crosses into the section above")

        let capped: [String] = MomentsGridPrefetchPolicy.pinchCandidatePhotoIDs(
            sectionPhotoIDs: sections,
            visiblePhotoIDs: visible,
            startColumns: 1,
            limit: 20
        )
        XCTAssertEqual(capped.count, 20)
        XCTAssertTrue(MomentsGridPrefetchPolicy.pinchCandidatePhotoIDs(
            sectionPhotoIDs: sections, visiblePhotoIDs: visible, startColumns: 9
        ).isEmpty, "at nine columns a pinch brings nothing new")
        XCTAssertTrue(MomentsGridPrefetchPolicy.pinchCandidatePhotoIDs(
            sectionPhotoIDs: sections, visiblePhotoIDs: [], startColumns: 3
        ).isEmpty)

        // Nearest the photo under the fingers first (the last visible one).
        let aroundFingers: [String] = MomentsGridPrefetchPolicy.pinchCandidatePhotoIDs(
            sectionPhotoIDs: sections,
            visiblePhotoIDs: visible,
            startColumns: 3,
            centerPhotoID: "b15"
        )
        XCTAssertEqual(Array(aroundFingers.prefix(4)), ["b16", "b17", "b18", "b19"])
        XCTAssertGreaterThanOrEqual(aroundFingers.count, 6 * 8)
        XCTAssertLessThanOrEqual(aroundFingers.count, MomentsGridPrefetchPolicy.pinchPrefetchLimit)
        XCTAssertTrue(visible.isDisjoint(with: aroundFingers))
    }
}
