import Foundation
import MomentsCore

/// A trip made while living somewhere else for a while, listed on the
/// long stay's card and between its days.
struct LongStayOuting: Identifiable, Sendable {
    let id: String
    let name: String
    let startDate: Date?
    let endDate: Date?
    /// Photos and videos together.
    let photoCount: Int
    /// The videos among them.
    var videoCount: Int = 0
    /// The days it has photos on.
    var photoDays: [Date] = []
    /// The cover photo id, for a small thumbnail beside the outing.
    var coverItemID: String? = nil
}

extension LongStayOuting {
    /// The outing's own chapter: its dates, its photos and videos, and the
    /// days they are on.
    init(trip: TimelineTrip) {
        self.init(
            id: trip.id,
            name: trip.name,
            startDate: trip.startDate ?? trip.orderedItems.compactMap(\.date).min(),
            endDate: trip.endDate,
            photoCount: trip.itemCount,
            videoCount: trip.videoCount,
            photoDays: trip.days.compactMap(\.date),
            coverItemID: trip.covers.first?.id ?? trip.orderedItems.first?.id
        )
    }

    /// Its days on the calendar, counted as its own card counts them.
    var days: ChapterDays? { days(calendar: .current) }

    func days(calendar: Calendar) -> ChapterDays? {
        ChapterDays(start: startDate, end: endDate, photoDays: photoDays, calendar: calendar)
    }

    /// Its photos and videos, counted apart.
    var media: MediaCounts { MediaCounts(all: photoCount, videos: videoCount) }
}

/// A long stay away from home (`TripSegmenter.Stay`) as a chapter of its
/// own: an exchange term or a work posting that ended with coming back.
/// It has no stored trip; it is found again whenever the photos change.
struct LongStayChapter: Identifiable, Sendable {
    /// `stay.` and the stay's key (`LongStayLayout.key(of:)`).
    let id: String
    /// The stay's own photos (those in no trip), built like a chapter.
    let trip: TimelineTrip
    /// The city most of its photos were taken in.
    let placeName: String
    /// The trips made from it, newest first.
    let outings: [LongStayOuting]
    /// The photos of those trips: a filter or search that finds one of them
    /// finds the stay too, since the trips show on its card only.
    let outingPhotoIDs: [String]
    let weeks: [LongStayLayout.Week]
    /// Photographed on most days with many photos a day: it may have been
    /// one long trip, so the card asks once.
    let looksLikeTravel: Bool
    let firstDate: Date
    let lastDate: Date

    static let idPrefix = "stay."

    static func isStay(_ id: String) -> Bool { id.hasPrefix(idPrefix) }

    /// "Berlin · 4 months": the place, and how long the stay lasted. Just
    /// "4 months" while the place has no name.
    static func name(place: String, first: Date, last: Date, calendar: Calendar) -> String {
        let months: Int = LongStayLayout.months(from: first, to: last, calendar: calendar)
        let length: String = String(localized: "\(months) months")
        let named: String = place.trimmingCharacters(in: .whitespacesAndNewlines)
        return named.isEmpty ? length : "\(named) · \(length)"
    }
}

/// The places visited again and again (`TripSegmenter.Result.frequentPlaces`)
/// as one chapter each: "Frequent place" or the name the person gave it,
/// with each visit (a trip of its own) listed in it.
struct FrequentPlaceChapter: Identifiable, Sendable {
    /// `often.` and the id of its oldest visit, so the card keeps its place
    /// while the visits' photos move a little.
    let id: String
    /// Every visit's photos, built like a chapter.
    let trip: TimelineTrip
    let centre: GeoPoint
    let placeName: String
    /// The visits, newest first.
    let visits: [LongStayOuting]
    /// How far the place is from home, in whole kilometres.
    let distanceKilometres: Int?
    /// Each visit's days: the place's page counts and numbers its days
    /// through these, as the card does.
    let visitDays: VisitDays
    /// The newest visit's start: where the chapter sits on the shelf.
    let latestDate: Date?

