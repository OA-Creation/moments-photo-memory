import XCTest
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import MomentsCore

final class ChapterSheetPathTests: XCTestCase {
    private let card = CGRect(x: 240, y: 270, width: 880, height: 181)
    private let page = CGRect(x: 200, y: 0, width: 960, height: 800)
    private let front = CGRect(x: 290, y: 302, width: 149, height: 118)
    private let cover = CGRect(x: 200, y: 0, width: 943, height: 320)
    /// The page's own corner is below the title bar, the cover's is not.
    private let origin = CGPoint(x: 200, y: 52)

    private func path() throws -> ChapterSheetPath {
        try XCTUnwrap(ChapterSheetPath(card: card, page: page, print: front, cover: cover))
    }

    /// Where a point of the open page is drawn at `progress`.
    private func drawn(_ point: CGPoint, _ path: ChapterSheetPath, at progress: Double) -> CGPoint {
        let scale = path.scale(at: progress)
        let shift = path.shift(at: progress, origin: origin)
        return CGPoint(
            x: origin.x + scale * (point.x - origin.x) + shift.width,
            y: origin.y + scale * (point.y - origin.y) + shift.height
        )
    }

    func testStartsAsTheCardAndEndsAsThePageAtRest() throws {
        let path = try path()
        XCTAssertEqual(path.sheet(at: 0), card)
        XCTAssertEqual(path.photo(at: 0), front)
        XCTAssertEqual(path.contentOpacity(at: 0), 0)
        XCTAssertEqual(path.sheet(at: 1), page)
        XCTAssertEqual(path.photo(at: 1), cover)
        XCTAssertEqual(path.scale(at: 1), 1)
        XCTAssertEqual(path.shift(at: 1, origin: origin).width, 0, accuracy: 1e-9)
        XCTAssertEqual(path.shift(at: 1, origin: origin).height, 0, accuracy: 1e-9)
        XCTAssertEqual(path.contentOpacity(at: 1), 1)
    }

    func testThePageHangsOnThePhotoAllTheWay() throws {
        let path = try path()
        for step in 0...20 {
            let progress = Double(step) / 20
            let photo = path.photo(at: progress)
            let left = drawn(CGPoint(x: cover.minX, y: cover.maxY), path, at: progress)
            let right = drawn(CGPoint(x: cover.maxX, y: cover.maxY), path, at: progress)
            XCTAssertEqual(left.x, photo.minX, accuracy: 1e-6)
            XCTAssertEqual(left.y, photo.maxY, accuracy: 1e-6)
            XCTAssertEqual(right.x, photo.maxX, accuracy: 1e-6)
        }
    }

    func testStaysWithinItsEndsAndOnlyGrows() throws {
        let path = try path()
        XCTAssertEqual(path.sheet(at: 1.2), page)
        XCTAssertEqual(path.sheet(at: -0.2), card)
        var last = path.sheet(at: 0)
        for step in 1...20 {
            let next = path.sheet(at: Double(step) / 20)
            XCTAssertLessThan(next.minX, last.minX)
            XCTAssertLessThan(next.minY, last.minY)
            XCTAssertGreaterThan(next.maxX, last.maxX)
            XCTAssertGreaterThan(next.maxY, last.maxY)
            last = next
        }
    }

    func testThePaperCoversTheCardBeforeThePageIsFullyIn() throws {
        let path = try path()
        XCTAssertEqual(path.sheetOpacity(at: 0), 0)
        XCTAssertEqual(path.sheetOpacity(at: 0.1), 0.5, accuracy: 1e-9)
        XCTAssertEqual(path.sheetOpacity(at: 0.2), 1, accuracy: 1e-9)
        XCTAssertLessThan(path.contentOpacity(at: 0.2), 1)
    }

    func testACoverFoundElsewhereMidwayIsReachedWithoutAJump() throws {
        var path = try path()
        let wider = CGRect(x: 200, y: 0, width: 960, height: 320)
        let before = path.photo(at: 0.4)
        path.settle(on: wider, at: 0.4)
        XCTAssertEqual(path.photo(at: 0.4), before)
        let halfway = path.photo(at: 0.7)
        path.settle(on: cover, at: 0.7)
        XCTAssertEqual(path.photo(at: 0.7).width, halfway.width, accuracy: 1e-9)
        path.settle(on: wider, at: 0.9)
        XCTAssertEqual(path.photo(at: 1).width, 960, accuracy: 1e-9)
        XCTAssertEqual(path.scale(at: 1), 1, accuracy: 1e-9)
        XCTAssertEqual(path.photo(at: 0), front, "Turned back, it still ends on the card")
        for step in 0...20 {
            let progress = Double(step) / 20
            let right = drawn(CGPoint(x: wider.maxX, y: wider.maxY), path, at: progress)
            XCTAssertEqual(right.x, path.photo(at: progress).maxX, accuracy: 1e-6)
            XCTAssertEqual(right.y, path.photo(at: progress).maxY, accuracy: 1e-6)
        }
    }

    func testNoPathWithoutACardInSight() {
        XCTAssertNil(ChapterSheetPath(card: .zero, page: page, print: front, cover: cover))
        XCTAssertNil(ChapterSheetPath(card: card, page: page, print: front, cover: .zero))
        let below = card.offsetBy(dx: 0, dy: 900)
        XCTAssertNil(ChapterSheetPath(card: below, page: page, print: front.offsetBy(dx: 0, dy: 900), cover: cover))
    }
}
