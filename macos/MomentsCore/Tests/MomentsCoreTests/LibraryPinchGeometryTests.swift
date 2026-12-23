import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import MomentsCore
import XCTest

final class LibraryPinchGeometryTests: XCTestCase {
    func testWindowLayoutBoundsWorkIndependentlyOfLibrarySize() {
        // 50,000 photos in one section: only rows near the anchor are laid out.
        let sections = [LibraryPinchSectionSpec(photoCount: 50_000, headerHeight: 38)]
        let anchor = LibraryPinchAnchor(section: 0, item: 25_000, fraction: CGPoint(x: 0.5, y: 0.5))
        var footerCalls = 0
        let printLayout = LibraryPinchWindowLayout.build(
            sections: sections,
            anchor: anchor,
            columns: 4,
            gridWidth: 1_100,
            maxUpDistance: 900,
            maxDownDistance: 900,
            footerHeight: { _, _ in
                footerCalls += 1
                return 54
            }
        )
        XCTAssertFalse(printLayout.reachedTop)
        XCTAssertFalse(printLayout.reachedBottom)
        XCTAssertLessThan(printLayout.tiles.count, 100, "Print window should only materialize nearby rows")
        XCTAssertLessThan(footerCalls, 100, "Footer measurement should only touch materialized nearby rows")
        XCTAssertTrue(printLayout.tiles.contains { $0.section == 0 && $0.item == 25_000 })

        // Compact layout at 15 columns never asks for footer heights and respects maxTiles cap.
        var compactFooterCalls = 0
        let compactLayout = LibraryPinchWindowLayout.build(
            sections: sections,
            anchor: anchor,
            columns: 15,
            gridWidth: 1_100,
            maxUpDistance: 900,
            maxDownDistance: 900,
            maxTiles: 500,
            footerHeight: { _, _ in
                compactFooterCalls += 1
                return 0
            }
        )
        XCTAssertEqual(compactFooterCalls, 0)
        XCTAssertLessThanOrEqual(compactLayout.tiles.count, 515)
        XCTAssertTrue(compactLayout.tiles.contains { $0.section == 0 && $0.item == 25_000 })
    }

    func testPrintRowHeightMatchesTallestFooterInRow() {
        let sections = [LibraryPinchSectionSpec(photoCount: 8, headerHeight: 38)]
        let anchor = LibraryPinchAnchor(section: 0, item: 0, fraction: CGPoint(x: 0.5, y: 0.5))
        let layout = LibraryPinchWindowLayout.build(
            sections: sections,
            anchor: anchor,
            columns: 4,
            gridWidth: 1_000,
            maxUpDistance: 1_200,
            maxDownDistance: 1_200,
            footerHeight: { _, item in
                item == 2 ? 110 : 40
            }
        )
        let row0 = layout.tiles.filter { $0.item < 4 }
        let row1 = layout.tiles.filter { $0.item >= 4 }
        XCTAssertEqual(row0.count, 4)
        XCTAssertEqual(row1.count, 4)
        let expectedRow0Height = layout.thumbnailHeight + LibraryPinchWindowLayout.printFooterTopGap + 110
        XCTAssertEqual(row0[0].rowHeight, expectedRow0Height, accuracy: 1e-6)
        XCTAssertEqual(Double(row1[0].thumbnailFrame.minY), expectedRow0Height + layout.rowSpacing, accuracy: 1e-6)
        // Top-aligned thumbnails in row 0 all share minY = 0 even with different footer heights.
        for tile in row0 {
            XCTAssertEqual(Double(tile.thumbnailFrame.minY), 0, accuracy: 1e-6)
        }
    }

