import Foundation
@testable import MomentsCore
import XCTest

final class MomentsGridGeometryTests: XCTestCase {
    private let width: Double = 402
    private let sections: [MomentsGridGeometry.Section] = [
        .init(photoCount: 7, headerHeight: 40),
        .init(photoCount: 3, headerHeight: 30),
        .init(photoCount: 0, headerHeight: 30),
        .init(photoCount: 25, headerHeight: 52),
    ]

    private func geometry(_ tier: MomentsGridZoomTier, blanks: Int = 0) -> MomentsGridGeometry {
        var sections = sections
        sections[3].blanks = blanks
        return MomentsGridGeometry(tier: tier, width: width, top: 100, bottom: 32, sections: sections)
    }

    /// Between any two tiers the pinched photo lands in the column nearest
    /// the fingers; without a lead it went up to 278 points sideways once
    /// they lifted (maple 2026-12-22).
    func testAPinchedPhotoKeepsItsColumnBetweenTiers() {
        for from in MomentsGridZoomTier.allCases {
            for to in MomentsGridZoomTier.allCases where to != from {
                for item in 0..<25 {
                    let anchor = MomentsGridAnchor(section: 3, item: item, fraction: CGPoint(x: 0.5, y: 0.5))
                    let fingers = Double(geometry(from).point(of: anchor).x)
                    let lead = geometry(to).lead(keeping: anchor, atX: fingers, sectionID: "d")
                    let grid = geometry(to, blanks: lead.blanks)
                    let half: Double = (grid.tileSide + to.gridSpacing) / 2
                    XCTAssertLessThanOrEqual(abs(Double(grid.point(of: anchor).x) - fingers), half + 1e-6, "\(from) to \(to), photo \(item)")
                }
            }
        }
    }

    func testBlanksShiftFramesRowsAndWhatIsUnderAPoint() {
        let grid = geometry(.fiveColumns, blanks: 4)
        let plain = geometry(.fiveColumns)
        XCTAssertEqual(grid.itemFrame(section: 3, item: 0), plain.itemFrame(section: 3, item: 4))
        XCTAssertEqual(grid.itemFrame(section: 1, item: 2), plain.itemFrame(section: 1, item: 2), "other chapters stay")
        // 25 photos and 4 empty places need six rows, one more than before.
        XCTAssertEqual(grid.rowCount(inSection: 3), 6)
        XCTAssertEqual(grid.contentHeight - plain.contentHeight, grid.tileSide + 2, accuracy: 1e-6)
        for item in 0..<25 {
            let frame: CGRect = grid.itemFrame(section: 3, item: item)
            XCTAssertEqual(grid.anchor(at: CGPoint(x: frame.midX, y: frame.midY))?.item, item)
            XCTAssertTrue(grid.items(inSection: 3, meeting: Double(frame.midY), Double(frame.midY)).contains(item))
        }
        // An empty place answers with the nearest photo, the first.
        let first: CGRect = grid.itemFrame(section: 3, item: 0)
        XCTAssertEqual(grid.anchor(at: CGPoint(x: 10, y: first.midY))?.item, 0)
        XCTAssertEqual(grid.items(inSection: 3, meeting: Double(first.midY), Double(first.midY)), 0..<1)
    }

    func testALeadHoldsForOneChapterInOneTierAndIsLessThanARow() {
        let lead = GridLead(sectionID: "a", columns: 5, keeping: 7, atColumn: 4.4)
        XCTAssertEqual(lead.blanks(in: "a", columns: 5), 2, "photo 7 goes from the third column to the fifth")
        XCTAssertEqual(lead.blanks(in: "a", columns: 3), 0)
        XCTAssertEqual(lead.blanks(in: "b", columns: 5), 0)
        XCTAssertEqual(GridLead(sectionID: "a", columns: 5, keeping: 0, atColumn: 99).blanks, 4)
        XCTAssertEqual(GridLead(sectionID: "a", columns: 5, keeping: 8, atColumn: -3).blanks, 2)
        XCTAssertNil(GridLead(sectionID: "a", columns: 1, keeping: 8, atColumn: 0).ifAny)
        XCTAssertNil(GridLead(sectionID: "a", columns: 5, keeping: 0, atColumn: .nan).ifAny)
    }

    func testFramesFollowTheTierAndTheSections() {
        let grid = geometry(.threeColumns)
        let side: Double = (402 - 32 - 8) / 3
        XCTAssertEqual(grid.tileSide, side, accuracy: 1e-9)
        XCTAssertEqual(grid.headerFrame(section: 0), CGRect(x: 0, y: 100, width: 402, height: 40))
        let fifth: CGRect = grid.itemFrame(section: 0, item: 4)
        XCTAssertEqual(Double(fifth.minX), 16 + side + 4, accuracy: 1e-9)
        XCTAssertEqual(Double(fifth.minY), 100 + 40 + 10 + side + 4, accuracy: 1e-9)
        // Seven photos make three rows; the next section starts 24 below.
        let firstEnd: Double = 150 + 3 * side + 2 * 4
        XCTAssertEqual(Double(grid.headerFrame(section: 1).minY), firstEnd + 24, accuracy: 1e-9)
        let last: CGRect = grid.itemFrame(section: 3, item: 24)
        XCTAssertEqual(grid.contentHeight, Double(last.maxY) + 32, accuracy: 1e-9)
    }

