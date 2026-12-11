import Foundation
import XCTest
@testable import MomentsCore

final class ChapterJumpStripP12bTests: XCTestCase {
    // MARK: - Threshold Gating (< 10 days AND < 3 cities => 100% hidden)

    func testEmptyChapterReturnsNil() {
        XCTAssertNil(ChapterJumpStrip.build(days: []))
        XCTAssertFalse(ChapterJumpStrip.shouldShow(dayCount: 0, distinctCityCount: 0))
    }

    func testShortWeekendChapterIsHidden() {
        let days = [
            ChapterJumpStrip.DayInput(dayID: "d-1", dayLabel: "Day 1", dayNumber: 1, placeLabels: ["Lisbon"]),
            ChapterJumpStrip.DayInput(dayID: "d-2", dayLabel: "Day 2", dayNumber: 2, placeLabels: ["Lisbon", "Sintra"]),
        ]
        XCTAssertNil(ChapterJumpStrip.build(days: days))
    }

    func testNineDaysWithTwoDistinctCitiesRemainsHidden() {
        let days = (1...9).map { (number: Int) in
            ChapterJumpStrip.DayInput(
                dayID: "d-\(number)",
                dayLabel: "Day \(number)",
                dayNumber: number,
                placeLabels: [number <= 5 ? "Lisbon" : "Porto"]
            )
        }
        XCTAssertNil(ChapterJumpStrip.build(days: days))
        XCTAssertFalse(ChapterJumpStrip.shouldShow(dayCount: 9, distinctCityCount: 2))
    }

    func testBlankAndWhitespacePlaceLabelsDoNotCountTowardCityThreshold() {
        let days = [
            ChapterJumpStrip.DayInput(dayID: "d-1", dayLabel: "Day 1", dayNumber: 1, placeLabels: ["", "   ", "\n", "Lisbon"]),
            ChapterJumpStrip.DayInput(dayID: "d-2", dayLabel: "Day 2", dayNumber: 2, placeLabels: ["  Lisbon  ", "\t", "Porto"]),
            ChapterJumpStrip.DayInput(dayID: "d-3", dayLabel: "Day 3", dayNumber: 3, placeLabels: ["porto", ""]),
        ]
        XCTAssertNil(ChapterJumpStrip.build(days: days))
    }

    // MARK: - City Mode (>= 3 distinct cities)

    func testThreeDistinctCitiesTriggerCityModeInChronologicalOrder() throws {
        let days = [
            ChapterJumpStrip.DayInput(dayID: "d-1", dayLabel: "Day 1", dayNumber: 1, placeLabels: ["Lisbon"]),
            ChapterJumpStrip.DayInput(dayID: "d-2", dayLabel: "Day 2", dayNumber: 2, placeLabels: ["Lisbon"]),
            ChapterJumpStrip.DayInput(dayID: "d-3", dayLabel: "Day 3", dayNumber: 3, placeLabels: ["Lisbon"]),
            ChapterJumpStrip.DayInput(dayID: "d-4", dayLabel: "Day 4", dayNumber: 4, placeLabels: ["Porto"]),
            ChapterJumpStrip.DayInput(dayID: "d-5", dayLabel: "Day 5", dayNumber: 5, placeLabels: ["Porto"]),
            ChapterJumpStrip.DayInput(dayID: "d-6", dayLabel: "Day 6", dayNumber: 6, placeLabels: ["Porto"]),
            ChapterJumpStrip.DayInput(dayID: "d-7", dayLabel: "Day 7", dayNumber: 7, placeLabels: ["Sintra"]),
        ]

        let strip = try XCTUnwrap(ChapterJumpStrip.build(days: days))
        XCTAssertEqual(strip.mode, .cities)
        XCTAssertEqual(strip.dayCount, 7)
        XCTAssertEqual(strip.distinctCityCount, 3)
        XCTAssertEqual(strip.pills.count, 3)

        XCTAssertEqual(strip.pills.map(\.title), ["Lisbon", "Porto", "Sintra"])
        XCTAssertEqual(strip.pills.map(\.subtitle), ["Day 1", "Day 4", "Day 7"])
        XCTAssertEqual(strip.pills.map(\.displayLabel), ["Lisbon · Day 1", "Porto · Day 4", "Sintra · Day 7"])
        XCTAssertEqual(strip.pills.map(\.targetDayID), ["d-1", "d-4", "d-7"])
        XCTAssertEqual(strip.pills.map(\.dayIndex), [0, 3, 6])
        XCTAssertEqual(strip.pills.map(\.dayNumber), [1, 4, 7])
        XCTAssertTrue(strip.pills.allSatisfy { $0.kind == .city })
        XCTAssertEqual(strip.pills[0].accessibilityIdentifier, "trips.detail.jumpChip.city.0.d-1")
        XCTAssertEqual(strip.pills[1].accessibilityIdentifier, "trips.detail.jumpChip.city.1.d-4")
        XCTAssertEqual(strip.pills[2].accessibilityIdentifier, "trips.detail.jumpChip.city.2.d-7")
    }