    func testMultiSectionSpacingAndTopBottomDetection() {
        let sections = [
            LibraryPinchSectionSpec(photoCount: 3, headerHeight: 40),
            LibraryPinchSectionSpec(photoCount: 4, headerHeight: 50)
        ]
        let anchor = LibraryPinchAnchor(section: 1, item: 1, fraction: CGPoint(x: 0.25, y: 0.75))
        let layout = LibraryPinchWindowLayout.build(
            sections: sections,
            anchor: anchor,
            columns: 6,
            gridWidth: 630,
            topPadding: 24,
            bottomPadding: 24,
            topContentHeight: 100,
            sectionSpacing: 34,
            maxUpDistance: 1_000,
            maxDownDistance: 1_000
        )
        XCTAssertTrue(layout.reachedTop)
        XCTAssertTrue(layout.reachedBottom)
        XCTAssertEqual(layout.headers.count, 2)
        // Section 1 header sits directly above anchor row (y = 0).
        XCTAssertEqual(Double(layout.headers[1].frame.maxY), 0, accuracy: 1e-6)
        XCTAssertEqual(Double(layout.headers[1].frame.minY), -50, accuracy: 1e-6)
        // Section 0 single row sits sectionSpacing (34) above section 1 header.
        let sec0Tiles = layout.tiles.filter { $0.section == 0 }
        XCTAssertEqual(sec0Tiles.count, 3)
        XCTAssertEqual(Double(sec0Tiles[0].thumbnailFrame.maxY), -50 - 34, accuracy: 1e-6)
        // Section 0 header sits directly above section 0 row.
        XCTAssertEqual(Double(layout.headers[0].frame.maxY), Double(sec0Tiles[0].thumbnailFrame.minY), accuracy: 1e-6)
        // Top of content includes people strip (100) + topPadding (24).
        XCTAssertEqual(layout.contentTopY!, Double(layout.headers[0].frame.minY) - 124, accuracy: 1e-6)
        // Bottom of content includes sectionSpacing (34) + bottomPadding (24).
        XCTAssertEqual(layout.contentBottomY!, layout.thumbnailHeight + 34 + 24, accuracy: 1e-6)
    }

    /// The photo under the pointer stays exactly under it on the way from any
    /// step to any other, as `LibraryPinch` draws it: before `GridLead` this
    /// one was up to 610 points off sideways (maple 2026-12-22).
    func testThePinchedPhotoStaysUnderThePointerSidewaysAcrossSteps() {
        let gridWidth = 892.0
        let steps = [3, 4, 5, 6, 8, 10]
        for (from, to, photos) in [(4, 8, 11), (8, 4, 11), (3, 10, 40), (10, 3, 40), (4, 6, 2)] {
            for item in 0..<photos {
                let start = LibraryPinchZoom.photoWidth(columns: from, gridWidth: gridWidth)
                let end = LibraryPinchZoom.photoWidth(columns: to, gridWidth: gridWidth)
                let anchor = LibraryPinchAnchor(section: 1, item: item, fraction: CGPoint(x: 0.3, y: 0.5))
                func layout(_ columns: Int, _ blanks: Int) -> LibraryPinchWindowLayout {
                    LibraryPinchWindowLayout.build(
                        sections: [5, photos, 7].map { LibraryPinchSectionSpec(photoCount: $0, headerHeight: 38) },
                        anchor: anchor, columns: columns, gridWidth: gridWidth,
                        lead: (section: 1, blanks: blanks), maxUpDistance: 900, maxDownDistance: 900
                    )
                }
                let pointer = CGPoint(x: Double(layout(from, 0).anchorPoint.x), y: 300)
                var columns = from
                for tick in 0...20 {
                    let width = start * pow(end / start, Double(tick) / 20)
                    columns = LibraryPinchZoom.layoutStep(forWidth: width, current: columns, steps: steps, gridWidth: gridWidth)
                    let lead = LibraryPinchWindowLayout.lead(
                        keeping: anchor, atX: Double(pointer.x), sectionID: "b", columns: columns, gridWidth: gridWidth
                    )
                    let shown = layout(columns, columns == from ? 0 : lead.blanks)
                    let scale = width / shown.photoWidth
                    let drawn = shown.viewportPoint(of: anchor, scale: scale, pointer: pointer)
                    XCTAssertEqual(Double(drawn?.x ?? -1), Double(pointer.x), accuracy: 1e-6)
                    // At rest the photo is in the column nearest the pointer.
                    let pitch = shown.photoWidth + shown.colSpacing
                    XCTAssertLessThanOrEqual(abs(Double(shown.anchorPoint.x - pointer.x)), pitch * 0.8, "\(from) to \(columns), photo \(item)")
                }
            }
        }
    }