    /// The days of all visits together.
    var dayCount: Int { visitDays.count }

    static let idPrefix = "often."

    static func isFrequentPlace(_ id: String) -> Bool { id.hasPrefix(idPrefix) }
}

/// What the finder reads from this Mac's own photos.
struct PlaceChapterFinds: Sendable {
    var stays: [TripSegmenter.Stay] = []
    /// Per frequent place, the photo ids of its visits.
    var frequentPlaceIDs: [[String]] = []
    var home: GeoPoint?
    /// The photos that came from the other person's Mac, read in the same
    /// pass: they belong to no stay.
    var receivedIDs: Set<String> = []
}

/// Finds the long stays and frequent places in this Mac's own photos and
/// lays them out as chapters.
enum LongStayFinder {
    /// What was found lately, newest last, under the photos and places it
    /// was found with: answering the question on a card and taking it back
    /// finds nothing again.
    @MainActor private static var found: [(key: Int, finds: PlaceChapterFinds)] = []
    private static let foundKept = 3

    /// Moves when the photos change, or anything about the person's places
    /// that changes what is found: the places themselves, the days that
    /// make a stay daily life, and the answer about stays like trips.
    @MainActor
    static func key(revision: Int, book: KnownPlaceBook) -> Int {
        var hasher = Hasher()
        hasher.combine(revision)
        for place in book.coordinates {
            hasher.combine(place.latitude)
            hasher.combine(place.longitude)
        }
        hasher.combine(book.effectiveLivedThereDays)
        hasher.combine(book.longStaysThatLookLikeTravel?.rawValue)
        return hasher.finalize()
    }

    /// What was found for this key before, if anything.
    @MainActor
    static func cached(key: Int) -> PlaceChapterFinds? {
        found.last { (entry: (key: Int, finds: PlaceChapterFinds)) -> Bool in entry.key == key }?.finds
    }

    /// The long stays and frequent places in the photos taken on this Mac:
    /// the other person's photos tell about their days, not about where
    /// this person lived or went. Nil when the photos or places changed
    /// while they were read: a newer look follows.
    @MainActor
    static func find(store: LibraryStore, key: Int, book: KnownPlaceBook) async -> PlaceChapterFinds? {
        if let finds = cached(key: key) { return finds }
        var segmenter = TripSegmenter()
        book.apply(to: &segmenter)
        let finder: TripSegmenter = segmenter
        // From the photo replica when it can answer: the stops and the
        // search off the main thread, no photo model read. The snapshot may
        // be newer than the revision in `key` (never older); a newer key
        // follows and looks again, so what is kept under `key` is never stale
        // for long, and revisions only grow, so `key` never comes back.
        if let finds: PlaceChapterFinds = await PlacePhotoSource.read(from: store, { (photos: PlacePhotoSource.Photos) -> PlaceChapterFinds in
            Self.finds(stops: photos.ownStops, receivedIDs: photos.receivedIDs, finder: finder)
        }) {
            remember(finds, key: key)
            return finds
        }
        guard !Task.isCancelled else { return nil }
        // Taken before anything is read: the photos below belong to it.
        let revisionAtStart: Int = store.photoPlaceRevision
        let items: [MediaItem] = store.regularItems
        let received: String = SyncModelCoding.sharedSourceRaw
        func readIsCurrent() -> Bool {
            PagePrebuildSliceRule.readIsCurrent(
                startedAtPhotoPlaceRevision: revisionAtStart,
                photoPlaceRevision: store.photoPlaceRevision,
                startedAtVisibleGeneration: nil,
                visibleGeneration: nil,
                isCancelled: Task.isCancelled
            )
        }
        // Read in slices with a yield between them, so a large library never
        // means one long pass on the main actor. A photo is only touched while
        // the library it was read for still stands.
        var stops: [PhotoStop] = []
        var receivedIDs: Set<String> = []
        var start = 0
        while start < items.count {
            // The main thread's shared budget (MainThreadTurns): each slice,
            // the first too, waits once the current pass is used up.
            await MainThreadTurns.waitForBudget()
            guard readIsCurrent() else { return nil }
            let end: Int = min(items.count, start + PagePrebuildSliceRule.sliceSize)
            var own: [MediaItem] = []
            own.reserveCapacity(end - start)
            for item in items[start..<end] {
                if item.sourceRaw == received {
                    receivedIDs.insert(item.id)
                } else {
                    own.append(item)
                }
            }
            stops += ImportOrganizer.libraryStops(own)
            start = end
        }
        guard readIsCurrent() else { return nil }
        let ownStops: [PhotoStop] = stops
        let theirs: Set<String> = receivedIDs
        let finds: PlaceChapterFinds = await Task.detached(priority: .utility) { () -> PlaceChapterFinds in
            Self.finds(stops: ownStops, receivedIDs: theirs, finder: finder)
        }.value
        guard !Task.isCancelled else { return nil }
        remember(finds, key: key)
        return finds
    }

