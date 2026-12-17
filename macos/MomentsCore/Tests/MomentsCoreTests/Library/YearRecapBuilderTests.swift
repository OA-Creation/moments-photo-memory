import Foundation
import XCTest
@testable import MomentsCore

final class YearRecapBuilderTests: XCTestCase {
    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    private func makeDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func testAvailableYearsExcludesDeletedScreenshotsAndUsesLocalDayKey() {
        let moments: [RecapMomentInput] = [
            RecapMomentInput(id: "p1", localDayKey: "2024-05-01"),
            RecapMomentInput(id: "p2", captureDate: makeDate(2026, 1, 1, hour: 1), localDayKey: "2025-12-31"),
            RecapMomentInput(id: "p3", captureDate: makeDate(2026, 10, 14)),
            RecapMomentInput(id: "del", localDayKey: "2023-07-07", isDeleted: true),
            RecapMomentInput(id: "shot", localDayKey: "2022-03-03", isScreenshot: true),
            RecapMomentInput(id: "undated"),
        ]

        let years = YearRecapBuilder.availableYears(from: moments, calendar: utcCalendar)
        XCTAssertEqual(years, [2026, 2025, 2024])
    }

    func testBuildAggregatesCountsCitiesSeasonsAndCoverDeterministically() {
        let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")
        let moments: [RecapMomentInput] = [
            RecapMomentInput(
                id: "jan-1", localDayKey: "2026-01-12",
                hasOwnMemory: true, featuredMemoryText: "\n  Fresh snow outside the cabin  \nSecond line",
                countryKey: "JP", cityName: "Sapporo", chapterID: "ch-winter",
                personIDs: ["partner"]
            ),
            RecapMomentInput(
                id: "apr-1", localDayKey: "2026-04-08",
                isVideo: true, countryKey: "CH", cityName: "Interlaken", chapterID: "ch-spring"
            ),
            RecapMomentInput(
                id: "jul-cover", localDayKey: "2026-07-19",
                isOwnFavorite: true, isPartnerFavorite: true,
                hasOwnMemory: true, hasPartnerMemory: true,
                ownReplyCount: 2, partnerReplyCount: 1,
                featuredMemoryText: "The lighthouse lit up right as the ferry arrived.",
                countryKey: "jp", cityName: "Kamakura", chapterID: "ch-summer",
                personIDs: ["me", "partner"], isChapterCover: true
            ),
            RecapMomentInput(
                id: "oct-1", localDayKey: "2026-10-14",
                countryKey: "JP", cityName: "Kyoto", chapterID: "ch-autumn",
                personIDs: ["me"]
            ),
            RecapMomentInput(
                id: "oct-2", localDayKey: "2026-10-15",
                hasOwnMemory: true, featuredMemoryText: "Ginkgo leaves along the Kamo River.",
                countryKey: "JP", cityName: "kyoto", chapterID: "ch-autumn"
            ),
            RecapMomentInput(
                id: "ignored-shot", localDayKey: "2026-10-15",
                isScreenshot: true, countryKey: "FR", cityName: "Paris", chapterID: "ch-shot"
            ),
            RecapMomentInput(
                id: "other-year", localDayKey: "2025-12-20",
                countryKey: "PT", cityName: "Lisbon", chapterID: "ch-2025"
            ),
        ]

        let recap = YearRecapBuilder.build(year: 2026, from: moments, couple: couple, calendar: utcCalendar)
        XCTAssertNotNil(recap)
        guard let recap else { return }

        XCTAssertEqual(recap.coverPhotoID, "jul-cover")
        XCTAssertEqual(recap.summary.year, 2026)
        XCTAssertEqual(recap.summary.photoCount, 4)
        XCTAssertEqual(recap.summary.videoCount, 1)
        XCTAssertEqual(recap.summary.chapterCount, 4)
        XCTAssertEqual(recap.summary.countryCount, 2)
        XCTAssertEqual(recap.summary.cityCount, 4)
        XCTAssertEqual(recap.summary.cities.first, "Kyoto")
        XCTAssertEqual(recap.summary.memoryCount, 4)
        XCTAssertEqual(recap.summary.replyCount, 3)
        XCTAssertEqual(recap.summary.firstHighlightCity, "Sapporo")
        XCTAssertEqual(recap.summary.lastHighlightCity, "Kyoto")

        XCTAssertEqual(recap.months.map(\.month), [1, 4, 7, 10])
        XCTAssertEqual(recap.months.map(\.season), [.winter, .spring, .summer, .autumn])
        XCTAssertEqual(recap.months[0].highlightSnippet, "Fresh snow outside the cabin")
        XCTAssertEqual(recap.months[0].dayKey, "2026-01-12")
        XCTAssertEqual(recap.months[3].representativePhotoID, "oct-2")
        XCTAssertEqual(recap.months[3].highlightSnippet, "Ginkgo leaves along the Kamo River.")
        XCTAssertEqual(recap.seasonalHighlights.map(\.month), [1, 4, 7, 10])
    }

