import Foundation

/// How a long stay (`TripSegmenter.Stay`) shows among the chapters: its key,
/// its length in months, the trips made from it and its weeks.
public enum LongStayLayout {
    /// One week of a stay for its little chart.
    public struct Week: Equatable, Sendable {
        /// The first day of the week.
        public let start: Date
        /// Days of the week with a photo of the stay.
        public let photoDays: Int
        /// An outing from the stay falls in this week.
        public let hasOuting: Bool
    }

    /// A stable key for the stay: the day it started and where, so its cover
    /// and what was written about it stay with it while photos come and go.
    /// Places within about 10 km share the same rounded spot.
    public static func key(of stay: TripSegmenter.Stay) -> String {
        let day: Int = stay.firstDayOrdinal ?? Int((stay.firstDate.timeIntervalSince1970 / 86_400).rounded(.down))
        let latitude: Int = Int((stay.centre.latitude * 10).rounded())
        let longitude: Int = Int((stay.centre.longitude * 10).rounded())
        return "\(day).\(latitude).\(longitude)"
    }

    /// The stay's length in months, rounded, at least one: 111 days are 4.
    public static func months(from first: Date, to last: Date, calendar: Calendar) -> Int {
        let days: Int = dayCount(from: first, to: last, calendar: calendar)
        return max(1, Int((Double(days) / 30).rounded()))
    }

    /// The calendar days from the first to the last, both counted, as every
    /// chapter counts its days (`ChapterDays.count(from:to:calendar:)`).
    public static func dayCount(from first: Date, to last: Date, calendar: Calendar) -> Int {
        ChapterDays.count(from: first, to: last, calendar: calendar)
    }

    /// The trips that start and end within the stay's days: the outings made
    /// from it. In the order given.
    public static func outings(
        from first: Date,
        to last: Date,
        among trips: [(id: String, start: Date, end: Date)],
        calendar: Calendar
    ) -> [String] {
        let stayStart: Date = calendar.startOfDay(for: first)
        guard let stayEnd: Date = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: last)) else { return [] }
        return trips
            .filter { (trip: (id: String, start: Date, end: Date)) -> Bool in
                !(trip.start < stayStart) && trip.end < stayEnd
            }
            .map { (trip: (id: String, start: Date, end: Date)) -> String in trip.id }
    }

    /// The stay week by week, from the week of its first day to the week of
    /// its last: how many days had a photo of the stay, and whether an outing
    /// fell in it.
    public static func weeks(
        photoDates: [Date],
        outings: [(start: Date, end: Date)],
        from first: Date,
        to last: Date,
        calendar: Calendar
    ) -> [Week] {
        let start: Date = calendar.startOfDay(for: first)
        let days: Int = dayCount(from: first, to: last, calendar: calendar)
        let count: Int = max(1, (days + 6) / 7)
        func weekIndex(of date: Date) -> Int? {
            let offset: Int = calendar.dateComponents([.day], from: start, to: calendar.startOfDay(for: date)).day ?? -1
            guard offset >= 0 else { return nil }
            let index: Int = offset / 7
            return index < count ? index : nil
        }
        var photoDays: [Set<Int>] = Array(repeating: [], count: count)
        for date in photoDates {
            guard let index = weekIndex(of: date) else { continue }
            let offset: Int = calendar.dateComponents([.day], from: start, to: calendar.startOfDay(for: date)).day ?? 0
            photoDays[index].insert(offset)
        }
        var outingWeeks: Set<Int> = []
        for outing in outings {
            guard let from = weekIndex(of: outing.start) else { continue }
            let to: Int = weekIndex(of: outing.end) ?? from
            for index in from...max(from, to) { outingWeeks.insert(index) }
        }
        return (0..<count).map { (index: Int) -> Week in
            Week(
                start: calendar.date(byAdding: .day, value: index * 7, to: start) ?? start,
                photoDays: photoDays[index].count,
                hasOuting: outingWeeks.contains(index)
            )
        }
    }

    /// A stay shows while most of its photos are in no trip; once someone
    /// put them in a trip of their own, the trip stands for it.
    public static func isShown(_ stay: TripSegmenter.Stay, tripPhotoIDs: Set<String>) -> Bool {
        guard !stay.photoIDs.isEmpty else { return false }
        let inTrips: Int = stay.photoIDs.filter { (id: String) -> Bool in tripPhotoIDs.contains(id) }.count
        return 2 * inTrips < stay.photoIDs.count
    }
}