    func testOnlyWhatMeetsAStretchIsAskedFor() {
        for tier in MomentsGridZoomTier.allCases {
            let grid = geometry(tier)
            var generator = SystemRandomNumberGenerator()
            for _ in 0..<300 {
                let minY = Double.random(in: -50...(grid.contentHeight + 50), using: &generator)
                let maxY = minY + Double.random(in: 0...400, using: &generator)
                let sectionRange: Range<Int> = grid.sections(meeting: minY, maxY)
                for section in 0..<grid.sectionCount {
                    let top = Double(grid.headerFrame(section: section).minY)
                    let count = grid.photoCount(inSection: section)
                    let bottom = count == 0
                        ? grid.gridTop(section: section)
                        : Double(grid.itemFrame(section: section, item: count - 1).maxY)
                    let meets = bottom >= minY && top <= maxY
                    XCTAssertEqual(sectionRange.contains(section), meets, "\(tier) section \(section) in \(minY)…\(maxY)")
                    let items: Range<Int> = grid.items(inSection: section, meeting: minY, maxY)
                    for item in 0..<count {
                        let frame = grid.itemFrame(section: section, item: item)
                        let shows = Double(frame.maxY) >= minY && Double(frame.minY) <= maxY
                        XCTAssertEqual(items.contains(item), shows, "\(tier) \(section)/\(item) in \(minY)…\(maxY)")
                    }
                }
            }
        }
    }

    func testTheAnchorIsThePhotoUnderTheFingersInEveryTier() {
        let three = geometry(.threeColumns)
        let frame: CGRect = three.itemFrame(section: 3, item: 10)
        let point = CGPoint(x: frame.minX + frame.width * 0.25, y: frame.minY + frame.height * 0.75)
        let anchor = try? XCTUnwrap(three.anchor(at: point))
        XCTAssertEqual(anchor?.section, 3)
        XCTAssertEqual(anchor?.item, 10)
        XCTAssertEqual(Double(anchor?.fraction.x ?? 0), 0.25, accuracy: 1e-9)
        XCTAssertEqual(Double(anchor?.fraction.y ?? 0), 0.75, accuracy: 1e-9)
        guard let anchor else { return }
        for tier in MomentsGridZoomTier.allCases {
            let grid = geometry(tier)
            let there: CGPoint = grid.point(of: anchor)
            let tile: CGRect = grid.itemFrame(section: 3, item: 10)
            XCTAssertEqual(Double(there.x), Double(tile.minX) + 0.25 * grid.tileSide, accuracy: 1e-9)
            XCTAssertEqual(Double(there.y), Double(tile.minY) + 0.75 * grid.tileSide, accuracy: 1e-9)
        }
    }

    func testAPinchOffThePhotosHoldsTheNearestOne() {
        let grid = geometry(.fiveColumns)
        // On the page's own header: the first photo of the first section.
        XCTAssertEqual(grid.anchor(at: CGPoint(x: 5, y: 10))?.item, 0)
        // On a header: its section's first row, under the fingers' column.
        let header: CGRect = grid.headerFrame(section: 3)
        let column3 = Double(grid.itemFrame(section: 3, item: 3).midX)
        let onHeader = grid.anchor(at: CGPoint(x: column3, y: Double(header.midY)))
        XCTAssertEqual(onHeader?.section, 3)
        XCTAssertEqual(onHeader?.item, 3)
        // Past the last photo of a short row: the last photo.
        let short: CGRect = grid.itemFrame(section: 1, item: 2)
        let pastEnd = grid.anchor(at: CGPoint(x: 395, y: Double(short.midY)))
        XCTAssertEqual(pastEnd?.section, 1)
        XCTAssertEqual(pastEnd?.item, 2)
        // A section without photos hands over to a neighbour.
        let empty: CGRect = grid.headerFrame(section: 2)
        XCTAssertNotEqual(grid.anchor(at: CGPoint(x: 100, y: Double(empty.midY)))?.section, 2)
        XCTAssertNil(MomentsGridGeometry(tier: .threeColumns, width: 402, top: 0, bottom: 0, sections: []).anchor(at: .zero))
    }

    func testScrollingStaysWithinTheContent() {
        let grid = geometry(.threeColumns)
        XCTAssertEqual(grid.offset(putting: 10, at: 400, viewportHeight: 874, insetTop: 150, insetBottom: 80), -150)
        let far: Double = grid.offset(putting: grid.contentHeight, at: 0, viewportHeight: 874, insetTop: 150, insetBottom: 80)
        XCTAssertEqual(far, max(-150, grid.contentHeight - 874 + 80), accuracy: 1e-9)
        XCTAssertEqual(grid.offset(putting: 600, at: 300, viewportHeight: 200, insetTop: 0, insetBottom: 0), 300, accuracy: 1e-9)
    }

