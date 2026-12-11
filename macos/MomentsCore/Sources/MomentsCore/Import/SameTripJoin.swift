import Foundation

/// One trip imported in two goes (review item 16): Apple Photos first, the
/// camera's folder days later. Each import used to start chapters of its
/// own, so the trip became two chapters to merge by hand.
///
/// A chapter an import would start (its photos, here a batch) is the same
/// trip as a chapter already in Moments when their days overlap or lie
/// within `Rules.maximumTimeGap` of each other, and nothing in the photos'
/// places says otherwise: every new photo with a place must be near the
/// chapter's photos with a place, on the same side of home. A camera's
/// photos often have no place; then the days decide. A chapter without
/// places (a camera's, imported first) takes photos only when some of them
/// were taken during its days. Of several such chapters, the nearest in
/// time wins.
///
/// What happens then depends on the chapter. One nobody touched takes the
/// photos in (the import can undo it). One the person touched (named it,
/// set its dates, merged or split it, wrote about it, chose its cover, put
/// photos in it or shared it) is not changed behind their back: the photos
/// make a chapter of their own for now, and the person is asked on theirs
/// whether they belong there. A chapter whose dates the person set is asked
/// only about the photos taken on those days. A chapter that came from the
/// other person's Mac is theirs: never joined, never asked about, and the
/// photos taken during it stay out of the chapters next to it.
public enum SameTripJoin {
    /// A chapter already in Moments.
    public struct Chapter: Equatable, Sendable {
        public let id: String
        /// Its first and last moment: its dates, or its photos' span.
        public let start: Date
        public let end: Date
        /// Where its photos with a place were taken.
        public let places: [GeoPoint]
        /// The person did something with it (`TripRegrouping.isTouched`).
        public let isTouched: Bool
        /// The days the person set as its dates, first to last, as day keys
        /// (`yyyy-MM-dd`, sorting as the days do); nil when they never did.
        public let daysByHand: ClosedRange<String>?
        /// It came from the other person's Mac.
        public let isTheOtherPersons: Bool

        public init(
            id: String,
            start: Date,
            end: Date,
            places: [GeoPoint],
            isTouched: Bool,
            daysByHand: ClosedRange<String>? = nil,
            isTheOtherPersons: Bool = false
        ) {
            self.id = id
            self.start = start
            self.end = end
            self.places = places
            self.isTouched = isTouched
            self.daysByHand = daysByHand
            self.isTheOtherPersons = isTheOtherPersons
        }
    }

    /// A chapter an import made, with its photos that carry a date of their
    /// own (a photo dated only by its file says nothing about the trip), as
    /// the import read them.
    public struct NewChapter: Equatable, Sendable {
        public let id: String
        public let name: String
        public let photos: [PhotoStop]

        public init(id: String, name: String, photos: [PhotoStop]) {
            self.id = id
            self.name = name
            self.photos = photos
        }
    }

    /// The import's own rules for what one trip is (`ImportConfiguration`).
    public struct Rules: Equatable, Sendable {
        /// Days further apart than this are not one trip.
        public var maximumTimeGap: TimeInterval
        /// Photos further apart than this are not one trip.
        public var maximumTripDistanceMeters: Double
        /// Home, when known: a photo near home and one away are not one trip.
        public var home: GeoPoint?
        /// Radius around `home` considered "near home" (50 km for v2 imports).
        /// When nil, falls back to `maximumTripDistanceMeters` for legacy callers.
        public var awayRadiusMeters: Double?
        /// Quiet gap tolerated when joining into a far-from-home chapter (> 1,500 km).
        public var farTimeGap: TimeInterval

        public init(
            maximumTimeGap: TimeInterval = 36 * 60 * 60,
            maximumTripDistanceMeters: Double = 300_000,
            home: GeoPoint? = nil,
            awayRadiusMeters: Double? = nil,
            farTimeGap: TimeInterval = 7 * 24 * 60 * 60
        ) {
            self.maximumTimeGap = maximumTimeGap
            self.maximumTripDistanceMeters = maximumTripDistanceMeters
            self.home = home
            self.awayRadiusMeters = awayRadiusMeters
            self.farTimeGap = farTimeGap
        }

        var effectiveAwayRadiusMeters: Double {
            awayRadiusMeters ?? maximumTripDistanceMeters
        }
    }

    /// Where the photos of one chapter an import would start go.
    public struct Placement: Equatable, Sendable {
        /// Photos that go into a chapter nobody touched, by its id.
        public var joins: [String: [String]] = [:]
        /// Photos a touched chapter is asked about, by its id. They stay in
        /// the import's own chapter until the person says.
        public var asks: [String: [String]] = [:]
        /// Photos that make the import's own chapter, those asked about
        /// included; empty when every photo joined a chapter.
        public var own: [String] = []

        public init(joins: [String: [String]] = [:], asks: [String: [String]] = [:], own: [String] = []) {
            self.joins = joins
            self.asks = asks
            self.own = own
        }
    }

