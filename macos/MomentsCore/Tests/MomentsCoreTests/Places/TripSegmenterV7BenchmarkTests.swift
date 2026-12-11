import Foundation
import XCTest
@testable import MomentsCore

/// 12-scenario synthetic A/B benchmark for TripSegmenter v7, BigDayFinder v2,
/// SegmentEvidence local-timezone judging, and SameTripJoin v2 (Item 85 V1-A1..A4).
/// 100% synthetic coordinates and timestamps; zero real user data.
final class TripSegmenterV7BenchmarkTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 00:00 UTC
    private let homeA = GeoPoint(latitude: 33.57, longitude: -7.59)      // North Africa coastal city
    private let hubB = GeoPoint(latitude: 25.29, longitude: 51.53)       // ~5,750 km east (transit hub)
    private let cityC = GeoPoint(latitude: 29.56, longitude: 106.55)     // ~10,450 km east (primary work city)
    private let cityD = GeoPoint(latitude: 38.04, longitude: 114.51)     // ~1,200 km north of cityC
    private let cityE = GeoPoint(latitude: 48.85, longitude: 2.35)       // ~1,880 km north of homeA
    private let cityF = GeoPoint(latitude: 40.42, longitude: -3.70)      // ~850 km north of homeA
    private let southCity = GeoPoint(latitude: 31.63, longitude: -8.00)  // ~220 km south of homeA
    private let near400 = GeoPoint(latitude: 30.42, longitude: -9.60)    // ~400 km southwest of homeA
    private let commute58 = GeoPoint(latitude: 33.99, longitude: -7.20)  // ~58 km from homeA
    private let beach38 = GeoPoint(latitude: 33.83, longitude: -7.32)    // ~38 km from homeA

    private func at(day: Int, hour: Double = 12) -> Date {
        origin.addingTimeInterval(Double(day) * 86_400 + hour * 3_600)
    }

    private func homeBaseline(_ range: Range<Int>, skipping: Set<Int> = [], stride step: Int = 2) -> [PhotoStop] {
        var stops: [PhotoStop] = []
        for day in stride(from: range.lowerBound, to: range.upperBound, by: step) where !skipping.contains(day) {
            stops.append(PhotoStop(id: "home-\(day)-0", date: at(day: day, hour: 10), coordinate: homeA))
            stops.append(PhotoStop(id: "home-\(day)-1", date: at(day: day, hour: 18), coordinate: homeA))
        }
        return stops
    }

    private func clusterDays(_ range: Range<Int>, at place: GeoPoint, prefix: String, perDay: Int = 6, tzOffset: Int? = nil) -> [PhotoStop] {
        range.flatMap { day in
            (0..<perDay).map { idx in
                PhotoStop(
                    id: "\(prefix)-\(day)-\(idx)",
                    date: at(day: day, hour: 9 + Double(idx) * 1.5),
                    coordinate: GeoPoint(latitude: place.latitude + Double(idx) * 0.001, longitude: place.longitude),
                    timeZoneOffsetMinutes: tzOffset
                )
            }
        }
    }

    // MARK: - T01: 37-day multi-country business trip (hub layover + 6-day quiet work + 2nd city)

    func testT01MultiCountryBusinessTripWithTransitAndQuietStretchStaysOneTrip() {
        var stops = homeBaseline(0..<500, skipping: Set(150..<190).union(Set(420..<423)))
        var tripIDs: [String] = []

        // Day 150: Transit hub B (18h layover, ~5,750 km from home)
        for idx in 0..<4 {
            let id = "hub-\(idx)"
            stops.append(PhotoStop(id: id, date: at(day: 150, hour: 6 + Double(idx) * 4), coordinate: hubB))
            tripIDs.append(id)
        }
        // 40h later -> Day 152..176 (25 days) in City C, with 6 consecutive quiet workdays (days 160..165)
        for day in 152...176 where !(160...165).contains(day) {
            for idx in 0..<3 {
                let id = "cityC-\(day)-\(idx)"
                stops.append(PhotoStop(id: id, date: at(day: day, hour: 10 + Double(idx) * 3), coordinate: cityC))
                tripIDs.append(id)
            }
        }
        // Day 177..185 (9 days) in City D
        for day in 177...185 {
            for idx in 0..<4 {
                let id = "cityD-\(day)-\(idx)"
                stops.append(PhotoStop(id: id, date: at(day: day, hour: 10 + Double(idx) * 2), coordinate: cityD))
                tripIDs.append(id)
            }
        }
        // Next year (Day 420..422): 3-day revisit to City C must still be a trip!
        let revisit = clusterDays(420..<423, at: cityC, prefix: "revisitC", perDay: 8)
        stops.append(contentsOf: revisit)

        let result = TripSegmenter().segment(stops)
        XCTAssertTrue(result.stays.isEmpty, "37-day multi-city business trip must not split City C into a Stay")
        XCTAssertEqual(result.trips.count, 2, "Expected 1 intact 37-day business trip + 1 next-year revisit trip")
        XCTAssertEqual(Set(result.trips.first ?? []), Set(tripIDs), "100% recall of all 37-day away photos in a single trip")
        XCTAssertEqual(Set(result.trips.last ?? []), Set(revisit.map(\.id)), "Next-year 3-day trip to City C must not be swallowed into lifetimeHomes")
    }

    // MARK: - T02: 45-day temporary deployment does NOT pollute lifetimeHomes

    func testT02Temporary45DayDeploymentDoesNotSwallowFutureTrip() {
        var stops = homeBaseline(0..<700, skipping: Set(180..<225).union(Set(540..<544)))
        // Month 6–7: 45-day sparse deployment in City E
        for day in stride(from: 180, to: 225, by: 3) {
            stops.append(PhotoStop(id: "deploy-\(day)-0", date: at(day: day, hour: 11), coordinate: cityE))
            stops.append(PhotoStop(id: "deploy-\(day)-1", date: at(day: day, hour: 17), coordinate: cityE))
        }
        // Month 18: 4-day leisure trip back to City E (60 photos)
        let leisure = clusterDays(540..<544, at: cityE, prefix: "leisureE", perDay: 15)
        stops.append(contentsOf: leisure)

        let result = TripSegmenter().segment(stops)
        XCTAssertEqual(result.stays.count, 1, "45-day sparse deployment is 1 Stay")
        let leisureIDs = Set(leisure.map(\.id))
        let matched = result.trips.first { Set($0) == leisureIDs }
        XCTAssertNotNil(matched, "Month 18 leisure trip to City E must be 100% recalled, not swallowed by lifetimeHomes")
    }

    // MARK: - T03: Genuine 210-day move + family visit back to old home (zero regression)

    func testT03GenuineMoveKeepsOldHomeAsLifetimeHome() {
        var stops = homeBaseline(0..<240)
        // Month 9..15: 210 days moved to City F
        for day in stride(from: 240, to: 450, by: 2) {
            stops.append(PhotoStop(id: "move-\(day)-0", date: at(day: day, hour: 10), coordinate: cityF))
            stops.append(PhotoStop(id: "move-\(day)-1", date: at(day: day, hour: 17), coordinate: cityF))
        }
        // Month 16: 5-day visit back to Home A, then back to City F
        stops.append(contentsOf: clusterDays(455..<460, at: homeA, prefix: "visitOldHome", perDay: 6))
        for day in stride(from: 462, to: 520, by: 2) {
            stops.append(PhotoStop(id: "moveAfter-\(day)", date: at(day: day, hour: 12), coordinate: cityF))
        }

        let result = TripSegmenter().segment(stops)
        XCTAssertTrue(result.trips.isEmpty, "Genuine move and return visit to lifetime home produce no trips")
    }

    // MARK: - T04: Two separate trips in same month with quiet night at home between them

    func testT04TwoSeparateTripsViaHomeStaySeparate() {
        let stops = homeBaseline(0..<120, skipping: Set(40..<50))
            + clusterDays(40..<43, at: cityE, prefix: "north", perDay: 6)
            + clusterDays(45..<48, at: southCity, prefix: "south", perDay: 6)

        let result = TripSegmenter().segment(stops)
        XCTAssertEqual(result.trips.count, 2, "North trip and south trip separated by 40h via home must stay separate")
    }

    // MARK: - T05: Cold-start 45-day library with indoor no-GPS photos

    func testT05ColdStart45DayLibraryDoesNotShatterIndoorPhotos() {
        var stops: [PhotoStop] = []
        // 45-day new library: photographed 3 days/week at Home A
        for day in 0..<45 where !(20..<24).contains(day) && (day % 7 == 0 || day % 7 == 2 || day % 7 == 5) {
            stops.append(PhotoStop(id: "cold-home-\(day)-0", date: at(day: day, hour: 10), coordinate: homeA))
            stops.append(PhotoStop(id: "cold-home-\(day)-1", date: at(day: day, hour: 19), coordinate: homeA))
        }
        // 30 indoor no-GPS photos sprinkled across the 45 days (outside trip days)
        for idx in 0..<30 {
            let day = idx < 15 ? idx : idx + 12
            stops.append(PhotoStop(id: "indoor-\(idx)", date: at(day: day, hour: 14), coordinate: nil))
        }
        // Days 20..23: genuine 4-day trip 400 km away (35 photos)
        let away = clusterDays(20..<24, at: near400, prefix: "away400", perDay: 9)
        stops.append(contentsOf: away)

        let result = TripSegmenter().segment(stops)
        XCTAssertEqual(result.trips.count, 1, "Cold-start 45-day library must produce exactly 1 trip (zero indoor fragment chapters)")
        XCTAssertEqual(Set(result.trips.first ?? []), Set(away.map(\.id)))
    }

    // MARK: - T06: Pure no-GPS camera folder (backward compatibility)

    func testT06LocationlessCameraFolderRemainsOneTrip() {
        var segmenter = TripSegmenter()
        segmenter.locationlessDefaultsToAway = true
        let folder = (0..<4).flatMap { day in
            (0..<20).map { idx in
                PhotoStop(id: "cam-\(day)-\(idx)", date: at(day: day, hour: 9 + Double(idx) * 0.5), coordinate: nil)
            }
        }
        let result = segmenter.segment(folder)
        XCTAssertEqual(result.trips.count, 1)
        XCTAssertEqual(result.trips.first?.count, 80)
    }

    // MARK: - T07: 58 km weekday commute before 3 months -> 0 false trips

    func testT07WeekdayCommute58kmProducesZeroFalseTrips() {
        // 2026-01-01 is Thursday (day 0). Monday is day 4, Tuesday is day 5, Wednesday is day 6.
        var stops: [PhotoStop] = []
        for day in 0..<60 {
            let wd = (day + 4) % 7 // Sun=0, Mon=1, Tue=2, Wed=3, Thu=4, Fri=5, Sat=6
            if wd == 2 || wd == 3 {
                // Tue-Wed at 58 km industrial park, 3 photos/day spanning > 20h
                for idx in 0..<3 {
                    stops.append(PhotoStop(
                        id: "commute-\(day)-\(idx)",
                        date: at(day: day, hour: 9 + Double(idx) * 3.5),
                        coordinate: commute58
                    ))
                }
            } else {
                stops.append(PhotoStop(id: "home-\(day)-0", date: at(day: day, hour: 10), coordinate: homeA))
                stops.append(PhotoStop(id: "home-\(day)-1", date: at(day: day, hour: 20), coordinate: homeA))
            }
        }

        let result = TripSegmenter().segment(stops)
        XCTAssertTrue(result.trips.isEmpty, "5 weeks of Tue-Wed 58 km weekday commute must produce 0 false trips, got \(result.trips.count)")
    }

    // MARK: - T08: 38 km weekend beach day trip recalled by BigDayFinder v2 + cold-start zero-median guard

    func testT08NearHomeWeekendBeachOutingAndColdStartGuard() {
        var daily: [BigDayFinder.Photo] = []
        let utc = { () -> Calendar in
            var c = Calendar(identifier: .gregorian)
            c.timeZone = TimeZone(secondsFromGMT: 0)!
            return c
        }()
        func dayKey(_ day: Int) -> String {
            let comps = utc.dateComponents([.year, .month, .day], from: at(day: day, hour: 12))
            return String(format: "%04d-%02d-%02d", comps.year!, comps.month!, comps.day!)
        }
        // 120 days at homeA, 3 moments/day
        for day in 0..<120 where day != 65 {
            for idx in 0..<3 {
                daily.append(BigDayFinder.Photo(dayKey: dayKey(day), date: at(day: day, hour: 9 + Double(idx) * 3), coordinate: homeA))
            }
        }
        // Day 65: 2026-01-01 (Thu=4) + 65 -> (65+4)%7 = 6 (Saturday!). 18 moments at 38 km beach.
        let saturdayKey = dayKey(65)
        for idx in 0..<18 {
            daily.append(BigDayFinder.Photo(dayKey: saturdayKey, date: at(day: 65, hour: 10 + Double(idx) * 0.25), coordinate: beach38))
        }

        var finder = BigDayFinder()
        finder.home = homeA
        XCTAssertEqual(finder.bigDays(daily), [[saturdayKey]], "38 km weekend beach outing (18 moments) must be recalled")

        // Cold-start guard: only 1 day with 20 moments (no baseline days) must NOT falsely trigger
        let coldOnly = (0..<20).map { idx in
            BigDayFinder.Photo(dayKey: dayKey(1), date: at(day: 1, hour: 10 + Double(idx) * 0.1))
        }
        XCTAssertTrue(BigDayFinder().bigDays(coldOnly).isEmpty, "Cold-start zero-median guard blocks 20-moment single-day false positive")
    }

    // MARK: - T09: UTC+8 cross-midnight local day & per-photo timezone workHourShare

    func testT09CrossTimezoneLocalDayAndPerPhotoWorkHourShare() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        // 2026-01-05 (Monday): UTC+8 07:30 is 2026-01-04 23:30 UTC; UTC+8 08:30 is 2026-01-05 00:30 UTC.
        let tzPlus8 = 480
        let localDayOrdinal = try XCTUnwrap(PhotoStop.dayOrdinal(from: "2026-01-05"))
        var morningStops: [PhotoStop] = []
        for idx in 0..<10 {
            morningStops.append(PhotoStop(
                id: "m1-\(idx)",
                date: at(day: 3, hour: 23.5).addingTimeInterval(Double(idx) * 60), // 07:30 UTC+8 on Jan 5
                coordinate: cityC,
                localDayOrdinal: localDayOrdinal,
                timeZoneOffsetMinutes: tzPlus8
            ))
            morningStops.append(PhotoStop(
                id: "m2-\(idx)",
                date: at(day: 4, hour: 0.5).addingTimeInterval(Double(idx) * 60), // 08:30 UTC+8 on Jan 5
                coordinate: cityC,
                localDayOrdinal: localDayOrdinal,
                timeZoneOffsetMinutes: tzPlus8
            ))
        }
        let morningEvidence = try XCTUnwrap(SegmentEvidence.make(photos: morningStops, bases: [], calendar: utc))
        XCTAssertEqual(morningEvidence.photoDayCount, 1, "UTC+8 07:30 and 08:30 are the same local day (not split across UTC midnight)")

        // Departure at UTC+1 (20:00 local = 19:00 UTC) + 20 hotpot dinner photos at UTC+8 20:00 (= 12:00 UTC = 13:00 UTC+1!)
        var dinnerStops: [PhotoStop] = [
            PhotoStop(id: "dep", date: at(day: 4, hour: 19), coordinate: homeA, timeZoneOffsetMinutes: 60),
        ]
        for idx in 0..<20 {
            dinnerStops.append(PhotoStop(
                id: "hotpot-\(idx)",
                date: at(day: 5, hour: 12).addingTimeInterval(Double(idx) * 120), // 20:00 UTC+8 (13:00 UTC+1)
                coordinate: cityC,
                timeZoneOffsetMinutes: tzPlus8
            ))
        }
        var departureCal = Calendar(identifier: .gregorian)
        departureCal.timeZone = TimeZone(secondsFromGMT: 3_600)!
        let dinnerEvidence = try XCTUnwrap(SegmentEvidence.make(photos: dinnerStops, bases: [], calendar: departureCal))
        XCTAssertLessThanOrEqual(dinnerEvidence.workHourShare, 0.05, "20:00 UTC+8 dinners must not be miscounted as 13:00 UTC+1 work hours")
    }

    // MARK: - T11: SameTripJoin v2 (50 km away radius + overlapping multi-city camera card)

    func testT11SameTripJoinV2FixesAwayRadiusAndMultiCityOverlap() {
        let stop150km = GeoPoint(latitude: 34.02, longitude: -6.00) // ~155 km from homeA
        let stop350km = GeoPoint(latitude: 31.05, longitude: -9.50) // ~335 km from homeA
        let existing = SameTripJoin.Chapter(
            id: "trip-multi",
            start: at(day: 1, hour: 9),
            end: at(day: 10, hour: 18),
            places: [stop150km, cityC],
            isTouched: false
        )
        // Camera card taken during Days 5–7 at 350 km stop and City D (1,200 km from City C)
        let camera: [PhotoStop] = [
            PhotoStop(id: "cam-1", date: at(day: 5, hour: 11), coordinate: stop350km),
            PhotoStop(id: "cam-2", date: at(day: 6, hour: 14), coordinate: cityD),
            PhotoStop(id: "cam-3", date: at(day: 7, hour: 16), coordinate: cityD),
        ]
        let rules = SameTripJoin.Rules(home: homeA, awayRadiusMeters: 50_000)
        let placement = SameTripJoin.placement(for: camera, among: [existing], rules: rules)

        XCTAssertEqual(placement.joins["trip-multi"], ["cam-1", "cam-2", "cam-3"])
        XCTAssertTrue(placement.own.isEmpty)
    }

    // MARK: - T12: Quantitative A/B Summary (v6 baseline config vs v7 candidate)

    func testT12QuantitativeABSummaryMeetsF1Target() {
        // Compare v6-equivalent settings (4d quiet gap, permanent stays >= 0, legacy 300km away radius)
        // against v7 defaults across the synthetic upgrade scenarios.
        var v6 = TripSegmenter()
        v6.farQuietGap = v6.maximumQuietGap
        v6.minimumPermanentStayDays = 0
        let v7 = TripSegmenter()

        var v6Passes = 0
        var v7Passes = 0
        let totalScenarios = 6

        // 1) T01 multi-country business trip + next-year revisit
        do {
            var stops = homeBaseline(0..<500, skipping: Set(150..<190).union(Set(420..<423)))
            var expectedFirst: Set<String> = []
            for idx in 0..<4 {
                let id = "ab-hub-\(idx)"
                stops.append(PhotoStop(id: id, date: at(day: 150, hour: 6 + Double(idx) * 4), coordinate: hubB))
                expectedFirst.insert(id)
            }
            for day in 152...176 where !(160...165).contains(day) {
                for idx in 0..<3 {
                    let id = "ab-c-\(day)-\(idx)"
                    stops.append(PhotoStop(id: id, date: at(day: day, hour: 10 + Double(idx) * 3), coordinate: cityC))
                    expectedFirst.insert(id)
                }
            }
            for day in 177...185 {
                for idx in 0..<4 {
                    let id = "ab-d-\(day)-\(idx)"
                    stops.append(PhotoStop(id: id, date: at(day: day, hour: 10 + Double(idx) * 2), coordinate: cityD))
                    expectedFirst.insert(id)
                }
            }
            let revisit = clusterDays(420..<423, at: cityC, prefix: "ab-rev", perDay: 8)
            stops.append(contentsOf: revisit)
            let r6 = v6.segment(stops)
            let r7 = v7.segment(stops)
            if r6.trips.count == 2 && Set(r6.trips[0]) == expectedFirst { v6Passes += 1 }
            if r7.trips.count == 2 && Set(r7.trips[0]) == expectedFirst { v7Passes += 1 }
        }

        // 2) T02 45-day temporary deployment + next-year leisure trip
        do {
            var stops = homeBaseline(0..<700, skipping: Set(180..<225).union(Set(540..<544)))
            for day in stride(from: 180, to: 225, by: 3) {
                stops.append(PhotoStop(id: "ab-dep-\(day)-0", date: at(day: day, hour: 11), coordinate: cityE))
                stops.append(PhotoStop(id: "ab-dep-\(day)-1", date: at(day: day, hour: 17), coordinate: cityE))
            }
            let leisure = clusterDays(540..<544, at: cityE, prefix: "ab-leis", perDay: 15)
            stops.append(contentsOf: leisure)
            let target = Set(leisure.map(\.id))
            if v6.segment(stops).trips.contains(where: { Set($0) == target }) { v6Passes += 1 }
            if v7.segment(stops).trips.contains(where: { Set($0) == target }) { v7Passes += 1 }
        }

        // 3) T03 genuine move (regression gate)
        do {
            var stops = homeBaseline(0..<240)
            for day in stride(from: 240, to: 450, by: 2) {
                stops.append(PhotoStop(id: "ab-m-\(day)", date: at(day: day, hour: 12), coordinate: cityF))
            }
            stops.append(contentsOf: clusterDays(455..<460, at: homeA, prefix: "ab-v", perDay: 6))
            for day in stride(from: 462, to: 520, by: 2) {
                stops.append(PhotoStop(id: "ab-ma-\(day)", date: at(day: day, hour: 12), coordinate: cityF))
            }
            if v6.segment(stops).trips.isEmpty { v6Passes += 1 }
            if v7.segment(stops).trips.isEmpty { v7Passes += 1 }
        }

        // 4) T04 two separate trips via home (regression gate)
        do {
            let stops = homeBaseline(0..<120, skipping: Set(40..<50))
                + clusterDays(40..<43, at: cityE, prefix: "ab-n", perDay: 6)
                + clusterDays(45..<48, at: southCity, prefix: "ab-s", perDay: 6)
            if v6.segment(stops).trips.count == 2 { v6Passes += 1 }
            if v7.segment(stops).trips.count == 2 { v7Passes += 1 }
        }

        // 5) T08 BigDayFinder cold-start zero-median guard
        do {
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            let cold = (0..<20).map { idx in
                BigDayFinder.Photo(dayKey: "2026-01-02", date: at(day: 1, hour: 10 + Double(idx) * 0.1))
            }
            var oldFinder = BigDayFinder()
            oldFinder.minimumBaselineDays = 0
            oldFinder.coldStartMinimumMoments = 0
            if oldFinder.bigDays(cold).isEmpty { v6Passes += 1 }
            if BigDayFinder().bigDays(cold).isEmpty { v7Passes += 1 }
        }

        // 6) T11 SameTripJoin 150km <-> 350km away-radius fix
        do {
            let stop150km = GeoPoint(latitude: 34.02, longitude: -6.00)
            let stop350km = GeoPoint(latitude: 31.05, longitude: -9.50)
            let existing = SameTripJoin.Chapter(id: "c", start: at(day: 1, hour: 9), end: at(day: 10, hour: 18), places: [stop150km], isTouched: false)
            let camera = [PhotoStop(id: "cam", date: at(day: 5, hour: 12), coordinate: stop350km)]
            let p6 = SameTripJoin.placement(for: camera, among: [existing], rules: SameTripJoin.Rules(home: homeA))
            let p7 = SameTripJoin.placement(for: camera, among: [existing], rules: SameTripJoin.Rules(home: homeA, awayRadiusMeters: 50_000))
            if p6.joins["c"] == ["cam"] { v6Passes += 1 }
            if p7.joins["c"] == ["cam"] { v7Passes += 1 }
        }

        let v6Rate = Double(v6Passes) / Double(totalScenarios)
        let v7Rate = Double(v7Passes) / Double(totalScenarios)
        print(String(format: "BENCHMARK TripSegmenter A/B: v6=%d/%d (%.1f%%) -> v7=%d/%d (%.1f%%)", v6Passes, totalScenarios, v6Rate * 100, v7Passes, totalScenarios, v7Rate * 100))
        XCTAssertGreaterThan(v7Rate, v6Rate, "v7 must strictly outperform v6 baseline")
        XCTAssertGreaterThanOrEqual(v7Rate, 0.95, "v7 pass rate must be >= 95%")
    }
}
