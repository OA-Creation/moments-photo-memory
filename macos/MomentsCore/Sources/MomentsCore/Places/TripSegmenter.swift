import Foundation

/// Finds trips in a photo library: the stretches spent away from the
/// places someone usually stays (常驻地).
///
/// A usual place is not a setting. It is any place that holds a good share
/// of the photo days of the surrounding months, so there can be several (a
/// work city and parents' town), and they follow a move to another city.
/// Photos taken within `awayRadiusMeters` of a usual place are daily life and
/// belong to no trip. Photos without a location take the side of the located
/// photo closest in time (within `locationlessMatchWindow`). When no usual
/// place stands out, as for a folder that holds a single trip, every photo
/// counts as away and the time and distance gaps alone split the trips.
public struct TripSegmenter: Sendable {
    public struct Result: Equatable, Sendable {
        /// Photo ids per trip, each in date order, trips in date order.
        public let trips: [[String]]
        /// Photos that belong to no trip: taken at a usual place, or in a stretch
        /// away too small to call a trip.
        public let atUsualPlaceIDs: Set<String>
        /// One entry per frequent place: the indices into the sorted photo
        /// list of its visits' photos, in date order. Those photos also stay
        /// inside `trips`. Empty while frequent places are off.
        public var frequentPlaces: [[Int]] = []
        /// The same groups as `frequentPlaces`, as photo ids in date order.
        public var frequentPlaceIDs: [[String]] = []
        /// The everyday place the library was read against, when there is one.
        public var home: GeoPoint?
        /// The long stays away that were daily life there and ended with
        /// coming back, in date order. Their photos are in no trip; the trips
        /// within their days are the outings made from them.
        public var stays: [Stay] = []
    }

    /// A stay of `minimumLongStayDays` or more near one place away from home
    /// that was daily life there and ended with coming back: an exchange
    /// term, a work posting. A move, a place the person named and a stay
    /// that runs to the end of the library are no such stay.
    public struct Stay: Equatable, Sendable {
        /// The centre of the stay's own photo days.
        public let centre: GeoPoint
        /// Every photo of the stay's days that is in no trip, in date order.
        public let photoIDs: [String]
        public let firstDate: Date
        public let lastDate: Date
        /// Photographed on most days with many photos a day, so it may as
        /// well have been one long trip: worth asking the person.
        public let looksLikeTravel: Bool
        /// First day of the stay in the photos' local calendar (days since 1970-01-01).
        public let firstDayOrdinal: Int?

        public init(
            centre: GeoPoint,
            photoIDs: [String],
            firstDate: Date,
            lastDate: Date,
            looksLikeTravel: Bool,
            firstDayOrdinal: Int? = nil
        ) {
            self.centre = centre
            self.photoIDs = photoIDs
            self.firstDate = firstDate
            self.lastDate = lastDate
            self.looksLikeTravel = looksLikeTravel
            self.firstDayOrdinal = firstDayOrdinal
        }
    }

    public var awayRadiusMeters: Double = 50_000
    public var usualPlaceClusterRadiusMeters: Double = 25_000
    /// Usual places are decided over this many days on either side of a photo.
    public var usualPlaceWindowDays: Int = 180
    /// A place needs this many photo days in the window, and this share of
    /// them, to count as a usual place.
    public var minimumUsualPlaceDays: Int = 10
    public var minimumUsualPlaceShare: Double = 0.25
    /// ... and in this share of the weeks of the place with the most weeks in
    /// the window: home is there week after week, while a few visits to a
    /// frequent place, a long stay or a slow travel touch only a handful of
    /// weeks. 0 turns it off.
    public var minimumUsualPlaceWeekShare: Double = 0.3
    /// A far place photographed in this many weeks is a second home or a new
    /// home, not a stay to leave out of the usual-place counts.
    public var minimumUsualPlaceSpreadWeeks: Int = 20
    /// ... spread over this many 30-day stretches, so one long stay away is
    /// never a usual place.
    public var minimumUsualPlaceMonths: Int = 3
    /// The place seen in the most 30-day stretches of the window is a usual
    /// place too, with this many photo days, whatever its share: a library
    /// with few photos at home and many away still has a home.
    public var homeByReturnMonths = true
    public var minimumReturnHomeDays: Int = 5
    /// A place that is a usual place in this many 30-day stretches of the
    /// library is home for the whole library: the home town, or a work site
    /// someone lived at before. 0 turns it off.
    public var minimumLifetimeHomeBuckets: Int = 3
    /// Away photos further apart than this start a new trip when they are
    /// also more than `maximumTripDistanceMeters` apart, and that move is
    /// more than `homeDetourRatio` of the way home.
    public var maximumTimeGap: TimeInterval = 36 * 60 * 60
    public var maximumTripDistanceMeters: Double = 300_000
    /// A move longer than this share of the way home counts as having gone home in between.
    public var homeDetourRatio: Double = 0.5
    /// A shorter quiet stretch than `maximumTimeGap`, down to this one, also
    /// ends a trip when home lies on the way of the far move: the way through
    /// home is at most `homeOnTheWayRatio` times the move itself. One night at
    /// home between two trips leaves about a day and a half without photos.
    public var homeVisitGap: TimeInterval = 24 * 60 * 60
    public var homeOnTheWayRatio: Double = 1.2
    /// Two days without photos also end a trip when the next photo is at
    /// another place and going home in between is at most this much further
    /// than the move: two weekends near home, not one trip.
    public var nearHomeVisitGap: TimeInterval = 48 * 60 * 60
    public var nearHomeDetourMeters: Double = 300_000
    /// Away photos further apart than this always start a new trip.
    public var maximumQuietGap: TimeInterval = 4 * 24 * 60 * 60
    /// Quiet gap tolerated while far from home (> `farQuietDistanceMeters`),
    /// so intercontinental business trips survive quiet workdays without splitting.
    public var farQuietGap: TimeInterval = 10 * 24 * 60 * 60
    public var farQuietDistanceMeters: Double = 1_500_000
    /// A single continuous daily-life stay that ended back home must span at
    /// least this many days to become a permanent lifetime home.
    public var minimumPermanentStayDays: Int = 120
    public var locationlessMatchWindow: TimeInterval = 12 * 60 * 60
    /// Photos without a location and no located photo nearby count as
    /// away: right for a folder from a camera without GPS. In a phone
    /// library they are mostly screenshots and saved images, so daily life.
    public var locationlessDefaultsToAway = false
    /// Where a usual place is known, a stretch away becomes a trip with this many
    /// photos, or when it spans more than one day.
    public var minimumTripItems: Int = 5
    /// A place the person set; it replaces the detected ones everywhere.
    public var fixedUsualPlace: GeoPoint?
    /// Places the person named (their home, home town and work sites, and
    /// places they said a visit to is no trip): each is home for the whole
    /// library, within `awayRadiusMeters`, next to the places found.
    public var knownPlaces: [GeoPoint] = []
    /// A stay away near one place for this many days is a long-stay candidate:
    /// either daily life there or one long trip.
    public var minimumLongStayDays: Int = 21
    /// "Near one place" for a long stay means within this distance of it.
    public var longStayClusterRadiusMeters: Double = 50_000
    /// Photo days at the stay further apart than this belong to different stays,
    /// so monthly weekends at one town are many short visits, not one long stay.
    public var longStayMaximumQuietDays: Int = 21
    /// A long-stay candidate is daily life when fewer than this share of its days
    /// have photos, or when its median photos per photo day is at most
    /// `longStayMedianPhotosPerDay`; otherwise it is one long trip.
    public var longStayPhotoDayShare: Double = 0.5
    public var longStayMedianPhotosPerDay: Double = 3
    /// A stretch away of at most `maximumJourneyDuration`, with photos at two
    /// different homes no more than `maximumJourneyGap` before and after it,
    /// is the journey between those homes and belongs to no trip.
    public var maximumJourneyDuration: TimeInterval = 36 * 60 * 60
    public var maximumJourneyGap: TimeInterval = 36 * 60 * 60
    /// A stay at one place of this many days or more is daily life there
    /// whatever its photos: a new work site, not one long trip.
    public var livedThereDays: Int = 30
    /// The person said a stay of `livedThereDays` or more photographed like a
    /// trip (most days, many photos a day) was one long trip: such stays are
    /// then judged by their photos alone, like shorter ones.
    public var denseLongStaysAreTrips = false
    /// A stay that touches the start or the end of the library is a move when
    /// it spans more days than this; a shorter stay may simply end with the year.
    public var maximumEdgeStayDays: Int = 200
    /// A place the usual places call home on at least this share of the days
    /// spent there is a second home, so its days never form a frequent place.
    public var minimumSecondHomeShare: Double = 0.5

    /// Frequent places (常去的地方): a place more than `awayRadiusMeters` from
    /// home whose photo days form separate visits within a year. Each visit is
    /// a run of photo days at the place with a day at home before and after it;
    /// a run of `maximumVisitDays` or more is a stay, not a visit. Its photos
    /// stay trip-like segments in `trips` and are also one group in
    /// `Result.frequentPlaces`.
    public var detectsFrequentPlaces = true
    public var frequentPlaceRadiusMeters: Double = 25_000
    /// Separate visits needed within `frequentPlaceWindow` for a frequent place.
    public var minimumFrequentPlaceVisits: Int = 3
    public var frequentPlaceWindow: TimeInterval = 365 * 24 * 60 * 60
    /// A visit is shorter than this many days: a long stay is not a visit.
    public var maximumVisitDays: Int = 21

    /// Raise this whenever a change moves photos between trips and daily life,
    /// so libraries grouped by older rules are grouped again (`TripRegrouping`).
    /// 2: trips are time away from usual places (#99). 3: a trip stays together
    /// across quiet days far from home (#111). 4: long stays vs trips by photo
    /// density, the everyday place found by spread, and frequent places.
    /// 5: homes of the whole library (home town, former work sites), stays of
    /// a month or more as daily life, and journeys between two homes.
    /// 6: a place counts as usual only when it holds a fair share of the
    /// weeks, and far places that are only stays or separate visits are left
    /// out of the counts, so a frequent place or a stay never eats home.
    /// 7: per-photo local days, adaptive quiet gaps and detour-through-home
    /// transit protection for long-haul trips, temporary stays decoupled from
    /// lifetime homes, cold-start provisional home and weekday commute guard.
    public static let rulesVersion = 7

