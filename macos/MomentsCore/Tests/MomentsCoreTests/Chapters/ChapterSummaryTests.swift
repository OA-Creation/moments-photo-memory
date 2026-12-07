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

    /// The first moment of a day, as a date set by hand starts.
    private static func dayStart(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.startOfDay(for: Self.day(year, month, day))
    }

    /// The last second of a day, as a date set by hand ends.
    private static func dayEnd(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(byAdding: .day, value: 1, to: dayStart(year, month, day))!.addingTimeInterval(-1)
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

    /// Without dates of its own, a chapter's days are its photos' days.
    /// Dates set by hand (the first moment of a day, the last second of one)
    /// widen them: given the 1st to the 8th with photos on the 2nd, 3rd and
    /// 6th, it has eight days and the 2nd is day 2. A photo day outside the
    /// dates set by hand widens them too, so no day is day 0.
    func testPhotoDaysFillInAndDatesSetByHandWidenThem() throws {
        let photos = try XCTUnwrap(ChapterDays(start: nil, end: nil, photoDays: [Self.day(2000, 2, 5), Self.day(2000, 2, 2)], calendar: Self.calendar))
        XCTAssertEqual(photos.first, Self.calendar.startOfDay(for: Self.day(2000, 2, 2)))
        XCTAssertEqual(photos.count, 4)

        let photoDays: [Date] = [2, 3, 6].map { (day: Int) -> Date in Self.day(2000, 2, day) }
        let byHand = try XCTUnwrap(ChapterDays(start: Self.dayStart(2000, 2, 1), end: Self.dayEnd(2000, 2, 8), photoDays: photoDays, calendar: Self.calendar))
        XCTAssertEqual(byHand.count, 8)
        XCTAssertEqual(byHand.number(of: Self.day(2000, 2, 2)), 2)
        XCTAssertEqual(byHand.number(of: Self.day(2000, 2, 6)), 6)

        let narrower = try XCTUnwrap(ChapterDays(start: Self.dayStart(2000, 2, 3), end: Self.dayEnd(2000, 2, 4), photoDays: [Self.day(2000, 2, 2), Self.day(2000, 2, 6)], calendar: Self.calendar))
        XCTAssertEqual(narrower.count, 5)
        XCTAssertEqual(narrower.number(of: Self.day(2000, 2, 2)), 1)
        XCTAssertEqual(narrower.number(of: Self.day(2000, 2, 6)), 5)

        XCTAssertNil(ChapterDays(start: nil, end: nil, calendar: Self.calendar), "nothing dated has no days")
    }

    /// A chapter found on import keeps its first and last photo's moments as
    /// its dates. On a Mac in Berlin, the first photo of a trip to Tokyo,
    /// taken at 07:00 on 1 January, is still 31 December: the trip keeps the
    /// three days its photos are on, and its first day is day 1.
    func testAMomentAbroadDoesNotAddADayBefore() throws {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let firstPhoto: Date = try XCTUnwrap(tokyo.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 7)))
        let lastPhoto: Date = try XCTUnwrap(tokyo.date(from: DateComponents(year: 2026, month: 1, day: 3, hour: 20)))
        XCTAssertEqual(Self.calendar.component(.day, from: firstPhoto), 31, "the evening before, in Berlin")
        // The photos' own days, 2026-01-01 to 2026-01-03, read in Berlin.
        let photoDays: [Date] = [1, 2, 3].map { (day: Int) -> Date in Self.dayStart(2026, 1, day) }

        let days = try XCTUnwrap(ChapterDays(start: firstPhoto, end: lastPhoto, photoDays: photoDays, calendar: Self.calendar))
        XCTAssertEqual(days.count, 3)
        XCTAssertEqual(days.number(of: photoDays[0]), 1)
        XCTAssertEqual(days.first, Self.dayStart(2026, 1, 1))
        let text: String = ChapterDateRange.text(days, locale: Self.english)
        XCTAssertFalse(text.contains("December") || text.contains("2025"), text)
    }

    /// The same at the end: on a Mac in Shanghai, a week in Paris whose last
    /// photo was taken at 21:00 on 7 May (03:00 on the 8th in Shanghai) is
    /// still seven days.
    func testAMomentAbroadDoesNotAddADayAfter() throws {
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var paris = Calendar(identifier: .gregorian)
        paris.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Paris"))
        let firstPhoto: Date = try XCTUnwrap(paris.date(from: DateComponents(year: 2026, month: 5, day: 1, hour: 10)))
        let lastPhoto: Date = try XCTUnwrap(paris.date(from: DateComponents(year: 2026, month: 5, day: 7, hour: 21)))
        XCTAssertEqual(shanghai.component(.day, from: lastPhoto), 8, "the next morning, in Shanghai")
        let photoDays: [Date] = try (1...7).map { (day: Int) throws -> Date in try XCTUnwrap(shanghai.date(from: DateComponents(year: 2026, month: 5, day: day))) }

        let days = try XCTUnwrap(ChapterDays(start: firstPhoto, end: lastPhoto, photoDays: photoDays, calendar: shanghai))
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days.number(of: photoDays[6]), 7)
    }

    /// Dates set by hand on a Mac in another time zone no longer fall on this
    /// calendar's day boundaries; the chapter then keeps its photo days.
    func testDatesSetByHandElsewhereLeaveThePhotoDays() throws {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let start: Date = tokyo.startOfDay(for: Self.day(2000, 2, 1))
        XCTAssertTrue(ChapterDays.isDayBoundary(start, calendar: tokyo))
        XCTAssertFalse(ChapterDays.isDayBoundary(start, calendar: Self.calendar))
        XCTAssertTrue(ChapterDays.isDayBoundary(Self.dayEnd(2000, 2, 1), calendar: Self.calendar))

        let days = try XCTUnwrap(ChapterDays(start: start, end: nil, photoDays: [Self.day(2000, 2, 3)], calendar: Self.calendar))
        XCTAssertEqual(days.count, 1)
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

    /// A place visited again and again: its days are the visits' days added
    /// up, never the months between them, and each day's number counts on
    /// through the visits, so its last day's number is its day count.
    func testAPlaceVisitedAgainCountsItsVisitsDaysOnly() throws {
        let spring = try XCTUnwrap(ChapterDays(start: nil, end: nil, photoDays: [Self.day(2025, 3, 1), Self.day(2025, 3, 3)], calendar: Self.calendar))
        let autumn = try XCTUnwrap(ChapterDays(start: nil, end: nil, photoDays: [Self.day(2025, 10, 25), Self.day(2025, 10, 27)], calendar: Self.calendar))
        let winter = try XCTUnwrap(ChapterDays(start: nil, end: nil, photoDays: [Self.day(2026, 1, 9)], calendar: Self.calendar))
        // Given in any order; numbered oldest first.
        let visits = VisitDays([winter, spring, autumn])
        XCTAssertEqual(visits.count, 3 + 3 + 1)
        XCTAssertEqual(visits.number(of: Self.day(2025, 3, 1)), 1)
        XCTAssertEqual(visits.number(of: Self.day(2025, 3, 3, hour: 23)), 3)
        // Autumn's visit spans the night the clocks go back (October 26).
        XCTAssertEqual(visits.number(of: Self.day(2025, 10, 25, hour: 0)), 4)
        XCTAssertEqual(visits.number(of: Self.day(2025, 10, 27)), 6)
        XCTAssertEqual(visits.number(of: Self.day(2026, 1, 9, hour: 7)), visits.count)
        XCTAssertNil(visits.number(of: Self.day(2025, 6, 1)), "a day between visits has no number")
        XCTAssertTrue(spring.contains(Self.dayEnd(2025, 3, 3)))
        XCTAssertFalse(spring.contains(Self.dayStart(2025, 3, 4)))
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

    /// Chinese gets a space between Chinese and digits, as the approved
    /// after-image and the copy guide write it.
    func testChineseHasASpaceBetweenChineseAndDigits() {
        XCTAssertEqual(ChapterDateRange.spacedChinese("2000年2月1日至7日"), "2000 年 2 月 1 日至 7 日")
        XCTAssertEqual(ChapterDateRange.spacedChinese("1999年12月30日至2000年1月2日"), "1999 年 12 月 30 日至 2000 年 1 月 2 日")
        XCTAssertEqual(ChapterDateRange.spacedChinese("2000 年 2 月"), "2000 年 2 月", "never a second space")
        // As the approved after-image writes it, whatever the system's own
        // Chinese ranges look like (「2000/2/1 – 2000/2/7」 in the long
        // style, 「2000年2月1日 – 7日」 on macOS 26).
        for identifier in ["zh-Hans", "zh_CN", "zh-Hans_CN"] {
            let locale = Locale(identifier: identifier)
            let range: (Date, Date) -> String = { (first: Date, last: Date) -> String in
                ChapterDateRange.text(from: first, to: last, locale: locale, calendar: Self.calendar)
            }
            XCTAssertEqual(range(Self.day(2000, 2, 1), Self.day(2000, 2, 7)), "2000 年 2 月 1 日至 7 日", identifier)
            XCTAssertEqual(range(Self.day(2000, 2, 28), Self.day(2000, 3, 2)), "2000 年 2 月 28 日至 3 月 2 日", identifier)
            XCTAssertEqual(range(Self.day(1999, 12, 30), Self.day(2000, 1, 2)), "1999 年 12 月 30 日至 2000 年 1 月 2 日", identifier)
            XCTAssertEqual(range(Self.day(2000, 2, 1), Self.day(2000, 2, 1)), "2000 年 2 月 1 日", identifier)
        }
        // The later day may come first; Chinese elsewhere reads the same.
        let reversed: String = ChapterDateRange.text(from: Self.day(2000, 2, 7), to: Self.day(2000, 2, 1), locale: Locale(identifier: "zh-Hans"), calendar: Self.calendar)
        XCTAssertEqual(reversed, "2000 年 2 月 1 日至 7 日")
        let taiwan: String = ChapterDateRange.text(from: Self.day(2000, 2, 1), to: Self.day(2000, 2, 7), locale: Locale(identifier: "zh_TW"), calendar: Self.calendar)
        XCTAssertEqual(taiwan, "2000 年 2 月 1 日至 7 日")
        // Another calendar is the system's, with its own years, not a
        // Gregorian pattern over them (「2543 年 2 月 1 日至 7 日」).
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = Self.calendar.timeZone
        let thai: String = ChapterDateRange.text(from: Self.day(2000, 2, 1), to: Self.day(2000, 2, 7), locale: Locale(identifier: "zh-Hans"), calendar: buddhist)
        XCTAssertNotEqual(thai, "2543 年 2 月 1 日至 7 日")
        XCTAssertTrue(thai.contains("2543"), thai)
        // No digit touches a Chinese character.
        let chinese: String = ChapterDateRange.text(from: Self.day(2000, 2, 1), to: Self.day(2000, 2, 7), locale: Locale(identifier: "zh-Hans"), calendar: Self.calendar)
        let pairs: [(Character, Character)] = Array(zip(chinese, chinese.dropFirst()))
        let touching: Bool = pairs.contains { (pair: (Character, Character)) -> Bool in
            let ideographic: (Character) -> Bool = { (character: Character) -> Bool in character.unicodeScalars.first?.properties.isIdeographic ?? false }
            let digit: (Character) -> Bool = { (character: Character) -> Bool in character.isASCII && character.isNumber }
            return (digit(pair.0) && ideographic(pair.1)) || (ideographic(pair.0) && digit(pair.1))
        }
        XCTAssertFalse(touching, chinese)
        let english: String = ChapterDateRange.text(from: Self.day(2000, 2, 1), to: Self.day(2000, 2, 7), locale: Self.english, calendar: Self.calendar)
        XCTAssertFalse(english.contains("  "), english)
        // English and German keep their long style, the month in full.
        XCTAssertTrue(english.hasPrefix("February 1") && english.hasSuffix("7, 2000"), english)
        let german: String = ChapterDateRange.text(from: Self.day(2000, 2, 1), to: Self.day(2000, 2, 7), locale: Locale(identifier: "de_DE"), calendar: Self.calendar)
        XCTAssertTrue(german.hasSuffix("7. Februar 2000"), german)
    }

    func testTheRangeOfChapterDaysIsItsFirstToLastDay() throws {
        let days = try XCTUnwrap(ChapterDays(start: Self.dayStart(2000, 2, 3), end: Self.dayEnd(2000, 2, 4), photoDays: [Self.day(2000, 2, 2)], calendar: Self.calendar))
        XCTAssertEqual(ChapterDateRange.text(days, locale: Self.english), ChapterDateRange.text(from: Self.day(2000, 2, 2), to: Self.day(2000, 2, 4), locale: Self.english, calendar: Self.calendar))
    }
}
