import XCTest
@testable import MomentsCore

/// The Mac chapter page's flat list of lazy lines: one line per heading,
/// journey and block, so a long day is never built in one piece, with the
/// spacing the nested stacks used to give.
final class ChapterReadLinesTests: XCTestCase {
    private typealias Lines = ChapterReadLines

    func testEveryBlockOfALongDayIsALineOfItsOwn() {
        // A day like the one that stalled: several places, the largest with
        // a photo and its memories followed by a grid.
        let day = Lines.Day(id: "d3", startsMonth: false, events: [
            .place(id: "p1", blockIDs: ["gallery.a"]),
            .travel(id: "t1"),
            .place(id: "p2", blockIDs: ["featured.b", "gallery.c", "featured.d", "gallery.e"])
        ])
        let lines = Lines.lines([.day(day)])
        XCTAssertEqual(lines.map(\.kind), [
            .dayHeading(dayID: "d3"),
            .placeHeading(dayID: "d3", placeID: "p1"),
            .block(dayID: "d3", placeID: "p1", index: 0),
            .travel(dayID: "d3", travelID: "t1"),
            .placeHeading(dayID: "d3", placeID: "p2"),
            .block(dayID: "d3", placeID: "p2", index: 0),
            .block(dayID: "d3", placeID: "p2", index: 1),
            .block(dayID: "d3", placeID: "p2", index: 2),
            .block(dayID: "d3", placeID: "p2", index: 3)
        ])
    }

    func testSpacingMatchesTheNestedStacks() {
        let days: [Lines.Row] = [
            .day(Lines.Day(id: "d1", startsMonth: false, events: [.place(id: "p", blockIDs: ["g1", "g2"])])),
            .day(Lines.Day(id: "d2", startsMonth: false, events: [.travel(id: "t"), .place(id: "q", blockIDs: ["g3"])]))
        ]
        let padding = Lines.lines(days).map(\.topPadding)
        XCTAssertEqual(padding, [
            0, // the first day starts the stack
            Lines.eventSpacing, Lines.blockSpacing, Lines.blockSpacing,
            Lines.daySpacing, // the next day
            Lines.eventSpacing, Lines.eventSpacing, Lines.blockSpacing
        ])
        XCTAssertEqual(Lines.daySpacing, 40)
        XCTAssertEqual(Lines.eventSpacing, 14)
        XCTAssertEqual(Lines.blockSpacing, 12)
    }

    func testSomethingAboveTheFirstDayGivesItDaySpacing() {
        let rows: [Lines.Row] = [.day(Lines.Day(id: "d1", startsMonth: false, events: []))]
        XCTAssertEqual(Lines.lines(rows, leadingSpace: true).first?.topPadding, Lines.daySpacing)
    }

    func testADaysFirstLineCarriesTheDayIDForJumps() {
        let rows: [Lines.Row] = [
            .outing(id: "o1"),
            .day(Lines.Day(id: "d1", startsMonth: true, events: [])),
            .day(Lines.Day(id: "d2", startsMonth: false, events: []))
        ]
        let lines = Lines.lines(rows)
        XCTAssertEqual(lines.map(\.id), ["outing.o1", "d1", "day|d1", "d2"])
        XCTAssertEqual(lines.map(\.kind), [.outing(id: "o1"), .month(dayID: "d1"), .dayHeading(dayID: "d1"), .dayHeading(dayID: "d2")])
        XCTAssertEqual(lines.map(\.topPadding), [0, Lines.daySpacing, Lines.monthToDay, Lines.daySpacing])
    }

    func testIDsAreUniqueAcrossAChapterOfSixHundredPhotos() {
        // Six days, a few places each, grids broken up by featured photos;
        // place ids repeat between days, as a place visited twice does.
        let rows: [Lines.Row] = (0..<6).map { day in
            .day(Lines.Day(id: "day\(day)", startsMonth: day == 0, events: (0..<5).flatMap { place -> [Lines.Event] in
                [
                    .place(id: "place\(place)", blockIDs: ["featured.\(day)-\(place)", "gallery.\(day)-\(place)"]),
                    .travel(id: "travel\(place)")
                ]
            }))
        }
        let lines = Lines.lines(rows)
        XCTAssertEqual(Set(lines.map(\.id)).count, lines.count)
        XCTAssertEqual(lines.count, 6 + 1 + 6 * 5 * 4)
    }
}
