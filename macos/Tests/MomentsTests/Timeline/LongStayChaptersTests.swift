import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// A long stay as a chapter: which photos it holds, which trips hang under
/// it, and when it gives way to a trip someone made. Synthetic places and
/// dates only.
final class LongStayChaptersTests: XCTestCase {
    private let stayPlace = GeoPoint(latitude: 48.86, longitude: 2.35)
    private let homePlace = GeoPoint(latitude: 52.52, longitude: 13.40)
    private let outingPlace = GeoPoint(latitude: 50.08, longitude: 14.44)
    /// 2026-09-01 10:00 UTC.
    private let base = Date(timeIntervalSince1970: 1_788_256_800)

    func testAStayHoldsItsOwnPhotosAndListsTheTripsMadeFromIt() throws {
        var unsorted: [TimelineItemSnapshot] = (0..<20).map { (index: Int) -> TimelineItemSnapshot in
            snapshot("stay-\(index)", day: index * 3, at: stayPlace)
        }
        // On the stay's days: a photo without a place taken here, and three
        // that arrived from the other person's Mac: one without a place, one
        // at home, and one right where the stay is.
        unsorted.append(snapshot("plain", day: 10, at: nil))
        unsorted.append(snapshot("theirs-plain", day: 11, at: nil))
        unsorted.append(snapshot("theirs-home", day: 12, at: homePlace))
        unsorted.append(snapshot("theirs-there", day: 13, at: stayPlace))
        // Home, after the stay.
        unsorted.append(snapshot("home-after", day: 70, at: homePlace))
        let outing: [TimelineItemSnapshot] = [
            snapshot("outing-1", day: 20, at: outingPlace, tripID: "outing"),
            snapshot("outing-2", day: 21, at: outingPlace, tripID: "outing")
        ]
        let later: [TimelineItemSnapshot] = [snapshot("later-1", day: 90, at: outingPlace, tripID: "later")]
        // A trip of the other person's alone, during the stay.
        let theirs: [TimelineItemSnapshot] = [snapshot("theirs-trip-1", day: 30, at: outingPlace, tripID: "theirs")]
        let document: TimelineDocument = TimelineBuilder(calendar: calendar).build(
            items: unsorted + outing + later + theirs,
            trips: [
                TimelineSourceTrip(id: "outing", name: "Outing", itemIDs: ["outing-1", "outing-2"], startDate: date(day: 20), endDate: date(day: 21)),
                TimelineSourceTrip(id: "later", name: "Later", itemIDs: ["later-1"], startDate: date(day: 90), endDate: date(day: 90)),
                TimelineSourceTrip(id: "theirs", name: "Theirs", itemIDs: ["theirs-trip-1"], startDate: date(day: 30), endDate: date(day: 30))
            ]
        )
        let stay = TripSegmenter.Stay(
            centre: stayPlace,
            photoIDs: (0..<20).map { (index: Int) -> String in "stay-\(index)" },
            firstDate: date(day: 0),
            lastDate: date(day: 57),
            looksLikeTravel: false
        )

        let chapters: [LongStayChapter] = LongStayFinder.chapters(
            stays: [stay],
            names: ["Paris"],
            document: document,
            receivedIDs: ["theirs-plain", "theirs-home", "theirs-there", "theirs-trip-1"],
            radiusMeters: 50_000,
            calendar: calendar
        )

        XCTAssertEqual(chapters.count, 1)
        let chapter: LongStayChapter = try XCTUnwrap(chapters.first)
        XCTAssertTrue(LongStayChapter.isStay(chapter.id))
        XCTAssertEqual(chapter.trip.id, chapter.id)
        XCTAssertTrue(chapter.trip.name.hasPrefix("Paris · "), chapter.trip.name)
        let expected: Set<String> = Set((0..<20).map { (index: Int) -> String in "stay-\(index)" } + ["plain"])
        XCTAssertEqual(Set(chapter.trip.orderedItems.map(\.id)), expected)
        XCTAssertEqual(chapter.outings.map(\.id), ["outing"])
        XCTAssertEqual(chapter.outings.first?.photoCount, 2)
        XCTAssertEqual(chapter.outings.first?.coverItemID, "outing-1")
        XCTAssertEqual(chapter.outingPhotoIDs, ["outing-1", "outing-2"])
        XCTAssertEqual(chapter.weeks.count, 9)
        XCTAssertTrue(chapter.weeks[2].hasOuting)
        XCTAssertFalse(chapter.looksLikeTravel)
    }