    /// Photos an import put into a chapter nobody touched, with what Undo
    /// needs to give them back the chapter the import would have made.
    public struct Joined: Equatable, Sendable {
        /// The chapter they went into, and its name as shown.
        public let chapterID: String
        public let chapterName: String
        public let photoIDs: [String]
        /// The chapter the import would have made for them.
        public let ownChapterID: String
        public let ownChapterName: String
        /// The joined chapter's dates before the photos came, and after.
        public let startBefore: Date?
        public let endBefore: Date?
        public let startAfter: Date?
        public let endAfter: Date?

        public init(
            chapterID: String,
            chapterName: String,
            photoIDs: [String],
            ownChapterID: String,
            ownChapterName: String,
            startBefore: Date?,
            endBefore: Date?,
            startAfter: Date?,
            endAfter: Date?
        ) {
            self.chapterID = chapterID
            self.chapterName = chapterName
            self.photoIDs = photoIDs
            self.ownChapterID = ownChapterID
            self.ownChapterName = ownChapterName
            self.startBefore = startBefore
            self.endBefore = endBefore
            self.startAfter = startAfter
            self.endAfter = endAfter
        }
    }

    /// Where the photos of one chapter an import would start belong.
    ///
    /// The chapters already there whose days overlap or lie next to the
    /// photos' days are the candidates. Each photo goes to the candidate
    /// nearest to it in time (inside its days first), so a chapter the
    /// import made across two trips (a camera without GPS splits only at
    /// long quiet stretches) is shared out between them; with one candidate
    /// all the photos go to it. A candidate takes its photos only when their
    /// places agree with its own; otherwise they stay in the import's chapter.
    /// The other person's chapters are candidates too, so the photos taken
    /// during one of their trips are not given to a chapter of this person's
    /// next to it: those stay in the import's chapter, where their trip
    /// offers to take them (`SharedTripJoining` in the app).
    /// `days` gives each photo's own day (`yyyy-MM-dd`, where it was taken),
    /// for chapters whose days the person set: only photos known to be taken
    /// on those days are asked about.
    public static func placement(
        for photos: [PhotoStop],
        among chapters: [Chapter],
        rules: Rules = Rules(),
        days: [String: String] = [:]
    ) -> Placement {
        var placement = Placement()
        guard let span = span(of: photos) else { return placement }
        let candidates: [Chapter] = chapters.filter { (chapter: Chapter) -> Bool in
            let gap = timeBetween(span.start, span.end, chapter.start, chapter.end)
            let allowedGap = effectiveTimeGap(for: chapter, rules: rules)
            return !(allowedGap < gap)
        }
        guard candidates.contains(where: { (chapter: Chapter) -> Bool in !chapter.isTheOtherPersons }) else {
            placement.own = photos.map(\.id)
            return placement
        }
        // Each photo to the nearest candidate.
        var parts: [String: [PhotoStop]] = [:]
        for photo in photos {
            var best: (chapter: Chapter, gap: TimeInterval)?
            for chapter in candidates {
                let gap: TimeInterval = timeBetween(photo.date, photo.date, chapter.start, chapter.end)
                if let current = best, !isCloser(gap, chapter, than: current) { continue }
                best = (chapter, gap)
            }
            if let chapter = best?.chapter { parts[chapter.id, default: []].append(photo) }
        }
        var joined: Set<String> = []
        // The other person's chapter is theirs: its photos stay.
        for chapter in candidates where !chapter.isTheOtherPersons {
            guard let part = parts[chapter.id] else { continue }
            let overlaps = part.contains { isDuring($0.date, chapter) }
                || (Self.span(of: part).map { timeBetween($0.start, $0.end, chapter.start, chapter.end) == 0 } ?? false)
            guard placesAgree(part, with: chapter.places, overlaps: overlaps, rules: rules) else { continue }
            // A chapter without places (a camera's, imported first) has
            // nothing to check the photos' places against, and the trip next
            // to it is often another one: it takes them only when some were
            // taken during its days.
            if chapter.places.isEmpty, !part.contains(where: { (photo: PhotoStop) -> Bool in isDuring(photo.date, chapter) }) { continue }
            if !chapter.isTouched {
                placement.joins[chapter.id] = part.map(\.id)
                joined.formUnion(part.map(\.id))
                continue
            }
            // Days the person set say where the trip ends: only photos taken
            // on them are asked about.
            var asked: [PhotoStop] = part
            if let range = chapter.daysByHand {
                asked = part.filter { (photo: PhotoStop) -> Bool in
                    guard let day = days[photo.id] else { return false }
                    return range.contains(day)
                }
            }
            if !asked.isEmpty { placement.asks[chapter.id] = asked.map(\.id) }
        }
        placement.own = photos.map(\.id).filter { (id: String) -> Bool in !joined.contains(id) }
        return placement
    }