    public init() {}

    /// `stops` are the photos to place. `context` adds photos already in the
    /// library: they tell where the usual places are, lend their side to nearby photos
    /// without a location, and keep a few new photos next to a trip in it.
    public func segment(_ stops: [PhotoStop], context: [PhotoStop] = []) -> Result {
        let ordered = stops.sorted(by: Self.photoOrder)
        guard !ordered.isEmpty else { return Result(trips: [], atUsualPlaceIDs: []) }
        let photoIndex: [String: Int] = Dictionary(
            ordered.enumerated().map { (offset: Int, stop: PhotoStop) -> (String, Int) in
                (stop.id, offset)
            },
            uniquingKeysWith: { (first: Int, _: Int) -> Int in first }
        )
        // Build the combined stop list once: repeating `ordered + context`
        // copies tens of thousands of stops on every stage below.
        let allStops: [PhotoStop] = ordered + context
        // The everyday place, even in a year a long stay or a slow travel
        // takes most of the photo days: the place whose photo days are spread
        // over the most months. It tells a day at home from a day away when a
        // usual place alone cannot.
        let home = fixedUsualPlace ?? Self.spreadHome(segmenter: self, stops: allStops)
        let initialUsual = UsualPlaceFinder(segmenter: self, stops: allStops, home: home)
        // A long stay (or a slow travel that is one long trip) must not turn
        // its far place into a usual place, and a place that is only ever
        // visited on separate short trips is a frequent place, not a home:
        // both kinds of day stay out of the usual-place counts.
        // The day maps behind long stays, frequent places and home days see
        // the whole library, not only the photos being placed: home days in
        // the context must end a stay or a visit just as they do in a full
        // import (`TripRegrouping` passes only suggested trip photos as stops).
        let longStays = Self.longStays(segmenter: self, stops: allStops, usual: initialUsual, home: home)
        let frequent = Self.frequentPlaceVisits(
            segmenter: self,
            stops: allStops,
            usual: initialUsual,
            home: home,
            longStays: longStays
        )
        let excludedIDs: Set<String> = longStays.isEmpty && frequent.excludedIDs.isEmpty
            ? []
            : Self.longStayIDs(segmenter: self, stops: allStops, longStays: longStays)
                .union(frequent.excludedIDs)
        let usual = Self.finalFinder(segmenter: self, stops: allStops, initial: initialUsual, home: home, longStays: longStays, excludedIDs: excludedIDs)
        func isAway(_ coordinate: GeoPoint, at date: Date) -> Bool {
            usual.places(at: date).allSatisfy { coordinate.distance(to: $0) > awayRadiusMeters }
        }
        func usualPlaceKnown(at date: Date) -> Bool { !usual.places(at: date).isEmpty }
        func distanceToNearestUsualPlace(_ coordinate: GeoPoint, at date: Date) -> Double? {
            usual.places(at: date).map { coordinate.distance(to: $0) }.min()
        }
        /// A move between two away photos ends a trip only when going home in
        /// between is a plausible detour (rather than continuing further away
        /// through a transit hub), or for short/medium-distance hops where the
        /// move is long relative to the distance home.
        func isFarMove(from last: GeoPoint?, at lastDate: Date?, to next: (coordinate: GeoPoint, date: Date)?) -> Bool {
            guard let last, let next else { return false }
            let move = last.distance(to: next.coordinate)
            guard move > maximumTripDistanceMeters else { return false }
            guard let lastDate,
                  let homeFromLast = distanceToNearestUsualPlace(last, at: lastDate),
                  let homeFromNext = distanceToNearestUsualPlace(next.coordinate, at: next.date)
            else { return true }
            let dHome = min(homeFromLast, homeFromNext)
            let detourThroughHome = homeFromLast + homeFromNext - move
            if detourThroughHome <= min(600_000, 0.35 * move) {
                return true
            }
            return dHome <= 1_000_000 && move > homeDetourRatio * dHome
        }
        /// Far from home (> `farQuietDistanceMeters`), an already-established
        /// trip tolerates a quiet work stretch of up to `farQuietGap` days
        /// without splitting (without gluing isolated sparse 1–3 photo days).
        func effectiveQuietGap(
            from last: GeoPoint?,
            at lastDate: Date?,
            to next: (coordinate: GeoPoint, date: Date)?,
            currentRun: [PhotoStop]
        ) -> TimeInterval {
            guard currentRun.count >= max(minimumTripItems, 8) else {
                return maximumQuietGap
            }
            guard let last, let lastDate, let next,
                  let homeFromLast = distanceToNearestUsualPlace(last, at: lastDate),
                  let homeFromNext = distanceToNearestUsualPlace(next.coordinate, at: next.date)
            else { return maximumQuietGap }
            return min(homeFromLast, homeFromNext) > farQuietDistanceMeters ? farQuietGap : maximumQuietGap
        }
        /// True when going home between two away photos costs little more
        /// than the move itself: home lies on the way of a far move, or a new
        /// place near home is a short drive from home and from the last one.
        func homeIsOnTheWay(from last: GeoPoint?, at lastDate: Date?, to next: (coordinate: GeoPoint, date: Date)?, gap: TimeInterval) -> Bool {
            guard let last, let lastDate, let next,
                  let homeFromLast = distanceToNearestUsualPlace(last, at: lastDate),
                  let homeFromNext = distanceToNearestUsualPlace(next.coordinate, at: next.date)
            else { return false }
            let move = last.distance(to: next.coordinate)
            if gap > homeVisitGap, move > maximumTripDistanceMeters,
               homeFromLast + homeFromNext <= homeOnTheWayRatio * move {
                return true
            }
            return gap > nearHomeVisitGap && move > awayRadiusMeters
                && homeFromLast + homeFromNext - move <= nearHomeDetourMeters
        }

        // A long stay is judged by what was done there, not by its length.
        // The context holds the photos that already explain the stay, so its
        // photos take the stay's side too: otherwise an import next to a
        // daily-life stay finds the library's photos marked away.
        // Recurring weekday commutes in the 50–100 km ring also stay daily life
        // before three months have passed.
        var forcedSide: [String: Bool] = {
            guard !longStays.isEmpty else { return [:] }
            // Locate days spent at home so a daily-life stay covers its whole
            // away episode (e.g. a quiet 22-day tail at the same city before
            // returning home) without ever reaching past a return home into
            // future or past trips to that city.
            var homeDaySet = Set<Int>()
            for stop in allStops {
                guard let coordinate = stop.coordinate else { continue }
                if let home, coordinate.distance(to: home) <= awayRadiusMeters {
                    homeDaySet.insert(Self.dayNumber(of: stop))
                } else if !isAway(coordinate, at: stop.date) {
                    homeDaySet.insert(Self.dayNumber(of: stop))
                }
            }
            let sortedHomeDays = homeDaySet.sorted()
            var sides: [String: Bool] = [:]
            for stay in longStays {
                let episodeRange: ClosedRange<Int>
                if stay.dailyLife {
                    let prevHome = sortedHomeDays.last { $0 < stay.days.lowerBound }
                    let nextHome = sortedHomeDays.first { $0 > stay.days.upperBound }
                    let lower = prevHome.map { $0 + 1 } ?? stay.days.lowerBound
                    let upper = nextHome.map { $0 - 1 } ?? stay.days.upperBound
                    episodeRange = min(lower, stay.days.lowerBound)...max(upper, stay.days.upperBound)
                } else {
                    episodeRange = stay.days
                }
                for stop in allStops {
                    guard let coordinate = stop.coordinate,
                          episodeRange.contains(Self.dayNumber(of: stop)),
                          coordinate.distance(to: stay.centre) <= longStayClusterRadiusMeters
                    else { continue }
                    sides[stop.id] = !stay.dailyLife
                }
            }
            return sides
        }()
        for id in Self.weekdayCommuteIDs(segmenter: self, stops: allStops, home: home, usual: usual) where forcedSide[id] == nil {
            forcedSide[id] = false
        }

        let located = allStops
            .compactMap { stop in
                stop.coordinate.map { coordinate in
                    (date: stop.date, coordinate: coordinate, away: forcedSide[stop.id] ?? isAway(coordinate, at: stop.date))
                }
            }
            .sorted { $0.date < $1.date }
        let locatedDates = located.map(\.date)
        let homeFixes = located.filter { !$0.away }
        let homeFixDates = homeFixes.map(\.date)
        /// A short stretch away between photos at two different homes is the
        /// journey from one to the other: the flight back to the home town,
        /// its layover, the drive to a new work site. It is no trip.
        func isJourneyBetweenHomes(_ run: [PhotoStop]) -> Bool {
            guard let first = run.first, let last = run.last,
                  last.date.timeIntervalSince(first.date) <= maximumJourneyDuration else { return false }
            let after = Self.lowerBound(last.date, in: homeFixDates, inclusive: true)
            let before = Self.lowerBound(first.date, in: homeFixDates) - 1
            guard homeFixes.indices.contains(before), homeFixes.indices.contains(after) else { return false }
            let from = homeFixes[before], to = homeFixes[after]
            guard first.date.timeIntervalSince(from.date) <= maximumJourneyGap,
                  to.date.timeIntervalSince(last.date) <= maximumJourneyGap else { return false }
            return from.coordinate.distance(to: to.coordinate) > 2 * awayRadiusMeters
        }
        let libraryAway = context
            .compactMap { stop in
                stop.coordinate.flatMap { coordinate in
                    (forcedSide[stop.id] ?? isAway(coordinate, at: stop.date)) ? stop.date : nil
                }
            }
            .sorted()

        let away: [Bool] = ordered.map { stop in
            if let forced = forcedSide[stop.id] { return forced }
            if let coordinate = stop.coordinate { return isAway(coordinate, at: stop.date) }
            let index = Self.lowerBound(stop.date, in: locatedDates)
            let nearest = [index - 1, index]
                .filter { located.indices.contains($0) }
                .min { abs(located[$0].date.timeIntervalSince(stop.date)) < abs(located[$1].date.timeIntervalSince(stop.date)) }
            if let nearest, abs(located[nearest].date.timeIntervalSince(stop.date)) <= locationlessMatchWindow {
                return located[nearest].away
            }
            return locationlessDefaultsToAway || (located.isEmpty && !usualPlaceKnown(at: stop.date))
        }

        // Where each photo was: its own location, or for a photo without one
        // the next located photo's within `locationlessMatchWindow`, so a
        // trip that starts with a photo without a location is still judged
        // by where it went.
        var positions = [(coordinate: GeoPoint, date: Date)?](repeating: nil, count: ordered.count)
        var nextLocated: (coordinate: GeoPoint, date: Date)?
        for index in ordered.indices.reversed() {
            let stop = ordered[index]
            if let coordinate = stop.coordinate {
                nextLocated = (coordinate, stop.date)
                positions[index] = nextLocated
            } else if let nextLocated, nextLocated.date.timeIntervalSince(stop.date) <= locationlessMatchWindow {
                positions[index] = nextLocated
            }
        }

        var runs: [[PhotoStop]] = []
        var current: [PhotoStop] = []
        var lastPosition: (coordinate: GeoPoint, date: Date)?
        for (index, stop) in ordered.enumerated() {
            guard away[index] else {
                if !current.isEmpty { runs.append(current); current = [] }
                lastPosition = nil
                continue
            }
            if let previous = current.last {
                let gap = stop.date.timeIntervalSince(previous.date)
                let far = isFarMove(from: lastPosition?.coordinate, at: lastPosition?.date, to: positions[index])
                let throughHome = homeIsOnTheWay(from: lastPosition?.coordinate, at: lastPosition?.date, to: positions[index], gap: gap)
                let quietLimit = effectiveQuietGap(from: lastPosition?.coordinate, at: lastPosition?.date, to: positions[index], currentRun: current)
                // Without a usual place, a quiet day and a half ends a trip as before.
                if gap > quietLimit || (gap > maximumTimeGap && (far || !usualPlaceKnown(at: stop.date))) || throughHome {
                    runs.append(current)
                    current = []
                }
            }
            current.append(stop)
            if let coordinate = stop.coordinate { lastPosition = (coordinate, stop.date) }
        }
        if !current.isEmpty { runs.append(current) }

        var trips: [[String]] = []
        var atUsualPlaceIDs = Set(ordered.indices.filter { !away[$0] }.map { ordered[$0].id })
        for run in runs {
            guard let first = run.first, let last = run.last else { continue }
            // Without a usual place there is no daily life to fall back to, and a
            // few photos next to the library's photos away belong with them.
            let nextToLibraryAway = Self.lowerBound(last.date.addingTimeInterval(maximumTimeGap), in: libraryAway, inclusive: true)
                > Self.lowerBound(first.date.addingTimeInterval(-maximumTimeGap), in: libraryAway)
            if isJourneyBetweenHomes(run) {
                atUsualPlaceIDs.formUnion(run.map(\.id))
            } else if run.count >= minimumTripItems || spansSeveralDays(run) || !usualPlaceKnown(at: first.date) || nextToLibraryAway {
                trips.append(run.map(\.id))
            } else {
                atUsualPlaceIDs.formUnion(run.map(\.id))
            }
        }
        var result = Result(trips: trips, atUsualPlaceIDs: atUsualPlaceIDs)
        if detectsFrequentPlaces {
            // A group holds trip photos only: a visit whose photos ended in
            // daily life is no frequent-place visit, and a place left with too
            // few visits that are trips is no frequent place.
            let tripIDs: Set<String> = Set(trips.flatMap { (trip: [String]) -> [String] in trip })
            let minimumVisits: Int = max(1, minimumFrequentPlaceVisits)
            var groups: [[Int]] = []
            for placeVisits in frequent.visits {
                let tripVisits: [[String]] = placeVisits
                    .map { (visit: [String]) -> [String] in
                        visit.filter { (id: String) -> Bool in tripIDs.contains(id) }
                    }
                    .filter { (visit: [String]) -> Bool in !visit.isEmpty }
                guard tripVisits.count >= minimumVisits else { continue }
                let indices: [Int] = tripVisits
                    .flatMap { (visit: [String]) -> [String] in visit }
                    .compactMap { (id: String) -> Int? in photoIndex[id] }
                guard !indices.isEmpty else { continue }
                groups.append(indices.sorted())
            }
            groups.sort { (left: [Int], right: [Int]) -> Bool in
                (left.first ?? Int.max) < (right.first ?? Int.max)
            }
            result.frequentPlaces = groups
            result.frequentPlaceIDs = groups.map { (group: [Int]) -> [String] in
                group.map { (index: Int) -> String in ordered[index].id }
            }
        }
        result.home = home
        // Most libraries have no long stay: nothing more to read then.
        guard longStays.contains(where: { (stay: LongStay) -> Bool in stay.dailyLife }) else { return result }
        let locatedFixes: [(date: Date, coordinate: GeoPoint)] = located.map { (fix: (date: Date, coordinate: GeoPoint, away: Bool)) -> (date: Date, coordinate: GeoPoint) in
            (date: fix.date, coordinate: fix.coordinate)
        }
        result.stays = Self.stays(
            segmenter: self,
            ordered: ordered,
            located: locatedFixes,
            longStays: longStays,
            usual: initialUsual,
            home: home,
            tripIDs: Set(trips.flatMap { (trip: [String]) -> [String] in trip })
        )
        return result
    }