    func testEmptyOrIneligibleYearReturnsNil() {
        let moments: [RecapMomentInput] = [
            RecapMomentInput(id: "d1", localDayKey: "2026-06-01", isDeleted: true),
            RecapMomentInput(id: "s1", localDayKey: "2026-06-02", isScreenshot: true),
            RecapMomentInput(id: "old", localDayKey: "2025-06-02"),
        ]
        XCTAssertNil(YearRecapBuilder.build(year: 2026, from: moments, calendar: utcCalendar))
    }

    func testVideoOnlyYearStillProducesCoverAndMonthlyCard() {
        let moments = [RecapMomentInput(id: "v1", localDayKey: "2026-08-03", isVideo: true, cityName: "Nara")]
        let recap = YearRecapBuilder.build(year: 2026, from: moments, calendar: utcCalendar)
        XCTAssertEqual(recap?.coverPhotoID, "v1")
        XCTAssertEqual(recap?.summary.photoCount, 0)
        XCTAssertEqual(recap?.summary.videoCount, 1)
    }

    func testShelfHintAppearsDecJanOnlyOnChaptersShelfAndNeverOnRecentTodayCard() {
        let policy = YearRecapHintPolicy.default
        let dec2026 = makeDate(2026, 12, 16)
        let jan2027 = makeDate(2027, 1, 8)
        let feb2027 = makeDate(2027, 2, 1)
        let nov2026 = makeDate(2026, 11, 30)

        // Section 5 item 6: lives ONLY on Chapters > Shelf, NEVER on Recent today card.
        let decShelf = policy.hint(
            for: .chaptersShelf, on: dec2026,
            availableYears: [2026, 2025], dismissedYears: [], calendar: utcCalendar
        )
        XCTAssertEqual(decShelf?.year, 2026)
        XCTAssertEqual(decShelf?.surface, .chaptersShelf)
        XCTAssertEqual(decShelf?.policy.stringTable, "Review")

        XCTAssertNil(policy.hint(
            for: .recentTodayCard, on: dec2026,
            availableYears: [2026, 2025], dismissedYears: [], calendar: utcCalendar
        ))

        // January hints the year that just wrapped up (2026), still shelf-only.
        let janShelf = policy.hint(
            for: .chaptersShelf, on: jan2027,
            availableYears: [2026, 2027], dismissedYears: [], calendar: utcCalendar
        )
        XCTAssertEqual(janShelf?.year, 2026)
        XCTAssertNil(policy.hint(
            for: .recentTodayCard, on: jan2027,
            availableYears: [2026, 2027], dismissedYears: [], calendar: utcCalendar
        ))

        // Outside Dec-Jan returns nil even on Chapters > Shelf.
        XCTAssertNil(policy.hint(
            for: .chaptersShelf, on: feb2027,
            availableYears: [2026, 2027], dismissedYears: [], calendar: utcCalendar
        ))
        XCTAssertNil(policy.hint(
            for: .chaptersShelf, on: nov2026,
            availableYears: [2026], dismissedYears: [], calendar: utcCalendar
        ))

        // Missing recap data for target year returns nil.
        XCTAssertNil(policy.hint(
            for: .chaptersShelf, on: dec2026,
            availableYears: [2025], dismissedYears: [], calendar: utcCalendar
        ))

        // Dismissing 2026 in Dec 2026 hides it in both Dec 2026 and Jan 2027,
        // while 2027 still appears the next December.
        let dismissed = YearRecapHintPolicy.recordDismissal(year: 2026, into: [])
        XCTAssertNil(policy.hint(
            for: .chaptersShelf, on: dec2026,
            availableYears: [2026], dismissedYears: dismissed, calendar: utcCalendar
        ))
        XCTAssertNil(policy.hint(
            for: .chaptersShelf, on: jan2027,
            availableYears: [2026, 2027], dismissedYears: dismissed, calendar: utcCalendar
        ))
        XCTAssertEqual(
            policy.hint(
                for: .chaptersShelf, on: makeDate(2027, 12, 5),
                availableYears: [2026, 2027], dismissedYears: dismissed, calendar: utcCalendar
            )?.year,
            2027
        )
    }

