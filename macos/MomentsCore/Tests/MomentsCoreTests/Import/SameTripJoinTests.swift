import XCTest
@testable import MomentsCore

/// Review item 16: where the photos of a trip imported a second time go.
final class SameTripJoinTests: XCTestCase {
    private let kyoto = GeoPoint(latitude: 35.01, longitude: 135.77)
    private let osaka = GeoPoint(latitude: 34.69, longitude: 135.50)
    private let sapporo = GeoPoint(latitude: 43.06, longitude: 141.35)
    private let tokyo = GeoPoint(latitude: 35.68, longitude: 139.69)
    private let day0 = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 00:00 UTC

    private func at(_ day: Double, _ hour: Double = 12) -> Date {
        day0.addingTimeInterval(day * 86_400 + hour * 3_600)
    }

    /// Photos on `days`, three a day, at `place` (nil: a camera without GPS).
    private func photos(_ prefix: String, days: [Double], at place: GeoPoint?) -> [PhotoStop] {
        days.flatMap { (day: Double) -> [PhotoStop] in
            [9.0, 13.0, 18.0].map { (hour: Double) -> PhotoStop in
                PhotoStop(id: "\(prefix)-\(Int(day))-\(Int(hour))", date: at(day, hour), coordinate: place)
            }
        }
    }

    private func ids(_ stops: [PhotoStop]) -> [String] { stops.map(\.id) }

    private func chapter(
        _ id: String,
        days: ClosedRange<Double>,
        at place: GeoPoint?,
        touched: Bool = false,
        daysByHand: ClosedRange<String>? = nil,
        theOtherPersons: Bool = false
    ) -> SameTripJoin.Chapter {
        SameTripJoin.Chapter(
            id: id,
            start: at(days.lowerBound, 9),
            end: at(days.upperBound, 18),
            places: place.map { (place: GeoPoint) -> [GeoPoint] in [place] } ?? [],
            isTouched: touched,
            daysByHand: daysByHand,
            isTheOtherPersons: theOtherPersons
        )
    }

    /// Each photo's own day, as the app reads it: here the UTC day of
    /// `day0`, so 2026-01-0N for day N - 1.
    private func days(_ stops: [PhotoStop]) -> [String: String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var days: [String: String] = [:]
        for stop in stops {
            let parts: DateComponents = calendar.dateComponents([.year, .month, .day], from: stop.date)
            days[stop.id] = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        }
        return days
    }

    private func joins(_ id: String, _ stops: [PhotoStop]) -> SameTripJoin.Placement {
        SameTripJoin.Placement(joins: [id: ids(stops)])
    }

    private func own(_ stops: [PhotoStop]) -> SameTripJoin.Placement {
        SameTripJoin.Placement(own: ids(stops))
    }

    func testACameraFolderOfTheSameDaysJoinsTheChapterNobodyTouched() {
        let camera: [PhotoStop] = photos("cam", days: [2, 3, 4], at: nil)
        let kyotoTrip = chapter("kyoto", days: 1...5, at: kyoto)
        XCTAssertEqual(SameTripJoin.placement(for: camera, among: [kyotoTrip]), joins("kyoto", camera))
    }

    func testDaysNextToTheChapterStillJoinButNotDaysApart() {
        let kyotoTrip = chapter("kyoto", days: 1...5, at: kyoto)
        // The next morning: within a day and a half of the chapter's end.
        let nextMorning: [PhotoStop] = [PhotoStop(id: "a", date: at(6, 8))]
        XCTAssertEqual(SameTripJoin.placement(for: nextMorning, among: [kyotoTrip]), joins("kyoto", nextMorning))
        let daysLater: [PhotoStop] = photos("later", days: [9, 10], at: nil)
        XCTAssertEqual(SameTripJoin.placement(for: daysLater, among: [kyotoTrip]), own(daysLater))
    }

    func testAChapterThatGoesOnPastTheOldOneJoinsWhole() {
        // The phone stopped after day 3; the camera's chapter goes on to day
        // 9 without a quiet stretch: one trip.
        let kyotoTrip = chapter("kyoto", days: 1...3, at: kyoto)
        let camera: [PhotoStop] = photos("cam", days: [2, 3, 4, 5, 6, 7, 8, 9], at: nil)
        XCTAssertEqual(SameTripJoin.placement(for: camera, among: [kyotoTrip]), joins("kyoto", camera))
    }