    /// The long stays that were daily life away and ended with a day back at
    /// a home: the places the person named, the everyday place, and the
    /// usual places just before the stay, as long as they are away from it.
    private static func stays(
        segmenter: TripSegmenter,
        ordered: [PhotoStop],
        located: [(date: Date, coordinate: GeoPoint)],
        longStays: [LongStay],
        usual: UsualPlaceFinder,
        home: GeoPoint?,
        tripIDs: Set<String>
    ) -> [Stay] {
        let locatedDates: [Date] = located.map { (fix: (date: Date, coordinate: GeoPoint)) -> Date in fix.date }
        var found: [Stay] = []
        for stay in longStays where stay.dailyLife && !segmenter.isNearKnownPlace(stay.centre) {
            let homes: [GeoPoint] = homesBeforeStay(at: stay.centre, firstDay: stay.days.lowerBound, segmenter: segmenter, usual: usual, home: home)
            guard !homes.isEmpty else { continue }
            let dayAfter = Date(timeIntervalSince1970: Double(stay.days.upperBound + 1) * 86_400)
            let next: Int = lowerBound(dayAfter, in: locatedDates)
            let cameBack: Bool = located[next...].contains { (fix: (date: Date, coordinate: GeoPoint)) -> Bool in
                homes.contains { (place: GeoPoint) -> Bool in fix.coordinate.distance(to: place) <= segmenter.awayRadiusMeters }
            }
            guard cameBack else { continue }
            let photos: [PhotoStop] = ordered.filter { (stop: PhotoStop) -> Bool in
                stay.days.contains(dayNumber(of: stop)) && !tripIDs.contains(stop.id)
            }
            guard let first = photos.first, let last = photos.last else { continue }
            found.append(Stay(
                centre: stay.centre,
                photoIDs: photos.map(\.id),
                firstDate: first.date,
                lastDate: last.date,
                looksLikeTravel: stay.dense,
                firstDayOrdinal: stay.days.lowerBound
            ))
        }
        return found.sorted { (left: Stay, right: Stay) -> Bool in left.firstDate < right.firstDate }
    }

    /// The places a stay at `centre` is away from: the places the person
    /// named, the home, and the usual places just before the stay, as long as
    /// they are away from it.
    private static func homesBeforeStay(
        at centre: GeoPoint,
        firstDay: Int,
        segmenter: TripSegmenter,
        usual: UsualPlaceFinder,
        home: GeoPoint?
    ) -> [GeoPoint] {
        let dayBefore = Date(timeIntervalSince1970: (Double(firstDay) - 0.5) * 86_400)
        var homes: [GeoPoint] = segmenter.knownPlaces + usual.places(at: dayBefore)
        if let home { homes.append(home) }
        return homes.filter { (place: GeoPoint) -> Bool in place.distance(to: centre) > segmenter.awayRadiusMeters }
    }

    /// A frequent place exists before the trips are read: a place away from
    /// home whose photo days form three or more separate visits within a year,
    /// each shorter than three weeks, with a day at home between the visits.
    /// Its photos stay trip-like segments in `trips` and are also one group in
    /// `Result.frequentPlaces`.
    ///
    /// A long stay is no frequent place: its venue is left out here. A road
    /// trip that merely passes through is no visit either: the day before or
    /// after such a one-night stay sits at another far place, not at home.
    private struct FrequentVisits {
        /// Photo ids of each frequent place's visits, in date order, one inner
        /// array per visit.
        let visits: [[[String]]]
        /// Photos of the places that must not count as usual places: a place
        /// visited on separate short trips holds far less of the year than the
        /// home, so it is no everyday place.
        let excludedIDs: Set<String>
    }