    func testAStayWhosePhotosAreInATripGivesWayToTheTrip() {
        let photos: [TimelineItemSnapshot] = (0..<10).map { (index: Int) -> TimelineItemSnapshot in
            snapshot("stay-\(index)", day: index * 4, at: stayPlace, tripID: index < 6 ? "made" : nil)
        }
        let document: TimelineDocument = TimelineBuilder(calendar: calendar).build(
            items: photos,
            trips: [TimelineSourceTrip(id: "made", name: "Made by hand", itemIDs: (0..<6).map { (index: Int) -> String in "stay-\(index)" })]
        )
        let stay = TripSegmenter.Stay(
            centre: stayPlace,
            photoIDs: photos.map(\.id),
            firstDate: date(day: 0),
            lastDate: date(day: 36),
            looksLikeTravel: true
        )

        let chapters: [LongStayChapter] = LongStayFinder.chapters(
            stays: [stay],
            names: ["Paris"],
            document: document,
            receivedIDs: [],
            radiusMeters: 50_000,
            calendar: calendar
        )

        XCTAssertTrue(chapters.isEmpty)
    }

    func testAFrequentPlaceGathersItsVisitsAndLeavesOutOwnChapters() {
        let town = GeoPoint(latitude: 49.0, longitude: 8.4)
        var items: [TimelineItemSnapshot] = []
        var trips: [TimelineSourceTrip] = []
        var group: [String] = []
        for (index, day) in [10, 80, 150, 220].enumerated() {
            let ids: [String] = ["visit-\(index)-a", "visit-\(index)-b"]
            items.append(snapshot(ids[0], day: day, at: town, tripID: "visit-\(index)"))
            items.append(snapshot(ids[1], day: day + 1, at: town, tripID: "visit-\(index)"))
            trips.append(TimelineSourceTrip(id: "visit-\(index)", name: "Visit \(index)", itemIDs: ids, startDate: date(day: day), endDate: date(day: day + 1)))
            group += ids
        }
        items.append(snapshot("elsewhere-a", day: 300, at: outingPlace, tripID: "elsewhere"))
        trips.append(TimelineSourceTrip(id: "elsewhere", name: "Elsewhere", itemIDs: ["elsewhere-a"]))
        let document: TimelineDocument = TimelineBuilder(calendar: calendar).build(items: items, trips: trips)

        let places: [FrequentPlaceChapter] = LongStayFinder.frequentChapters(
            groups: [group],
            names: ["Town"],
            home: homePlace,
            document: document,
            leftOut: ["visit-1"],
            calendar: calendar
        )

        XCTAssertEqual(places.count, 1)
        XCTAssertTrue(places.allSatisfy { (place: FrequentPlaceChapter) -> Bool in FrequentPlaceChapter.isFrequentPlace(place.id) })
        // Named after its oldest visit, so it keeps its place on the shelf.
        XCTAssertEqual(places.first?.id, "often.visit-0")
        XCTAssertEqual(places.first?.visits.map(\.id), ["visit-3", "visit-2", "visit-0"])
        XCTAssertEqual(places.first?.trip.itemCount, 6)
        XCTAssertEqual(places.first?.dayCount, 6)
        XCTAssertEqual(places.first?.latestDate, date(day: 220))
        XCTAssertNotNil(places.first?.distanceKilometres)

        // One visit left is no frequent place.
        let fewer: [FrequentPlaceChapter] = LongStayFinder.frequentChapters(
            groups: [group],
            names: ["Town"],
            home: nil,
            document: document,
            leftOut: ["visit-0", "visit-1", "visit-2"],
            calendar: calendar
        )
        XCTAssertTrue(fewer.isEmpty)
    }

