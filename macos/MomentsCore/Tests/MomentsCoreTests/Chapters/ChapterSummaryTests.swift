import Foundation
import XCTest
@testable import MomentsCore

/// Synthetic dates only. Days are counted in Berlin, whose clocks change in
/// spring and autumn, so a day of 23 or 25 hours is counted as one day too.
final class ChapterSummaryTests: XCTestCase {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    private static func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private static let english = Locale(identifier: "en_US")

    // MARK: - Days

    /// The review's example: seven days, photos on five of them. The card
    /// counted 7 and the page 5; both count 7 now.
    func testDaysCountTheCalendarNotTheDaysWithPhotos() throws {
        let photoDays: [Date] = [1, 2, 3, 6, 7].map { (day: Int) -> Date in Self.day(2000, 2, day) }
        let days = try XCTUnwrap(ChapterDays(start: Self.day(2000, 2, 1, hour: 8), end: Self.day(2000, 2, 7, hour: 20), photoDays: photoDays, calendar: Self.calendar))
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days.number(of: Self.day(2000, 2, 1)), 1)
        // The 3rd after a 2nd with photos, and the 6th after two days without.
        XCTAssertEqual(days.number(of: Self.day(2000, 2, 3, hour: 23)), 3)
        XCTAssertEqual(days.number(of: Self.day(2000, 2, 6, hour: 0)), 6)
        XCTAssertEqual(days.number(of: Self.day(2000, 2, 7)), 7)
    }

    func testDaysAcrossAMonth() throws {
        let days = try XCTUnwrap(ChapterDays(start: Self.day(2000, 1, 30), end: Self.day(2000, 2, 2), calendar: Self.calendar))
        XCTAssertEqual(days.count, 4)
        XCTAssertEqual(days.number(of: Self.day(2000, 2, 1)), 3)
    }

    func testDaysAcrossAYear() throws {
        let days = try XCTUnwrap(ChapterDays(start: Self.day(1999, 12, 30), end: Self.day(2000, 1, 2), calendar: Self.calendar))
        XCTAssertEqual(days.count, 4)
        XCTAssertEqual(days.number(of: Self.day(2000, 1, 1)), 3)
        XCTAssertEqual(ChapterDays.count(from: Self.day(1999, 12, 31, hour: 23), to: Self.day(2000, 1, 1, hour: 1), calendar: Self.calendar), 2)
    }

    /// The last Sunday of March has 23 hours in Berlin, the last of
    /// October 25; each is still one day.
    func testDaysAcrossTheClockChanges() throws {
        let spring = try XCTUnwrap(ChapterDays(start: Self.day(2026, 3, 28), end: Self.day(2026, 3, 30), calendar: Self.calendar))
        XCTAssertEqual(spring.count, 3)
        XCTAssertEqual(spring.number(of: Self.day(2026, 3, 30, hour: 0)), 3)
        let autumn = try XCTUnwrap(ChapterDays(start: Self.day(2026, 10, 24), end: Self.day(2026, 10, 26), calendar: Self.calendar))
        XCTAssertEqual(autumn.count, 3)
        XCTAssertEqual(autumn.number(of: Self.day(2026, 10, 26, hour: 23)), 3)
    }

    func testOneDayIsOneDay() throws {
        let days = try XCTUnwrap(ChapterDays(start: Self.day(2000, 2, 1, hour: 0), end: Self.day(2000, 2, 1, hour: 23), calendar: Self.calendar))
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days.first, days.last)
    }

    /// Without dates of its own, a chapter's days are its photos' days; a
    /// photo day outside the dates it was given widens them, so no day is
    /// day 0 and the count covers every numbered day.
    func testPhotoDaysFillInAndWidenTheChaptersDates() throws {
        let photos = try XCTUnwrap(ChapterDays(start: nil, end: nil, photoDays: [Self.day(2000, 2, 5), Self.day(2000, 2, 2)], calendar: Self.calendar))
        XCTAssertEqual(photos.first, Self.calendar.startOfDay(for: Self.day(2000, 2, 2)))
        XCTAssertEqual(photos.count, 4)

        let widened = try XCTUnwrap(ChapterDays(start: Self.day(2000, 2, 3), end: Self.day(2000, 2, 4), photoDays: [Self.day(2000, 2, 2), Self.day(2000, 2, 6)], calendar: Self.calendar))
        XCTAssertEqual(widened.count, 5)
        XCTAssertEqual(widened.number(of: Self.day(2000, 2, 2)), 1)
        XCTAssertEqual(widened.number(of: Self.day(2000, 2, 6)), 5)

        XCTAssertNil(ChapterDays(start: nil, end: nil, calendar: Self.calendar), "nothing dated has no days")
    }

    func testEndBeforeStartCountsTheSameDays() throws {
        let days = try XCTUnwrap(ChapterDays(start: Self.day(2000, 2, 7), end: Self.day(2000, 2, 1), calendar: Self.calendar))
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(ChapterDays.count(from: Self.day(2000, 2, 7), to: Self.day(2000, 2, 1), calendar: Self.calendar), 7)
    }

    /// Long stays count their days the same way.
    func testALongStayCountsItsDaysTheSameWay() {
        let first: Date = Self.day(2025, 9, 1)
        let last: Date = Self.day(2026, 1, 31)
        XCTAssertEqual(LongStayLayout.dayCount(from: first, to: last, calendar: Self.calendar), ChapterDays.count(from: first, to: last, calendar: Self.calendar))
        XCTAssertEqual(ChapterDays.count(from: first, to: last, calendar: Self.calendar), 153)
    }

    // MARK: - Counts

    func testPhotosAndVideosAreCountedApart() {
        let summary = ChapterSummary(days: 7, places: 1, media: MediaCounts(all: 15, videos: 2))
        XCTAssertEqual(summary.media, MediaCounts(photos: 13, videos: 2))
        XCTAssertEqual(summary.parts, [.days(7), .places(1), .photos(13), .videos(2)])
        XCTAssertEqual(summary.mediaParts, [.photos(13), .videos(2)])
    }

    func testOnlyVideosSaysNoPhotos() {
        let summary = ChapterSummary(days: 2, places: 0, media: MediaCounts(all: 3, videos: 3))
        XCTAssertEqual(summary.parts, [.days(2), .videos(3)], "no places and no photos are left out")
        XCTAssertEqual(summary.mediaParts, [.videos(3)])
    }

    func testOnlyPhotosAndNothingAtAll() {
        XCTAssertEqual(ChapterSummary(media: MediaCounts(photos: 4, videos: 0)).parts, [.photos(4)])
        XCTAssertEqual(ChapterSummary(media: .zero).parts, [.photos(0)], "a chapter with nothing still says 0 photos")
        XCTAssertEqual(MediaCounts(photos: 1, videos: 2) + MediaCounts(photos: 3, videos: 4), MediaCounts(photos: 4, videos: 6))
        XCTAssertEqual(MediaCounts(all: 1, videos: 2), MediaCounts(photos: 0, videos: 2), "never fewer than no photos")
    }

    // MARK: - Date range

    func testOneDateRangeForEveryPage() {
        let text: String = ChapterDateRange.text(from: Self.day(2000, 2, 1), to: Self.day(2000, 2, 7), locale: Self.english, calendar: Self.calendar)
        XCTAssertTrue(text.contains("February"), text)
        XCTAssertTrue(text.contains("2000"), text)
        XCTAssertEqual(text.components(separatedBy: "2000").count, 2, "the year once: \(text)")
        // The same days at other times of day are written the same way, in
        // either order.
        XCTAssertEqual(ChapterDateRange.text(from: Self.day(2000, 2, 7, hour: 23), to: Self.day(2000, 2, 1, hour: 0), locale: Self.english, calendar: Self.calendar), text)
    }

    func testADateRangeAcrossAYearNamesBothYears() {
        let text: String = ChapterDateRange.text(from: Self.day(1999, 12, 30), to: Self.day(2000, 1, 2), locale: Self.english, calendar: Self.calendar)
        XCTAssertTrue(text.contains("1999") && text.contains("2000"), text)
        XCTAssertTrue(text.contains("December") && text.contains("January"), text)
    }

    func testOneDayIsWrittenAsThatDay() {
        let text: String = ChapterDateRange.text(from: Self.day(2000, 2, 1, hour: 9), to: Self.day(2000, 2, 1, hour: 18), locale: Self.english, calendar: Self.calendar)
        XCTAssertTrue(text.contains("February") && text.contains("1") && text.contains("2000"), text)
        XCTAssertFalse(text.contains("–") || text.contains("-"), "one day has no range: \(text)")
    }

    /// The days are read in the calendar's time zone: 23:30 in Berlin on the
    /// 7th is the 7th, though it is the 8th in Tokyo.
    func testTheRangeFollowsTheCalendarsTimeZone() throws {
        let late: Date = Self.day(2000, 2, 7, hour: 23)
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let berlin: String = ChapterDateRange.text(from: Self.day(2000, 2, 1), to: late, locale: Self.english, calendar: Self.calendar)
        let there: String = ChapterDateRange.text(from: Self.day(2000, 2, 1), to: late, locale: Self.english, calendar: tokyo)
        XCTAssertTrue(berlin.contains("7"), berlin)
        XCTAssertTrue(there.contains("8"), there)
    }

    func testTheRangeOfChapterDaysIsItsFirstToLastDay() throws {
        let days = try XCTUnwrap(ChapterDays(start: Self.day(2000, 2, 3), end: Self.day(2000, 2, 4), photoDays: [Self.day(2000, 2, 2)], calendar: Self.calendar))
        XCTAssertEqual(ChapterDateRange.text(days, locale: Self.english), ChapterDateRange.text(from: Self.day(2000, 2, 2), to: Self.day(2000, 2, 4), locale: Self.english, calendar: Self.calendar))
    }
}