    private static func frequentPlaceVisits(
        segmenter: TripSegmenter,
        stops: [PhotoStop],
        usual: UsualPlaceFinder,
        home: GeoPoint?,
        longStays: [LongStay]
    ) -> FrequentVisits {
        guard let home else { return FrequentVisits(visits: [], excludedIDs: []) }
        var pointsByDay: [Int: [GeoPoint]] = [:]
        var idsByDay: [Int: [String]] = [:]
        for stop in stops {
            let day = dayNumber(of: stop)
            idsByDay[day, default: []].append(stop.id)
            if let coordinate = stop.coordinate {
                pointsByDay[day, default: []].append(coordinate)
            }
        }
        let allDays: [Int] = pointsByDay.keys.sorted()
        guard let firstDay = allDays.first, let lastDay = allDays.last else {
            return FrequentVisits(visits: [], excludedIDs: [])
        }
        // One median point per photo day, read by home days, stay days and the
        // visit splits, so no day is measured twice.
        var medianByDay: [Int: GeoPoint] = [:]
        for day in allDays {
            guard let points = pointsByDay[day] else { continue }
            medianByDay[day] = median(points)
        }
        let homeDays: Set<Int> = Set(allDays.filter { (day: Int) -> Bool in
            guard let point = medianByDay[day] else { return false }
            return point.distance(to: home) <= segmenter.awayRadiusMeters
        })

        // Days of a long stay's venue are no visits: that is where someone
        // lives for a while, whether it is daily life or one long trip.
        var stayDays = Set<Int>()
        for stay in longStays {
            stayDays.formUnion(stay.days.filter { (day: Int) -> Bool in
                guard let point = medianByDay[day] else { return false }
                return point.distance(to: stay.centre) <= segmenter.longStayClusterRadiusMeters
            })
        }

        // Every day's one median point, grouped by place, stays left out.
        var centres: [GeoPoint] = []
        var daysByPlace: [[Int]] = []
        for day in allDays where !stayDays.contains(day) {
            guard let point = medianByDay[day] else { continue }
            let known: Int? = centres.firstIndex { (centre: GeoPoint) -> Bool in
                centre.distance(to: point) <= segmenter.frequentPlaceRadiusMeters
            }
            if let known {
                daysByPlace[known].append(day)
            } else {
                centres.append(point)
                daysByPlace.append([day])
            }
        }
        guard !centres.isEmpty else { return FrequentVisits(visits: [], excludedIDs: []) }
        // The homes: the everyday place, plus a second home such as the
        // parents' town, which the usual places call home on most of the days
        // spent there. A place that only holds a few separate visits is no
        // home, even when those visits add up to some days.
        var homeCentres: [GeoPoint] = [home]
        for index in centres.indices {
            let centre: GeoPoint = centres[index]
            guard homeCentres.allSatisfy({ (known: GeoPoint) -> Bool in known.distance(to: centre) > segmenter.awayRadiusMeters }) else {
                continue
            }
            let days: [Int] = daysByPlace[index]
            var usualDays = 0
            for day in days {
                let date = Date(timeIntervalSince1970: (Double(day) + 0.5) * 86_400)
                if usual.places(at: date).contains(where: { (place: GeoPoint) -> Bool in
                    place.distance(to: centre) <= segmenter.awayRadiusMeters
                }) {
                    usualDays += 1
                }
            }
            guard Double(usualDays) >= segmenter.minimumSecondHomeShare * Double(days.count) else { continue }
            homeCentres.append(centre)
        }
        func isHomeDay(_ day: Int) -> Bool {
            if homeDays.contains(day) { return true }
            guard let point = medianByDay[day] else { return false }
            return homeCentres.contains { (centre: GeoPoint) -> Bool in point.distance(to: centre) <= segmenter.awayRadiusMeters }
        }
        // Home days between two days, counted once for the whole library:
        // `homePrefix[d - firstDay]` is the number of home days before `d`.
        var homePrefix = [Int](repeating: 0, count: lastDay - firstDay + 2)
        for day in firstDay...lastDay {
            let before: Int = homePrefix[day - firstDay]
            homePrefix[day - firstDay + 1] = before + (isHomeDay(day) ? 1 : 0)
        }
        // A quiet stretch between two photo days at the place ends a visit
        // just as a day at home does, so a place seen only now and then stays
        // separate visits even when the library holds no photos at home.
        let quietDays: Int = Int((segmenter.maximumQuietGap / 86_400).rounded(.down))
        /// True when a whole day at home lies between two photo days, or when
        /// the two days are further apart than the maximum quiet gap.
        func splitByHome(_ first: Int, _ last: Int) -> Bool {
            guard last - first > 1 else { return false }
            if last - first > quietDays { return true }
            return homePrefix[last - firstDay] - homePrefix[first + 1 - firstDay] > 0
        }
        var places: [(firstDay: Int, visits: [[String]])] = []
        var excludedIDs = Set<String>()
        for (index, days) in daysByPlace.enumerated() {
            let centre: GeoPoint = centres[index]
            // A home is no frequent place, however often the person goes there.
            guard homeCentres.allSatisfy({ (known: GeoPoint) -> Bool in known.distance(to: centre) > segmenter.awayRadiusMeters }) else {
                continue
            }
            // Visits: runs of this place's photo days that a day at home ends.
            var runs: [[Int]] = []
            var current: [Int] = []
            for day in days.sorted() {
                if let previous = current.last, splitByHome(previous, day) {
                    runs.append(current)
                    current = []
                }
                current.append(day)
            }
            if !current.isEmpty { runs.append(current) }
            // A night between two other far places is a pass-through.
            func farDay(_ day: Int) -> Bool {
                guard let point = medianByDay[day] else { return false }
                return point.distance(to: home) > segmenter.awayRadiusMeters
                    && point.distance(to: centre) > segmenter.frequentPlaceRadiusMeters
            }
            let visits: [[Int]] = runs.filter { (run: [Int]) -> Bool in
                guard let first = run.first, let last = run.last else { return false }
                guard last - first + 1 < segmenter.maximumVisitDays else { return false }
                return !farDay(first - 1) && !farDay(last + 1)
            }
            let minimumVisits: Int = max(1, segmenter.minimumFrequentPlaceVisits)
            guard visits.count >= minimumVisits else { continue }
            // Three visits within twelve months.
            let firstDays: [Int] = visits.compactMap { (run: [Int]) -> Int? in run.first }
            let windowDays = Int((segmenter.frequentPlaceWindow / 86_400).rounded(.down))
            var enoughInWindow = false
            for start in 0...(firstDays.count - minimumVisits) {
                let lastIndex = start + minimumVisits - 1
                if firstDays[lastIndex] - firstDays[start] <= windowDays {
                    enoughInWindow = true
                    break
                }
            }
            guard enoughInWindow else { continue }
            guard let firstVisitDay = firstDays.first else { continue }
            var visitIDs: [[String]] = []
            for run in visits {
                var ids: [String] = []
                for day in run { ids.append(contentsOf: idsByDay[day] ?? []) }
                if !ids.isEmpty { visitIDs.append(ids) }
            }
            guard visitIDs.count >= minimumVisits else { continue }
            places.append((firstDay: firstVisitDay, visits: visitIDs))
            // A place visited on separate short trips is no home: its days
            // must not count towards the usual places of a half-year window.
            for run in visits {
                for day in run { excludedIDs.formUnion(idsByDay[day] ?? []) }
            }
        }
        let orderedPlaces: [(firstDay: Int, visits: [[String]])] = places.sorted { (left: (firstDay: Int, visits: [[String]]), right: (firstDay: Int, visits: [[String]])) -> Bool in
            left.firstDay < right.firstDay
        }
        return FrequentVisits(visits: orderedPlaces.map(\.visits), excludedIDs: excludedIDs)
    }

    /// The photo ids of the days that belong to a long stay's venue.
    /// The usual places that decide trips: the ones found around each date,
    /// the homes of the whole library, the places someone lived at for a
    /// while and the places the person named.
    private static func finalFinder(
        segmenter: TripSegmenter,
        stops: [PhotoStop],
        initial: UsualPlaceFinder,
        home: GeoPoint?,
        longStays: [LongStay],
        excludedIDs: Set<String>
    ) -> UsualPlaceFinder {
        guard !longStays.isEmpty || !excludedIDs.isEmpty || segmenter.minimumLifetimeHomeBuckets > 0
            || !segmenter.knownPlaces.isEmpty else { return initial }
        // Only permanent residences enter `lifetimeHomes`: stays that did not
        // return home (a move), single stays >= `minimumPermanentStayDays`, or
        // places with >= 2 separate daily-life stays spanning >= 4 30-day buckets.
        // A single temporary 30–90 day project deployment stays daily life only
        // within its own `stay.days` (`forcedSide`) and never swallows future trips.
        let dailyStays = longStays.filter(\.dailyLife)
        var permanentStayCentres: [GeoPoint] = []
        for stay in dailyStays {
            if !stay.returnedToSameHome || stay.days.count >= segmenter.minimumPermanentStayDays {
                permanentStayCentres.append(stay.centre)
                continue
            }
            let matching = dailyStays.filter { $0.centre.distance(to: stay.centre) <= segmenter.longStayClusterRadiusMeters }
            if matching.count >= 2 {
                var buckets = Set<Int>()
                for item in matching {
                    let firstBucket = Int((Double(item.days.lowerBound) / 30).rounded(.down))
                    let lastBucket = Int((Double(item.days.upperBound) / 30).rounded(.down))
                    for bucket in firstBucket...lastBucket { buckets.insert(bucket) }
                }
                if buckets.count >= 4 {
                    permanentStayCentres.append(stay.centre)
                }
            }
        }
        return UsualPlaceFinder(
            segmenter: segmenter,
            stops: stops.filter { (stop: PhotoStop) -> Bool in !excludedIDs.contains(stop.id) },
            home: home,
            lifetimeHomes: true,
            livedAt: permanentStayCentres + segmenter.knownPlaces
        )
    }

    /// True within `awayRadiusMeters` of a place the person named.
    func isNearKnownPlace(_ point: GeoPoint) -> Bool {
        knownPlaces.contains { (place: GeoPoint) -> Bool in place.distance(to: point) <= awayRadiusMeters }
    }

