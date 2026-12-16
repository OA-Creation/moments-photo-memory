import Foundation
import XCTest
@testable import MomentsCore

final class DateQuickPresetTests: XCTestCase {
    private func makeCalendar(identifier: String = "UTC", firstWeekday: Int = 2) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier) ?? TimeZone(secondsFromGMT: 0)!
        calendar.firstWeekday = firstWeekday
        return calendar
    }

    private func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        hour: Int = 12,
        minute: Int = 0,
        second: Int = 0,
        calendar: Calendar
    ) throws -> Date {
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        return try XCTUnwrap(calendar.date(from: components))
    }

    func testRecommendedPolicyDefaults() {
        let policy = DateQuickPresetPolicy.recommended
        XCTAssertEqual(policy.orderedPresets, [.last30Days, .thisYear, .lastYear])
        XCTAssertEqual(policy.rollingWindowDays, 30)
        XCTAssertTrue(policy.showsInlinePresets)
    }

    func testLast30DaysSpansExactly30InclusiveDaysAcrossMonthAndYearBoundaries() throws {
        let calendar = makeCalendar()
        let ref = try makeDate(2026, 1, 10, hour: 18, minute: 45, calendar: calendar)

        let range = DateQuickPreset.last30Days.dateRange(relativeTo: ref, calendar: calendar)
        XCTAssertEqual(range.from, try makeDate(2025, 12, 12, hour: 0, calendar: calendar))
        XCTAssertEqual(range.to, try makeDate(2026, 1, 10, hour: 0, calendar: calendar))
        XCTAssertEqual(range.dayCount(in: calendar), 30)

        // Boundary checks: inclusive of Dec 12 00:00 and Jan 10 23:59:59; exclusive outside.
        XCTAssertFalse(range.contains(try makeDate(2025, 12, 11, hour: 23, minute: 59, second: 59, calendar: calendar), calendar: calendar))
        XCTAssertTrue(range.contains(try makeDate(2025, 12, 12, hour: 0, minute: 0, second: 0, calendar: calendar), calendar: calendar))
        XCTAssertTrue(range.contains(try makeDate(2026, 1, 10, hour: 23, minute: 59, second: 59, calendar: calendar), calendar: calendar))
        XCTAssertFalse(range.contains(try makeDate(2026, 1, 11, hour: 0, minute: 0, second: 0, calendar: calendar), calendar: calendar))
    }

    func testLast30DaysAcrossDaylightSavingTransition() throws {
        let calendar = makeCalendar(identifier: "Europe/Berlin")
        // Spring forward in Europe/Berlin is late March 2026.
        let ref = try makeDate(2026, 4, 10, hour: 15, calendar: calendar)

        let range = DateQuickPreset.last30Days.dateRange(relativeTo: ref, calendar: calendar)
        XCTAssertEqual(range.from, try makeDate(2026, 3, 12, hour: 0, calendar: calendar))
        XCTAssertEqual(range.to, try makeDate(2026, 4, 10, hour: 0, calendar: calendar))
        XCTAssertEqual(range.dayCount(in: calendar), 30)
    }

    func testThisYearAndLastYearCoverWholeCalendarYearsIncludingLeapYear() throws {
        let calendar = makeCalendar()
        let ref = try makeDate(2025, 10, 14, calendar: calendar)

        let thisYear = DateQuickPreset.thisYear.dateRange(relativeTo: ref, calendar: calendar)
        XCTAssertEqual(thisYear.from, try makeDate(2025, 1, 1, hour: 0, calendar: calendar))
        XCTAssertEqual(thisYear.to, try makeDate(2025, 12, 31, hour: 0, calendar: calendar))
        XCTAssertEqual(thisYear.dayCount(in: calendar), 365)

        let lastYear = DateQuickPreset.lastYear.dateRange(relativeTo: ref, calendar: calendar)
        XCTAssertEqual(lastYear.from, try makeDate(2024, 1, 1, hour: 0, calendar: calendar))
        XCTAssertEqual(lastYear.to, try makeDate(2024, 12, 31, hour: 0, calendar: calendar))
        XCTAssertEqual(lastYear.dayCount(in: calendar), 366)
        XCTAssertTrue(lastYear.contains(try makeDate(2024, 2, 29, hour: 14, calendar: calendar), calendar: calendar))
    }

    func testMatchAndSelectionClassifyNonePresetAndCustom() throws {
        let calendar = makeCalendar()
        let ref = try makeDate(2026, 10, 14, calendar: calendar)

        XCTAssertEqual(DateQuickPreset.selection(from: nil, to: nil, relativeTo: ref, calendar: calendar), .none)

        for preset in DateQuickPreset.allCases {
            let range = preset.dateRange(relativeTo: ref, calendar: calendar)
            XCTAssertEqual(
                DateQuickPreset.selection(from: range.from, to: range.to, relativeTo: ref, calendar: calendar),
                .preset(preset)
            )
            // Mid-day timestamps on the same calendar days still match the preset.
            let fromNoon = range.from.addingTimeInterval(12 * 3600)
            let toEvening = range.to.addingTimeInterval(20 * 3600)
            XCTAssertEqual(
                DateQuickPreset.match(from: fromNoon, to: toEvening, relativeTo: ref, calendar: calendar),
                preset
            )
        }

        // Open-ended After / Before, custom ranges, and older years resolve to `.custom`.
        let oct14 = try makeDate(2026, 10, 14, hour: 0, calendar: calendar)
        let oct18 = try makeDate(2026, 10, 18, hour: 0, calendar: calendar)
        XCTAssertEqual(DateQuickPreset.selection(from: oct14, to: nil, relativeTo: ref, calendar: calendar), .custom)
        XCTAssertEqual(DateQuickPreset.selection(from: nil, to: oct18, relativeTo: ref, calendar: calendar), .custom)
        XCTAssertEqual(DateQuickPreset.selection(from: oct14, to: oct18, relativeTo: ref, calendar: calendar), .custom)

        let jan2024 = try makeDate(2024, 1, 1, hour: 0, calendar: calendar)
        let dec2024 = try makeDate(2024, 12, 31, hour: 0, calendar: calendar)
        XCTAssertEqual(DateQuickPreset.selection(from: jan2024, to: dec2024, relativeTo: ref, calendar: calendar), .custom)
    }

    func testToggledRangeActivatesSwitchesAndClears() throws {
        let calendar = makeCalendar()
        let ref = try makeDate(2026, 10, 14, calendar: calendar)

        // None -> activate lastYear
        let activated = try XCTUnwrap(
            DateQuickPreset.toggledRange(for: .lastYear, currentFrom: nil, currentTo: nil, relativeTo: ref, calendar: calendar)
        )
        XCTAssertEqual(activated, DateQuickPreset.lastYear.dateRange(relativeTo: ref, calendar: calendar))

        // Active lastYear -> tap lastYear again clears
        let cleared = DateQuickPreset.toggledRange(
            for: .lastYear,
            currentFrom: activated.from,
            currentTo: activated.to,
            relativeTo: ref,
            calendar: calendar
        )
        XCTAssertNil(cleared)

        // Active lastYear -> tap thisYear switches
        let switched = try XCTUnwrap(
            DateQuickPreset.toggledRange(
                for: .thisYear,
                currentFrom: activated.from,
                currentTo: activated.to,
                relativeTo: ref,
                calendar: calendar
            )
        )
        XCTAssertEqual(switched, DateQuickPreset.thisYear.dateRange(relativeTo: ref, calendar: calendar))
    }

    func testCustomPolicyOverridesWindowAndOrder() throws {
        let calendar = makeCalendar()
        let ref = try makeDate(2026, 10, 14, calendar: calendar)
        let customPolicy = DateQuickPresetPolicy(
            orderedPresets: [.thisYear, .last30Days],
            rollingWindowDays: 7,
            showsInlinePresets: false
        )

        let range = DateQuickPreset.last30Days.dateRange(relativeTo: ref, calendar: calendar, policy: customPolicy)
        XCTAssertEqual(range.dayCount(in: calendar), 7)
        XCTAssertEqual(range.from, try makeDate(2026, 10, 8, hour: 0, calendar: calendar))

        // Excluded preset does not match when policy omits it.
        let lastYearRange = DateQuickPreset.lastYear.dateRange(relativeTo: ref, calendar: calendar, policy: customPolicy)
        XCTAssertNil(
            DateQuickPreset.match(
                from: lastYearRange.from,
                to: lastYearRange.to,
                relativeTo: ref,
                calendar: calendar,
                policy: customPolicy
            )
        )
    }

    func testReversedRangeInitNormalizesOrder() throws {
        let calendar = makeCalendar()
        let earlier = try makeDate(2026, 10, 1, hour: 0, calendar: calendar)
        let later = try makeDate(2026, 10, 14, hour: 0, calendar: calendar)
        let range = DateQuickRange(from: later, to: earlier)
        XCTAssertEqual(range.from, earlier)
        XCTAssertEqual(range.to, later)
        XCTAssertEqual(range.dayCount(in: calendar), 14)
    }
}