    /// Fingers just lifted from 4 to 8 a row leave paper at the left until the
    /// grid has glided to rest: a click there picks the photo that rests
    /// there, one on a drawn photo picks that photo, and the margin none.
    func testAClickOnThePaperOfAGlidePicksThePhotoThatRestsThere() throws {
        let gridWidth = 892.0
        var clicksOnPaper = 0
        for item in 40..<48 {
            let anchor = LibraryPinchAnchor(section: 0, item: item, fraction: CGPoint(x: 0.5, y: 0.5))
            func layout(_ columns: Int, _ blanks: Int) -> LibraryPinchWindowLayout {
                LibraryPinchWindowLayout.build(
                    sections: [LibraryPinchSectionSpec(photoCount: 200, headerHeight: 38)],
                    anchor: anchor, columns: columns, gridWidth: gridWidth,
                    lead: (section: 0, blanks: blanks), maxUpDistance: 900, maxDownDistance: 900
                )
            }
            let pointer = CGPoint(x: Double(layout(4, 0).anchorPoint.x), y: 300)
            let lead = LibraryPinchWindowLayout.lead(
                keeping: anchor, atX: Double(pointer.x), sectionID: "a", columns: 8, gridWidth: gridWidth
            )
            let resting = layout(8, lead.blanks)
            let restingPointer = CGPoint(x: Double(resting.anchorPoint.x), y: 300)
            let first = try XCTUnwrap(resting.tiles.first { ($0.item + lead.blanks) % 8 == 0 && $0.item > item - 8 && $0.item <= item })
            let restingOrigin = resting.layerOrigin(scale: 1, pointer: restingPointer)
            func click(_ x: Double, _ y: Double = 300) -> Int? {
                resting.tile(
                    clickedAt: CGPoint(x: x, y: y), scale: 1.02, pointer: pointer,
                    resting: resting, restingPointer: restingPointer
                )?.item
            }
            let x = Double(first.thumbnailFrame.minX) + 4
            if resting.tile(atViewportPoint: CGPoint(x: x, y: 300), scale: 1.02, pointer: pointer) == nil {
                clicksOnPaper += 1
                XCTAssertEqual(click(x), first.item, "photo \(item)")
                XCTAssertNil(click(Double(first.thumbnailFrame.minX) - 1), "the margin")
                let gap = Double(restingOrigin.y) + Double(first.thumbnailFrame.maxY) + 3
                XCTAssertNil(click(x, gap), "between two rows")
            }
            XCTAssertEqual(click(Double(pointer.x)), item)
        }
        XCTAssertGreaterThan(clicksOnPaper, 0)
    }

    /// Photos that arrive or leave during a pinch change the photo's number,
    /// not its column.
    func testALeadFollowsAPhotoWhoseNumberChanges() {
        for blanks in 0..<6 {
            let lead = GridLead(sectionID: "a", columns: 6, blanks: blanks)
            for new in [0, 12, 13, 14, 19] {
                XCTAssertEqual((new + lead.following(from: 13, to: new).blanks) % 6, (13 + blanks) % 6)
            }
            XCTAssertEqual(lead.following(from: 13, to: 13), lead)
        }
    }

    /// Empty places only shift the one chapter: its photos stay in order, a
    /// row holds no more than its columns, and the chapters round it start at
    /// the left as before.
    func testALeadShiftsOnlyItsOwnChapter() {
        let layout = LibraryPinchWindowLayout.build(
            sections: [7, 9, 4].map { LibraryPinchSectionSpec(photoCount: $0, headerHeight: 40) },
            anchor: LibraryPinchAnchor(section: 1, item: 0, fraction: .zero),
            columns: 6, gridWidth: 630, lead: (section: 1, blanks: 4), maxUpDistance: 2_000, maxDownDistance: 2_000
        )
        func columns(_ section: Int) -> [Int] {
            layout.tiles.filter { $0.section == section }.sorted { $0.item < $1.item }.map {
                Int(((Double($0.thumbnailFrame.minX) - 34) / (layout.photoWidth + 6)).rounded())
            }
        }
        XCTAssertEqual(columns(0), [0, 1, 2, 3, 4, 5, 0])
        XCTAssertEqual(columns(1), [4, 5, 0, 1, 2, 3, 4, 5, 0])
        XCTAssertEqual(columns(2), [0, 1, 2, 3])
        let rows = Set(layout.tiles.filter { $0.section == 1 }.map { $0.thumbnailFrame.minY })
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(layout.reachedTop && layout.reachedBottom)
    }