    func testChronologicalDeduplicationKeepsFirstVisitDayAndCaseSpelling() throws {
        let days = [
            ChapterJumpStrip.DayInput(dayID: "d-1", dayLabel: "Day 1", dayNumber: 1, placeLabels: ["Tokyo"]),
            ChapterJumpStrip.DayInput(dayID: "d-2", dayLabel: "Day 2", dayNumber: 2, placeLabels: ["TOKYO", "Kyoto"]),
            ChapterJumpStrip.DayInput(dayID: "d-3", dayLabel: "Day 3", dayNumber: 3, placeLabels: ["Osaka"]),
            ChapterJumpStrip.DayInput(dayID: "d-4", dayLabel: "Day 4", dayNumber: 4, placeLabels: ["tokyo", "kyoto"]),
        ]

        let strip = try XCTUnwrap(ChapterJumpStrip.build(days: days))
        XCTAssertEqual(strip.mode, .cities)
        XCTAssertEqual(strip.distinctCityCount, 3)
        XCTAssertEqual(strip.pills.map(\.title), ["Tokyo", "Kyoto", "Osaka"])
        XCTAssertEqual(strip.pills.map(\.targetDayID), ["d-1", "d-2", "d-3"])
    }

    func testMultipleDistinctCitiesOnSameDayHaveUniquePillIDsAndSharedTargetDayID() throws {
        let days = [
            ChapterJumpStrip.DayInput(dayID: "d-1", dayLabel: "Day 1", dayNumber: 1, placeLabels: ["Lisbon"]),
            ChapterJumpStrip.DayInput(dayID: "d-2", dayLabel: "Day 2", dayNumber: 2, placeLabels: ["Sintra", "Cascais"]),
        ]

        let strip = try XCTUnwrap(ChapterJumpStrip.build(days: days))
        XCTAssertEqual(strip.mode, .cities)
        XCTAssertEqual(strip.pills.count, 3)
        XCTAssertEqual(Set(strip.pills.map(\.id)).count, 3)
        XCTAssertEqual(strip.pills[1].targetDayID, "d-2")
        XCTAssertEqual(strip.pills[2].targetDayID, "d-2")
    }

    // MARK: - Day Mode (>= 10 days AND < 3 cities)

    func testTenDaysWithSingleCityTriggersDayMode() throws {
        let days = (1...10).map { (number: Int) in
            ChapterJumpStrip.DayInput(
                dayID: "day-\(number)",
                dayLabel: "Day \(number)",
                dayNumber: number,
                placeLabels: ["Kyoto"]
            )
        }

        let strip = try XCTUnwrap(ChapterJumpStrip.build(days: days))
        XCTAssertEqual(strip.mode, .days)
        XCTAssertEqual(strip.dayCount, 10)
        XCTAssertEqual(strip.distinctCityCount, 1)
        XCTAssertEqual(strip.pills.count, 10)
        XCTAssertEqual(strip.pills.first?.title, "Day 1")
        XCTAssertNil(strip.pills.first?.subtitle)
        XCTAssertEqual(strip.pills.first?.displayLabel, "Day 1")
        XCTAssertEqual(strip.pills.first?.targetDayID, "day-1")
        XCTAssertEqual(strip.pills.first?.accessibilityIdentifier, "trips.detail.jumpChip.day.day-1")
        XCTAssertEqual(strip.pills.last?.title, "Day 10")
        XCTAssertEqual(strip.pills.last?.targetDayID, "day-10")
        XCTAssertTrue(strip.pills.allSatisfy { $0.kind == .day })
    }

    func testTenDaysWithNoPlaceNamesTriggersDayMode() throws {
        let days = (1...12).map { (number: Int) in
            ChapterJumpStrip.DayInput(
                dayID: "undated-\(number)",
                dayLabel: "May \(number)",
                dayNumber: nil,
                placeLabels: []
            )
        }

        let strip = try XCTUnwrap(ChapterJumpStrip.build(days: days))
        XCTAssertEqual(strip.mode, .days)
        XCTAssertEqual(strip.distinctCityCount, 0)
        XCTAssertEqual(strip.pills.count, 12)
        XCTAssertEqual(strip.pills[5].title, "May 6")
        XCTAssertEqual(strip.pills[5].targetDayID, "undated-6")
        XCTAssertNil(strip.pills[5].dayNumber)
    }

    // MARK: - Place Label Resolution Helper

    func testResolvePlaceLabelPrefersCityNameOverLandmarkName() {
        XCTAssertEqual(ChapterJumpStrip.resolvePlaceLabel(cityName: "Lisbon", placeName: "Alfama"), "Lisbon")
        XCTAssertEqual(ChapterJumpStrip.resolvePlaceLabel(cityName: "  Porto  ", placeName: "Ribeira"), "Porto")
        XCTAssertEqual(ChapterJumpStrip.resolvePlaceLabel(cityName: "   ", placeName: "Yosemite Valley"), "Yosemite Valley")
        XCTAssertEqual(ChapterJumpStrip.resolvePlaceLabel(cityName: nil, placeName: "Big Sur"), "Big Sur")
        XCTAssertNil(ChapterJumpStrip.resolvePlaceLabel(cityName: nil, placeName: nil))
        XCTAssertNil(ChapterJumpStrip.resolvePlaceLabel(cityName: "", placeName: "  \n "))
    }
}