    private static func longStayIDs(segmenter: TripSegmenter, stops: [PhotoStop], longStays: [LongStay]) -> Set<String> {
        guard !longStays.isEmpty else { return [] }
        var ids = Set<String>()
        for stop in stops {
            guard let coordinate = stop.coordinate else { continue }
            let day = dayNumber(of: stop)
            for stay in longStays where stay.days.contains(day) {
                if coordinate.distance(to: stay.centre) <= segmenter.longStayClusterRadiusMeters {
                    ids.insert(stop.id)
                }
            }
        }
        return ids
    }

    /// The place whose photo days spread over the most months: the everyday
    /// place, even in a year where a long stay takes most of the photo days.
    /// Ties go to the place with more days, then to the earlier one.
    private static func spreadHome(segmenter: TripSegmenter, stops: [PhotoStop]) -> GeoPoint? {
        var pointsByDay: [Int: [GeoPoint]] = [:]
        for stop in stops {
            guard let coordinate = stop.coordinate else { continue }
            pointsByDay[dayNumber(of: stop), default: []].append(coordinate)
        }
        var centres: [GeoPoint] = []
        var daysByCluster: [Set<Int>] = []
        for day in pointsByDay.keys.sorted() {
            let point = median(pointsByDay[day] ?? [])
            let known: Int? = centres.firstIndex { (centre: GeoPoint) -> Bool in
                centre.distance(to: point) <= segmenter.usualPlaceClusterRadiusMeters
            }
            if let known {
                daysByCluster[known].insert(day)
            } else {
                centres.append(point)
                daysByCluster.append([day])
            }
        }
        var best: (index: Int, months: Int, days: Int)?
        for index in centres.indices {
            let days: Set<Int> = daysByCluster[index]
            let months: Int = Set(days.map { (day: Int) -> Int in Int((Double(day) / 30).rounded(.down)) }).count
            if let current = best {
                let better: Bool = months > current.months || (months == current.months && days.count > current.days)
                if better { best = (index: index, months: months, days: days.count) }
            } else {
                best = (index: index, months: months, days: days.count)
            }
        }
        guard let best else { return nil }
        return centres[best.index]
    }

    private static func photoOrder(_ lhs: PhotoStop, _ rhs: PhotoStop) -> Bool {
        lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date < rhs.date
    }

    /// The places that are home in this library, as `segment` finds them,
    /// for the person to confirm: the homes of the whole library, the places
    /// lived at for a month or more and the usual places of the last months.
    /// The person's own `knownPlaces` are left out of the search, so a place
    /// they named shows here only if the photos call it home too. Ordered by
    /// photo days, most first.
    public func homeCandidates(_ stops: [PhotoStop]) -> [HomeCandidate] {
        let ordered = stops.sorted(by: Self.photoOrder)
        guard let lastStop = ordered.last(where: { $0.coordinate != nil }) else { return [] }
        var search = self
        search.knownPlaces = []
        search.fixedUsualPlace = nil
        let home = Self.spreadHome(segmenter: search, stops: ordered)
        let initial = UsualPlaceFinder(segmenter: search, stops: ordered, home: home)
        let longStays = Self.longStays(segmenter: search, stops: ordered, usual: initial, home: home)
        let frequent = Self.frequentPlaceVisits(segmenter: search, stops: ordered, usual: initial, home: home, longStays: longStays)
        let excludedIDs = Self.longStayIDs(segmenter: search, stops: ordered, longStays: longStays).union(frequent.excludedIDs)
        let finder = Self.finalFinder(segmenter: search, stops: ordered, initial: initial, home: home, longStays: longStays, excludedIDs: excludedIDs)

        var centres: [GeoPoint] = []
        for centre in finder.lifetimeHomes + finder.places(at: lastStop.date)
        where !centres.contains(where: { $0.distance(to: centre) <= usualPlaceClusterRadiusMeters }) {
            centres.append(centre)
        }
        let lastDay = Self.dayNumber(of: lastStop)
        var found: [HomeCandidate] = []
        for centre in centres {
            let near = ordered.filter { (stop: PhotoStop) -> Bool in
                stop.coordinate.map { $0.distance(to: centre) <= usualPlaceClusterRadiusMeters } ?? false
            }
            guard let first = near.first, let last = near.last else { continue }
            let days = Array(Set(near.map { Self.dayNumber(of: $0) })).sorted()
            // Separate stretches: back after two months or more away.
            var visits = 1
            for (previous, next) in zip(days, days.dropFirst()) where next - previous > 60 { visits += 1 }
            let recentDays = days.filter { lastDay - $0 <= 180 }.count
            found.append(HomeCandidate(
                centre: centre,
                firstDate: first.date,
                lastDate: last.date,
                photoDays: days.count,
                recentPhotoDays: recentDays,
                visits: visits,
                isCurrent: lastDay - Self.dayNumber(of: last) <= 60,
                suggestedRole: .formerWork,
                photoIDs: near.map(\.id)
            ))
        }
        // The current place with the most recent days is home; another
        // current place is work; of the places left behind, the one with the
        // most days that someone keeps coming back to is the home town.
        let homeIndex = found.indices.filter { found[$0].isCurrent }.max { found[$0].recentPhotoDays < found[$1].recentPhotoDays }
        let town = found.indices.filter { !found[$0].isCurrent && found[$0].visits >= 2 }.max { found[$0].photoDays < found[$1].photoDays }
        for index in found.indices {
            if index == homeIndex {
                found[index].suggestedRole = .home
            } else if found[index].isCurrent {
                found[index].suggestedRole = .work
            } else if index == town {
                found[index].suggestedRole = .homeTown
            }
        }
        return found.sorted { $0.photoDays == $1.photoDays ? $0.firstDate < $1.firstDate : $0.photoDays > $1.photoDays }
    }

    /// One stay away, judged by what was done there.
    private struct LongStay {
        /// The centre of the stay's own photo days.
        let centre: GeoPoint
        /// Every day the stay covers, from its first to its last photo day.
        let days: ClosedRange<Int>
        /// True when the stay is daily life there, false when it is one long trip.
        let dailyLife: Bool
        /// Photographed like a trip: most days, many photos a day.
        let dense: Bool
        /// True when a photo after the stay was taken back at a home before the stay.
        let cameHome: Bool
        /// True when the person lived at a prior home before the stay (>= 5 photo
        /// days) and returned to live at that same home after the stay (>= 5 photo
        /// days), marking a round-trip temporary deployment rather than a move.
        let returnedToSameHome: Bool
    }