    /// A frequent place's page and its memory book count and number its
    /// visits' days only, as its card counts them: never the months between
    /// the visits.
    func testAFrequentPlacesPageCountsItsVisitsDaysAsItsCardDoes() throws {
        let town = GeoPoint(latitude: 49.0, longitude: 8.4)
        var items: [TimelineItemSnapshot] = []
        var trips: [TimelineSourceTrip] = []
        var group: [String] = []
        // Visits of two, three and one days, months apart.
        for (index, days) in [[10, 11], [150, 151, 152], [220]].enumerated() {
            let ids: [String] = days.map { (day: Int) -> String in "visit-\(index)-\(day)" }
            for (id, day) in zip(ids, days) {
                items.append(snapshot(id, day: day, at: town, tripID: "visit-\(index)"))
            }
            trips.append(TimelineSourceTrip(id: "visit-\(index)", name: "Visit \(index)", itemIDs: ids))
            group += ids
        }
        let document: TimelineDocument = TimelineBuilder(calendar: calendar).build(items: items, trips: trips)
        let places: [FrequentPlaceChapter] = LongStayFinder.frequentChapters(
            groups: [group],
            names: ["Town"],
            home: homePlace,
            document: document,
            leftOut: [],
            calendar: calendar
        )
        let place: FrequentPlaceChapter = try XCTUnwrap(places.first)

        XCTAssertEqual(place.dayCount, 2 + 3 + 1)
        XCTAssertEqual(TripText.days(place.trip, calendar: calendar)?.count, 211, "first visit to last on the calendar")
        // The page's line, as the card's.
        XCTAssertEqual(TripText.summary(place.trip, visits: place.visitDays).days, place.dayCount)
        XCTAssertTrue(TripText.summaryLine(place.trip, visits: place.visitDays).hasPrefix(TripText.words(.days(place.dayCount))))
        // And the title bar's line once the cover has scrolled away.
        let titleLine: String? = TripWindowTitle.compactLine(place.trip, visits: place.visitDays, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(titleLine?.hasSuffix(" · " + TripText.words(.days(place.dayCount))), true, titleLine ?? "no title line")
        // Its days numbered on through the visits, the last one being its count.
        let numbers: [String: Int] = TripText.dayNumbers(place.trip, visits: place.visitDays, calendar: calendar)
        let dated: [TimelineDay] = place.trip.days
            .filter { (day: TimelineDay) -> Bool in day.date != nil }
            .sorted { (left: TimelineDay, right: TimelineDay) -> Bool in (left.date ?? .distantPast) < (right.date ?? .distantPast) }
        XCTAssertEqual(dated.map { (day: TimelineDay) -> Int? in numbers[day.id] }, [1, 2, 3, 4, 5, 6])

        // Its memory book numbers them the same way.
        let book = MemoryBookDocument(
            title: "Town",
            startDate: place.trip.startDate,
            endDate: place.trip.endDate,
            days: dated.map { (day: TimelineDay) -> MemoryBookDay in
                MemoryBookDay(id: day.id, date: day.date, photos: [MemoryBookPhoto(id: "photo-\(day.id)")])
            },
            visits: place.visitDays.visits
        )
        let prepared: MemoryBookDocument = MemoryBookPlan.prepared(book, options: MemoryBookOptions(photos: .all), calendar: calendar)
        XCTAssertEqual(prepared.days.compactMap(\.number), [1, 2, 3, 4, 5, 6])
    }

    /// A filter or search that finds a photo of a trip listed on a long
    /// stay's card finds the stay.
    func testAFilterFindsAStayByTheTripsOnItsCard() throws {
        let document: TimelineDocument = TimelineBuilder(calendar: calendar).build(
            items: [snapshot("stay-1", day: 0, at: stayPlace, tripID: "stay.x")],
            trips: [TimelineSourceTrip(id: "stay.x", name: "Stay", itemIDs: ["stay-1"])]
        )
        let stay: TimelineTrip = try XCTUnwrap(document.trips.first { (trip: TimelineTrip) -> Bool in trip.id == "stay.x" })
        let extra: [String: [String]] = ["stay.x": ["outing-1"]]

        XCTAssertEqual(ChapterShelfFilter.chapters([stay], passing: ["outing-1"], alsoHolding: extra).map(\.id), ["stay.x"])
        XCTAssertEqual(ChapterShelfFilter.chapters([stay], passing: ["stay-1"], alsoHolding: extra).map(\.id), ["stay.x"])
        XCTAssertTrue(ChapterShelfFilter.chapters([stay], passing: ["elsewhere"], alsoHolding: extra).isEmpty)
        XCTAssertTrue(ChapterShelfFilter.chapters([stay], passing: ["outing-1"]).isEmpty)
    }

    /// Without a place name the stay is called by its length alone.
    func testAStayWithoutAPlaceNameIsCalledByItsLength() {
        let name: String = LongStayChapter.name(place: " ", first: date(day: 0), last: date(day: 60), calendar: calendar)

        XCTAssertFalse(name.contains("·"), name)
        XCTAssertFalse(name.hasPrefix(" "), name)
    }

    // MARK: Helpers

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func date(day: Int) -> Date {
        base.addingTimeInterval(Double(day) * 86_400)
    }

    private func snapshot(_ id: String, day: Int, at place: GeoPoint?, tripID: String? = nil) -> TimelineItemSnapshot {
        TimelineItemSnapshot(
            id: id,
            date: date(day: day),
            latitude: place?.latitude,
            longitude: place?.longitude,
            tripID: tripID
        )
    }
}
