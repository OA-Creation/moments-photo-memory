import Foundation
import MomentsCore
import XCTest

final class OnThisDayPickerTests: XCTestCase {
    private static func fixedCalendar(timeZoneID: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID)!
        return calendar
    }

    private static func makeDate(
        year: Int, month: Int, day: Int, hour: Int = 12, minute: Int = 0,
        calendar: Calendar
    ) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testSelectsPastYearHighlightsSortedNewestFirstAndCountsAllDayPhotos() {
        let utc = Self.fixedCalendar(timeZoneID: "UTC")
        let now = Self.makeDate(year: 2026, month: 12, day: 17, calendar: utc)

        let candidates: [OnThisDayPicker.Candidate] = [
            // Same year and future year must be ignored.
            OnThisDayPicker.Candidate(
                photoID: "same-year", chapterName: "Now",
                captureDate: Self.makeDate(year: 2026, month: 12, day: 17, calendar: utc),
                memoryLines: [OnThisDayPicker.MemoryLine(text: "Today", isOwn: true)], isFavorite: true
            ),
            OnThisDayPicker.Candidate(
                photoID: "future-year", chapterName: "Future",
                captureDate: Self.makeDate(year: 2027, month: 12, day: 17, calendar: utc),
                memoryLines: [OnThisDayPicker.MemoryLine(text: "Future", isOwn: true)]
            ),
            // Screenshot must be ignored (neither selected nor counted).
            OnThisDayPicker.Candidate(
                photoID: "shot-2025", chapterName: "Lisbon",
                captureDate: Self.makeDate(year: 2025, month: 12, day: 17, calendar: utc),
                memoryLines: [OnThisDayPicker.MemoryLine(text: "Screenshot", isOwn: true)], isFavorite: true, isScreenshot: true
            ),
            // 2025: 1 favorite photo + 1 unwritten photo => photoCount == 2.
            OnThisDayPicker.Candidate(
                photoID: "lisbon-fav", chapterID: "c-lisbon", chapterName: "Lisbon",
                captureDate: Self.makeDate(year: 2025, month: 12, day: 17, hour: 15, calendar: utc),
                isFavorite: true
            ),
            OnThisDayPicker.Candidate(
                photoID: "lisbon-extra", chapterID: "c-lisbon", chapterName: "Lisbon",
                captureDate: Self.makeDate(year: 2025, month: 12, day: 17, hour: 16, calendar: utc)
            ),
            // 2024: 3 photos, one with both authors' memories outranks single-author favorite.
            OnThisDayPicker.Candidate(
                photoID: "kyoto-1", chapterID: "c-kyoto", chapterName: "Kyoto",
                captureDate: Self.makeDate(year: 2024, month: 12, day: 17, hour: 10, calendar: utc),
                isFavorite: true
            ),
            OnThisDayPicker.Candidate(
                photoID: "kyoto-2", chapterID: "c-kyoto", chapterName: "Kyoto",
                captureDate: Self.makeDate(year: 2024, month: 12, day: 17, hour: 17, calendar: utc),
                memoryLines: [
                    OnThisDayPicker.MemoryLine(text: "\n  Bought two hot cocoas  \nsecond line", isOwn: true),
                    OnThisDayPicker.MemoryLine(text: "Wind by the river was chilly", isOwn: false)
                ]
            ),
            OnThisDayPicker.Candidate(
                photoID: "kyoto-3", chapterID: "c-kyoto", chapterName: "Kyoto",
                captureDate: Self.makeDate(year: 2024, month: 12, day: 17, hour: 18, calendar: utc)
            ),
            // 2023: only unwritten non-favorite photo -> must not surface.
            OnThisDayPicker.Candidate(
                photoID: "clutter-2023", chapterName: "Clutter",
                captureDate: Self.makeDate(year: 2023, month: 12, day: 17, calendar: utc)
            )
        ]

        let selection = OnThisDayPicker.selectCard(candidates: candidates, now: now, calendar: utc)
        XCTAssertEqual(selection?.dayKey, "2026-12-17")
        XCTAssertEqual(selection?.highlights.map(\.year), [2025, 2024])
        XCTAssertEqual(selection?.highlights.map(\.yearsAgo), [1, 2])
        XCTAssertEqual(selection?.highlights.first?.photoID, "lisbon-fav")
        XCTAssertEqual(selection?.highlights.first?.photoCount, 2)

        let kyoto = selection?.highlights.last
        XCTAssertEqual(kyoto?.photoID, "kyoto-2")
        XCTAssertEqual(kyoto?.photoCount, 3)
        XCTAssertEqual(kyoto?.memoryLines, [
            OnThisDayPicker.MemoryLine(text: "Wind by the river was chilly", isOwn: false),
            OnThisDayPicker.MemoryLine(text: "Bought two hot cocoas", isOwn: true)
        ])
    }

    func testLeapDayMatchingAcrossLeapAndNonLeapYears() {
        let utc = Self.fixedCalendar(timeZoneID: "UTC")
        let leapPhoto = OnThisDayPicker.Candidate(
            photoID: "leap-2024", chapterName: "Leap Day",
            localDayKey: "2024-02-29",
            memoryLines: [OnThisDayPicker.MemoryLine(text: "Once every four years", isOwn: true)]
        )
        let feb28Photo = OnThisDayPicker.Candidate(
            photoID: "feb28-2024", chapterName: "Feb 28",
            localDayKey: "2024-02-28",
            isFavorite: true
        )

        // 1. Feb 28 in a non-leap year (2026) surfaces past Feb 29 as leap fallback.
        let nonLeapFeb28 = Self.makeDate(year: 2026, month: 2, day: 28, calendar: utc)
        let fallbackSelection = OnThisDayPicker.selectCard(candidates: [leapPhoto], now: nonLeapFeb28, calendar: utc)
        XCTAssertEqual(fallbackSelection?.highlights.count, 1)
        XCTAssertEqual(fallbackSelection?.highlights.first?.photoID, "leap-2024")
        XCTAssertEqual(fallbackSelection?.highlights.first?.isLeapDayFallback, true)

        // Exact Feb 28 in the same past year outranks Feb 29 fallback on non-leap Feb 28.
        let exactWins = OnThisDayPicker.selectCard(candidates: [leapPhoto, feb28Photo], now: nonLeapFeb28, calendar: utc)
        XCTAssertEqual(exactWins?.highlights.first?.photoID, "feb28-2024")
        XCTAssertEqual(exactWins?.highlights.first?.isLeapDayFallback, false)

        // 2. Feb 28 in a leap year (2028) does NOT pull in Feb 29 (tomorrow is Feb 29).
        let leapYearFeb28 = Self.makeDate(year: 2028, month: 2, day: 28, calendar: utc)
        XCTAssertNil(OnThisDayPicker.selectCard(candidates: [leapPhoto], now: leapYearFeb28, calendar: utc))

        // 3. Feb 29 in a leap year (2028) matches Feb 29 as an exact match.
        let leapYearFeb29 = Self.makeDate(year: 2028, month: 2, day: 29, calendar: utc)
        let exactLeap = OnThisDayPicker.selectCard(candidates: [leapPhoto], now: leapYearFeb29, calendar: utc)
        XCTAssertEqual(exactLeap?.highlights.first?.photoID, "leap-2024")
        XCTAssertEqual(exactLeap?.highlights.first?.yearsAgo, 4)
        XCTAssertEqual(exactLeap?.highlights.first?.isLeapDayFallback, false)

        // 4. Policy flag can disable Feb 28 non-leap fallback cleanly.
        let disabledPolicy = OnThisDayPicker.Policy(includesLeapDayOnFeb28InNonLeapYear: false)
        XCTAssertNil(OnThisDayPicker.selectCard(candidates: [leapPhoto], now: nonLeapFeb28, calendar: utc, policy: disabledPolicy))

        // 5. referenceDate rejects invalid calendar dates such as 2026-02-29 instead of rolling over.
        XCTAssertNil(OnThisDayPicker.referenceDate(fromDayKey: "2026-02-29", calendar: utc))
        XCTAssertNotNil(OnThisDayPicker.referenceDate(fromDayKey: "2028-02-29", calendar: utc))
    }

    func testDateEdgesAndTimeZonesWithFixedCalendars() {
        let utc = Self.fixedCalendar(timeZoneID: "UTC")
        let tokyo = Self.fixedCalendar(timeZoneID: "Asia/Tokyo")
        let losAngeles = Self.fixedCalendar(timeZoneID: "America/Los_Angeles")

        // 2026-12-31 20:00 UTC is Dec 31, 2026 in UTC & LA, but Jan 1, 2027 in Tokyo.
        let instant = Self.makeDate(year: 2026, month: 12, day: 31, hour: 20, calendar: utc)

        let dec31 = OnThisDayPicker.Candidate(
            photoID: "dec31-2025", chapterName: "New Year's Eve",
            localDayKey: "2025-12-31",
            memoryLines: [OnThisDayPicker.MemoryLine(text: "Fireworks", isOwn: true)]
        )
        let jan01 = OnThisDayPicker.Candidate(
            photoID: "jan01-2026", chapterName: "New Year's Day",
            localDayKey: "2026-01-01",
            memoryLines: [OnThisDayPicker.MemoryLine(text: "First sunrise", isOwn: true)]
        )

        let utcSelection = OnThisDayPicker.selectCard(candidates: [dec31, jan01], now: instant, calendar: utc)
        XCTAssertEqual(utcSelection?.dayKey, "2026-12-31")
        XCTAssertEqual(utcSelection?.highlights.map(\.photoID), ["dec31-2025"])

        let laSelection = OnThisDayPicker.selectCard(candidates: [dec31, jan01], now: instant, calendar: losAngeles)
        XCTAssertEqual(laSelection?.dayKey, "2026-12-31")
        XCTAssertEqual(laSelection?.highlights.map(\.photoID), ["dec31-2025"])

        let tokyoSelection = OnThisDayPicker.selectCard(candidates: [dec31, jan01], now: instant, calendar: tokyo)
        XCTAssertEqual(tokyoSelection?.dayKey, "2027-01-01")
        XCTAssertEqual(tokyoSelection?.highlights.map(\.photoID), ["jan01-2026"])
        XCTAssertEqual(tokyoSelection?.highlights.first?.yearsAgo, 1)
    }

    func testDismissForTodayHidesOnlyTodayAndReturnsQuietlyNextDay() {
        let utc = Self.fixedCalendar(timeZoneID: "UTC")
        let tokyo = Self.fixedCalendar(timeZoneID: "Asia/Tokyo")
        let dec17 = Self.makeDate(year: 2026, month: 12, day: 17, hour: 20, calendar: utc)
        let dec18 = Self.makeDate(year: 2026, month: 12, day: 18, hour: 8, calendar: utc)

        let candidates: [OnThisDayPicker.Candidate] = [
            OnThisDayPicker.Candidate(
                photoID: "dec17-2024", chapterName: "Winter Walk",
                localDayKey: "2024-12-17", isFavorite: true
            ),
            OnThisDayPicker.Candidate(
                photoID: "dec18-2024", chapterName: "Morning Coffee",
                localDayKey: "2024-12-18", isFavorite: true
            )
        ]

        // Dismissed on 2026-12-17 -> hidden on 2026-12-17 in UTC.
        XCTAssertNil(OnThisDayPicker.selectCard(
            candidates: candidates, now: dec17, calendar: utc, dismissedDayKey: "2026-12-17"
        ))
        // Same instant in Tokyo is already 2026-12-18 -> quietly returns.
        let tokyoNextDay = OnThisDayPicker.selectCard(
            candidates: candidates, now: dec17, calendar: tokyo, dismissedDayKey: "2026-12-17"
        )
        XCTAssertEqual(tokyoNextDay?.dayKey, "2026-12-18")
        XCTAssertEqual(tokyoNextDay?.highlights.map(\.photoID), ["dec18-2024"])

        // Next day in UTC -> quietly returns with Dec 18's memories.
        let utcNextDay = OnThisDayPicker.selectCard(
            candidates: candidates, now: dec18, calendar: utc, dismissedDayKey: "2026-12-17"
        )
        XCTAssertEqual(utcNextDay?.dayKey, "2026-12-18")
        XCTAssertEqual(utcNextDay?.highlights.map(\.photoID), ["dec18-2024"])
    }

    func testSingleSlotArbitrationWithTodayCardPolicyAndFavoritesOverride() {
        let utc = Self.fixedCalendar(timeZoneID: "UTC")
        let now = Self.makeDate(year: 2026, month: 6, day: 15, calendar: utc)
        let photo = OnThisDayPicker.Candidate(
            photoID: "summer-2024", chapterName: "Coast", localDayKey: "2024-06-15"
        )

        // Unwritten and not favorite -> nil; passing favoritePhotoIDs promotes it.
        XCTAssertNil(OnThisDayPicker.selectCard(candidates: [photo], now: now, calendar: utc))
        let promoted = OnThisDayPicker.selectCard(
            candidates: [photo], now: now, calendar: utc, favoritePhotoIDs: ["summer-2024"]
        )
        XCTAssertEqual(promoted?.highlights.first?.isFavorite, true)

        // Higher-priority Today card (due capsule / anniversary) wins the single slot.
        XCTAssertNil(OnThisDayPicker.selectCard(
            candidates: [photo], now: now, calendar: utc, favoritePhotoIDs: ["summer-2024"], hasDueCapsule: true
        ))
        XCTAssertNil(OnThisDayPicker.selectCard(
            candidates: [photo], now: now, calendar: utc, favoritePhotoIDs: ["summer-2024"], hasAnniversaryToday: true
        ))

        // Active person filter hides the Today card slot.
        XCTAssertNil(OnThisDayPicker.selectCard(
            candidates: [photo], now: now, calendar: utc, favoritePhotoIDs: ["summer-2024"], isFiltered: true
        ))
    }
}
