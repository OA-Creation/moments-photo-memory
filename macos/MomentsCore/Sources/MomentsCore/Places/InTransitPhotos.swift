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
/// the way when the person reached it and left it at `minimumLegSpeed` or
/// more (but no faster than `maximumLegSpeed`, which no plane flies, so
/// two people's photos from two cities at once never look like a flight),
/// and its photos span less than `maximumStay`. A row of such moments is
/// one journey, from the moment before it to the moment after, when those
/// two are at least `minimumSpanMeters` apart and that distance over the
/// time between them is at least `minimumSpanSpeed` (door to door, airport
/// waits included). So the airports at both ends stay visits, as does any
/// place with photos over an hour or more, however far the trip.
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
    public let maximumStay: TimeInterval
    /// Metres per second.
    public let minimumLegSpeed: Double
    /// Metres per second.
    public let maximumLegSpeed: Double
    public let minimumSpanMeters: Double
    /// Metres per second.
    public let minimumSpanSpeed: Double

    public init(
        momentRadiusMeters: Double = 25_000,
        maximumStay: TimeInterval = 60 * 60,
        minimumLegSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 100),
        maximumLegSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 1_300),
        minimumSpanMeters: Double = 300_000,
        minimumSpanSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 150)
    ) {
        self.momentRadiusMeters = momentRadiusMeters
        self.maximumStay = maximumStay
        self.minimumLegSpeed = minimumLegSpeed
        self.maximumLegSpeed = maximumLegSpeed
        self.minimumSpanMeters = minimumSpanMeters
        self.minimumSpanSpeed = minimumSpanSpeed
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

        // fast[k]: from moment k to moment k + 1.
        let fast: [Bool] = (0..<(moments.count - 1)).map { (index: Int) in
            let leg: Double = Self.speed(
                moments[index].last.point.distance(to: moments[index + 1].first.point),
                from: moments[index].last.date,
                to: moments[index + 1].first.date
            )
            return leg >= minimumLegSpeed && leg <= maximumLegSpeed
        }
        let passing: [Bool] = moments.indices.map { (index: Int) in
            guard index > 0, index < moments.count - 1, fast[index - 1], fast[index] else { return false }
            return moments[index].last.date.timeIntervalSince(moments[index].first.date) < maximumStay
        }

        var journeys: [Journey] = []
        var index: Int = 1
        while index < moments.count - 1 {
            guard passing[index] else {
                index += 1
                continue
            }
            var end: Int = index
            while passing[end + 1] {
                end += 1
            }
            let before: Moment = moments[index - 1]
            let after: Moment = moments[end + 1]
            let span: Double = before.last.point.distance(to: after.first.point)
            if span >= minimumSpanMeters, Self.speed(span, from: before.last.date, to: after.first.date) >= minimumSpanSpeed {
                journeys.append(Journey(
                    stopIDs: moments[index...end].flatMap(\.stopIDs),
                    fromStopID: before.last.id,
                    toStopID: after.first.id
                ))
            }
            index = end + 1
        }
        return journeys
    }

    /// Metres per second; photos at the same second are as fast as can be.
    private static func speed(_ meters: Double, from start: Date, to end: Date) -> Double {
        let seconds: TimeInterval = end.timeIntervalSince(start)
        guard seconds > 0 else { return meters > 0 ? .infinity : 0 }
        return meters / seconds
    }
}
