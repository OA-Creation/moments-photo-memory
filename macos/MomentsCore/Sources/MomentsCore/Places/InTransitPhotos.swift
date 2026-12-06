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
/// its photos span less than `maximumStay`, and one of the legs to it and
/// from it leaves at most `maximumGroundTime` beyond flying the distance at
/// `flightSpeed` (more on both sides: the person spent the day there, if
/// with one photo). A row of such moments is one journey, from the moment
/// before it to the moment after, when those two are at least
/// `minimumSpanMeters` apart, that distance over the time between them is
/// at least `minimumSpanSpeed` (door to door, airport waits included), and
/// the row never comes back to where it started (two people taking turns
/// in two cities). So the airports at both ends stay visits, as does any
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
    /// Metres per second over the ground, about, for a plane.
    public let flightSpeed: Double
    /// Time on the ground a leg may leave beyond flying it, on one side of
    /// a moment at least.
    public let maximumGroundTime: TimeInterval

    public init(
        momentRadiusMeters: Double = 25_000,
        maximumStay: TimeInterval = 60 * 60,
        minimumLegSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 100),
        maximumLegSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 1_300),
        minimumSpanMeters: Double = 300_000,
        minimumSpanSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 150),
        flightSpeed: Double = InTransitPhotos.speed(kilometresPerHour: 800),
        maximumGroundTime: TimeInterval = 6 * 60 * 60
    ) {
        self.momentRadiusMeters = momentRadiusMeters
        self.maximumStay = maximumStay
        self.minimumLegSpeed = minimumLegSpeed
        self.maximumLegSpeed = maximumLegSpeed
        self.minimumSpanMeters = minimumSpanMeters
        self.minimumSpanSpeed = minimumSpanSpeed
        self.flightSpeed = flightSpeed
        self.maximumGroundTime = maximumGroundTime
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

        // Leg k: from moment k to moment k + 1. Fast enough to be a plane
        // (or a fast train), and how long it leaves on the ground.
        let legs: [(meters: Double, seconds: TimeInterval)] = (0..<(moments.count - 1)).map { (index: Int) in
            (
                moments[index].last.point.distance(to: moments[index + 1].first.point),
                moments[index + 1].first.date.timeIntervalSince(moments[index].last.date)
            )
        }
        let fast: [Bool] = legs.map { (leg: (meters: Double, seconds: TimeInterval)) in
            let speed: Double = Self.speed(leg.meters, seconds: leg.seconds)
            return speed >= minimumLegSpeed && speed <= maximumLegSpeed
        }
        let groundTime: [TimeInterval] = legs.map { (leg: (meters: Double, seconds: TimeInterval)) in
            leg.seconds - leg.meters / flightSpeed
        }
        let passing: [Bool] = moments.indices.map { (index: Int) in
            guard index > 0, index < moments.count - 1, fast[index - 1], fast[index] else { return false }
            guard moments[index].last.date.timeIntervalSince(moments[index].first.date) < maximumStay else { return false }
            return min(groundTime[index - 1], groundTime[index]) <= maximumGroundTime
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
            let seconds: TimeInterval = after.first.date.timeIntervalSince(before.last.date)
            let comesBack: Bool = moments[index...end].contains { (moment: Moment) in
                moment.first.point.distance(to: before.last.point) < momentRadiusMeters
                    || moment.last.point.distance(to: before.last.point) < momentRadiusMeters
            }
            if span >= minimumSpanMeters, !comesBack, Self.speed(span, seconds: seconds) >= minimumSpanSpeed {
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
    private static func speed(_ meters: Double, seconds: TimeInterval) -> Double {
        guard seconds > 0 else { return meters > 0 ? .infinity : 0 }
        return meters / seconds
    }
}
