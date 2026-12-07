import Foundation

// How every page writes a chapter's dates and counts: the chapter card, the
// chapter page, the Moments page's headings, a long stay's outings and the
// memory book. Each page used to count and write them its own way, so one
// chapter could read "7 days · 13 photos · 2 videos" on its card and
// "5 days · 15 photos" on its own page. Only what is shown is decided here;
// which photos make up a chapter is not.

/// The days a chapter covers, counted on the calendar: from its first day to
/// its last, both included, whether or not every day has photos. The day
/// count and each day's number ("Day 3") both come from here, so they agree
/// with the dates written above them.
public struct ChapterDays: Equatable, Sendable {
    /// The start of the first day.
    public let first: Date
    /// The start of the last day.
    public let last: Date
    public let calendar: Calendar

    /// From the first day the chapter has photos on to the last, widened by
    /// its own dates where they were set by hand.
    ///
    /// `photoDays` are the photos' own days: where each was taken, read on
    /// `calendar` (a photo taken at 07:00 in Tokyo on the 1st is on the 1st,
    /// whatever the Mac's time zone). `start` and `end` are the chapter's own
    /// dates. Set by hand (the date editor, taking a day out, a split), each
    /// is the first moment or the last second of a day on `calendar`, and it
    /// widens the photo days: a chapter given the 1st to the 7th covers seven
    /// days even with photos on the 2nd to the 5th only. A chapter found on
    /// import holds its first and last photo's moments instead. Their days
    /// are photo days already, except that read on this Mac's clock a moment
    /// abroad can fall on the day before or after (07:00 in Tokyo is 23:00
    /// the evening before in Berlin), so such a date never widens them.
    /// Without photo days, the chapter's own dates are its days. `nil` when
    /// there is no date at all.
    public init?(start: Date?, end: Date?, photoDays: [Date] = [], calendar: Calendar) {
        var low: Date? = photoDays.min()
        var high: Date? = photoDays.max()
        let hasPhotoDays: Bool = low != nil
        for date in [start, end].compactMap({ (date: Date?) -> Date? in date }) where !hasPhotoDays || Self.isDayBoundary(date, calendar: calendar) {
            low = min(low ?? date, date)
            high = max(high ?? date, date)
        }
        guard let low, let high else { return nil }
        first = calendar.startOfDay(for: low)
        last = calendar.startOfDay(for: high)
        self.calendar = calendar
    }

    /// Whether `date` is the first moment of a day or the last second of one
    /// on `calendar`, as a chapter's dates set by hand are kept.
    public static func isDayBoundary(_ date: Date, calendar: Calendar) -> Bool {
        if calendar.startOfDay(for: date) == date { return true }
        let next: Date = date.addingTimeInterval(1)
        return calendar.startOfDay(for: next) == next
    }

    /// How many days: 1 for a chapter within one day, 7 for the 1st to the 7th.
    public var count: Int { Self.count(from: first, to: last, calendar: calendar) }

    /// The number of the day `day` falls on, counting the first day as 1 and
    /// every day after it, photos or not: with photos on the 1st and the 3rd,
    /// the 3rd is day 3.
    public func number(of day: Date) -> Int {
        let start: Date = calendar.startOfDay(for: day)
        return (calendar.dateComponents([.day], from: first, to: start).day ?? 0) + 1
    }

    /// Calendar days from one day to another, both counted, in either order.
    public static func count(from first: Date, to last: Date, calendar: Calendar) -> Int {
        let start: Date = calendar.startOfDay(for: min(first, last))
        let end: Date = calendar.startOfDay(for: max(first, last))
        return (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1
    }

    /// Whether `day` falls on one of these days.
    public func contains(_ day: Date) -> Bool {
        let start: Date = calendar.startOfDay(for: day)
        return !(start < first) && !(last < start)
    }
}

/// The days of a chapter made of separate visits, such as a place visited
/// again and again: each visit's days, oldest first. Its day count adds the
/// visits' days up, as the place's card counts them, and a day's number
/// counts on through the visits: with a first visit of three days, the
/// second visit's first day is day 4. The time between visits is not counted.
/// Two visits that share a day each count it, as each visit's own line does.
public struct VisitDays: Equatable, Sendable {
    public let visits: [ChapterDays]

    public init(_ visits: [ChapterDays]) {
        self.visits = visits.sorted { (left: ChapterDays, right: ChapterDays) -> Bool in left.first < right.first }
    }

    public var count: Int {
        visits.reduce(0) { (sum: Int, visit: ChapterDays) -> Int in sum + visit.count }
    }

    /// The number of the day `day` falls on, in the first visit that covers
    /// it, after every earlier visit's days; nil when no visit covers it.
    public func number(of day: Date) -> Int? {
        var before: Int = 0
        for visit in visits {
            if visit.contains(day) { return before + visit.number(of: day) }
            before += visit.count
        }
        return nil
    }
}

/// Photos and videos, counted apart: a video is never one of the photos.
public struct MediaCounts: Equatable, Sendable {
    public var photos: Int
    public var videos: Int

    public init(photos: Int, videos: Int) {
        self.photos = max(0, photos)
        self.videos = max(0, videos)
    }

    /// From everything counted together and the videos among it.
    public init(all: Int, videos: Int) {
        self.init(photos: all - videos, videos: videos)
    }

    public static let zero = MediaCounts(photos: 0, videos: 0)

    public static func + (left: MediaCounts, right: MediaCounts) -> MediaCounts {
        MediaCounts(photos: left.photos + right.photos, videos: left.videos + right.videos)
    }
}

/// What a page says about a chapter, in the order it says it. The app turns
/// each part into words ("7 days", "13 photos") and joins them with " · ".
public struct ChapterSummary: Equatable, Sendable {
    public enum Part: Equatable, Sendable {
        case days(Int)
        case places(Int)
        case photos(Int)
        case videos(Int)
    }