    func testNonGregorianCalendarsAndNonUTCTimeZonesResolveGregorianYearAndHintWindow() {
        let tokyoTZ = TimeZone(identifier: "Asia/Tokyo")!
        let laTZ = TimeZone(identifier: "America/Los_Angeles")!

        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = tokyoTZ
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = laTZ

        // 2026-12-31 20:00 UTC is 2027-01-01 05:00 in Tokyo and 2026-12-31 12:00 in LA.
        let dec31LateUTC = makeDate(2026, 12, 31, hour: 20)
        let moments = [
            RecapMomentInput(id: "with-key", localDayKey: "2026-06-15"),
            RecapMomentInput(id: "date-only", captureDate: dec31LateUTC),
        ]

        XCTAssertEqual(YearRecapBuilder.availableYears(from: moments, calendar: buddhist), [2027, 2026])
        XCTAssertEqual(YearRecapBuilder.availableYears(from: moments, calendar: japanese), [2026])
        XCTAssertEqual(YearRecapBuilder.build(year: 2026, from: moments, calendar: japanese)?.summary.photoCount, 2)

        // Hint policy under non-Gregorian calendars and non-UTC boundaries.
        let policy = YearRecapHintPolicy.default
        let nov30LateUTC = utcCalendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 23, minute: 30))!
        XCTAssertEqual(
            policy.hint(for: .chaptersShelf, on: nov30LateUTC, availableYears: [2026], dismissedYears: [], calendar: buddhist)?.year,
            2026
        )
        XCTAssertNil(
            policy.hint(for: .chaptersShelf, on: nov30LateUTC, availableYears: [2026], dismissedYears: [], calendar: japanese)
        )

        let jan31LateUTC = utcCalendar.date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 23, minute: 30))!
        XCTAssertNil(
            policy.hint(for: .chaptersShelf, on: jan31LateUTC, availableYears: [2026], dismissedYears: [], calendar: buddhist)
        )
        XCTAssertEqual(
            policy.hint(for: .chaptersShelf, on: jan31LateUTC, availableYears: [2026], dismissedYears: [], calendar: japanese)?.year,
            2026
        )
    }

    func testInvalidLocalDayKeysAreRejectedWhileValidLeapDayIsAccepted() {
        let moments = [
            RecapMomentInput(id: "neg", localDayKey: "-001-01-01"),
            RecapMomentInput(id: "feb31", localDayKey: "2026-02-31"),
            RecapMomentInput(id: "non-leap", localDayKey: "2025-02-29"),
            RecapMomentInput(id: "leap", localDayKey: "2024-02-29"),
            RecapMomentInput(id: "fallback", captureDate: makeDate(2026, 3, 10), localDayKey: "2026-02-31"),
        ]
        XCTAssertEqual(YearRecapBuilder.availableYears(from: moments, calendar: utcCalendar), [2026, 2024])
    }

    func testCityCanonicalizationAndSameDayOrderingAreInputOrderIndependent() {
        let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")
        let morning = makeDate(2026, 10, 14, hour: 9)
        let evening = makeDate(2026, 10, 14, hour: 18)
        let longMemory = String(repeating: "a", count: 95)

        let forward: [RecapMomentInput] = [
            RecapMomentInput(
                id: "z-morning", captureDate: morning, localDayKey: "2026-10-14",
                cityName: "Nara", chapterID: "ch1"
            ),
            RecapMomentInput(
                id: "a-evening-lower", captureDate: evening, localDayKey: "2026-10-14",
                featuredMemoryText: longMemory, cityName: "kyoto", chapterID: "ch1"
            ),
            RecapMomentInput(
                id: "b-evening-upper", captureDate: evening, localDayKey: "2026-10-14",
                isOwnFavorite: true, isPartnerFavorite: true,
                cityName: "Kyoto", chapterID: "ch1"
            ),
            // Competing autumn month (September vs October)
            RecapMomentInput(
                id: "sep-1", localDayKey: "2026-09-02",
                cityName: "Osaka", chapterID: "ch0"
            ),
        ]

        let recapForward = YearRecapBuilder.build(year: 2026, from: forward, couple: couple, calendar: utcCalendar)
        let recapReversed = YearRecapBuilder.build(year: 2026, from: forward.reversed(), couple: couple, calendar: utcCalendar)
        XCTAssertEqual(recapForward, recapReversed)
        guard let recap = recapForward else { return XCTFail("Expected recap") }

        XCTAssertEqual(recap.summary.cities.first, "Kyoto")
        XCTAssertEqual(recap.summary.firstHighlightCity, "Osaka")
        XCTAssertEqual(recap.summary.lastHighlightCity, "Kyoto")

        // Same-day check without September: Nara (09:00, id "z-morning") precedes Kyoto (18:00, id "a-evening-lower").
        let sameDay = YearRecapBuilder.build(year: 2026, from: Array(forward.prefix(3)).reversed(), couple: couple, calendar: utcCalendar)
        XCTAssertEqual(sameDay?.summary.firstHighlightCity, "Nara")
        XCTAssertEqual(sameDay?.summary.lastHighlightCity, "Kyoto")

        // Representative photo in October (b-evening-upper) has no memory, so snippet falls back and truncates at 80 chars + ellipsis.
        let octCard = recap.months.first { $0.month == 10 }
        XCTAssertEqual(octCard?.representativePhotoID, "b-evening-upper")
        XCTAssertEqual(octCard?.placeName, "Kyoto")
        XCTAssertEqual(octCard?.highlightSnippet, String(repeating: "a", count: 80) + "…")

        // October beats September for the autumn seasonal highlight.
        XCTAssertEqual(recap.seasonalHighlights.map(\.month), [10])
    }

    func testShelfHintPolicyIsCheapToFlipInOnePlace() {
        var custom = YearRecapHintPolicy.default
        custom.allowedSurfaces.insert(.recentTodayCard)
        custom.activeMonths.insert(11)

        let nov2026 = makeDate(2026, 11, 25)
        let recentHint = custom.hint(
            for: .recentTodayCard, on: nov2026,
            availableYears: [2026], dismissedYears: [], calendar: utcCalendar
        )
        XCTAssertEqual(recentHint?.year, 2026)
        XCTAssertEqual(recentHint?.surface, .recentTodayCard)
    }
}