    func testAPhotoFarFromTheChaptersPlacesIsAnotherTrip() {
        let kyotoTrip = chapter("kyoto", days: 1...5, at: kyoto)
        // Osaka is near Kyoto: one trip. Sapporo, the same days, is not.
        let osakaDay: [PhotoStop] = photos("o", days: [3], at: osaka)
        XCTAssertEqual(SameTripJoin.placement(for: osakaDay, among: [kyotoTrip]), joins("kyoto", osakaDay))
        let sapporoDay: [PhotoStop] = photos("s", days: [3], at: sapporo)
        XCTAssertEqual(SameTripJoin.placement(for: sapporoDay, among: [kyotoTrip]), own(sapporoDay))
        // One photo with a place far away is enough to say so.
        let mixed: [PhotoStop] = photos("m", days: [3], at: nil) + [PhotoStop(id: "far", date: at(3, 20), coordinate: sapporo)]
        XCTAssertEqual(SameTripJoin.placement(for: mixed, among: [kyotoTrip]), own(mixed))
    }

    func testAChapterWithoutPlacesIsJudgedByItsDays() {
        let cameraTrip = chapter("camera", days: 1...5, at: nil)
        let located: [PhotoStop] = photos("p", days: [2], at: kyoto)
        XCTAssertEqual(SameTripJoin.placement(for: located, among: [cameraTrip]), joins("camera", located))
    }

    func testAChapterWithoutPlacesTakesPhotosOnlyFromItsDays() {
        // The camera's chapter came first, without places: the phone's trip
        // that starts the morning after it ends is another trip.
        let camera = chapter("camera", days: 1...3, at: nil)
        let nextTrip: [PhotoStop] = photos("p", days: [4, 5], at: osaka)
        XCTAssertEqual(SameTripJoin.placement(for: nextTrip, among: [camera]), own(nextTrip))
        // The same trip, the phone going on a day longer: some were taken
        // during its days, so all of them join.
        let sameTrip: [PhotoStop] = photos("p", days: [2, 3, 4], at: kyoto)
        XCTAssertEqual(SameTripJoin.placement(for: sameTrip, among: [camera]), joins("camera", sameTrip))
        // A touched chapter without places is not asked about the next trip.
        let named = chapter("named", days: 1...3, at: nil, touched: true)
        XCTAssertEqual(SameTripJoin.placement(for: nextTrip, among: [named]), own(nextTrip))
    }

    func testNearHomeAndAwayAreNotOneTrip() {
        // Tokyo is home. Two places 64 km apart, one 265 km from home and
        // one 329 km: one trip by distance, but one is near home and the
        // other away, so not when home is known.
        let nearHome = GeoPoint(latitude: 35.68, longitude: 136.79)
        let away = GeoPoint(latitude: 35.68, longitude: 136.09)
        let edge = chapter("edge", days: 1...3, at: nearHome)
        let shot: [PhotoStop] = photos("a", days: [2], at: away)
        XCTAssertEqual(SameTripJoin.placement(for: shot, among: [edge]), joins("edge", shot))
        XCTAssertEqual(SameTripJoin.placement(for: shot, among: [edge], rules: SameTripJoin.Rules(home: tokyo)), own(shot))
    }

    func testAChapterTheImportMadeAcrossTwoTripsIsSharedOut() {
        // Without GPS the camera's import split nothing between two trips
        // three days apart; the phone's chapters say where each photo goes.
        let first = chapter("first", days: 1...3, at: kyoto)
        let second = chapter("second", days: 7...9, at: tokyo)
        let early: [PhotoStop] = photos("cam", days: [1, 2, 3, 4], at: nil)
        let late: [PhotoStop] = photos("cam", days: [6, 7, 8], at: nil)
        let placement = SameTripJoin.placement(for: early + late, among: [second, first])
        XCTAssertEqual(placement, SameTripJoin.Placement(joins: ["first": ids(early), "second": ids(late)]))
    }

    func testTheNearestChapterInTimeWins() {
        let first = chapter("first", days: 1...3, at: kyoto)
        let second = chapter("second", days: 5...7, at: kyoto)
        // Day 4 evening is nearer the second chapter's morning.
        let evening: [PhotoStop] = [PhotoStop(id: "e", date: at(4, 23))]
        XCTAssertEqual(SameTripJoin.placement(for: evening, among: [first, second]), joins("second", evening))
        XCTAssertEqual(SameTripJoin.placement(for: evening, among: [second, first]), joins("second", evening), "the order chapters are read in does not matter")
        // Inside both: the earlier chapter.
        let overlapping = chapter("overlapping", days: 2...6, at: kyoto)
        let inside: [PhotoStop] = photos("x", days: [2], at: nil)
        XCTAssertEqual(SameTripJoin.placement(for: inside, among: [overlapping, first]), joins("first", inside))
    }

