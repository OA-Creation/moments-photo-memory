import XCTest
@testable import MomentsCore

final class RecentUnwrittenGridTests: XCTestCase {
    func testWideContentUsesFourColumns() {
        // The Recent page caps its content at 880 pt.
        let grid = RecentUnwrittenGrid(availableWidth: 880)
        XCTAssertEqual(grid.columns, 4)
        XCTAssertEqual(grid.cardWidth, (880 - 3 * 14) / 4, accuracy: 0.001)
        XCTAssertEqual(grid.cardHeight, grid.cardWidth * 0.75, accuracy: 0.001)
    }

    func testSmallWindowUsesThreeColumns() {
        // About a 900 × 600 window: sidebar plus page margins leave ~620 pt.
        let grid = RecentUnwrittenGrid(availableWidth: 620)
        XCTAssertEqual(grid.columns, 3)
        XCTAssertEqual(grid.cardWidth, (620 - 2 * 14) / 3, accuracy: 0.001)
    }

    func testFourthColumnStartsWhenCardsStayWideEnough() {
        // 4 × 190 + 3 × 14 = 802.
        XCTAssertEqual(RecentUnwrittenGrid(availableWidth: 801.9).columns, 3)
        XCTAssertEqual(RecentUnwrittenGrid(availableWidth: 802).columns, 4)
        XCTAssertEqual(RecentUnwrittenGrid(availableWidth: 5000).columns, 4)
    }

    func testDegenerateWidthsNeverCrashOrGoNegative() {
        for width in [0, -10, .infinity, .nan] as [Double] {
            let grid = RecentUnwrittenGrid(availableWidth: width)
            XCTAssertEqual(grid.columns, 3)
            XCTAssertEqual(grid.cardWidth, 0)
            XCTAssertEqual(grid.height(for: 5), 14) // two zero-height rows, one gap
        }
    }

    func testRowsHeightAndOrigins() {
        let grid = RecentUnwrittenGrid(availableWidth: 880)
        XCTAssertEqual(grid.rows(for: 0), 0)
        XCTAssertEqual(grid.height(for: 0), 0)
        XCTAssertEqual(grid.rows(for: 7), 2)
        XCTAssertEqual(grid.rows(for: 12), 3)
        XCTAssertEqual(grid.height(for: 7), 2 * grid.cardHeight + 14, accuracy: 0.001)
        let first = grid.origin(at: 0)
        XCTAssertEqual(first.x, 0)
        XCTAssertEqual(first.y, 0)
        let fifth = grid.origin(at: 4)
        XCTAssertEqual(fifth.x, 0)
        XCTAssertEqual(fifth.y, grid.cardHeight + 14, accuracy: 0.001)
        let fourth = grid.origin(at: 3)
        XCTAssertEqual(fourth.x, 3 * (grid.cardWidth + 14), accuracy: 0.001)
    }
}