    func testRestingPointerYClampsAtTopAndBottomAndPinsShortLibraryToTop() {
        let shortSections = [LibraryPinchSectionSpec(photoCount: 6, headerHeight: 38)]
        let anchor = LibraryPinchAnchor(section: 0, item: 2, fraction: CGPoint(x: 0.5, y: 0.5))
        let shortLayout = LibraryPinchWindowLayout.build(
            sections: shortSections,
            anchor: anchor,
            columns: 6,
            gridWidth: 630,
            maxUpDistance: 800,
            maxDownDistance: 800
        )
        // Entire short library fits inside an 800 pt viewport -> pinned to top.
        let pinnedY = shortLayout.clampedRestingPointerY(wantedY: 500, viewportHeight: 800, insetTop: 0, insetBottom: 0)
        XCTAssertEqual(pinnedY, Double(shortLayout.anchorPoint.y) - shortLayout.contentTopY!, accuracy: 1e-6)

        // Tall library near top clamps so contentTopY never drops below insetTop.
        let tallSections = [LibraryPinchSectionSpec(photoCount: 200, headerHeight: 38)]
        let topLayout = LibraryPinchWindowLayout.build(
            sections: tallSections,
            anchor: anchor,
            columns: 6,
            gridWidth: 630,
            maxUpDistance: 800,
            maxDownDistance: 800
        )
        let topClamped = topLayout.clampedRestingPointerY(wantedY: 500, viewportHeight: 800, insetTop: 0, insetBottom: 0)
        XCTAssertEqual(topClamped, Double(topLayout.anchorPoint.y) - topLayout.contentTopY!, accuracy: 1e-6)
    }

    func testVisualAnchorRoundTripsForInterruptedSettle() {
        let sections = [LibraryPinchSectionSpec(photoCount: 40, headerHeight: 38)]
        let anchor = LibraryPinchAnchor(section: 0, item: 10, fraction: CGPoint(x: 0.5, y: 0.5))
        let layout = LibraryPinchWindowLayout.build(
            sections: sections,
            anchor: anchor,
            columns: 5,
            gridWidth: 1_000,
            maxUpDistance: 800,
            maxDownDistance: 800
        )
        let pointer = CGPoint(x: 500, y: 400)
        let scale = 1.12
        let origin = layout.layerOrigin(scale: scale, pointer: pointer)
        let targetTile = layout.tiles.first { $0.item == 12 }!
        let vpPoint = CGPoint(
            x: Double(origin.x) + scale * (Double(targetTile.thumbnailFrame.minX) + 0.3 * Double(targetTile.thumbnailFrame.width)),
            y: Double(origin.y) + scale * (Double(targetTile.thumbnailFrame.minY) + 0.7 * Double(targetTile.thumbnailFrame.height))
        )
        let picked = layout.visualAnchor(atViewportPoint: vpPoint, scale: scale, pointer: pointer)
        XCTAssertEqual(picked?.section, 0)
        XCTAssertEqual(picked?.item, 12)
        XCTAssertEqual(Double(picked?.fraction.x ?? -1), 0.3, accuracy: 1e-6)
        XCTAssertEqual(Double(picked?.fraction.y ?? -1), 0.7, accuracy: 1e-6)
    }

