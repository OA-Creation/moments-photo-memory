import MomentsCore
import XCTest

final class PhotoFilmstripLayoutTests: XCTestCase {
    func testActiveWidthClampsAspectRatioToMacMetrics() {
        let portrait = PhotoFilmstripLayout(count: 10, activeIndex: 2, activeAspectRatio: 0.5)
        XCTAssertEqual(portrait.activeWidth, PhotoFilmstripLayout.Metrics.mac.minActiveWidth)

        let square = PhotoFilmstripLayout(count: 10, activeIndex: 2, activeAspectRatio: 1.0)
        XCTAssertEqual(square.activeWidth, 38)

        let landscape = PhotoFilmstripLayout(count: 10, activeIndex: 2, activeAspectRatio: 4.0 / 3.0)
        XCTAssertEqual(landscape.activeWidth, 51)

        let panorama = PhotoFilmstripLayout(count: 10, activeIndex: 2, activeAspectRatio: 2.5)
        XCTAssertEqual(panorama.activeWidth, PhotoFilmstripLayout.Metrics.mac.maxActiveWidth)

        let invalid = PhotoFilmstripLayout(count: 10, activeIndex: 2, activeAspectRatio: .nan)
        XCTAssertEqual(invalid.activeWidth, 51)
    }

    func testNarrowStripCentersInViewportAndKeepsBreathingGapsAroundActive() {
        let layout = PhotoFilmstripLayout(count: 5, activeIndex: 2, activeAspectRatio: 1.0)
        let viewport = 800.0
        XCTAssertEqual(layout.contentWidth(viewportWidth: viewport), viewport)
        let first = layout.frame(at: 0, viewportWidth: viewport)
        let before = layout.frame(at: 1, viewportWidth: viewport)
        let active = layout.frame(at: 2, viewportWidth: viewport)
        let after = layout.frame(at: 3, viewportWidth: viewport)
        let last = layout.frame(at: 4, viewportWidth: viewport)

        // Symmetric centering
        XCTAssertEqual(first.minX, viewport - last.maxX, accuracy: 0.001)
        // Packed spacing between unselected neighbors
        XCTAssertEqual(before.minX - first.maxX, PhotoFilmstripLayout.Metrics.mac.spacing, accuracy: 0.001)
        // Active item expanded with symmetric breathing gap + spacing
        let expectedGap = PhotoFilmstripLayout.Metrics.mac.spacing + PhotoFilmstripLayout.Metrics.mac.activeGap
        XCTAssertEqual(active.minX - before.maxX, expectedGap, accuracy: 0.001)
        XCTAssertEqual(after.minX - active.maxX, expectedGap, accuracy: 0.001)
        XCTAssertEqual(active.width, 38, accuracy: 0.001)
    }

    func testVisibleIndexRangeVirtualizes4000PhotosInO1() {
        let count = 4_000
        let viewport = 1_000.0
        let layout = PhotoFilmstripLayout(count: count, activeIndex: 2_000, activeAspectRatio: 4.0 / 3.0)

        let startRange = layout.visibleIndexRange(visibleMinX: 0, visibleMaxX: viewport, viewportWidth: viewport, overscan: 4)
        XCTAssertEqual(startRange.lowerBound, 0)
        XCTAssertLessThanOrEqual(startRange.count, 55)

        let centerScroll = layout.scrollOffsetToCenter(index: 2_000, viewportWidth: viewport)
        let middleRange = layout.visibleIndexRange(
            visibleMinX: centerScroll,
            visibleMaxX: centerScroll + viewport,
            viewportWidth: viewport,
            overscan: 4
        )
        XCTAssertTrue(middleRange.contains(2_000))
        XCTAssertLessThanOrEqual(middleRange.count, 55)

        let endScroll = layout.scrollOffsetToCenter(index: count - 1, viewportWidth: viewport)
        let endRange = layout.visibleIndexRange(
            visibleMinX: endScroll,
            visibleMaxX: endScroll + viewport,
            viewportWidth: viewport,
            overscan: 4
        )
        XCTAssertEqual(endRange.upperBound, count)
        XCTAssertTrue(endRange.contains(count - 1))
        XCTAssertLessThanOrEqual(endRange.count, 55)
    }

