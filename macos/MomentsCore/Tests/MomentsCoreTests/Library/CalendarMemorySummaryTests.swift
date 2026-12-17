import Foundation
import XCTest
@testable import MomentsCore

final class CalendarMemorySummaryTests: XCTestCase {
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
        calendar: Calendar
    ) throws -> Date {
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )
        return try XCTUnwrap(calendar.date(from: components))
    }

    func testDayKeyParsingAndLeapYearValidation() {
        XCTAssertEqual(CalendarDayKey(parsing: "2024-02-29")?.keyString, "2024-02-29")
        XCTAssertNil(CalendarDayKey(parsing: "2026-02-29"))
        XCTAssertEqual(CalendarDayKey(parsing: "2000-02-29")?.day, 29)
        XCTAssertNil(CalendarDayKey(parsing: "1900-02-29"))
        XCTAssertNil(CalendarDayKey(parsing: "2026-13-01"))
        XCTAssertNil(CalendarDayKey(parsing: "2026-04-31"))
        XCTAssertNil(CalendarDayKey(parsing: "2026/10/14"))
        XCTAssertNil(CalendarDayKey(parsing: "2026-10-1"))
        XCTAssertNil(CalendarDayKey(parsing: "abcd-10-14"))
    }

    func testYearMonthShiftingAndDaysInMonth() throws {
        let jan = try XCTUnwrap(CalendarYearMonth(year: 2026, month: 1))
        XCTAssertEqual(jan.shifted(byMonths: -1), CalendarYearMonth(year: 2025, month: 12))
        XCTAssertEqual(jan.shifted(byMonths: 11), CalendarYearMonth(year: 2026, month: 12))
        XCTAssertEqual(jan.shifted(byMonths: 12), CalendarYearMonth(year: 2027, month: 1))
        XCTAssertEqual(CalendarYearMonth(year: 2024, month: 2)?.daysInMonth, 29)
        XCTAssertEqual(CalendarYearMonth(year: 2026, month: 2)?.daysInMonth, 28)
        XCTAssertEqual(CalendarYearMonth(year: 2026, month: 10)?.daysInMonth, 31)
        XCTAssertNil(CalendarYearMonth(year: 1, month: 1)?.shifted(byMonths: -1))

        let calendar = makeCalendar()
        let oct = try XCTUnwrap(CalendarYearMonth(year: 2026, month: 10))
        let range = try XCTUnwrap(oct.dateRange(in: calendar))
        XCTAssertEqual(range.dayCount(in: calendar), 31)
    }

    func testGentleFourSeasonColourScalePolicyAndModes() {
        let recommended = CalendarMemoryPolicy.recommended
        XCTAssertEqual(recommended.coloringMode, .photosAndMemories)
        XCTAssertFalse(recommended.showsNumbersOnSeasonTiles)
        XCTAssertFalse(recommended.tracksStreaks)

        // Quiet day
        XCTAssertEqual(recommended.toneLevel(photoCount: 0, writtenMemoryCount: 0), .empty)
        // Photos without written memories
        XCTAssertEqual(recommended.toneLevel(photoCount: 1, writtenMemoryCount: 0), .whisper)
        XCTAssertEqual(recommended.toneLevel(photoCount: 2, writtenMemoryCount: 0), .whisper)
        XCTAssertEqual(recommended.toneLevel(photoCount: 3, writtenMemoryCount: 0), .soft)
        XCTAssertEqual(recommended.toneLevel(photoCount: 8, writtenMemoryCount: 0), .warm)
        XCTAssertEqual(recommended.toneLevel(photoCount: 15, writtenMemoryCount: 0), .rich)

        // Written memories warm the day up by one gentle step (capped at .rich)
        XCTAssertEqual(recommended.toneLevel(photoCount: 1, writtenMemoryCount: 1), .soft)
        XCTAssertEqual(recommended.toneLevel(photoCount: 3, writtenMemoryCount: 1), .warm)
        XCTAssertEqual(recommended.toneLevel(photoCount: 8, writtenMemoryCount: 2), .rich)
        XCTAssertEqual(recommended.toneLevel(photoCount: 20, writtenMemoryCount: 5), .rich)

        // Day-only written memory without photos still registers gently
        XCTAssertEqual(recommended.toneLevel(photoCount: 0, writtenMemoryCount: 1), .whisper)
        XCTAssertEqual(recommended.toneLevel(photoCount: 0, writtenMemoryCount: 2), .soft)

        // Cheap policy flip: photos-only (Q4 B) and memories-only (Q4 C)
        let photosOnly = CalendarMemoryPolicy(coloringMode: .photosOnly)
        XCTAssertEqual(photosOnly.toneLevel(photoCount: 1, writtenMemoryCount: 5), .whisper)
        XCTAssertEqual(photosOnly.toneLevel(photoCount: 0, writtenMemoryCount: 3), .empty)

        let memoriesOnly = CalendarMemoryPolicy(coloringMode: .memoriesOnly)
        XCTAssertEqual(memoriesOnly.toneLevel(photoCount: 25, writtenMemoryCount: 0), .empty)
        XCTAssertEqual(memoriesOnly.toneLevel(photoCount: 1, writtenMemoryCount: 1), .whisper)
        XCTAssertEqual(memoriesOnly.toneLevel(photoCount: 1, writtenMemoryCount: 2), .soft)
        XCTAssertEqual(memoriesOnly.toneLevel(photoCount: 1, writtenMemoryCount: 3), .warm)
        XCTAssertEqual(memoriesOnly.toneLevel(photoCount: 1, writtenMemoryCount: 5), .rich)
    }

    func testAggregationPrefersLocalDayKeyResolvesWritersCoverAndPrimaryPlace() throws {
        let utc = makeCalendar(identifier: "UTC")
        // 2026-10-13 23:30 UTC would be Oct 13 in UTC, but localDayKey pins it to Oct 14 (Tokyo).
        let tokyoMorningUTC = try makeDate(2026, 10, 13, hour: 23, minute: 30, calendar: utc)
        let afternoon = try makeDate(2026, 10, 14, hour: 5, minute: 0, calendar: utc)
        let evening = try makeDate(2026, 10, 14, hour: 9, minute: 0, calendar: utc)

        let photos: [CalendarPhotoItem] = [
            CalendarPhotoItem(id: "p3", localDayKey: "2026-10-14", captureDate: evening, isFavorite: false, hasOwnMemory: true, hasPartnerMemory: true, placeName: "Kyoto"),
            CalendarPhotoItem(id: "p1", localDayKey: "2026-10-14", captureDate: tokyoMorningUTC, isFavorite: true, hasOwnMemory: false, hasPartnerMemory: false, placeName: "Kyoto"),
            CalendarPhotoItem(id: "p2", localDayKey: "2026-10-14", captureDate: afternoon, isFavorite: false, hasOwnMemory: false, hasPartnerMemory: false, placeName: "Arashiyama"),
            // Fallback to captureDate when localDayKey is nil
            CalendarPhotoItem(id: "p4", localDayKey: nil, captureDate: try makeDate(2026, 10, 16, hour: 10, calendar: utc), hasOwnMemory: true, placeName: "  Uji  "),
            // Undated photo is ignored safely
            CalendarPhotoItem(id: "undated", localDayKey: nil, captureDate: nil),
        ]

        let index = CalendarMemorySummary.aggregate(photos: photos, calendar: utc)
        XCTAssertEqual(index.availableYears, [2026])
        XCTAssertEqual(index.availableMonths, [CalendarYearMonth(year: 2026, month: 10)!])
        XCTAssertEqual(index.totalPhotoCount, 4)
        XCTAssertEqual(index.totalWrittenMemoryCount, 3)

        let oct = try XCTUnwrap(index.monthSummary(year: 2026, month: 10))
        XCTAssertEqual(oct.photoCount, 4)
        XCTAssertEqual(oct.writtenMemoryCount, 3)
        XCTAssertEqual(oct.activeDayCount, 2)

        let day14 = try XCTUnwrap(oct.day(number: 14))
        XCTAssertEqual(day14.photoIDs, ["p1", "p2", "p3"])
        // Both-wrote memory beats favorite-only and earliest photo for cover.
        XCTAssertEqual(day14.coverPhotoID, "p3")
        XCTAssertEqual(day14.writer, .both)
        XCTAssertEqual(day14.writtenMemoryCount, 2)
        XCTAssertEqual(day14.primaryPlaceName, "Kyoto")
        // 3 photos -> base .soft(2) + written memory boost(+1) = .warm(3)
        XCTAssertEqual(day14.seasonTone, .warm)

        let day16 = try XCTUnwrap(oct.day(number: 16))
        XCTAssertEqual(day16.photoIDs, ["p4"])
        XCTAssertEqual(day16.writer, .me)
        XCTAssertEqual(day16.primaryPlaceName, "Uji")
        // 1 photo -> base .whisper(1) + written memory boost(+1) = .soft(2)
        XCTAssertEqual(day16.seasonTone, .soft)
    }

    func testWholeDayMemoriesMergeWithAndWithoutPhotos() throws {
        let utc = makeCalendar()
        let photos = [
            CalendarPhotoItem(id: "p1", localDayKey: "2026-10-10", hasOwnMemory: true),
        ]
        let dayMemories = [
            CalendarDayMemoryItem(dayKey: "2026-10-10", isOwn: false, count: 1),
            CalendarDayMemoryItem(dayKey: "2026-10-20", isOwn: false, count: 1),
        ]

        let index = CalendarMemorySummary.aggregate(photos: photos, dayMemories: dayMemories, calendar: utc)
        let oct = try XCTUnwrap(index.monthSummary(year: 2026, month: 10))

        let day10 = try XCTUnwrap(oct.day(number: 10))
        XCTAssertEqual(day10.writer, .both)
        XCTAssertEqual(day10.writtenMemoryCount, 2)

        let day20 = try XCTUnwrap(oct.day(number: 20))
        XCTAssertEqual(day20.photoCount, 0)
        XCTAssertNil(day20.coverPhotoID)
        XCTAssertEqual(day20.writer, .partner)
        XCTAssertEqual(day20.seasonTone, .whisper)
    }

    func testMonthGridSlotsRespectFirstWeekdayAndDayTonesLength() throws {
        // October 1, 2026 is a Thursday (weekday = 5).
        let mondayFirst = makeCalendar(firstWeekday: 2)
        let sundayFirst = makeCalendar(firstWeekday: 1)

        let index = CalendarMemorySummary.aggregate(
            photos: [CalendarPhotoItem(id: "p1", localDayKey: "2026-10-14")],
            calendar: mondayFirst
        )
        let oct = try XCTUnwrap(index.monthSummary(year: 2026, month: 10))

        let monSlots = oct.gridSlots(calendar: mondayFirst)
        XCTAssertEqual(monSlots.count, 3 + 31)
        XCTAssertEqual(monSlots.prefix(3).compactMap(\.dayNumber), [])
        XCTAssertEqual(monSlots[3].dayNumber, 1)
        XCTAssertEqual(monSlots.last?.dayNumber, 31)
        XCTAssertTrue(monSlots[3 + 13].hasPhotos)

        let sunSlots = oct.gridSlots(calendar: sundayFirst)
        XCTAssertEqual(sunSlots.count, 4 + 31)
        XCTAssertEqual(sunSlots.prefix(4).compactMap(\.dayNumber), [])
        XCTAssertEqual(sunSlots[4].dayNumber, 1)

        let tones = oct.dayTones()
        XCTAssertEqual(tones.count, 31)
        XCTAssertEqual(tones[0], .empty)
        XCTAssertEqual(tones[13], .whisper)
    }

    func testYearSummaryAndDefaultNavigationSelections() throws {
        let utc = makeCalendar()
        let photos = [
            CalendarPhotoItem(id: "a", localDayKey: "2026-04-02", hasOwnMemory: true),
            CalendarPhotoItem(id: "b", localDayKey: "2026-10-03"),
            CalendarPhotoItem(id: "c", localDayKey: "2026-10-14", hasPartnerMemory: true),
            CalendarPhotoItem(id: "d", localDayKey: "2025-12-25"),
        ]

        let index = CalendarMemorySummary.aggregate(photos: photos, calendar: utc)
        XCTAssertEqual(index.availableYears, [2026, 2025])
        XCTAssertEqual(index.availableMonths.map(\.keyString), ["2026-10", "2026-04", "2025-12"])

        let year2026 = index.yearSummary(year: 2026)
        XCTAssertEqual(year2026.months.count, 12)
        XCTAssertEqual(year2026.photoCount, 3)
        XCTAssertEqual(year2026.writtenMemoryCount, 2)
        XCTAssertEqual(year2026.activeDayCount, 3)
        XCTAssertEqual(year2026.month(4)?.photoCount, 1)
        XCTAssertEqual(year2026.month(10)?.photoCount, 2)
        XCTAssertEqual(year2026.month(6)?.photoCount, 0)

        // Default selected day prefers today if it has photos, else latest photo day in month.
        let oct = try XCTUnwrap(year2026.month(10))
        XCTAssertEqual(oct.defaultSelectedDayKey(today: CalendarDayKey(parsing: "2026-10-03")), CalendarDayKey(parsing: "2026-10-03"))
        XCTAssertEqual(oct.defaultSelectedDayKey(today: CalendarDayKey(parsing: "2026-10-20")), CalendarDayKey(parsing: "2026-10-14"))
        XCTAssertNil(year2026.month(6)?.defaultSelectedDayKey(today: CalendarDayKey(parsing: "2026-06-15")))

        // Initial month prefers today's month if it has photos, else newest month with photos.
        XCTAssertEqual(index.initialMonth(today: try makeDate(2026, 4, 15, calendar: utc), calendar: utc).keyString, "2026-04")
        XCTAssertEqual(index.initialMonth(today: try makeDate(2026, 12, 16, calendar: utc), calendar: utc).keyString, "2026-10")

        // Empty index falls back to today's month.
        let empty = CalendarMemorySummary.aggregate(photos: [], calendar: utc)
        XCTAssertEqual(empty.initialMonth(today: try makeDate(2026, 12, 16, calendar: utc), calendar: utc).keyString, "2026-12")
    }

    func testDateWasCorrectedOverridesStaleLocalDayKeyLikePhotoNoteDay() throws {
        let utc = makeCalendar(identifier: "UTC")
        let correctedDate = try makeDate(2026, 10, 20, hour: 14, calendar: utc)
        let originalDate = try makeDate(2026, 10, 13, hour: 23, minute: 30, calendar: utc)

        let photos = [
            // User corrected the date: stale localDayKey ("2026-10-14") must be ignored.
            CalendarPhotoItem(
                id: "corrected",
                localDayKey: "2026-10-14",
                dateWasCorrected: true,
                captureDate: correctedDate
            ),
            // Uncorrected travel photo: localDayKey ("2026-10-14") stays authoritative.
            CalendarPhotoItem(
                id: "uncorrected",
                localDayKey: "2026-10-14",
                dateWasCorrected: false,
                captureDate: originalDate
            ),
        ]

        let index = CalendarMemorySummary.aggregate(photos: photos, calendar: utc)
        let oct = try XCTUnwrap(index.monthSummary(year: 2026, month: 10))
        XCTAssertEqual(oct.day(number: 14)?.photoIDs, ["uncorrected"])
        XCTAssertEqual(oct.day(number: 20)?.photoIDs, ["corrected"])
    }

    func testNonGregorianCalendarsKeepGregorianDayKeysAndGridAlignment() throws {
        let utc = makeCalendar(identifier: "UTC", firstWeekday: 2)
        let oct14 = try makeDate(2026, 10, 14, hour: 15, calendar: utc)
        let oct1Start = try makeDate(2026, 10, 1, hour: 0, calendar: utc)

        for identifier in [Calendar.Identifier.buddhist, Calendar.Identifier.japanese] {
            var nonGregorian = Calendar(identifier: identifier)
            nonGregorian.timeZone = utc.timeZone
            nonGregorian.firstWeekday = 2

            XCTAssertEqual(CalendarDayKey(date: oct14, calendar: nonGregorian)?.keyString, "2026-10-14")
            XCTAssertEqual(CalendarYearMonth(date: oct14, calendar: nonGregorian).keyString, "2026-10")
            XCTAssertEqual(CalendarDayKey(parsing: "2026-10-01")?.startOfDay(in: nonGregorian), oct1Start)

            let octYM = try XCTUnwrap(CalendarYearMonth(year: 2026, month: 10))
            let range = try XCTUnwrap(octYM.dateRange(in: nonGregorian))
            XCTAssertEqual(range.from, oct1Start)
            XCTAssertEqual(range.dayCount(in: nonGregorian), 31)

            // Aggregate mixes a localDayKey photo and a captureDate-only photo; both land on 2026-10-14.
            let index = CalendarMemorySummary.aggregate(
                photos: [
                    CalendarPhotoItem(id: "local", localDayKey: "2026-10-14"),
                    CalendarPhotoItem(id: "fallback", captureDate: oct14),
                ],
                calendar: nonGregorian
            )
            let oct = try XCTUnwrap(index.monthSummary(year: 2026, month: 10))
            XCTAssertEqual(oct.day(number: 14)?.photoCount, 2)

            // Oct 1, 2026 is Thursday -> 3 leading blanks in Monday-first layout even under Buddhist/Japanese calendars.
            let slots = oct.gridSlots(calendar: nonGregorian)
            XCTAssertEqual(slots.count, 3 + 31)
            XCTAssertEqual(slots.prefix(3).compactMap(\.dayNumber), [])
            XCTAssertEqual(slots[3].dayNumber, 1)
        }
    }

    func testMonthAndYearSummaryInitDefendAgainstDuplicatesCrossMonthAndUnsortedInput() throws {
        let octYM = try XCTUnwrap(CalendarYearMonth(year: 2026, month: 10))
        let sep14 = try XCTUnwrap(CalendarDayKey(parsing: "2026-09-14"))
        let oct14 = try XCTUnwrap(CalendarDayKey(parsing: "2026-10-14"))

        let first = CalendarDaySummary(
            dayKey: oct14, photoIDs: ["a"], coverPhotoID: "a",
            writtenMemoryCount: 0, writer: .none, primaryPlaceName: nil, seasonTone: .whisper
        )
        let replacement = CalendarDaySummary(
            dayKey: oct14, photoIDs: ["a", "b"], coverPhotoID: "b",
            writtenMemoryCount: 1, writer: .me, primaryPlaceName: "Kyoto", seasonTone: .soft
        )
        let foreign = CalendarDaySummary(
            dayKey: sep14, photoIDs: ["x"], coverPhotoID: "x",
            writtenMemoryCount: 2, writer: .both, primaryPlaceName: "Osaka", seasonTone: .warm
        )

        // Must not fatal-trap on duplicate day 14 and must ignore September's day.
        let oct = CalendarMonthSummary(yearMonth: octYM, days: [first, foreign, replacement])
        XCTAssertEqual(oct.activeDayCount, 1)
        XCTAssertEqual(oct.photoCount, 2)
        XCTAssertEqual(oct.writtenMemoryCount, 1)
        XCTAssertEqual(oct.day(number: 14), replacement)

        // CalendarYearSummary looks up by calendar month number even for unsorted subsets and drops other years.
        let apr2026 = CalendarMonthSummary(yearMonth: try XCTUnwrap(CalendarYearMonth(year: 2026, month: 4)), days: [])
        let oct2025 = CalendarMonthSummary(yearMonth: try XCTUnwrap(CalendarYearMonth(year: 2025, month: 10)), days: [])
        let yearSummary = CalendarYearSummary(year: 2026, months: [oct, oct2025, apr2026])
        XCTAssertEqual(yearSummary.months.map(\.yearMonth.month), [4, 10])
        XCTAssertEqual(yearSummary.month(10)?.photoCount, 2)
        XCTAssertEqual(yearSummary.month(4)?.photoCount, 0)
        XCTAssertNil(yearSummary.month(1))
    }

    func testEmptyMonthLeapFebAndZeroLeadingBlankGridSlots() throws {
        let mondayFirst = makeCalendar(identifier: "UTC", firstWeekday: 2)
        let empty = CalendarMemorySummary.aggregate(photos: [], calendar: mondayFirst)

        // Leap-year February 2024 (29 days; Feb 1, 2024 is Thursday -> 3 leading blanks Monday-first).
        let feb2024 = try XCTUnwrap(empty.monthSummary(year: 2024, month: 2))
        let febSlots = feb2024.gridSlots(calendar: mondayFirst)
        XCTAssertEqual(febSlots.count, 3 + 29)
        XCTAssertEqual(feb2024.dayTones(), Array(repeating: .empty, count: 29))
        XCTAssertTrue(febSlots.allSatisfy { !$0.hasPhotos })

        // June 1, 2026 is a Monday -> 0 leading blanks in Monday-first layout.
        let jun2026 = try XCTUnwrap(empty.monthSummary(year: 2026, month: 6))
        let junSlots = jun2026.gridSlots(calendar: mondayFirst)
        XCTAssertEqual(junSlots.count, 30)
        XCTAssertEqual(junSlots.first?.dayNumber, 1)
        XCTAssertEqual(junSlots.last?.dayNumber, 30)
    }

    func testTieBreakingForPrimaryPlaceAndCoverPhotoID() throws {
        let utc = makeCalendar(identifier: "UTC")
        let t1 = try makeDate(2026, 10, 14, hour: 9, calendar: utc)
        let t2 = try makeDate(2026, 10, 14, hour: 10, calendar: utc)

        // Equal frequency places ("Uji" x1 at t1, "Nara" x1 at t2): earliest chronological photo wins.
        // Equal cover priority (both favorite, no memories): earliest photo ("p-early") wins.
        let photos = [
            CalendarPhotoItem(id: "p-late", localDayKey: "2026-10-14", captureDate: t2, isFavorite: true, placeName: "Nara"),
            CalendarPhotoItem(id: "p-early", localDayKey: "2026-10-14", captureDate: t1, isFavorite: true, placeName: "Uji"),
        ]
        let index = CalendarMemorySummary.aggregate(photos: photos, calendar: utc)
        let day = try XCTUnwrap(index.monthSummary(year: 2026, month: 10)?.day(number: 14))
        XCTAssertEqual(day.primaryPlaceName, "Uji")
        XCTAssertEqual(day.coverPhotoID, "p-early")

        // Equal timestamp and equal priority: lexicographically smallest ID wins deterministically.
        let sameTimePhotos = [
            CalendarPhotoItem(id: "b-photo", localDayKey: "2026-10-15", captureDate: t1, isFavorite: true),
            CalendarPhotoItem(id: "a-photo", localDayKey: "2026-10-15", captureDate: t1, isFavorite: true),
        ]
        let sameTimeIndex = CalendarMemorySummary.aggregate(photos: sameTimePhotos, calendar: utc)
        let day15 = try XCTUnwrap(sameTimeIndex.monthSummary(year: 2026, month: 10)?.day(number: 15))
        XCTAssertEqual(day15.photoIDs, ["a-photo", "b-photo"])
        XCTAssertEqual(day15.coverPhotoID, "a-photo")
    }

    func testZeroCountDayMemoryItemIsIgnoredWithoutCreatingDayBucket() throws {
        let utc = makeCalendar(identifier: "UTC")
        let index = CalendarMemorySummary.aggregate(
            photos: [],
            dayMemories: [CalendarDayMemoryItem(dayKey: "2026-10-14", isOwn: true, count: 0)],
            calendar: utc
        )
        XCTAssertTrue(index.daysByKey.isEmpty)
        XCTAssertTrue(index.availableMonths.isEmpty)
        XCTAssertEqual(index.totalWrittenMemoryCount, 0)
    }

    func testToneLevelMonotonicityAcrossAllBoostsAndColoringModes() {
        let policies: [CalendarMemoryPolicy] = [
            CalendarMemoryPolicy(coloringMode: .photosAndMemories, writtenMemoryToneBoost: 0),
            CalendarMemoryPolicy(coloringMode: .photosAndMemories, writtenMemoryToneBoost: 1),
            CalendarMemoryPolicy(coloringMode: .photosAndMemories, writtenMemoryToneBoost: 2),
            CalendarMemoryPolicy(coloringMode: .photosOnly),
            CalendarMemoryPolicy(coloringMode: .memoriesOnly),
        ]

        for policy in policies {
            XCTAssertFalse(policy.showsNumbersOnSeasonTiles)
            XCTAssertFalse(policy.tracksStreaks)

            for photos in 0...20 {
                for memories in 0...5 {
                    let current = policy.toneLevel(photoCount: photos, writtenMemoryCount: memories)
                    if photos > 0 {
                        let fewerPhotos = policy.toneLevel(photoCount: photos - 1, writtenMemoryCount: memories)
                        XCTAssertGreaterThanOrEqual(
                            current,
                            fewerPhotos,
                            "Non-monotonic in photoCount for \(policy) at photos=\(photos), memories=\(memories)"
                        )
                    }
                    if memories > 0 {
                        let fewerMemories = policy.toneLevel(photoCount: photos, writtenMemoryCount: memories - 1)
                        XCTAssertGreaterThanOrEqual(
                            current,
                            fewerMemories,
                            "Non-monotonic in writtenMemoryCount for \(policy) at photos=\(photos), memories=\(memories)"
                        )
                    }
                }
            }
        }
    }
}
