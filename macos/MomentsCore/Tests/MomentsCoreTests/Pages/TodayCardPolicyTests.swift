import Foundation
@testable import MomentsCore
import XCTest

final class TodayCardPolicyTests: XCTestCase {
    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        let components = DateComponents(
            calendar: utcCalendar,
            timeZone: utcCalendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour
        )
        return utcCalendar.date(from: components)!
    }

    func testPriorityOrderSelectsDueCapsuleThenAnniversaryThenOnThisDay() {
        let dec16 = utcDate(2026, 12, 16)

        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(
                    hasDueCapsule: true,
                    hasAnniversaryToday: true,
                    hasOnThisDay: true,
                    hasYearRecap: true
                ),
                now: dec16,
                calendar: utcCalendar
            ),
            .dueCapsule
        )

        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(
                    hasDueCapsule: false,
                    hasAnniversaryToday: true,
                    hasOnThisDay: true,
                    hasYearRecap: true
                ),
                now: dec16,
                calendar: utcCalendar
            ),
            .anniversaryToday
        )

        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(
                    hasDueCapsule: false,
                    hasAnniversaryToday: false,
                    hasOnThisDay: true,
                    hasYearRecap: true
                ),
                now: dec16,
                calendar: utcCalendar
            ),
            .onThisDay
        )

        XCTAssertNil(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(),
                now: dec16,
                calendar: utcCalendar
            )
        )
    }

    func testDefaultRulesExcludeYearRecapFromTodaySlotToAvoidShelfDuplication() {
        let dec16 = utcDate(2026, 12, 16)
        let jan10 = utcDate(2027, 1, 10)
        let inputs = TodayCardInputs(hasYearRecap: true)

        XCTAssertFalse(TodayCardPolicy.Rules.current.includesYearRecapInTodaySlot)
        XCTAssertTrue(TodayCardPolicy.isYearRecapSeason(on: dec16, calendar: utcCalendar))
        XCTAssertTrue(TodayCardPolicy.isYearRecapSeason(on: jan10, calendar: utcCalendar))
        XCTAssertFalse(TodayCardPolicy.isYearRecapSeason(on: utcDate(2026, 11, 30), calendar: utcCalendar))
        XCTAssertFalse(TodayCardPolicy.isYearRecapSeason(on: utcDate(2027, 2, 1), calendar: utcCalendar))

        XCTAssertNil(TodayCardPolicy.select(inputs: inputs, now: dec16, calendar: utcCalendar))
        XCTAssertNil(TodayCardPolicy.select(inputs: inputs, now: jan10, calendar: utcCalendar))
    }

    func testEnablingYearRecapInRulesShowsItOnlyInDecAndJanAsLowestPriority() {
        let rules = TodayCardPolicy.Rules(includesYearRecapInTodaySlot: true)
        let dec16 = utcDate(2026, 12, 16)
        let jan10 = utcDate(2027, 1, 10)
        let feb1 = utcDate(2027, 2, 1)
        let nov30 = utcDate(2026, 11, 30)

        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(hasYearRecap: true),
                now: dec16,
                calendar: utcCalendar,
                rules: rules
            ),
            .yearRecap
        )
        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(hasYearRecap: true),
                now: jan10,
                calendar: utcCalendar,
                rules: rules
            ),
            .yearRecap
        )
        XCTAssertNil(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(hasYearRecap: true),
                now: feb1,
                calendar: utcCalendar,
                rules: rules
            )
        )
        XCTAssertNil(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(hasYearRecap: true),
                now: nov30,
                calendar: utcCalendar,
                rules: rules
            )
        )
        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(hasOnThisDay: true, hasYearRecap: true),
                now: dec16,
                calendar: utcCalendar,
                rules: rules
            ),
            .onThisDay
        )
    }

    func testDismissalRotatesToNextEligibleCardByDefaultAndReappearsNextDay() {
        let dec16 = utcDate(2026, 12, 16)
        let dec17 = utcDate(2026, 12, 17)
        let inputs = TodayCardInputs(
            hasDueCapsule: true,
            hasAnniversaryToday: true,
            hasOnThisDay: true
        )

        let capsuleDismissed: Set<String> = [
            TodayCardPolicy.dismissalKey(for: .dueCapsule, on: dec16, calendar: utcCalendar)
        ]
        XCTAssertEqual(
            TodayCardPolicy.select(inputs: inputs, now: dec16, calendar: utcCalendar, dismissedKeys: capsuleDismissed),
            .anniversaryToday
        )

        let capsuleAndAnniversaryDismissed: Set<String> = capsuleDismissed.union([
            TodayCardPolicy.dismissalKey(for: .anniversaryToday, on: dec16, calendar: utcCalendar)
        ])
        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: inputs,
                now: dec16,
                calendar: utcCalendar,
                dismissedKeys: capsuleAndAnniversaryDismissed
            ),
            .onThisDay
        )

        let allDismissed: Set<String> = capsuleAndAnniversaryDismissed.union([
            TodayCardPolicy.dismissalKey(for: .onThisDay, on: dec16, calendar: utcCalendar)
        ])
        XCTAssertNil(
            TodayCardPolicy.select(inputs: inputs, now: dec16, calendar: utcCalendar, dismissedKeys: allDismissed)
        )

        // Next calendar day: yesterday's dismissal keys no longer apply.
        XCTAssertEqual(
            TodayCardPolicy.select(inputs: inputs, now: dec17, calendar: utcCalendar, dismissedKeys: allDismissed),
            .dueCapsule
        )
    }

    func testNonRotatingRuleStopsSlotAfterDismissingHighestAvailableButAllowsNewHigherCard() {
        let rules = TodayCardPolicy.Rules(advancesToLowerPriorityWhenDismissed: false)
        let dec16 = utcDate(2026, 12, 16)

        XCTAssertNil(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(hasAnniversaryToday: true, hasOnThisDay: true),
                now: dec16,
                calendar: utcCalendar,
                dismissedKinds: [.anniversaryToday],
                rules: rules
            )
        )

        // If a higher-priority card arrives later the same day, it still surfaces.
        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: TodayCardInputs(hasDueCapsule: true, hasOnThisDay: true),
                now: dec16,
                calendar: utcCalendar,
                dismissedKinds: [.onThisDay],
                rules: rules
            ),
            .dueCapsule
        )
    }

    func testActiveFilterSuppressesTodayCardByDefaultAndRespectsRuleToggle() {
        let dec16 = utcDate(2026, 12, 16)
        let filteredInputs = TodayCardInputs(hasOnThisDay: true, isFiltered: true)

        XCTAssertNil(
            TodayCardPolicy.select(inputs: filteredInputs, now: dec16, calendar: utcCalendar)
        )

        let allowWhenFiltered = TodayCardPolicy.Rules(suppressesWhenFiltered: false)
        XCTAssertEqual(
            TodayCardPolicy.select(
                inputs: filteredInputs,
                now: dec16,
                calendar: utcCalendar,
                rules: allowWhenFiltered
            ),
            .onThisDay
        )
    }

    func testStorageKeyPreservesLegacyOnThisDayKeyAndSeparatesOtherKinds() {
        XCTAssertEqual(TodayCardPolicy.storageKey(for: .onThisDay), "moments.onThisDay.dismissed")
        let allKeys = Set(TodayCardKind.allCases.map(TodayCardPolicy.storageKey(for:)))
        XCTAssertEqual(allKeys.count, TodayCardKind.allCases.count)
    }

    func testDayKeyUsesCalendarTimeZone() {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let utcLate = utcDate(2026, 12, 16, hour: 20) // 2026-12-17 05:00 in Asia/Tokyo

        XCTAssertEqual(TodayCardPolicy.dayKey(for: utcLate, calendar: utcCalendar), "2026-12-16")
        XCTAssertEqual(TodayCardPolicy.dayKey(for: utcLate, calendar: tokyo), "2026-12-17")
        XCTAssertEqual(
            TodayCardPolicy.dismissalKey(for: .onThisDay, on: utcLate, calendar: tokyo),
            "onThisDay:2026-12-17"
        )
    }

    func testEligibleKindsDeduplicatesCustomPriorityOrder() {
        let dec16 = utcDate(2026, 12, 16)
        let rules = TodayCardPolicy.Rules(priorityOrder: [.onThisDay, .onThisDay, .dueCapsule])
        let eligible = TodayCardPolicy.eligibleKinds(
            inputs: TodayCardInputs(hasDueCapsule: true, hasOnThisDay: true),
            now: dec16,
            calendar: utcCalendar,
            rules: rules
        )
        XCTAssertEqual(eligible, [.onThisDay, .dueCapsule])
    }
}