    func testCrossfadeCurveMatchesMacMoveTempo() {
        XCTAssertEqual(LibraryPinchCrossfadeCurve.duration, 0.30, accuracy: 1e-9)
        XCTAssertEqual(LibraryPinchCrossfadeCurve.outgoingOpacity(elapsed: 0), 1.0, accuracy: 1e-9)
        XCTAssertGreaterThan(LibraryPinchCrossfadeCurve.outgoingOpacity(elapsed: 0.15), 0.1)
        XCTAssertLessThan(LibraryPinchCrossfadeCurve.outgoingOpacity(elapsed: 0.15), 0.5)
        XCTAssertEqual(LibraryPinchCrossfadeCurve.outgoingOpacity(elapsed: 0.30), 0.0, accuracy: 1e-9)
        XCTAssertTrue(LibraryPinchCrossfadeCurve.isDone(elapsed: 0.30))
        XCTAssertFalse(LibraryPinchCrossfadeCurve.isDone(elapsed: 0.15))
    }

    func testLazyHeaderHeightMeasuresOnlyVisitedSections() {
        let sections = (0..<200).map { _ in LibraryPinchSectionSpec(photoCount: 30, headerHeight: 0) }
        var measuredSections: Set<Int> = []
        let layout = LibraryPinchWindowLayout.build(
            sections: sections,
            anchor: LibraryPinchAnchor(section: 100, item: 15, fraction: CGPoint(x: 0.5, y: 0.5)),
            columns: 5,
            gridWidth: 1_000,
            maxUpDistance: 700,
            maxDownDistance: 700,
            headerHeight: { sec in
                measuredSections.insert(sec)
                return 48
            }
        )
        XCTAssertFalse(layout.headers.isEmpty)
        XCTAssertLessThanOrEqual(measuredSections.count, 4, "Lazy header callback should visit only sections near anchor")
        for header in layout.headers {
            XCTAssertEqual(Double(header.frame.height), 48, accuracy: 1e-6)
        }
    }

    func testFingerWidthStartWidthPreservesMidScaleOnInterrupt() {
        let steps = [3, 4, 5, 6, 8, 10, 12]
        let gridWidth = 1_000.0
        let col6 = LibraryPinchZoom.photoWidth(columns: 6, gridWidth: gridWidth)
        let midScale = col6 * 1.12
        let atOne = LibraryPinchZoom.fingerWidth(
            startWidth: midScale,
            magnification: 1.0,
            steps: steps,
            gridWidth: gridWidth
        )
        XCTAssertEqual(atOne, midScale, accuracy: 1e-6)
    }

    func testPrewarmTargetCompactStaysActiveAcrossTierCrossAndCompactZoomOut() {
        let start = 200.0
        // Stationary / inside ±2% deadband never starts prewarm.
        XCTAssertNil(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 6, width: start, startWidth: start))
        XCTAssertNil(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 6, width: start * 1.015, startWidth: start))
        XCTAssertNil(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 4, width: start * 0.985, startWidth: start))

        // Zooming out from print (4 -> 5 -> 6 -> 8): stays `true` BEFORE and AFTER crossing 5->6.
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 4, width: start * 0.95, startWidth: start), true)
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 5, width: start * 0.85, startWidth: start), true)
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 6, width: start * 0.72, startWidth: start), true)
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 8, width: start * 0.55, startWidth: start), true)

        // Zooming out deeper inside compact (6 -> 8 -> 12): continuously prewarms compact bitmaps.
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 6, width: start * 0.90, startWidth: start), true)
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 12, width: start * 0.50, startWidth: start), true)

        // Zooming in from compact (8 -> 6 -> 5 -> 4): stays `false` BEFORE and AFTER crossing 6->5.
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 8, width: start * 1.08, startWidth: start), false)
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 6, width: start * 1.25, startWidth: start), false)
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 5, width: start * 1.45, startWidth: start), false)
        XCTAssertEqual(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 4, width: start * 1.80, startWidth: start), false)

        // Very dense compact (12 -> 10) waits until approaching print tiers (<= 8).
        XCTAssertNil(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 12, width: start * 1.10, startWidth: start))
        XCTAssertNil(LibraryPinchZoom.prewarmTargetCompact(activeColumns: 10, width: start * 1.20, startWidth: start))
    }
}
