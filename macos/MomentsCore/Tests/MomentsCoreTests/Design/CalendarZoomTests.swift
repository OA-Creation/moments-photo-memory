import Foundation
import XCTest
@testable import MomentsCore

final class CalendarZoomTests: XCTestCase {
    private let grid = CGRect(x: 16, y: 150, width: 361, height: 300)
    private let card = CGRect(x: 141, y: 230, width: 114, height: 120)
    private let tones = CGRect(x: 151, y: 258, width: 94, height: 78)
    private let visible = CGRect(x: 0, y: 0, width: 393, height: 660)
    private let page = CGRect(x: 0, y: -120, width: 393, height: 900)

    private func path() throws -> CalendarZoomPath {
        try XCTUnwrap(CalendarZoomPath(grid: grid, tones: tones, card: card, visible: visible, page: page, cardRadius: 12))
    }

    private func assertEqual(_ a: CGRect, _ b: CGRect, line: UInt = #line) {
        XCTAssertEqual(Double(a.minX), Double(b.minX), accuracy: 0.001, line: line)
        XCTAssertEqual(Double(a.minY), Double(b.minY), accuracy: 0.001, line: line)
        XCTAssertEqual(Double(a.width), Double(b.width), accuracy: 0.001, line: line)
        XCTAssertEqual(Double(a.height), Double(b.height), accuracy: 0.001, line: line)
    }

    func testTheMonthRestsUntouchedAndTheYearIsUnderItsGrid() throws {
        let start = try path().frame(at: 0)
        XCTAssertEqual(start.month, .rest)
        XCTAssertEqual(start.monthOpacity, 1)
        XCTAssertEqual(start.windowRadius, 0)
        assertEqual(start.window, page)
        XCTAssertEqual(Double(start.year.draws(tones).minX), Double(grid.minX), accuracy: 0.001)
        XCTAssertEqual(Double(start.year.draws(tones).width), Double(grid.width), accuracy: 0.001)
    }

    func testTheYearRestsUntouchedWithTheMonthOnItsCard() throws {
        let end = try path().frame(at: 1)
        XCTAssertEqual(end.year.scale, 1, accuracy: 0.0001)
        XCTAssertEqual(end.year.x, 0, accuracy: 0.001)
        XCTAssertEqual(end.year.y, 0, accuracy: 0.001)
        XCTAssertEqual(end.monthOpacity, 0)
        XCTAssertEqual(end.windowRadius, 12, accuracy: 0.001)
        assertEqual(end.window, card)
        XCTAssertEqual(Double(end.month.draws(grid).minX), Double(tones.minX), accuracy: 0.001)
        XCTAssertEqual(Double(end.month.draws(grid).width), Double(tones.width), accuracy: 0.001)
    }

    func testTheGridAndTheTonesStayTogetherAllTheWay() throws {
        let zoom = try path()
        var lastWidth = Double.infinity
        for step in 0...20 {
            let frame = zoom.frame(at: Double(step) / 20)
            let days = frame.month.draws(grid)
            let same = frame.year.draws(tones)
            XCTAssertEqual(Double(days.minX), Double(same.minX), accuracy: 0.001)
            XCTAssertEqual(Double(days.minY), Double(same.minY), accuracy: 0.001)
            XCTAssertEqual(Double(days.width), Double(same.width), accuracy: 0.001)
            XCTAssertLessThan(Double(days.width), lastWidth)
            lastWidth = Double(days.width)
        }
    }

    func testAPageWithoutASizeCannotZoom() {
        XCTAssertNil(CalendarZoomPath(grid: .zero, tones: tones, card: card, visible: visible, page: page, cardRadius: 12))
        XCTAssertNil(CalendarZoomPath(grid: grid, tones: tones, card: card, visible: visible, page: .zero, cardRadius: 12))
    }

    func testACardOutOfSightIsNotFlownTo() {
        let below = visible.offsetBy(dx: 0, dy: -600)
        XCTAssertNil(CalendarZoomPath(grid: grid, tones: tones, card: card, visible: below, page: page, cardRadius: 12))
    }

    func testACardAsWideAsTheGridStillEndsOnTheCard() throws {
        let wide = CGRect(x: 40, y: 500, width: 361, height: 300)
        let zoom = try XCTUnwrap(CalendarZoomPath(grid: grid, tones: wide, card: wide, visible: visible, page: page, cardRadius: 0))
        assertEqual(zoom.frame(at: 1).window, wide)
        XCTAssertEqual(zoom.frame(at: 1).year.y, 0, accuracy: 0.001)
    }

    func testBothPagesAreThereOnlyDuringTheZoom() {
        var state = CalendarZoomState(showsYear: false)
        XCTAssertFalse(state.hasYear)
        XCTAssertTrue(state.aim(atYear: true))
        XCTAssertTrue(state.isWaiting && state.hasMonth && state.hasYear)
        let zoom = state.start()
        XCTAssertFalse(state.isWaiting)
        state.finish(zoom)
        XCTAssertTrue(state.hasYear)
        XCTAssertFalse(state.hasMonth)
    }

    func testTurningAroundKeepsBothPagesUntilTheLastZoomEnds() {
        var state = CalendarZoomState(showsYear: false)
        XCTAssertTrue(state.aim(atYear: true))
        let there = state.start()
        XCTAssertTrue(state.aim(atYear: false))
        XCTAssertFalse(state.isWaiting, "both pages are measured already")
        let back = state.start()
        state.finish(there)
        XCTAssertTrue(state.hasMonth && state.hasYear)
        state.finish(back)
        XCTAssertTrue(state.hasMonth)
        XCTAssertFalse(state.hasYear)
    }

    func testTurningAroundToAnotherMonthMeasuresItsCardFirst() {
        var state = CalendarZoomState(showsYear: false)
        XCTAssertTrue(state.aim(atYear: true))
        let there = state.start()
        XCTAssertTrue(state.aim(atYear: false, remeasures: true))
        XCTAssertTrue(state.isWaiting)
        state.finish(there)
        XCTAssertTrue(state.hasMonth && state.hasYear)
        state.finish(state.start())
        XCTAssertFalse(state.hasYear)
    }

    func testTappingBackBeforeTheZoomStarts() {
        var state = CalendarZoomState(showsYear: false)
        XCTAssertTrue(state.aim(atYear: true))
        XCTAssertTrue(state.aim(atYear: false))
        XCTAssertTrue(state.isWaiting)
        state.finish(state.start())
        XCTAssertTrue(state.hasMonth)
        XCTAssertFalse(state.hasYear)
        XCTAssertFalse(state.aim(atYear: false))
    }
}