    func testTheDenserTierFadesInBetweenTwoTiers() {
        let three: Double = MomentsGridZoomTier.threeColumns.tileSide(gridWidth: width)
        let five: Double = MomentsGridZoomTier.fiveColumns.tileSide(gridWidth: width)
        let atThree = MomentsGridPinchBlend(tileSide: three, gridWidth: width)
        XCTAssertEqual(atThree.base, .threeColumns)
        XCTAssertEqual(atThree.baseOpacity, 1, accuracy: 1e-9)
        XCTAssertEqual(atThree.overlayOpacity, 0, accuracy: 1e-9)
        let middle = MomentsGridPinchBlend(tileSide: (three * five).squareRoot(), gridWidth: width)
        XCTAssertEqual(middle.base, .threeColumns)
        XCTAssertEqual(middle.overlay, .fiveColumns)
        XCTAssertEqual(middle.overlayOpacity, 0.5, accuracy: 1e-9)
        let atFive = MomentsGridPinchBlend(tileSide: five, gridWidth: width)
        XCTAssertEqual(atFive.base, .fiveColumns)
        XCTAssertEqual(atFive.overlayOpacity, 0, accuracy: 1e-9)
        var previous = -1.0
        for step in 0...40 {
            let side = three * pow(five / three, Double(step) / 40)
            let blend = MomentsGridPinchBlend(tileSide: side, gridWidth: width)
            let shown: Double = blend.base == .threeColumns ? blend.overlayOpacity : 1
            XCTAssertGreaterThanOrEqual(shown, previous - 1e-9, "the fade only goes one way")
            previous = shown
        }
        let past = MomentsGridPinchBlend(tileSide: 1000, gridWidth: width)
        XCTAssertEqual(past.base, .oneColumn)
        XCTAssertNil(past.overlay)
        let under = MomentsGridPinchBlend(tileSide: 10, gridWidth: width)
        XCTAssertEqual(under.base, .nineColumns)
        XCTAssertNil(under.overlay)
    }

    /// The sparser tier stays opaque under the fading one, so the page
    /// never shows through more than 5 % where both have a photo (the
    /// review of #585: a plain crossfade let 12 % through midway).
    func testTheSparserTierStaysUnderTheFade() {
        let three: Double = MomentsGridZoomTier.threeColumns.tileSide(gridWidth: width)
        let five: Double = MomentsGridZoomTier.fiveColumns.tileSide(gridWidth: width)
        var previousBase = 1.0
        for step in 0...80 {
            let side = three * pow(five / three, Double(step) / 80)
            let blend = MomentsGridPinchBlend(tileSide: side, gridWidth: width)
            guard blend.base == .threeColumns, blend.overlay != nil else { continue }
            let through: Double = (1 - blend.baseOpacity) * (1 - blend.overlayOpacity)
            XCTAssertLessThanOrEqual(through, 0.05 + 1e-9, "the page shows through at step \(step)")
            if blend.overlayOpacity <= 1 - MomentsGridPinchBlend.baseFadeSpan {
                XCTAssertEqual(blend.baseOpacity, 1, accuracy: 1e-9)
            }
            XCTAssertLessThanOrEqual(blend.baseOpacity, previousBase + 1e-9, "the sparser tier only fades out")
            previousBase = blend.baseOpacity
        }
        XCTAssertEqual(MomentsGridPinchBlend(base: .threeColumns, overlay: .fiveColumns, overlayOpacity: 1).baseOpacity, 0)
        XCTAssertEqual(MomentsGridPinchBlend(base: .threeColumns, overlay: nil, overlayOpacity: 0).baseOpacity, 1)
    }

    func testTheSettleGlidesWithoutOvershoot() {
        XCTAssertEqual(MomentsGridSettleCurve.progress(elapsed: 0, duration: 0.35), 0)
        var previous = 0.0
        for step in 1...70 {
            let value = MomentsGridSettleCurve.progress(elapsed: Double(step) * 0.01, duration: 0.35)
            XCTAssertGreaterThanOrEqual(value, previous)
            XCTAssertLessThanOrEqual(value, 1)
            previous = value
        }
        XCTAssertTrue(MomentsGridSettleCurve.isDone(elapsed: 0.7, duration: 0.35))
        XCTAssertFalse(MomentsGridSettleCurve.isDone(elapsed: 0.1, duration: 0.35))
        XCTAssertEqual(MomentsGridSettleCurve.progress(elapsed: 1, duration: 0), 1)
        XCTAssertEqual(MomentsGridSettleCurve.tileSide(from: 40, to: 160, progress: 0.5), 80, accuracy: 1e-9)
        XCTAssertEqual(MomentsGridSettleCurve.tileSide(from: 40, to: 160, progress: 1), 160, accuracy: 1e-9)
    }
}
