import Foundation

/// Photos most likely taken on the way between two far-apart places, such
/// as out of a plane window, so the visited lists can leave them out: a
/// flight over Korea is not a visit to Korea. Only where and when each
/// photo was taken is known (no altitude or speed), so a fast train counts
/// too; the lists say "maybe on a plane".
///
/// The photos are read in time order as moments: a photo within
/// `momentRadiusMeters` of the current moment's first photo belongs to it
/// (a burst out of the window, an afternoon in one city). A moment is on
/// the way when
/// - the moments either side of it are at least `minimumSpanMeters` apart
///   and that distance over the time between them is at least
///   `minimumSpanSpeed` (door to door, airport waits included), and
/// - the person moved at least `minimumLegSpeed` to get to it and to leave
///   it, so a photo at the departure or arrival airport, followed by one
///   in town an hour later, stays a visit.
/// Consecutive moments on the way are one journey, from the moment before
/// them to the moment after.
public struct InTransitPhotos: Sendable {
    public struct Journey: Equatable, Sendable {
        /// The photos on the way, in time order.
        public let stopIDs: [String]
        /// The last photo before the journey.
        public let fromStopID: String
        /// The first photo after it.
        public let toStopID: String
    }

    /// Metres per second from kilometres per hour.
    public static func speed(kilometresPerHour: Double) -> Double {
        kilometresPerHour / 3.6
    }

    public let momentRadiusMeters: Double
    public let minimumSpanMeters: Double
    /// Metres per second.
    public let minimumSpanSpeed: Double
    /// Metres per second.
    public let minimumLegSpeed: Double

    public init(
        momentRadiusMeters: Double = 25_000,
        minimumSpanMeters: Double = 300_000,
        minimumSpanSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 150),
        minimumLegSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 80)
    ) {
        self.momentRadiusMeters = momentRadiusMeters
        self.minimumSpanMeters = minimumSpanMeters
        self.minimumSpanSpeed = minimumSpanSpeed
        self.minimumLegSpeed = minimumLegSpeed
    }

    private struct Moment {
        let first: (id: String, date: Date, point: GeoPoint)
        var last: (id: String, date: Date, point: GeoPoint)
        var stopIDs: [String]
    }

    /// The journeys among `stops`. Photos without a place or a date
    /// (`Date.distantPast`) are skipped.
    public func journeys(in stops: [PhotoStop]) -> [Journey] {
        let dated: [(id: String, date: Date, point: GeoPoint)] = stops
            .compactMap { (stop: PhotoStop) -> (id: String, date: Date, point: GeoPoint)? in
                guard let point = stop.coordinate, stop.date != .distantPast else { return nil }
                return (stop.id, stop.date, point)
            }
            .sorted { (lhs, rhs) in lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date < rhs.date }

        var moments: [Moment] = []
        for photo in dated {
            if let current = moments.last, current.first.point.distance(to: photo.point) < momentRadiusMeters {
                moments[moments.count - 1].last = photo
                moments[moments.count - 1].stopIDs.append(photo.id)
            } else {
                moments.append(Moment(first: photo, last: photo, stopIDs: [photo.id]))
            }
        }
        guard moments.count >= 3 else { return [] }

        var onTheWay: [Bool] = Array(repeating: false, count: moments.count)
        for index in 1..<(moments.count - 1) {
            onTheWay[index] = isOnTheWay(moments[index], after: moments[index - 1], before: moments[index + 1])
        }

        var journeys: [Journey] = []
        var index: Int = 1
        while index < moments.count - 1 {
            guard onTheWay[index] else {
                index += 1
                continue
            }
            var end: Int = index
            while end + 1 < moments.count - 1, onTheWay[end + 1] {
                end += 1
            }
            journeys.append(Journey(
                stopIDs: moments[index...end].flatMap(\.stopIDs),
                fromStopID: moments[index - 1].last.id,
                toStopID: moments[end + 1].first.id
            ))
            index = end + 1
        }
        return journeys
    }

    private func isOnTheWay(_ moment: Moment, after previous: Moment, before next: Moment) -> Bool {
        let span: Double = previous.last.point.distance(to: next.first.point)
        guard span >= minimumSpanMeters,
              Self.speed(span, from: previous.last.date, to: next.first.date) >= minimumSpanSpeed else { return false }
        let arriving: Double = Self.speed(previous.last.point.distance(to: moment.first.point), from: previous.last.date, to: moment.first.date)
        let leaving: Double = Self.speed(moment.last.point.distance(to: next.first.point), from: moment.last.date, to: next.first.date)
        return arriving >= minimumLegSpeed && leaving >= minimumLegSpeed
    }

    /// Metres per second; photos at the same second are as fast as can be.
    private static func speed(_ meters: Double, from start: Date, to end: Date) -> Double {
        let seconds: TimeInterval = end.timeIntervalSince(start)
        guard seconds > 0 else { return meters > 0 ? .infinity : 0 }
        return meters / seconds
    }
}