    /// Finds stays away from home that last `minimumLongStayDays` days or more
    /// near one place, and decides for each whether it was daily life (a long
    /// stay) or one long trip.
    ///
    /// Days are grouped by place first, so a weekend excursion out of a stay is
    /// a place of its own and does not cut the stay in two. Days at home end a
    /// stay, so short visits to one town stay separate visits. The place
    /// someone lives at touches the start or the end of the library.
    private static func longStays(
        segmenter: TripSegmenter,
        stops: [PhotoStop],
        usual: UsualPlaceFinder,
        home: GeoPoint?
    ) -> [LongStay] {
        var pointsByDay: [Int: [GeoPoint]] = [:]
        var photosByDay: [Int: Int] = [:]
        for stop in stops {
            guard let coordinate = stop.coordinate else { continue }
            let day = dayNumber(of: stop)
            pointsByDay[day, default: []].append(coordinate)
            photosByDay[day, default: 0] += 1
        }
        let allDays: [Int] = pointsByDay.keys.sorted()
        guard let firstDay = allDays.first, let lastDay = allDays.last else { return [] }

        // One median point per day, clustered by place: a day's point joins the
        // first place whose centre is within `longStayClusterRadiusMeters`.
        var centres: [GeoPoint] = []
        var daysByPlace: [[Int]] = []
        for day in allDays {
            let point = median(pointsByDay[day] ?? [])
            let known: Int? = centres.firstIndex { (centre: GeoPoint) -> Bool in
                centre.distance(to: point) <= segmenter.longStayClusterRadiusMeters
            }
            if let known {
                daysByPlace[known].append(day)
            } else {
                centres.append(point)
                daysByPlace.append([day])
            }
        }

        // The library's half-year windows, each with the usual places read
        // once. A window outside a stay that calls the stay's place home means
        // the person lives there at another time of the library: the stay is
        // part of a move, not a long trip.
        let firstBucket: Int = Int((Double(firstDay) / 30).rounded(.down))
        let lastBucket: Int = Int((Double(lastDay) / 30).rounded(.down))
        var windows: [(window: ClosedRange<Int>, places: [GeoPoint])] = []
        for bucket in firstBucket...lastBucket {
            let middle = bucket * 30 + 15
            let window: ClosedRange<Int> = (middle - segmenter.usualPlaceWindowDays)...(middle + segmenter.usualPlaceWindowDays)
            let date = Date(timeIntervalSince1970: (Double(middle) + 0.5) * 86_400)
            windows.append((window: window, places: usual.places(at: date)))
        }
        func isUsualPlaceOutside(_ span: ClosedRange<Int>, centre: GeoPoint) -> Bool {
            for entry in windows {
                guard entry.window.upperBound < span.lowerBound || entry.window.lowerBound > span.upperBound else { continue }
                if entry.places.contains(where: { (place: GeoPoint) -> Bool in
                    place.distance(to: centre) <= segmenter.longStayClusterRadiusMeters
                }) {
                    return true
                }
            }
            return false
        }

        /// A photo after the stay at one of its homes, as `stays` reads it.
        func cameHome(after span: ClosedRange<Int>, centre: GeoPoint) -> Bool {
            let homes: [GeoPoint] = homesBeforeStay(at: centre, firstDay: span.lowerBound, segmenter: segmenter, usual: usual, home: home)
            return allDays.contains { (later: Int) -> Bool in
                guard later > span.upperBound else { return false }
                return (pointsByDay[later] ?? []).contains { (point: GeoPoint) -> Bool in
                    homes.contains { (place: GeoPoint) -> Bool in point.distance(to: place) <= segmenter.awayRadiusMeters }
                }
            }
        }

        /// True when a prior home has >= 5 photo days before `span` and >= 5
        /// photo days after `span` (round-trip deployment A -> B -> A rather
        /// than relocating across consecutive sites A -> B -> C).
        func returnedToSameHome(for span: ClosedRange<Int>, centre: GeoPoint) -> Bool {
            let homes: [GeoPoint] = homesBeforeStay(at: centre, firstDay: span.lowerBound, segmenter: segmenter, usual: usual, home: home)
            for place in homes {
                var daysBefore = 0
                var daysAfter = 0
                for day in allDays {
                    if day < span.lowerBound {
                        if (pointsByDay[day] ?? []).contains(where: { $0.distance(to: place) <= segmenter.awayRadiusMeters }) {
                            daysBefore += 1
                        }
                    } else if day > span.upperBound {
                        if (pointsByDay[day] ?? []).contains(where: { $0.distance(to: place) <= segmenter.awayRadiusMeters }) {
                            daysAfter += 1
                        }
                    }
                    if daysBefore >= 5 && daysAfter >= 5 { return true }
                }
            }
            return false
        }

        var stays: [LongStay] = []
        for (index, days) in daysByPlace.enumerated() {
            let centre = centres[index]
            // A long stay is away from home: the everyday place itself is no
            // stay, however sparse its photo days look.
            if let home, centre.distance(to: home) <= segmenter.awayRadiusMeters { continue }
            for run in stayRuns(days, maximumQuietDays: segmenter.longStayMaximumQuietDays) {
                for part in stayRunsWithoutHomeDays(
                    run,
                    centre: centre,
                    segmenter: segmenter,
                    usual: usual,
                    home: home,
                    pointsByDay: pointsByDay
                ) {
                    guard let first = part.first, let last = part.last else { continue }
                    let span = first...last
                    guard span.count >= segmenter.minimumLongStayDays else { continue }
                    // A long stay longer than a few months is a move, whether
                    // it touches the edge of the library or not: a year in one
                    // city is where someone lived, not one long trip.
                    guard span.count <= segmenter.maximumEdgeStayDays else { continue }
                    // The same place called home at another time of the
                    // library is a move as well, edge or not.
                    guard !isUsualPlaceOutside(span, centre: centre) else { continue }
                    let counts: [Int] = part.map { (day: Int) -> Int in photosByDay[day] ?? 0 }.sorted()
                    guard !counts.isEmpty else { continue }
                    let photoDayShare = Double(part.count) / Double(span.count)
                    let medianPhotos = counts[counts.count / 2]
                    let dense: Bool = photoDayShare >= segmenter.longStayPhotoDayShare
                        && Double(medianPhotos) > segmenter.longStayMedianPhotosPerDay
                    let didComeHome = cameHome(after: span, centre: centre)
                    // Multi-city business trip protection: a sub-month leg
                    // (< `livedThereDays`, i.e., 21–29 days) that returns home
                    // and is directly contiguous (gap <= 4 days) with another
                    // substantial destination city (> 300 km away, >= 4 photo
                    // days) inside a <= 60-day continuous away episode stays
                    // one intact multi-city trip instead of splitting this city
                    // into a daily-life Stay.
                    if didComeHome, span.count < segmenter.livedThereDays, !segmenter.isNearKnownPlace(centre) {
                        let homes = homesBeforeStay(at: centre, firstDay: span.lowerBound, segmenter: segmenter, usual: usual, home: home)
                        if !homes.isEmpty {
                            let isHome: (Int) -> Bool = { day in
                                (pointsByDay[day] ?? []).contains { point in
                                    homes.contains { place in point.distance(to: place) <= segmenter.awayRadiusMeters }
                                }
                            }
                            let prevHomeDay = allDays.last { $0 < span.lowerBound && isHome($0) }
                            let nextHomeDay = allDays.first { $0 > span.upperBound && isHome($0) }
                            if let prevHomeDay, let nextHomeDay {
                                let episodeDays = allDays.filter { $0 > prevHomeDay && $0 < nextHomeDay }
                                if let epFirst = episodeDays.first, let epLast = episodeDays.last,
                                   epLast - epFirst + 1 <= 60 {
                                    // Contiguous away days touching `span` with no > 4-day gap.
                                    var beforeContiguous: [Int] = []
                                    var anchorBefore = span.lowerBound
                                    for day in episodeDays.filter({ $0 < span.lowerBound }).reversed() {
                                        if anchorBefore - day <= 4 {
                                            beforeContiguous.append(day)
                                            anchorBefore = day
                                        } else {
                                            break
                                        }
                                    }
                                    var afterContiguous: [Int] = []
                                    var anchorAfter = span.upperBound
                                    for day in episodeDays.filter({ $0 > span.upperBound }) {
                                        if day - anchorAfter <= 4 {
                                            afterContiguous.append(day)
                                            anchorAfter = day
                                        } else {
                                            break
                                        }
                                    }
                                    let legDays = (beforeContiguous + afterContiguous).filter { day in
                                        let point = median(pointsByDay[day] ?? [])
                                        let awayFromHomes = homes.allSatisfy { point.distance(to: $0) > segmenter.awayRadiusMeters }
                                        return awayFromHomes && point.distance(to: centre) > segmenter.maximumTripDistanceMeters
                                    }
                                    if legDays.count >= 4 {
                                        continue
                                    }
                                }
                            }
                        }
                    }
                    // A month or more at one place is living there, however
                    // many photos it holds: a new work site photographed
                    // every day is no trip. Unless the person said such a
                    // stay was one long trip, and this one ended with a day
                    // back home: a stay that goes on is still where they live.
                    let livedThere: Bool = span.count >= segmenter.livedThereDays
                        && !(segmenter.denseLongStaysAreTrips && dense && didComeHome)
                    let dailyLife = !dense
                        || livedThere
                        // A stay at a place the person named is never a trip.
                        || segmenter.isNearKnownPlace(centre)
                    stays.append(LongStay(
                        centre: centre,
                        days: span,
                        dailyLife: dailyLife,
                        dense: dense,
                        cameHome: didComeHome,
                        returnedToSameHome: returnedToSameHome(for: span, centre: centre)
                    ))
                }
            }
        }
        return stays
    }