    /// Calendar days (`ChapterDays.count`); 0 when nothing has a date.
    public var days: Int
    /// Distinct named places.
    public var places: Int
    public var media: MediaCounts

    public init(days: Int = 0, places: Int = 0, media: MediaCounts) {
        self.days = max(0, days)
        self.places = max(0, places)
        self.media = media
    }

    /// The chapter page's line: "7 days · 1 place · 13 photos · 2 videos".
    /// A part that is zero is left out, except the photos of a chapter with
    /// nothing else to count ("0 photos").
    public var parts: [Part] {
        var parts: [Part] = []
        if days > 0 { parts.append(.days(days)) }
        if places > 0 { parts.append(.places(places)) }
        return parts + Self.mediaParts(media)
    }

    /// Only the photos and videos: "13 photos · 2 videos", "2 videos",
    /// "13 photos". The card's count line, a day's, a heading's.
    public var mediaParts: [Part] { Self.mediaParts(media) }

    public static func mediaParts(_ media: MediaCounts) -> [Part] {
        var parts: [Part] = []
        if media.photos > 0 || media.videos == 0 { parts.append(.photos(media.photos)) }
        if media.videos > 0 { parts.append(.videos(media.videos)) }
        return parts
    }
}

/// The one way every page writes a run of days in the reader's language:
/// "February 1 – 7, 2000", 「2000 年 2 月 1 日至 7 日」, "1.–7. Februar 2000".
/// A single day is written as that day.
public enum ChapterDateRange {
    public static func text(from first: Date, to last: Date, locale: Locale, calendar: Calendar) -> String {
        let start: Date = min(first, last)
        let end: Date = max(first, last)
        guard locale.identifier.hasPrefix("zh") else {
            return Formatters.shared.text(from: start, to: end, locale: locale, calendar: calendar)
        }
        let written: String = chinese(from: start, to: end, calendar: calendar)
            ?? Formatters.shared.text(from: start, to: end, locale: locale, calendar: calendar)
        return spacedChinese(written)
    }

    /// Chinese as the approved after-image writes a run of days:
    /// 「2000年2月1日至7日」, 「2000年2月28日至3月2日」,
    /// 「1999年12月30日至2000年1月2日」, one day 「2000年2月1日」. Written
    /// here rather than by the system, whose Chinese ranges differ from one
    /// system to the next: the long style gave 「2000/2/1 – 2000/2/7」 on a
    /// Mac and on Linux, and a GitHub-hosted Mac (macOS 26) joins the days
    /// with 「 – 」 where Linux writes 「至」. Only on the Gregorian calendar,
    /// the after-image's: another (Buddhist, Japanese, the Republic of
    /// China's, the Chinese one) is left to the system, which writes its
    /// eras and months (nil).
    static func chinese(from first: Date, to last: Date, calendar: Calendar) -> String? {
        guard calendar.identifier == .gregorian || calendar.identifier == .iso8601 else { return nil }
        let one: DateComponents = calendar.dateComponents([.year, .month, .day], from: first)
        let two: DateComponents = calendar.dateComponents([.year, .month, .day], from: last)
        guard let year = one.year, let month = one.month, let day = one.day,
              let lastYear = two.year, let lastMonth = two.month, let lastDay = two.day else { return nil }
        let start: String = "\(year)年\(month)月\(day)日"
        if year != lastYear { return start + "至\(lastYear)年\(lastMonth)月\(lastDay)日" }
        if month != lastMonth { return start + "至\(lastMonth)月\(lastDay)日" }
        if day != lastDay { return start + "至\(lastDay)日" }
        return start
    }

    /// The days of `days`, first to last.
    public static func text(_ days: ChapterDays, locale: Locale) -> String {
        text(from: days.first, to: days.last, locale: locale, calendar: days.calendar)
    }

    /// Chinese puts a space between Chinese and digits (`docs/design/copy.md`),
    /// as the approved after-image writes a run of days: 「2000 年 2 月 1 日至
    /// 7 日」.
    static func spacedChinese(_ text: String) -> String {
        var result: String = ""
        result.reserveCapacity(text.utf8.count + 8)
        var previous: Character? = nil
        for character in text {
            if let previous, (isDigit(previous) && isHan(character)) || (isHan(previous) && isDigit(character)) {
                result.append(" ")
            }
            result.append(character)
            previous = character
        }
        return result
    }

    private static func isDigit(_ character: Character) -> Bool {
        character.isASCII && character.isNumber
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.first?.properties.isIdeographic ?? false
    }

    /// One formatter per language, calendar and time zone, kept (Chinese on
    /// the Gregorian calendar is written without one, see `chinese`): a chapter
    /// card lays its line out up to three times to fit its width, and making
    /// a formatter each time cost more than the formatting. The lock keeps
    /// the table whole and lets one formatter serve one caller at a time.
    private final class Formatters: @unchecked Sendable {
        static let shared = Formatters()
        private let lock = NSLock()
        private var byKey: [String: DateIntervalFormatter] = [:]

        func text(from first: Date, to last: Date, locale: Locale, calendar: Calendar) -> String {
            let key: String = "\(locale.identifier)|\(calendar.identifier)|\(calendar.timeZone.identifier)"
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateIntervalFormatter
            if let kept = byKey[key] {
                formatter = kept
            } else {
                formatter = DateIntervalFormatter()
                formatter.locale = locale
                formatter.calendar = calendar
                formatter.timeZone = calendar.timeZone
                formatter.dateStyle = .long
                formatter.timeStyle = .none
                byKey[key] = formatter
            }
            return formatter.string(from: first, to: last)
        }
    }
}