    func testDragScrubbingAcrossMixedAspectRatiosIsStrictlyMonotonicWithoutOscillation() {
        // Alternate extreme aspect ratios (panorama -> portrait -> square -> wide)
        let ratios: [Double] = (0..<80).map { i in
            switch i % 4 {
            case 0: return 2.4
            case 1: return 0.55
            case 2: return 1.0
            default: return 1.5
            }
        }
        let viewport = 900.0
        var active = 0
        var currentLayout = PhotoFilmstripLayout(count: ratios.count, activeIndex: active, activeAspectRatio: ratios[active])
        let total = currentLayout.contentWidth(viewportWidth: viewport)

        // Sweep left to right, 1 pt at a time: index must never decrease or skip more than 1.
        for x in stride(from: 0.0, through: total, by: 1.0) {
            guard let hit = currentLayout.index(atContentX: x, viewportWidth: viewport) else {
                XCTFail("Expected valid index at \(x)")
                return
            }
            XCTAssertGreaterThanOrEqual(hit, active, "Scrubbed backwards from \(active) to \(hit) at x=\(x)")
            XCTAssertLessThanOrEqual(hit - active, 1, "Skipped item from \(active) to \(hit) at x=\(x)")
            if hit != active {
                active = hit
                currentLayout = PhotoFilmstripLayout(count: ratios.count, activeIndex: active, activeAspectRatio: ratios[active])
            }
        }
        XCTAssertEqual(active, ratios.count - 1)

        // Sweep right to left, 1 pt at a time: index must never increase or skip more than 1.
        for x in stride(from: total, through: 0.0, by: -1.0) {
            guard let hit = currentLayout.index(atContentX: x, viewportWidth: viewport) else {
                XCTFail("Expected valid index at \(x)")
                return
            }
            XCTAssertLessThanOrEqual(hit, active, "Scrubbed forwards from \(active) to \(hit) at x=\(x)")
            XCTAssertLessThanOrEqual(active - hit, 1, "Skipped item from \(active) to \(hit) at x=\(x)")
            if hit != active {
                active = hit
                currentLayout = PhotoFilmstripLayout(count: ratios.count, activeIndex: active, activeAspectRatio: ratios[active])
            }
        }
        XCTAssertEqual(active, 0)
    }

    func testScrollOffsetToCenterClampsAtBothEnds() {
        let layout = PhotoFilmstripLayout(count: 200, activeIndex: 0)
        let viewport = 600.0
        XCTAssertEqual(layout.scrollOffsetToCenter(index: 0, viewportWidth: viewport), 0, accuracy: 0.001)

        let mid = PhotoFilmstripLayout(count: 200, activeIndex: 100)
        let midOffset = mid.scrollOffsetToCenter(index: 100, viewportWidth: viewport)
        let midFrame = mid.frame(at: 100, viewportWidth: viewport)
        XCTAssertEqual(midFrame.midX - midOffset, viewport / 2, accuracy: 0.001)

        let end = PhotoFilmstripLayout(count: 200, activeIndex: 199)
        let maxOffset = end.contentWidth(viewportWidth: viewport) - viewport
        XCTAssertEqual(end.scrollOffsetToCenter(index: 199, viewportWidth: viewport), maxOffset, accuracy: 0.001)
    }

    func testEdgeAutoScrollSpeedRampsSmoothlyInsideHotZone() {
        let layout = PhotoFilmstripLayout(count: 100, activeIndex: 50)
        let viewport = 800.0
        XCTAssertEqual(layout.edgeAutoScrollSpeed(pointerXInViewport: 400, viewportWidth: viewport), 0)
        XCTAssertEqual(layout.edgeAutoScrollSpeed(pointerXInViewport: 36, viewportWidth: viewport), 0)
        XCTAssertEqual(layout.edgeAutoScrollSpeed(pointerXInViewport: 764, viewportWidth: viewport), 0)

        let leftSlow = layout.edgeAutoScrollSpeed(pointerXInViewport: 30, viewportWidth: viewport)
        let leftFast = layout.edgeAutoScrollSpeed(pointerXInViewport: 0, viewportWidth: viewport)
        XCTAssertLessThan(leftSlow, 0)
        XCTAssertEqual(leftFast, -PhotoFilmstripLayout.Metrics.mac.maxAutoScrollSpeed, accuracy: 0.001)
        XCTAssertLessThan(leftFast, leftSlow)

        let rightSlow = layout.edgeAutoScrollSpeed(pointerXInViewport: 770, viewportWidth: viewport)
        let rightFast = layout.edgeAutoScrollSpeed(pointerXInViewport: 800, viewportWidth: viewport)
        XCTAssertGreaterThan(rightSlow, 0)
        XCTAssertEqual(rightFast, PhotoFilmstripLayout.Metrics.mac.maxAutoScrollSpeed, accuracy: 0.001)
        XCTAssertGreaterThan(rightFast, rightSlow)
    }

    func testStackPagingOrderedItemIDsMatchesArrowKeyTraversal() {
        let stack = PhotoStack(id: "stack-1", memberIDs: ["s1", "s2", "s3"], coverID: "s2", isCoverChosen: false)
        let index = PhotoStackIndex([stack])
        let paging = StackPaging(order: ["p1", "s3", "s2", "s1", "p2"], stacks: index)

        var walked: [String] = []
        var cursor: String? = paging.orderedItemIDs.first
        while let current = cursor {
            walked.append(current)
            cursor = paging.neighbour(of: current, offset: 1)
        }

        XCTAssertEqual(paging.orderedItemIDs, ["p1", "s1", "s2", "s3", "p2"])
        XCTAssertEqual(walked, paging.orderedItemIDs)
        for (idx, id) in paging.orderedItemIDs.enumerated() {
            XCTAssertEqual(paging.orderedIndex(of: id), idx)
        }
        XCTAssertNil(paging.orderedIndex(of: "missing"))
    }
}
