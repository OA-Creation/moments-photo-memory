import CoreLocation
import Foundation
import MapKit
import MomentsCore
import XCTest
@testable import MomentsPhone

final class PhoneChapterRouteCardTests: XCTestCase {
    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 10) -> Date {
        Self.utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func makeKyotoChapter() -> TimelineTrip {
        let d1 = date(2026, 10, 12), d2 = date(2026, 10, 13), d3 = date(2026, 10, 14), d4 = date(2026, 10, 15)
        let day1 = TimelineDay(id: "day-1", date: d1, events: [
            .place(TimelinePlace(id: "p-kyoto-1", date: d1, name: "Kiyomizu", cityName: "Kyoto", items: [
                TimelineItemSnapshot(id: "k1", date: d1, latitude: 35.0110, longitude: 135.7680, dayKey: "2026-10-12"),
                TimelineItemSnapshot(id: "k2", date: d1.addingTimeInterval(3600), latitude: 35.0130, longitude: 135.7700, dayKey: "2026-10-12"),
            ])),
        ], memoryKey: "2026-10-12")
        let day2 = TimelineDay(id: "day-2", date: d2, events: [
            .place(TimelinePlace(id: "p-kyoto-2", date: d2, name: "Arashiyama", cityName: "kyoto", items: [
                TimelineItemSnapshot(id: "k3", date: d2, latitude: 35.0090, longitude: 135.7660, dayKey: "2026-10-13"),
            ])),
        ], memoryKey: "2026-10-13")
        let day3 = TimelineDay(id: "day-3", date: d3, events: [
            .place(TimelinePlace(id: "p-uji", date: d3, name: "Byodoin", cityName: "Uji", items: [
                TimelineItemSnapshot(id: "u1", date: d3, latitude: 34.8893, longitude: 135.8077, dayKey: "2026-10-14"),
            ])),
        ], memoryKey: "2026-10-14")
        let day4 = TimelineDay(id: "day-4", date: d4, events: [
            .place(TimelinePlace(id: "p-osaka", date: d4, name: "Dotonbori", cityName: "Osaka", items: [
                TimelineItemSnapshot(id: "o1", date: d4, latitude: 34.6937, longitude: 135.5023, dayKey: "2026-10-15"),
                TimelineItemSnapshot(id: "o2", date: d4.addingTimeInterval(1800), latitude: nil, longitude: nil, dayKey: "2026-10-15"),
            ])),
        ], memoryKey: "2026-10-15")
        return TimelineTrip(id: "kyoto-autumn", name: "Autumn in Kyoto", days: [day1, day2, day3, day4], startDate: d1)
    }

    func testMultiCityChapterMergesStopsInVisitOrderWithDayRangesAndDistance() throws {
        let trip = makeKyotoChapter()
        let route = try XCTUnwrap(PhoneChapterRoute.build(chapter: trip, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en"))

        XCTAssertEqual(route.chapterID, "kyoto-autumn")
        XCTAssertEqual(route.stops.map(\.name), ["Kyoto", "Uji", "Osaka"])
        XCTAssertEqual(route.stops.map(\.index), [1, 2, 3])
        XCTAssertEqual(route.routeLineText, "Kyoto → Uji → Osaka")
        XCTAssertTrue(route.hasMultipleStops)
        XCTAssertEqual(route.totalPhotoCount, 5, "Non-geotagged photo o2 should be excluded from route stops")

        let kyoto = route.stops[0]
        XCTAssertEqual(kyoto.photoCount, 3)
        XCTAssertEqual(kyoto.firstDayID, "day-1")
        XCTAssertEqual(kyoto.firstDayNumber, 1)
        XCTAssertEqual(kyoto.lastDayNumber, 2)
        XCTAssertEqual(kyoto.coordinate.latitude, 35.011, accuracy: 0.0005)
        XCTAssertEqual(kyoto.coordinate.longitude, 135.768, accuracy: 0.0005)

        let uji = route.stops[1]
        XCTAssertEqual(uji.photoCount, 1)
        XCTAssertEqual(uji.firstDayID, "day-3")
        XCTAssertEqual(uji.firstDayNumber, 3)
        XCTAssertEqual(uji.lastDayNumber, 3)

        let osaka = route.stops[2]
        XCTAssertEqual(osaka.photoCount, 1)
        XCTAssertEqual(osaka.firstDayID, "day-4")
        XCTAssertEqual(osaka.firstDayNumber, 4)
        XCTAssertEqual(osaka.lastDayNumber, 4)

        XCTAssertGreaterThan(route.totalDistanceKilometres, 35.0)
        XCTAssertLessThan(route.totalDistanceKilometres, 65.0)
    }

    func testFilteredVisibleDaysSubsetsStopsWhileKeepingChapterDayNumbers() throws {
        let trip = makeKyotoChapter()
        let filteredDays = [trip.days[2], trip.days[3]]
        let route = try XCTUnwrap(PhoneChapterRoute.build(chapter: trip, visibleDays: filteredDays, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en"))
        XCTAssertEqual(route.stops.map(\.name), ["Uji", "Osaka"])
        XCTAssertEqual(route.stops.first?.firstDayNumber, 3)
        XCTAssertEqual(route.stops.last?.firstDayNumber, 4)
    }

    func testChapterWithoutGeotaggedPhotosReturnsNil() {
        let d1 = date(2026, 5, 1)
        let day = TimelineDay(id: "d1", date: d1, events: [
            .place(TimelinePlace(id: "p1", date: d1, name: "Home", cityName: nil, items: [
                TimelineItemSnapshot(id: "no-gps-1", date: d1, latitude: nil, longitude: nil),
                TimelineItemSnapshot(id: "no-gps-2", date: d1, latitude: .nan, longitude: 10.0),
            ])),
        ])
        let trip = TimelineTrip(id: "no-gps", name: "Indoors", days: [day], startDate: d1)
        XCTAssertNil(PhoneChapterRoute.build(chapter: trip, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en"))
    }

    func testSingleStopAndUndatedFallbackFormatting() throws {
        let day = TimelineDay(id: "undated", date: nil, events: [
            .place(TimelinePlace(id: "p1", date: nil, name: nil, cityName: nil, items: [
                TimelineItemSnapshot(id: "u1", date: nil, latitude: 38.722, longitude: -9.139, placeHint: "Lisbon"),
            ])),
        ])
        let trip = TimelineTrip(id: "solo-stop", name: "Lisbon", days: [day], startDate: nil)
        let route = try XCTUnwrap(PhoneChapterRoute.build(chapter: trip, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en"))
        let stop = try XCTUnwrap(route.stops.first)

        XCTAssertFalse(route.hasMultipleStops)
        XCTAssertEqual(route.totalDistanceKilometres, 0, accuracy: 0.001)
        XCTAssertEqual(stop.name, "Lisbon")
        XCTAssertNil(stop.firstDayNumber)
        XCTAssertNil(PhoneChapterRouteCopy.dayRangeText(firstDay: stop.firstDayNumber, lastDay: stop.lastDayNumber))
        let detail = PhoneChapterRouteCopy.stopDetailText(for: stop)
        XCTAssertTrue(detail.contains("Lisbon"))
        XCTAssertTrue(detail.contains("1"))
    }

    func testUnnamedCoordinateFallsBackToUnknownPlaceWhenOfflineUnavailable() throws {
        let d1 = date(2026, 6, 1)
        let day = TimelineDay(id: "d1", date: d1, events: [
            .place(TimelinePlace(id: "p1", date: d1, name: nil, cityName: nil, items: [
                TimelineItemSnapshot(id: "ocean", date: d1, latitude: 12.34, longitude: 56.78),
            ])),
        ])
        let trip = TimelineTrip(id: "unnamed", name: "Sea", days: [day], startDate: d1)
        let route = try XCTUnwrap(PhoneChapterRoute.build(chapter: trip, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en"))
        XCTAssertEqual(route.stops.count, 1)
        XCTAssertTrue(route.stops[0].name.contains("12.34"))
    }

    func testCompactCardStopsCapsLongTripsWhilePreservingEndpoints() throws {
        let d0 = date(2026, 7, 1)
        let days: [TimelineDay] = (0..<10).map { i in
            let dt = d0.addingTimeInterval(Double(i) * 86_400)
            return TimelineDay(id: "d-\(i)", date: dt, events: [
                .place(TimelinePlace(id: "p-\(i)", date: dt, name: nil, cityName: "City \(i + 1)", items: [
                    TimelineItemSnapshot(id: "m-\(i)", date: dt, latitude: 35.0 + Double(i) * 0.5, longitude: 135.0 + Double(i) * 0.4),
                ])),
            ])
        }
        let trip = TimelineTrip(id: "long-trip", name: "Grand Tour", days: days, startDate: d0)
        let route = try XCTUnwrap(PhoneChapterRoute.build(chapter: trip, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en"))
        XCTAssertEqual(route.stops.count, 10)
        let compact = route.compactCardStops
        XCTAssertLessThanOrEqual(compact.count, PhoneChapterRoutePolicy.maxCompactPins)
        XCTAssertEqual(compact.first?.name, "City 1")
        XCTAssertEqual(compact.last?.name, "City 10")
    }

    func testCameraRegionFramesSingleMultiAndFocusedStops() throws {
        let trip = makeKyotoChapter()
        let route = try XCTUnwrap(PhoneChapterRoute.build(chapter: trip, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en"))

        let multi = PhoneChapterRoute.cameraRegion(for: route.stops)
        XCTAssertGreaterThan(multi.span.latitudeDelta, 0.3)
        XCTAssertGreaterThan(multi.span.longitudeDelta, 0.3)

        let focused = PhoneChapterRoute.cameraRegion(for: route.stops, focusedStop: route.stops[1])
        XCTAssertEqual(focused.center.latitude, route.stops[1].coordinate.latitude, accuracy: 0.0001)
        XCTAssertEqual(focused.center.longitude, route.stops[1].coordinate.longitude, accuracy: 0.0001)

        let single = PhoneChapterRoute.cameraRegion(for: [route.stops[0]])
        XCTAssertEqual(single.center.latitude, route.stops[0].coordinate.latitude, accuracy: 0.0001)
        XCTAssertGreaterThan(single.span.latitudeDelta, 0.1)

        let empty = PhoneChapterRoute.cameraRegion(for: [])
        XCTAssertGreaterThan(empty.span.latitudeDelta, 10)
    }

    func testCompactLayoutKeepsPointsInBoundsClearOfExpandPillAndFansCoincidentStops() throws {
        let trip = makeKyotoChapter()
        let route = try XCTUnwrap(PhoneChapterRoute.build(chapter: trip, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en"))
        let cardSize = CGSize(width: 343, height: PhoneChapterRoutePolicy.mapAreaHeight)

        let layout = PhoneChapterRouteLayout.compute(stops: route.compactCardStops, in: cardSize, outline: WorldOutline(rings: []))
        XCTAssertEqual(layout.points.count, 3)
        for pt in layout.points {
            XCTAssertGreaterThanOrEqual(pt.x, 0)
            XCTAssertLessThanOrEqual(pt.x, cardSize.width)
            XCTAssertGreaterThanOrEqual(pt.y, 0)
            XCTAssertLessThanOrEqual(pt.y, cardSize.height)
            if pt.x > cardSize.width - 144 {
                XCTAssertGreaterThanOrEqual(pt.y, 52, "Top-right pin must clear the Expand Map pill including longer German copy")
            }
        }

        // Explicitly verify a stop landing in the top-right corner gets pushed below the pill.
        let topRightStops = [
            PhoneChapterRoute.Stop(id: "sw", index: 1, name: "SouthWest", coordinate: GeoPoint(latitude: 34.0, longitude: 134.0), photoCount: 1, firstDayID: "d1", firstDayNumber: 1, lastDayNumber: 1),
            PhoneChapterRoute.Stop(id: "ne", index: 2, name: "NorthEast", coordinate: GeoPoint(latitude: 36.0, longitude: 138.0), photoCount: 1, firstDayID: "d2", firstDayNumber: 2, lastDayNumber: 2),
        ]
        let topRightLayout = PhoneChapterRouteLayout.compute(stops: topRightStops, in: cardSize, outline: WorldOutline(rings: []))
        XCTAssertEqual(topRightLayout.points.count, 2)
        XCTAssertGreaterThanOrEqual(topRightLayout.points[1].y, 52, "NE stop under top-right pill must be pushed below y=52")

        let sameCoordStops = [
            PhoneChapterRoute.Stop(id: "s1", index: 1, name: "A", coordinate: GeoPoint(latitude: 0.0, longitude: 0.0), photoCount: 1, firstDayID: "d1", firstDayNumber: 1, lastDayNumber: 1),
            PhoneChapterRoute.Stop(id: "s2", index: 2, name: "B", coordinate: GeoPoint(latitude: 0.0001, longitude: 0.0001), photoCount: 1, firstDayID: "d2", firstDayNumber: 2, lastDayNumber: 2),
        ]
        let fanned = PhoneChapterRouteLayout.compute(stops: sameCoordStops, in: cardSize, outline: WorldOutline(rings: []))
        XCTAssertEqual(fanned.points.count, 2)
        XCTAssertGreaterThan(abs(fanned.points[1].x - fanned.points[0].x), 40)
    }

    @MainActor
    func testBuildAsyncAndCachesStoreAndReuseRouteAndLayoutOffMain() async throws {
        PhoneChapterRouteCache.resetForTesting()
        let trip = makeKyotoChapter()
        let builtRoute = await PhoneChapterRoute.buildAsync(chapter: trip, calendar: Self.utcCalendar, offlineLookup: .custom(nil), language: "en")
        let route = try XCTUnwrap(builtRoute)
        XCTAssertEqual(route.stops.map(\.name), ["Kyoto", "Uji", "Osaka"])

        PhoneChapterRouteCache.storeRoute(route, for: "kyoto-key")
        let cachedRoute = try XCTUnwrap(PhoneChapterRouteCache.route(for: "kyoto-key"))
        XCTAssertEqual(cachedRoute, route)

        let size = CGSize(width: 370, height: PhoneChapterRoutePolicy.mapAreaHeight)
        let layout = await PhoneChapterRouteLayout.computeAsync(stops: route.compactCardStops, in: size)
        XCTAssertEqual(layout.points.count, 3)

        let layoutKey = PhoneChapterRouteCache.LayoutKey(stops: route.compactCardStops, size: size)
        PhoneChapterRouteCache.storeLayout(layout, for: layoutKey)
        XCTAssertEqual(PhoneChapterRouteCache.layout(for: layoutKey), layout)

        let otherKey = PhoneChapterRouteCache.LayoutKey(stops: route.compactCardStops, size: CGSize(width: 320, height: PhoneChapterRoutePolicy.mapAreaHeight))
        XCTAssertNil(PhoneChapterRouteCache.layout(for: otherKey))
    }

    func testDayJumpTopClearanceClearsCollapsedTopBar() {
        let safeTop = 59.0, containerHeight = 874.0
        let clearance = PhoneChapterRoutePolicy.dayJumpTopClearance(safeTop: safeTop)
        let collapsedTopBarHeight = CGFloat(safeTop) + 6 + PhoneMetrics.control + 10
        XCTAssertGreaterThan(clearance, collapsedTopBarHeight, "Day jump top clearance must leave breathing room below collapsed top bar")
        let anchor = PhoneChapterRoutePolicy.dayJumpAnchor(safeTop: safeTop, containerHeight: containerHeight)
        XCTAssertEqual(anchor.y * containerHeight, Double(clearance), accuracy: 0.5)
        XCTAssertEqual(PhoneChapterRoutePolicy.dayAnchorID("day-3"), "chapter.route.dayAnchor.day-3")
    }
}