    /// The stays and frequent places in these stops. Any thread.
    private static func finds(stops: [PhotoStop], receivedIDs: Set<String>, finder: TripSegmenter) -> PlaceChapterFinds {
        var finds = PlaceChapterFinds(receivedIDs: receivedIDs)
        guard !stops.isEmpty else { return finds }
        let result: TripSegmenter.Result = finder.segment(stops)
        finds.stays = result.stays
        finds.frequentPlaceIDs = result.frequentPlaceIDs
        finds.home = result.home
        return finds
    }

    @MainActor
    private static func remember(_ finds: PlaceChapterFinds, key: Int) {
        found.removeAll { (entry: (key: Int, finds: PlaceChapterFinds)) -> Bool in entry.key == key }
        found.append((key: key, finds: finds))
        if found.count > foundKept { found.removeFirst(found.count - foundKept) }
    }

    /// The stays as chapters, from the shelf's document. A stay holds the
    /// photos taken on this Mac on its days that are still in no trip and
    /// were taken near it or without a place; the trips within its days with
    /// a photo from this Mac are its outings. A stay whose photos someone
    /// put in a trip of their own is left to that trip.
    nonisolated static func chapters(
        stays: [TripSegmenter.Stay],
        names: [String],
        document: TimelineDocument,
        receivedIDs: Set<String>,
        radiusMeters: Double,
        calendar: Calendar
    ) -> [LongStayChapter] {
        let unsorted: [TimelineItemSnapshot] = document.trips.first { (trip: TimelineTrip) -> Bool in trip.isUnsorted }?.orderedItems ?? []
        let trips: [TimelineTrip] = document.trips.filter { (trip: TimelineTrip) -> Bool in !trip.isUnsorted && trip.itemCount > 0 }
        var inTrips: Set<String> = []
        for trip in trips {
            for item in trip.orderedItems { inTrips.insert(item.id) }
        }
        // Only the trips this person was on: one made of the other person's
        // photos alone tells about their days.
        let ownTrips: [TimelineTrip] = trips.filter { (trip: TimelineTrip) -> Bool in
            trip.orderedItems.contains { (item: TimelineItemSnapshot) -> Bool in !receivedIDs.contains(item.id) }
        }
        let builder = TimelineBuilder(calendar: calendar)
        var chapters: [LongStayChapter] = []
        for (index, stay) in stays.enumerated() where LongStayLayout.isShown(stay, tripPhotoIDs: inTrips) {
            let start: Date = calendar.startOfDay(for: stay.firstDate)
            guard let end: Date = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: stay.lastDate)) else { continue }
            let members: [TimelineItemSnapshot] = unsorted.filter { (item: TimelineItemSnapshot) -> Bool in
                guard !receivedIDs.contains(item.id), let date = item.date, !(date < start), date < end else { return false }
                guard let coordinate = item.coordinate else { return true }
                return coordinate.distance(to: stay.centre) <= radiusMeters
            }
            guard !members.isEmpty else { continue }
            let id: String = LongStayChapter.idPrefix + LongStayLayout.key(of: stay)
            let place: String = index < names.count ? names[index] : ""
            let name: String = LongStayChapter.name(place: place, first: stay.firstDate, last: stay.lastDate, calendar: calendar)
            let source = TimelineSourceTrip(
                id: id,
                name: name,
                itemIDs: members.map(\.id),
                startDate: stay.firstDate,
                endDate: stay.lastDate
            )
            guard let built = builder.build(items: members, trips: [source]).trips.first(where: { (trip: TimelineTrip) -> Bool in trip.id == id }) else { continue }
            let spans: [(id: String, start: Date, end: Date)] = ownTrips.compactMap { (trip: TimelineTrip) -> (id: String, start: Date, end: Date)? in
                guard let first = trip.startDate ?? trip.orderedItems.compactMap(\.date).min() else { return nil }
                return (id: trip.id, start: first, end: max(first, trip.endDate ?? first))
            }
            let outingIDs: [String] = LongStayLayout.outings(from: stay.firstDate, to: stay.lastDate, among: spans, calendar: calendar)
            let byID: [String: TimelineTrip] = Dictionary(ownTrips.map { (trip: TimelineTrip) -> (String, TimelineTrip) in (trip.id, trip) }, uniquingKeysWith: { (first: TimelineTrip, _: TimelineTrip) -> TimelineTrip in first })
            let outings: [LongStayOuting] = outingIDs.compactMap { (outingID: String) -> LongStayOuting? in
                guard let trip = byID[outingID] else { return nil }
                return LongStayOuting(trip: trip)
            }
            .sorted { (left: LongStayOuting, right: LongStayOuting) -> Bool in
                (left.startDate ?? .distantPast) > (right.startDate ?? .distantPast)
            }
            let outingPhotoIDs: [String] = outings.flatMap { (outing: LongStayOuting) -> [String] in
                byID[outing.id]?.orderedItems.map(\.id) ?? []
            }
            let outingSpans: [(start: Date, end: Date)] = outings.compactMap { (outing: LongStayOuting) -> (start: Date, end: Date)? in
                guard let first = outing.startDate else { return nil }
                return (start: first, end: max(first, outing.endDate ?? first))
            }
            let weeks: [LongStayLayout.Week] = LongStayLayout.weeks(
                photoDates: members.compactMap(\.date),
                outings: outingSpans,
                from: stay.firstDate,
                to: stay.lastDate,
                calendar: calendar
            )
            chapters.append(LongStayChapter(
                id: id,
                trip: built,
                placeName: place,
                outings: outings,
                outingPhotoIDs: outingPhotoIDs,
                weeks: weeks,
                looksLikeTravel: stay.looksLikeTravel,
                firstDate: stay.firstDate,
                lastDate: stay.lastDate
            ))
        }
        return chapters
    }

    /// The frequent places as chapters, from the shelf's document. A visit
    /// is a trip at least half of whose photos are the place's; trips listed
    /// under a long stay, and visits the person made a chapter of their own,
    /// stay out. A place left with fewer than two visits is no chapter.
    nonisolated static func frequentChapters(
        groups: [[String]],
        names: [String],
        home: GeoPoint?,
        document: TimelineDocument,
        leftOut: Set<String>,
        calendar: Calendar
    ) -> [FrequentPlaceChapter] {
        let trips: [TimelineTrip] = document.trips.filter { (trip: TimelineTrip) -> Bool in
            !trip.isUnsorted && trip.itemCount > 0 && !leftOut.contains(trip.id)
        }
        let builder = TimelineBuilder(calendar: calendar)
        var claimed: Set<String> = []
        var chapters: [FrequentPlaceChapter] = []
        for (index, group) in groups.enumerated() {
            let ids: Set<String> = Set(group)
            let visits: [TimelineTrip] = trips.filter { (trip: TimelineTrip) -> Bool in
                guard !claimed.contains(trip.id) else { return false }
                let inside: Int = trip.orderedItems.filter { (item: TimelineItemSnapshot) -> Bool in ids.contains(item.id) }.count
                return 2 * inside >= trip.itemCount
            }
            guard visits.count >= 2 else { continue }
            claimed.formUnion(visits.map(\.id))
            let members: [TimelineItemSnapshot] = visits.flatMap(\.orderedItems)
            let located: [GeoPoint] = members.filter { (item: TimelineItemSnapshot) -> Bool in ids.contains(item.id) }.compactMap(\.coordinate)
            guard let centre: GeoPoint = Self.middle(of: located) else { continue }
            let starts: [Date] = visits.compactMap { (trip: TimelineTrip) -> Date? in trip.startDate ?? trip.orderedItems.compactMap(\.date).min() }
            let oldest: TimelineTrip? = visits.min { (left: TimelineTrip, right: TimelineTrip) -> Bool in
                let leftStart: Date = left.startDate ?? left.orderedItems.compactMap(\.date).min() ?? .distantFuture
                let rightStart: Date = right.startDate ?? right.orderedItems.compactMap(\.date).min() ?? .distantFuture
                return leftStart == rightStart ? left.id < right.id : leftStart < rightStart
            }
            let id: String = FrequentPlaceChapter.idPrefix + (oldest?.id ?? "\(index)")
            let place: String = index < names.count ? names[index] : ""
            let ends: [Date] = visits.compactMap(\.endDate)
            let source = TimelineSourceTrip(
                id: id,
                name: place,
                itemIDs: members.map(\.id),
                startDate: starts.min(),
                endDate: ends.max()
            )
            guard let built = builder.build(items: members, trips: [source]).trips.first(where: { (trip: TimelineTrip) -> Bool in trip.id == id }) else { continue }
            let rows: [LongStayOuting] = visits.map { (trip: TimelineTrip) -> LongStayOuting in
                LongStayOuting(trip: trip)
            }
            .sorted { (left: LongStayOuting, right: LongStayOuting) -> Bool in
                (left.startDate ?? .distantPast) > (right.startDate ?? .distantPast)
            }
            // Each visit's days as its own line under the card counts them.
            let days = VisitDays(rows.compactMap { (visit: LongStayOuting) -> ChapterDays? in visit.days(calendar: calendar) })
            chapters.append(FrequentPlaceChapter(
                id: id,
                trip: built,
                centre: centre,
                placeName: place,
                visits: rows,
                distanceKilometres: home.map { (point: GeoPoint) -> Int in Int((point.distance(to: centre) / 1_000).rounded()) },
                visitDays: days,
                latestDate: starts.max()
            ))
        }
        return chapters
    }

    /// The middle of the points, by the middle latitude and longitude.
    nonisolated static func middle(of points: [GeoPoint]) -> GeoPoint? {
        guard !points.isEmpty else { return nil }
        let latitudes: [Double] = points.map(\.latitude).sorted()
        let longitudes: [Double] = points.map(\.longitude).sorted()
        return GeoPoint(latitude: latitudes[latitudes.count / 2], longitude: longitudes[longitudes.count / 2])
    }
}

extension LongStayFinder {
    /// "It was one trip": each stay becomes a trip over its days, with the
    /// trips made from it merged in. A trip shared with the other person
    /// stays as it is. Every change goes into `session`, so one Undo takes
    /// it all back.
    @MainActor
    static func makeTrips(
        of stays: [LongStayChapter],
        tripsByID: [String: Trip],
        sharing: TripRegrouping.Sharing,
        session: TripEdits.Session,
        locked: Set<String> = TripAssignmentLocks.lockedIDs()
    ) {
        for stay in stays {
            let created: (trip: Trip, outcome: TripEdits.DatesOutcome) = TripEdits.create(
                named: "",
                start: stay.firstDate,
                end: stay.lastDate,
                session: session,
                locked: locked
            )
            for outing in stay.outings {
                guard let other = tripsByID[outing.id], !TripRegrouping.isShared(other, sharing: sharing),
                      !sharing.friendsTripIDs.contains(other.id) else { continue }
                TripEdits.merge(other, into: created.trip, session: session)
            }
        }
    }
}
