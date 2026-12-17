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

    func testMidnightDSTSpringForwardInHavanaContainsAndDayCount() throws {
        let havana = makeCalendar(identifier: "America/Havana")
        let mar8 = try makeDate(2026, 3, 8, hour: 12, calendar: havana)
        let mar8Start = havana.startOfDay(for: mar8)
        let mar9Start = havana.startOfDay(for: try makeDate(2026, 3, 9, hour: 12, calendar: havana))

        // Range ending on the midnight-DST spring-forward day must not leak into 00:30 the next day.
        let singleDay = DateQuickRange(from: mar8Start, to: mar8Start)
        XCTAssertEqual(singleDay.dayCount(in: havana), 1)
        XCTAssertTrue(singleDay.contains(try makeDate(2026, 3, 8, hour: 23, minute: 59, second: 59, calendar: havana), calendar: havana))
        XCTAssertFalse(singleDay.contains(try makeDate(2026, 3, 9, hour: 0, minute: 0, second: 0, calendar: havana), calendar: havana))
        XCTAssertFalse(singleDay.contains(try makeDate(2026, 3, 9, hour: 0, minute: 30, second: 0, calendar: havana), calendar: havana))

        // Adjacent days starting on the spring-forward day span 2 calendar days, not 1.
        let twoDays = DateQuickRange(from: mar8Start, to: mar9Start)
        XCTAssertEqual(twoDays.dayCount(in: havana), 2)

        // last30Days ending 2026-04-06 starts on 2026-03-08 (01:00) and must still count 30 days.
        let apr6 = try makeDate(2026, 4, 6, hour: 15, calendar: havana)
        let rolling = DateQuickPreset.last30Days.dateRange(relativeTo: apr6, calendar: havana)
        XCTAssertEqual(rolling.from, mar8Start)
        XCTAssertEqual(rolling.dayCount(in: havana), 30)
    }

    func testFallBackDSTInBerlinContainsAndDayCount() throws {
        let berlin = makeCalendar(identifier: "Europe/Berlin")
        let oct25 = try makeDate(2026, 10, 25, hour: 12, calendar: berlin)
        let oct25Start = berlin.startOfDay(for: oct25)

        let singleDay = DateQuickRange(from: oct25Start, to: oct25Start)
        XCTAssertEqual(singleDay.dayCount(in: berlin), 1)
        XCTAssertTrue(singleDay.contains(try makeDate(2026, 10, 25, hour: 23, minute: 59, second: 59, calendar: berlin), calendar: berlin))
        XCTAssertFalse(singleDay.contains(try makeDate(2026, 10, 26, hour: 0, minute: 0, second: 0, calendar: berlin), calendar: berlin))

        let nov10 = try makeDate(2026, 11, 10, hour: 10, calendar: berlin)
        let rolling = DateQuickPreset.last30Days.dateRange(relativeTo: nov10, calendar: berlin)
        XCTAssertEqual(rolling.dayCount(in: berlin), 30)
    }

    func testSameUTCInstantResolvesDifferentYearsAcrossTimeZones() throws {
        let utc = makeCalendar(identifier: "UTC")
        let tokyo = makeCalendar(identifier: "Asia/Tokyo")
        // 2026-12-31 23:30 UTC is already 2027-01-01 08:30 in Tokyo.
        let instant = try makeDate(2026, 12, 31, hour: 23, minute: 30, calendar: utc)

        let utcThisYear = DateQuickPreset.thisYear.dateRange(relativeTo: instant, calendar: utc)
        XCTAssertEqual(utc.component(.year, from: utcThisYear.from), 2026)
        XCTAssertEqual(utc.component(.year, from: utcThisYear.to), 2026)

        let tokyoThisYear = DateQuickPreset.thisYear.dateRange(relativeTo: instant, calendar: tokyo)
        XCTAssertEqual(tokyo.component(.year, from: tokyoThisYear.from), 2027)
        XCTAssertEqual(tokyo.component(.year, from: tokyoThisYear.to), 2027)

        let tokyoLastYear = DateQuickPreset.lastYear.dateRange(relativeTo: instant, calendar: tokyo)
        XCTAssertEqual(tokyo.component(.year, from: tokyoLastYear.from), 2026)
        XCTAssertEqual(tokyo.component(.year, from: tokyoLastYear.to), 2026)
    }

    func testLeapDayReferenceDatesForLast30Days() throws {
        let utc = makeCalendar(identifier: "UTC")
        let feb29 = try makeDate(2024, 2, 29, hour: 12, calendar: utc)
        let fromFeb29 = DateQuickPreset.last30Days.dateRange(relativeTo: feb29, calendar: utc)
        XCTAssertEqual(fromFeb29.from, try makeDate(2024, 1, 31, hour: 0, calendar: utc))
        XCTAssertEqual(fromFeb29.to, try makeDate(2024, 2, 29, hour: 0, calendar: utc))
        XCTAssertEqual(fromFeb29.dayCount(in: utc), 30)

        let mar1 = try makeDate(2024, 3, 1, hour: 12, calendar: utc)
        let fromMar1 = DateQuickPreset.last30Days.dateRange(relativeTo: mar1, calendar: utc)
        XCTAssertEqual(fromMar1.from, try makeDate(2024, 2, 1, hour: 0, calendar: utc))
        XCTAssertEqual(fromMar1.to, try makeDate(2024, 3, 1, hour: 0, calendar: utc))
        XCTAssertEqual(fromMar1.dayCount(in: utc), 30)
    }

    func testNonGregorianCalendarsResolveGregorianYearsAndEraYearOne() throws {
        let utc = makeCalendar(identifier: "UTC")
        // 2019-06-15 is Japanese Reiwa 1 (era year 1) and Buddhist 2562.
        let reiwa1Date = try makeDate(2019, 6, 15, hour: 12, calendar: utc)

        for identifier in [Calendar.Identifier.buddhist, Calendar.Identifier.japanese] {
            var nonGregorian = Calendar(identifier: identifier)
            nonGregorian.timeZone = utc.timeZone

            let thisYear = DateQuickPreset.thisYear.dateRange(relativeTo: reiwa1Date, calendar: nonGregorian)
            XCTAssertEqual(thisYear.from, try makeDate(2019, 1, 1, hour: 0, calendar: utc))
            XCTAssertEqual(thisYear.to, try makeDate(2019, 12, 31, hour: 0, calendar: utc))
            XCTAssertEqual(thisYear.dayCount(in: nonGregorian), 365)

            let lastYear = DateQuickPreset.lastYear.dateRange(relativeTo: reiwa1Date, calendar: nonGregorian)
            XCTAssertEqual(lastYear.from, try makeDate(2018, 1, 1, hour: 0, calendar: utc))
            XCTAssertEqual(lastYear.to, try makeDate(2018, 12, 31, hour: 0, calendar: utc))
            XCTAssertEqual(lastYear.dayCount(in: nonGregorian), 365)

            let rolling = DateQuickPreset.last30Days.dateRange(relativeTo: reiwa1Date, calendar: nonGregorian)
            XCTAssertEqual(rolling.from, try makeDate(2019, 5, 17, hour: 0, calendar: utc))
            XCTAssertEqual(rolling.to, try makeDate(2019, 6, 15, hour: 0, calendar: utc))
            XCTAssertEqual(rolling.dayCount(in: nonGregorian), 30)
        }
    }

    func testInvertedRangeDoesNotMatchPresetAndClassifiesAsCustom() throws {
        let utc = makeCalendar(identifier: "UTC")
        let ref = try makeDate(2026, 10, 14, calendar: utc)
        let thisYear = DateQuickPreset.thisYear.dateRange(relativeTo: ref, calendar: utc)

        // Swapped endpoints match 0 photos in LibraryModel and must never match a preset.
        XCTAssertNil(
            DateQuickPreset.match(
                from: thisYear.to,
                to: thisYear.from,
                relativeTo: ref,
                calendar: utc
            )
        )
        XCTAssertEqual(
            DateQuickPreset.selection(
                from: thisYear.to,
                to: thisYear.from,
                relativeTo: ref,
                calendar: utc
            ),
            .custom
        )
        // Tapping .thisYear while an inverted range is active selects the valid .thisYear range.
        XCTAssertEqual(
            DateQuickPreset.toggledRange(
                for: .thisYear,
                currentFrom: thisYear.to,
                currentTo: thisYear.from,
                relativeTo: ref,
                calendar: utc
            ),
            thisYear
        )
    }
}