    func testATouchedChapterIsAskedAboutAllThePhotos() {
        let named = chapter("named", days: 1...5, at: kyoto, touched: true)
        let camera: [PhotoStop] = photos("cam", days: [0, 2, 3], at: nil)
        // Dates nobody set: the day before belongs too. Until the person
        // says, the photos make their own chapter.
        XCTAssertEqual(
            SameTripJoin.placement(for: camera, among: [named]),
            SameTripJoin.Placement(asks: ["named": ids(camera)], own: ids(camera))
        )
    }

    func testAChapterWithDatesByHandIsAskedOnlyAboutPhotosTakenOnThoseDays() {
        // The person set days 1-3: 2026-01-02 to 2026-01-04.
        let dated = chapter("dated", days: 1...3, at: kyoto, touched: true, daysByHand: "2026-01-02"..."2026-01-04")
        let camera: [PhotoStop] = photos("cam", days: [0, 2, 3, 4], at: nil)
        let inside: [String] = ids(photos("cam", days: [2, 3], at: nil))
        XCTAssertEqual(
            SameTripJoin.placement(for: camera, among: [dated], days: days(camera)),
            SameTripJoin.Placement(asks: ["dated": inside], own: ids(camera))
        )
        // None inside: nothing to ask, the photos keep their own chapter.
        let after: [PhotoStop] = photos("after", days: [4], at: nil)
        XCTAssertEqual(SameTripJoin.placement(for: after, among: [dated], days: days(after)), own(after))
    }

    func testAPhotosOwnDayDecidesNotTheMacsClock() {
        // Taken at 23:00 UTC on the last day the person set: on the Mac,
        // in a later time zone, that is the next morning, but its own day
        // is inside, as the Chapters page shows it.
        let dated = chapter("dated", days: 1...3, at: kyoto, touched: true, daysByHand: "2026-01-02"..."2026-01-04")
        let late = PhotoStop(id: "late", date: at(3, 23), coordinate: nil)
        XCTAssertEqual(
            SameTripJoin.placement(for: [late], among: [dated], days: ["late": "2026-01-04"]),
            SameTripJoin.Placement(asks: ["dated": ["late"]], own: ["late"])
        )
        // A photo whose day is not known is not asked about.
        XCTAssertEqual(SameTripJoin.placement(for: [late], among: [dated]), own([late]))
    }

    func testAJoinAndAQuestionFromOneImport() {
        let untouched = chapter("untouched", days: 1...3, at: nil)
        let named = chapter("named", days: 7...9, at: nil, touched: true)
        let early: [PhotoStop] = photos("cam", days: [2, 3], at: nil)
        let late: [PhotoStop] = photos("cam", days: [7, 8], at: nil)
        XCTAssertEqual(
            SameTripJoin.placement(for: early + late, among: [untouched, named]),
            SameTripJoin.Placement(joins: ["untouched": ids(early)], asks: ["named": ids(late)], own: ids(late))
        )
    }

    func testTheOtherPersonsChapterIsNeverJoinedNorAskedAbout() {
        let theirs = chapter("theirs", days: 1...5, at: kyoto, theOtherPersons: true)
        let camera: [PhotoStop] = photos("cam", days: [2], at: nil)
        XCTAssertEqual(SameTripJoin.placement(for: camera, among: [theirs]), own(camera))
        let mine = chapter("mine", days: 2...8, at: nil)
        XCTAssertEqual(SameTripJoin.placement(for: camera, among: [theirs, mine]), joins("mine", camera))
    }

    func testPhotosTakenDuringTheOtherPersonsTripStayOutOfMyChapterNextToIt() {
        // Their trip, days 10–14; mine starts the next morning.
        let theirs = chapter("theirs", days: 10...14, at: kyoto, theOtherPersons: true)
        let mine = chapter("mine", days: 15...16, at: kyoto)
        let during: [PhotoStop] = photos("cam", days: [13, 14], at: nil)
        XCTAssertEqual(SameTripJoin.placement(for: during, among: [theirs, mine]), own(during))
        XCTAssertEqual(SameTripJoin.placement(for: during, among: [mine, theirs]), own(during), "the order chapters are read in does not matter")
        // The photos of my days still join mine.
        let after: [PhotoStop] = photos("cam", days: [15, 16], at: nil)
        XCTAssertEqual(
            SameTripJoin.placement(for: during + after, among: [theirs, mine]),
            SameTripJoin.Placement(joins: ["mine": ids(after)], own: ids(during))
        )
    }

    func testNothingToJudgeMakesItsOwnChapter() {
        XCTAssertEqual(SameTripJoin.placement(for: [], among: [chapter("kyoto", days: 1...5, at: kyoto)]), SameTripJoin.Placement())
        let camera: [PhotoStop] = photos("cam", days: [2], at: nil)
        XCTAssertEqual(SameTripJoin.placement(for: camera, among: []), own(camera))
    }
}