    /// Two places can be one trip: not too far apart, and not one near home
    /// and the other away (`ImportOrganizer.tripCoordinatesCanJoin`).
    public static func placesCanJoin(_ lhs: GeoPoint, _ rhs: GeoPoint, rules: Rules) -> Bool {
        if rules.maximumTripDistanceMeters < lhs.distance(to: rhs) { return false }
        if let home = rules.home {
            let awayRadius = rules.effectiveAwayRadiusMeters
            let lhsNearHome: Bool = !(awayRadius < lhs.distance(to: home))
            let rhsNearHome: Bool = !(awayRadius < rhs.distance(to: home))
            if lhsNearHome != rhsNearHome { return false }
        }
        return true
    }

    /// Time window allowed for joining into `chapter`: widened to `farTimeGap`
    /// when `home` is known and the chapter has stops far (> 1,500 km) from home.
    static func effectiveTimeGap(for chapter: Chapter, rules: Rules) -> TimeInterval {
        guard let home = rules.home,
              chapter.places.contains(where: { $0.distance(to: home) > 1_500_000 })
        else { return rules.maximumTimeGap }
        return max(rules.maximumTimeGap, rules.farTimeGap)
    }

    /// A chapter's places for `Chapter.places`: one per cell of about a
    /// kilometre, so a chapter of thousands of photos is checked against a
    /// few hundred points. A kilometre is nothing next to the distances
    /// that decide (`Rules.maximumTripDistanceMeters`).
    public static func thinned(_ places: [GeoPoint]) -> [GeoPoint] {
        var seen: Set<Cell> = []
        var kept: [GeoPoint] = []
        for place in places where seen.insert(Cell(place)).inserted {
            kept.append(place)
        }
        return kept
    }

    /// Every new photo with a place is near the chapter's nearest photo with
    /// a place. Without places on either side nothing says otherwise. When the
    /// batch overlaps the chapter in time and `home` is known, multi-city away
    /// imports (all stops on both sides strictly away from home) are also allowed
    /// to join without a single-city 300 km veto.
    static func placesAgree(_ photos: [PhotoStop], with places: [GeoPoint], overlaps: Bool = false, rules: Rules) -> Bool {
        guard !places.isEmpty else { return true }
        let locatedPhotos = photos.compactMap(\.coordinate)
        guard !locatedPhotos.isEmpty else { return true }
        if overlaps, let home = rules.home {
            let awayRadius = rules.effectiveAwayRadiusMeters
            let allChapterAway = places.allSatisfy { $0.distance(to: home) > awayRadius }
            let allPhotosAway = locatedPhotos.allSatisfy { $0.distance(to: home) > awayRadius }
            if allChapterAway && allPhotosAway {
                return true
            }
        }
        // Photos of one spot are looked at once.
        var checked: Set<Cell> = []
        for coordinate in locatedPhotos where checked.insert(Cell(coordinate)).inserted {
            var nearest: GeoPoint?
            var nearestDistance: Double = .infinity
            for place in places {
                let distance: Double = place.distance(to: coordinate)
                if distance < nearestDistance {
                    nearest = place
                    nearestDistance = distance
                }
            }
            guard let nearest, placesCanJoin(nearest, coordinate, rules: rules) else { return false }
        }
        return true
    }

    /// A cell of a hundredth of a degree, about a kilometre.
    private struct Cell: Hashable {
        let latitude: Int
        let longitude: Int

        init(_ point: GeoPoint) {
            latitude = Int((point.latitude * 100).rounded(.down))
            longitude = Int((point.longitude * 100).rounded(.down))
        }
    }

    /// The time between two spans; 0 when they overlap.
    public static func timeBetween(_ start: Date, _ end: Date, _ otherStart: Date, _ otherEnd: Date) -> TimeInterval {
        max(0, otherStart.timeIntervalSince(end), start.timeIntervalSince(otherEnd))
    }

    /// From the chapter's first moment to its last, both included.
    private static func isDuring(_ date: Date, _ chapter: Chapter) -> Bool {
        !(date < chapter.start) && !(chapter.end < date)
    }

    private static func span(of photos: [PhotoStop]) -> (start: Date, end: Date)? {
        guard var start = photos.first?.date else { return nil }
        var end: Date = start
        for photo in photos.dropFirst() {
            if photo.date < start { start = photo.date }
            if end < photo.date { end = photo.date }
        }
        return (start, end)
    }

    /// Nearer in time first; as near, this person's chapter before the other
    /// person's (inside both, theirs is often the same trip, shared); then
    /// the earlier chapter, then by id, so the answer never depends on the
    /// order chapters are read in.
    private static func isCloser(_ gap: TimeInterval, _ chapter: Chapter, than current: (chapter: Chapter, gap: TimeInterval)) -> Bool {
        if gap != current.gap { return gap < current.gap }
        if chapter.isTheOtherPersons != current.chapter.isTheOtherPersons { return !chapter.isTheOtherPersons }
        if chapter.start != current.chapter.start { return chapter.start < current.chapter.start }
        return chapter.id < current.chapter.id
    }
}
