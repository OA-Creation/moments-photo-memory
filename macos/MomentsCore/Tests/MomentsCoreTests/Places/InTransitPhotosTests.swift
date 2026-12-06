import Foundation
import XCTest
@testable import MomentsCore

/// Synthetic trips between public places (city centres and airports), one
/// photo per line, to set and hold the thresholds.
final class InTransitPhotosTests: XCTestCase {
    private let day: Date = Date(timeIntervalSince1970: 1_800_000_000)

    private func photo(_ id: String, hours: Double, _ latitude: Double, _ longitude: Double) -> PhotoStop {
        PhotoStop(id: id, date: day.addingTimeInterval(hours * 3_600), coordinate: GeoPoint(latitude: latitude, longitude: longitude))
    }

    func testPhotosOutOfAPlaneWindowAreOneJourneyBetweenTheAirports() {
        let stops: [PhotoStop] = [
            photo("home", hours: 6, 31.2304, 121.4737),
            photo("pudong", hours: 8, 31.1443, 121.8083),
            photo("sea", hours: 10, 32.20, 125.50),
            photo("sea-again", hours: 10 + 1.0 / 60, 32.21, 125.52),
            photo("kyushu", hours: 11, 33.50, 131.00),
            photo("narita", hours: 13.5, 35.7720, 140.3929),
            photo("hotel", hours: 15.5, 35.6812, 139.7671),
        ]
        let journeys = InTransitPhotos().journeys(in: stops.shuffled())
        XCTAssertEqual(journeys, [
            InTransitPhotos.Journey(stopIDs: ["sea", "sea-again", "kyushu"], fromStopID: "pudong", toStopID: "narita"),
        ], "The airports stay visits: the photo before Pudong is close, and so is the one after Narita")
    }

    func testAShortFlightIsFoundThroughTheWaitsAtBothAirports() {
        // Home at six, the hotel in Tokyo at half past three: about 190 km/h
        // door to door, though the plane flew at 800.
        let stops: [PhotoStop] = [
            photo("home", hours: 6, 31.2304, 121.4737),
            photo("window", hours: 10.5, 32.50, 127.50),
            photo("hotel", hours: 15.5, 35.6812, 139.7671),
        ]
        XCTAssertEqual(InTransitPhotos().journeys(in: stops).map(\.stopIDs), [["window"]])
        let strict = InTransitPhotos(minimumSpanSpeed: InTransitPhotos.speed(kilometresPerHour: 200))
        XCTAssertTrue(strict.journeys(in: stops).isEmpty, "Why the door-to-door speed is 150, not 200")
    }

    func testALayoverIsOnTheWay() {
        let stops: [PhotoStop] = [
            photo("shanghai", hours: 0, 31.2304, 121.4737),
            photo("over-china", hours: 4, 38.0, 95.0),
            photo("dubai", hours: 9, 25.2532, 55.3657),
            photo("over-turkey", hours: 14, 40.0, 30.0),
            photo("charles-de-gaulle", hours: 18.5, 49.0097, 2.5479),
            photo("paris", hours: 20.5, 48.8566, 2.3522),
        ]
        let journeys = InTransitPhotos().journeys(in: stops)
        XCTAssertEqual(journeys.map(\.stopIDs), [["over-china", "dubai", "over-turkey"]])
        XCTAssertEqual(journeys.first?.fromStopID, "shanghai")
        XCTAssertEqual(journeys.first?.toStopID, "charles-de-gaulle")
    }

    func testADriveIsNeverOnTheWay() {
        let stops: [PhotoStop] = [
            photo("shanghai", hours: 7, 31.2304, 121.4737),
            photo("motorway", hours: 11, 32.06, 118.80),
            photo("services", hours: 12.5, 31.82, 117.23),
            photo("wuhan", hours: 16, 30.5928, 114.3055),
        ]
        XCTAssertTrue(InTransitPhotos().journeys(in: stops).isEmpty, "About 100 km/h door to door")
    }

    func testAFastTrainLooksLikeAFlight() {
        // Only places and times are known; the lists say "maybe on a plane".
        let stops: [PhotoStop] = [
            photo("hongqiao", hours: 9, 31.1979, 121.3270),
            photo("train", hours: 10, 33.62, 118.96),
            photo("beijing-south", hours: 13.5, 39.8652, 116.3786),
        ]
        XCTAssertEqual(InTransitPhotos().journeys(in: stops).map(\.stopIDs), [["train"]])
    }

    func testAShortHopIsNotOnTheWay() {
        let stops: [PhotoStop] = [
            photo("shanghai", hours: 9, 31.2304, 121.4737),
            photo("train", hours: 9.5, 30.75, 120.75),
            photo("hangzhou", hours: 10, 30.2741, 120.1551),
        ]
        XCTAssertTrue(InTransitPhotos().journeys(in: stops).isEmpty, "Under 300 km from end to end")
    }

    func testAWeekAwayIsAVisit() {
        let stops: [PhotoStop] = [
            photo("shanghai", hours: 0, 31.2304, 121.4737),
            photo("tokyo", hours: 48, 35.6812, 139.7671),
            photo("tokyo-again", hours: 120, 35.6586, 139.7454),
            photo("shanghai-again", hours: 170, 31.2304, 121.4737),
        ]
        XCTAssertTrue(InTransitPhotos().journeys(in: stops).isEmpty)
    }

    func testAWrongPlaceBetweenTwoPhotosAtHomeIsNotOnTheWay() {
        let stops: [PhotoStop] = [
            photo("home", hours: 10, 31.2304, 121.4737),
            photo("glitch", hours: 10 + 1.0 / 60, 0, 0),
            photo("home-again", hours: 10 + 2.0 / 60, 31.2304, 121.4737),
        ]
        XCTAssertTrue(InTransitPhotos().journeys(in: stops).isEmpty, "The photos either side are in one place")
    }

    func testPhotosWithoutAPlaceOrADateAreSkipped() {
        let stops: [PhotoStop] = [
            photo("pudong", hours: 8, 31.1443, 121.8083),
            PhotoStop(id: "no-place", date: day.addingTimeInterval(10 * 3_600)),
            photo("sea", hours: 10, 32.20, 125.50),
            PhotoStop(id: "no-date", date: .distantPast, coordinate: GeoPoint(latitude: 33.0, longitude: 128.0)),
            photo("narita", hours: 13.5, 35.7720, 140.3929),
        ]
        XCTAssertEqual(InTransitPhotos().journeys(in: stops).map(\.stopIDs), [["sea"]])
        XCTAssertTrue(InTransitPhotos().journeys(in: Array(stops.prefix(3))).isEmpty, "Nothing after the photo at sea")
    }
}