    /// Splits sorted photo days into stretches without a gap longer than
    /// `maximumQuietDays`, so monthly weekends at one town stay separate visits.
    private static func stayRuns(_ days: [Int], maximumQuietDays: Int) -> [[Int]] {
        var runs: [[Int]] = []
        var current: [Int] = []
        for day in days {
            if let previous = current.last, day - previous > maximumQuietDays {
                runs.append(current)
                current = []
            }
            current.append(day)
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    /// Cuts a run wherever a day at home lies between two days at the place.
    private static func stayRunsWithoutHomeDays(
        _ run: [Int],
        centre: GeoPoint,
        segmenter: TripSegmenter,
        usual: UsualPlaceFinder,
        home: GeoPoint?,
        pointsByDay: [Int: [GeoPoint]]
    ) -> [[Int]] {
        var parts: [[Int]] = []
        var current: [Int] = []
        for day in run {
            let previous: Int? = current.last
            if let previous, isHomeDay(
                between: previous,
                and: day,
                awayFrom: centre,
                segmenter: segmenter,
                usual: usual,
                home: home,
                pointsByDay: pointsByDay
            ) {
                parts.append(current)
                current = []
            }
            current.append(day)
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// True when a day between `first` and `last` lies at a usual place other
    /// than the one being judged: then the person went home in between.
    private static func isHomeDay(
        between first: Int,
        and last: Int,
        awayFrom centre: GeoPoint,
        segmenter: TripSegmenter,
        usual: UsualPlaceFinder,
        home: GeoPoint?,
        pointsByDay: [Int: [GeoPoint]]
    ) -> Bool {
        guard last - first > 1 else { return false }
        for day in (first + 1)..<last {
            guard let points = pointsByDay[day] else { continue }
            let point = median(points)
            if let home, point.distance(to: home) <= segmenter.awayRadiusMeters { return true }
            let date = Date(timeIntervalSince1970: (Double(day) + 0.5) * 86_400)
            let homes: [GeoPoint] = usual.places(at: date).filter { (place: GeoPoint) -> Bool in
                place.distance(to: centre) > segmenter.awayRadiusMeters
            }
            for home in homes where point.distance(to: home) <= segmenter.awayRadiusMeters {
                return true
            }
        }
        return false
    }

    /// The per-axis median keeps one stray photo from moving the day.
    private static func median(_ points: [GeoPoint]) -> GeoPoint {
        let latitudes = points.map(\.latitude).sorted()
        let longitudes = points.map(\.longitude).sorted()
        return GeoPoint(latitude: latitudes[latitudes.count / 2], longitude: longitudes[longitudes.count / 2])
    }

    /// Days since the epoch, so photo days can be counted.
    private static func dayNumber(of date: Date) -> Int {
        Int((date.timeIntervalSince1970 / 86_400).rounded(.down))
    }

    /// Days since the epoch in the photo's own local calendar when known.
    private static func dayNumber(of stop: PhotoStop) -> Int {
        stop.effectiveDayOrdinal
    }

    /// Detects recurring weekday commutes in the 50–100 km ring around home
    /// before a place has accumulated three months of history: >= 3 separate
    /// Mon–Fri visits within 60 days, each <= 2 days, median < 12 photos/visit,
    /// returning home between visits.
    private static func weekdayCommuteIDs(
        segmenter: TripSegmenter,
        stops: [PhotoStop],
        home: GeoPoint?,
        usual: UsualPlaceFinder
    ) -> Set<String> {
        guard let home else { return [] }
        let commuteOuterMeters = 100_000.0
        var pointsByDay: [Int: [GeoPoint]] = [:]
        var stopsByDay: [Int: [PhotoStop]] = [:]
        for stop in stops {
            guard let coordinate = stop.coordinate else { continue }
            let day = dayNumber(of: stop)
            pointsByDay[day, default: []].append(coordinate)
            stopsByDay[day, default: []].append(stop)
        }
        let allDays = pointsByDay.keys.sorted()
        guard !allDays.isEmpty else { return [] }
        var medianByDay: [Int: GeoPoint] = [:]
        var homeDays = Set<Int>()
        for day in allDays {
            let point = median(pointsByDay[day] ?? [])
            medianByDay[day] = point
            if point.distance(to: home) <= segmenter.awayRadiusMeters {
                homeDays.insert(day)
            }
        }
        guard !homeDays.isEmpty else { return [] }

        // Cluster days in the 50–100 km ring around home.
        var centres: [GeoPoint] = []
        var daysByCluster: [[Int]] = []
        for day in allDays {
            guard let point = medianByDay[day] else { continue }
            let dist = point.distance(to: home)
            guard dist > segmenter.awayRadiusMeters, dist <= commuteOuterMeters else { continue }
            if let existing = centres.firstIndex(where: { $0.distance(to: point) <= segmenter.usualPlaceClusterRadiusMeters }) {
                daysByCluster[existing].append(day)
            } else {
                centres.append(point)
                daysByCluster.append([day])
            }
        }
        guard !centres.isEmpty else { return [] }

        func isWorkday(_ dayOrdinal: Int) -> Bool {
            // 1970-01-01 (0) was Thursday (4); Sun=0, Mon=1..Fri=5, Sat=6.
            let weekday = ((dayOrdinal + 4) % 7 + 7) % 7
            return (1...5).contains(weekday)
        }
        let sortedHomeDays = homeDays.sorted()
        func hasHomeBetween(_ first: Int, _ last: Int) -> Bool {
            guard last - first > 1 else { return false }
            return sortedHomeDays.contains { $0 > first && $0 < last }
        }

        var commuteIDs = Set<String>()
        for (index, clusterDays) in daysByCluster.enumerated() {
            let centre = centres[index]
            // Split into visits separated by home days or > 2-day gaps.
            var visits: [[Int]] = []
            var current: [Int] = []
            for day in clusterDays.sorted() {
                if let prev = current.last, day - prev > 2 || hasHomeBetween(prev, day) {
                    visits.append(current)
                    current = []
                }
                current.append(day)
            }
            if !current.isEmpty { visits.append(current) }
            // Keep only short pure-workday visits (<= 2 calendar days, Mon–Fri).
            let workdayVisits: [(days: [Int], photoCount: Int)] = visits.compactMap { visit in
                guard let first = visit.first, let last = visit.last else { return nil }
                guard last - first + 1 <= 2 else { return nil }
                guard (first...last).allSatisfy(isWorkday) else { return nil }
                let count = visit.reduce(0) { total, day in
                    total + (stopsByDay[day]?.filter {
                        ($0.coordinate?.distance(to: centre) ?? .infinity) <= segmenter.usualPlaceClusterRadiusMeters
                    }.count ?? 0)
                }
                return (days: visit, photoCount: count)
            }
            guard workdayVisits.count >= 3 else { continue }
            // Check sliding 60-day windows with >= 3 workday visits & median < 12 photos.
            var qualifyingDays = Set<Int>()
            for start in 0...(workdayVisits.count - 3) {
                guard let startDay = workdayVisits[start].days.first else { continue }
                let windowVisits = workdayVisits[start...].prefix { visit in
                    (visit.days.last ?? startDay) - startDay <= 60
                }
                guard windowVisits.count >= 3 else { continue }
                let counts = windowVisits.map(\.photoCount).sorted()
                let medianCount = counts[counts.count / 2]
                guard medianCount < 12 else { continue }
                // Confirm returns to home and consecutive-week commute cadence
                // (3+ consecutive calendar weeks, consecutive gap <= 9 days) so
                // sporadic leisure visits to a frequent place near 50–100 km
                // are never suppressed.
                var returns = 0
                var regularCadence = true
                let list = Array(windowVisits)
                for idx in 0..<(list.count - 1) {
                    if let endA = list[idx].days.last, let startB = list[idx + 1].days.first {
                        if startB - endA > 9 {
                            regularCadence = false
                            break
                        }
                        if hasHomeBetween(endA, startB) {
                            returns += 1
                        }
                    }
                }
                guard regularCadence, returns >= list.count - 1 else { continue }
                for visit in list { qualifyingDays.formUnion(visit.days) }
            }
            for day in qualifyingDays {
                for stop in stopsByDay[day] ?? [] {
                    if let coord = stop.coordinate, coord.distance(to: centre) <= segmenter.usualPlaceClusterRadiusMeters {
                        commuteIDs.insert(stop.id)
                    }
                }
            }
        }
        return commuteIDs
    }

    /// The first index whose date is not before `date` (after it, when
    /// `inclusive`).
    private static func lowerBound(_ date: Date, in sorted: [Date], inclusive: Bool = false) -> Int {
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid] < date || (inclusive && sorted[mid] == date) { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func spansSeveralDays(_ run: [PhotoStop]) -> Bool {
        guard let first = run.first, let last = run.last else { return false }
        return last.date.timeIntervalSince(first.date) >= 20 * 60 * 60
    }
}

/// Usual places per 30-day bucket: the clusters of daily locations that hold enough
/// of the photo days within `usualPlaceWindowDays`.
private final class UsualPlaceFinder {
    private let fixed: GeoPoint?
    private let centres: [GeoPoint]
    private let daysByCluster: [[Int]]
    /// The distinct weeks that hold photo days, per cluster and for the whole
    /// library, so a few visits or one long stay cannot pass for home.
    private let weeksByCluster: [[Int]]
    private let weeksWithDays: [Int]
    /// Per cluster: more than `awayRadiusMeters` from the everyday place (or
    /// none known), and visited now and then rather than week after week.
    /// Only such a place must hold a share of the weeks; home, places near
    /// it, a second home and a work site someone commutes to are judged by
    /// their days as before.
    private let needsWeekShare: [Bool]
    private let segmenter: TripSegmenter
    /// Provisional home for cold-start libraries (< 3 months) that have a clear
    /// dominant home cluster, preventing indoor no-GPS photos from shattering
    /// into fragment chapters. Never promoted to `lifetimeHomes`.
    private var provisionalHome: GeoPoint?
    private var cache: [Int: [GeoPoint]] = [:]

    /// `lifetimeHomes` adds the homes of the whole library to every window.
    /// Only the final finder may: before long stays are left out, a long
    /// stay would look like a home of its own.
    init(segmenter: TripSegmenter, stops: [PhotoStop], home: GeoPoint?, lifetimeHomes: Bool = false, livedAt: [GeoPoint] = []) {
        self.segmenter = segmenter
        fixed = segmenter.fixedUsualPlace
        guard fixed == nil else {
            centres = []
            daysByCluster = []
            weeksByCluster = []
            weeksWithDays = []
            needsWeekShare = []
            return
        }
        var pointsByDay: [Int: [GeoPoint]] = [:]
        for stop in stops {
            guard let coordinate = stop.coordinate else { continue }
            pointsByDay[stop.effectiveDayOrdinal, default: []].append(coordinate)
        }
        var centres: [GeoPoint] = []
        var days: [[Int]] = []
        for day in pointsByDay.keys.sorted() {
            let point = Self.median(pointsByDay[day] ?? [])
            if let cluster = centres.firstIndex(where: { $0.distance(to: point) <= segmenter.usualPlaceClusterRadiusMeters }) {
                days[cluster].append(day)
            } else {
                centres.append(point)
                days.append([day])
            }
        }
        // A far place someone stays at for three weeks or more in one stretch,
        // or visits on three or more short separate trips, is a stay or a
        // frequent place, never an everyday place: its days are left out of
        // the counts, so it cannot eat home's share. A second home, or a work
        // site someone commutes to for the week, is there week after week and
        // keeps its days.
        if let home {
            let libraryWeeks: Int = Set(days.joined().map { (day: Int) -> Int in Self.week(of: day) }).count
            // Days at home, to tell separate visits apart: someone who
            // visits a place goes home in between, while the place someone
            // moved to has no day at the old home between its photo days.
            let homeDays: [Int] = pointsByDay.keys
                .filter { (day: Int) -> Bool in
                    Self.median(pointsByDay[day] ?? []).distance(to: home) <= segmenter.awayRadiusMeters
                }
                .sorted()
            var excludedDays = Set<Int>()
            for index in centres.indices where centres[index].distance(to: home) > segmenter.awayRadiusMeters {
                let clusterDays: [Int] = days[index]
                let clusterWeeks: [Int] = Array(Set(clusterDays.map { (day: Int) -> Int in Self.week(of: day) })).sorted()
                let weeks: Int = clusterWeeks.count
                // Separate visits: a day at home lies between them.
                let visits: [[Int]] = Self.visits(of: clusterDays, homeDays: homeDays)
                // A stay is one visit whose photo days have no quiet gap
                // longer than `stayMaximumGapDays`, so monthly weekends seen
                // with no photo at home between them are no stay either.
                let stretches: [[Int]] = visits.flatMap { (visit: [Int]) -> [[Int]] in
                    Self.runs(of: visit, maximumGap: Self.stayMaximumGapDays)
                }
                let oneLongStay: Bool = weeks < segmenter.minimumUsualPlaceSpreadWeeks
                    && stretches.contains { (stretch: [Int]) -> Bool in
                        guard let first = stretch.first, let last = stretch.last else { return false }
                        return last - first + 1 >= segmenter.minimumLongStayDays
                    }
                // A weekly commute or a second home is there week after week.
                let shortVisits: Bool = !Self.isRegular(clusterWeeks)
                    && visits.count >= segmenter.minimumFrequentPlaceVisits
                    && visits.allSatisfy { (visit: [Int]) -> Bool in
                        guard let first = visit.first, let last = visit.last else { return false }
                        return last - first + 1 < segmenter.maximumVisitDays
                    }
                    && libraryWeeks > 0
                    && 4 * weeks < libraryWeeks
                guard oneLongStay || shortVisits else { continue }
                excludedDays.formUnion(clusterDays)
            }
            if !excludedDays.isEmpty {
                var keptCentres: [GeoPoint] = []
                var keptDays: [[Int]] = []
                for index in centres.indices {
                    let kept: [Int] = days[index].filter { (day: Int) -> Bool in !excludedDays.contains(day) }
                    guard !kept.isEmpty else { continue }
                    keptCentres.append(centres[index])
                    keptDays.append(kept)
                }
                centres = keptCentres
                days = keptDays
            }
        }
        let clusterWeeks: [[Int]] = days.map { (clusterDays: [Int]) -> [Int] in
            Array(Set(clusterDays.map { (day: Int) -> Int in Self.week(of: day) })).sorted()
        }
        weeksByCluster = clusterWeeks
        weeksWithDays = Array(Set(days.joined().map { (day: Int) -> Int in Self.week(of: day) })).sorted()
        needsWeekShare = centres.indices.map { (index: Int) -> Bool in
            if let home, centres[index].distance(to: home) <= segmenter.awayRadiusMeters { return false }
            return !Self.isRegular(clusterWeeks[index])
        }
        self.centres = centres
        daysByCluster = days
        // Cold-start provisional home: ONLY when the entire library spans less
        // than 90 days (3 months, too short to satisfy `minimumUsualPlaceMonths`)
        // and is not a camera folder import, establish a dominant home cluster
        // so indoor/daily photos stay out of trips.
        if !segmenter.locationlessDefaultsToAway, !centres.isEmpty,
           let libraryFirst = days.compactMap(\.first).min(),
           let libraryLast = days.compactMap(\.last).max(),
           libraryLast - libraryFirst + 1 < segmenter.minimumUsualPlaceMonths * 30 {
            let totalLocatedDays = days.reduce(0) { $0 + $1.count }
            if let bestIndex = days.indices.max(by: { days[$0].count < days[$1].count }),
               let first = days[bestIndex].first, let last = days[bestIndex].last {
                let clusterCount = days[bestIndex].count
                let span = last - first + 1
                let photoDayShare = Double(clusterCount) / Double(max(1, span))
                if clusterCount >= 4,
                   Double(clusterCount) >= 0.55 * Double(totalLocatedDays),
                   span >= 21,
                   (span >= 30 || photoDayShare < 0.85 || centres.count >= 2) {
                    provisionalHome = centres[bestIndex]
                }
            }
        }
        // Homes of the whole library: a place that is a usual place for long
        // enough at any time stays home at every other time, so going back to
        // the home town or a former work site is no trip.
        guard lifetimeHomes else { return }
        var lifetime: [GeoPoint] = []
        if segmenter.minimumLifetimeHomeBuckets > 0,
           let firstDay = days.compactMap(\.first).min(),
           let lastDay = days.compactMap(\.last).max() {
            var buckets = [Int](repeating: 0, count: centres.count)
            let firstBucket = Int((Double(firstDay) / 30).rounded(.down))
            let lastBucket = Int((Double(lastDay) / 30).rounded(.down))
            for bucket in firstBucket...lastBucket {
                let found = windowPlaces(bucket: bucket)
                cache[bucket] = found.map { centres[$0] }
                for index in found { buckets[index] += 1 }
            }
            lifetime = buckets.indices.filter { buckets[$0] >= segmenter.minimumLifetimeHomeBuckets }.map { centres[$0] }
        }
        lifetime += livedAt
        guard !lifetime.isEmpty else { return }
        self.lifetimeHomes = lifetime
        for bucket in cache.keys {
            cache[bucket] = Self.merge(cache[bucket] ?? [], lifetime)
        }
    }

    /// The library's lifetime homes.
    private(set) var lifetimeHomes: [GeoPoint] = []

    func places(at date: Date) -> [GeoPoint] {
        if let fixed { return [fixed] }
        let bucket = Int((Double(Self.day(of: date)) / 30).rounded(.down))
        if let cached = cache[bucket] {
            if !cached.isEmpty { return cached }
            return provisionalHome.map { [$0] } ?? []
        }
        let found = Self.merge(windowPlaces(bucket: bucket).map { centres[$0] }, lifetimeHomes)
        cache[bucket] = found
        if !found.isEmpty { return found }
        return provisionalHome.map { [$0] } ?? []
    }

    private static func merge(_ places: [GeoPoint], _ more: [GeoPoint]) -> [GeoPoint] {
        var merged = places
        for place in more where !merged.contains(place) { merged.append(place) }
        return merged
    }

    /// The clusters that are usual places in the window around `bucket`.
    private func windowPlaces(bucket: Int) -> [Int] {
        let middle = bucket * 30 + 15
        let window = (middle - segmenter.usualPlaceWindowDays)...(middle + segmenter.usualPlaceWindowDays)
        let counts = daysByCluster.map { Self.count(of: window, in: $0) }
        let months = daysByCluster.map { Self.months(of: window, in: $0) }
        let total = Double(counts.reduce(0, +))
        let weekWindow: ClosedRange<Int> = Self.weeks(of: window)
        let weeks: [Int] = weeksByCluster.map { (clusterWeeks: [Int]) -> Int in Self.count(of: weekWindow, in: clusterWeeks) }
        let weeksInWindow: Int = Self.count(of: weekWindow, in: weeksWithDays)
        var usual = counts.indices
            .filter { counts[$0] >= segmenter.minimumUsualPlaceDays && Double(counts[$0]) >= segmenter.minimumUsualPlaceShare * total }
            .filter { months[$0] >= segmenter.minimumUsualPlaceMonths }
            .filter { (cluster: Int) -> Bool in
                guard weeksInWindow > 0, needsWeekShare[cluster] else { return true }
                return Double(weeks[cluster]) >= segmenter.minimumUsualPlaceWeekShare * Double(weeksInWindow)
            }
        // Someone who takes few photos at home and many away still comes
        // back home month after month: the place seen in the most months of
        // the window is a usual place even when trips hold most photo days.
        if segmenter.homeByReturnMonths,
           let returning = counts.indices.max(by: { (months[$0], counts[$0], $1) < (months[$1], counts[$1], $0) }),
           !usual.contains(returning),
           months[returning] >= segmenter.minimumUsualPlaceMonths,
           counts[returning] >= segmenter.minimumReturnHomeDays {
            usual.append(returning)
        }
        return usual
    }

    private static func count(of window: ClosedRange<Int>, in sorted: [Int]) -> Int {
        lowerBound(window.upperBound + 1, in: sorted) - lowerBound(window.lowerBound, in: sorted)
    }

    /// How many 30-day stretches the days in `window` touch.
    private static func months(of window: ClosedRange<Int>, in sorted: [Int]) -> Int {
        let slice = sorted[lowerBound(window.lowerBound, in: sorted)..<lowerBound(window.upperBound + 1, in: sorted)]
        return Set(slice.map { Int((Double($0) / 30).rounded(.down)) }).count
    }

    private static func lowerBound(_ value: Int, in sorted: [Int]) -> Int {
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static func day(of date: Date) -> Int {
        Int((date.timeIntervalSince1970 / 86_400).rounded(.down))
    }

    /// The week a day belongs to: weeks start every seven days from the epoch.
    private static func week(of day: Int) -> Int {
        Int((Double(day) / 7).rounded(.down))
    }

    /// The same day window in week numbers.
    private static func weeks(of window: ClosedRange<Int>) -> ClosedRange<Int> {
        week(of: window.lowerBound)...week(of: window.upperBound)
    }

    /// Splits sorted days at a place into visits: a day at home between two
    /// of its days ends a visit.
    private static func visits(of days: [Int], homeDays: [Int]) -> [[Int]] {
        var visits: [[Int]] = []
        var current: [Int] = []
        for day in days {
            if let previous = current.last,
               lowerBound(day, in: homeDays) > lowerBound(previous + 1, in: homeDays) {
                visits.append(current)
                current = []
            }
            current.append(day)
        }
        if !current.isEmpty { visits.append(current) }
        return visits
    }

    /// Photo days at a far place at most this many days apart belong to
    /// one stay: a weekend without photos inside a stay is still the stay.
    private static let stayMaximumGapDays = 4
    /// A far place with photo days in this many weeks in a row is visited
    /// week after week, like a work site someone commutes to for the week:
    /// never a frequent place. Visits now and then leave weeks between them.
    private static let regularRunWeeks = 8
    /// The same over a longer stretch with a week now and then without a
    /// photo there (a two-week holiday, a quiet week): photo days in
    /// `regularSpanVisitedWeeks` of any `regularSpanWeeks` weeks in a row.
    private static let regularSpanWeeks = 20
    private static let regularSpanVisitedWeeks = 16

    /// True when the sorted, distinct weeks hold `regularRunWeeks` weeks in a
    /// row, or `regularSpanVisitedWeeks` weeks within `regularSpanWeeks`.
    private static func isRegular(_ weeks: [Int]) -> Bool {
        var run = 0
        var previous: Int?
        for (index, week) in weeks.enumerated() {
            run = previous.map { (last: Int) -> Bool in week == last + 1 } == true ? run + 1 : 1
            if run >= regularRunWeeks { return true }
            let spanStart: Int = index - regularSpanVisitedWeeks + 1
            if spanStart >= 0, week - weeks[spanStart] < regularSpanWeeks { return true }
            previous = week
        }
        return false
    }

    /// Splits sorted days into runs with a gap of at most `maximumGap` days.
    private static func runs(of days: [Int], maximumGap: Int) -> [[Int]] {
        var runs: [[Int]] = []
        var current: [Int] = []
        for day in days {
            if let previous = current.last, day - previous > maximumGap {
                runs.append(current)
                current = []
            }
            current.append(day)
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    /// The per-axis median keeps one stray photo from moving the day.
    private static func median(_ points: [GeoPoint]) -> GeoPoint {
        let latitudes = points.map(\.latitude).sorted()
        let longitudes = points.map(\.longitude).sorted()
        return GeoPoint(latitude: latitudes[latitudes.count / 2], longitude: longitudes[longitudes.count / 2])
    }
}
