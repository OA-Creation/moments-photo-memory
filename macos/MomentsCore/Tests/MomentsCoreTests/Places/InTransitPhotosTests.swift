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

    func testAWindowPhotoEveryFiveMinutesIsOneJourney() {
        // Pudong to Narita, a photo out of the window every five minutes
        // from a tenth of the way to nine tenths: each is its own moment.
        let pudong: GeoPoint = GeoPoint(latitude: 31.1443, longitude: 121.8083)
        let narita: GeoPoint = GeoPoint(latitude: 35.7720, longitude: 140.3929)
        let window: [PhotoStop] = (0...24).map { (step: Int) -> PhotoStop in
            let share: Double = 0.1 + 0.8 * Double(step) / 24
            let latitude: Double = pudong.latitude + (narita.latitude - pudong.latitude) * share
            let longitude: Double = pudong.longitude + (narita.longitude - pudong.longitude) * share
            return photo("window-\(step)", hours: 8.75 + Double(step) * 5 / 60, latitude, longitude)
        }
        let stops: [PhotoStop] = [photo("pudong", hours: 8, pudong.latitude, pudong.longitude)]
            + window
            + [
                photo("narita", hours: 11.5, narita.latitude, narita.longitude),
                photo("hotel", hours: 13, 35.6812, 139.7671),
            ]
        let journeys = InTransitPhotos().journeys(in: stops.shuffled())
        XCTAssertEqual(journeys, [
            InTransitPhotos.Journey(stopIDs: window.map(\.id), fromStopID: "pudong", toStopID: "narita"),
        ])
    }

    func testADayInACityBetweenTwoFlightsIsAVisit() {
        // Overnight from Shanghai, a day in Tokyo from seven to eight, then
        // on to Sydney.
        let stops: [PhotoStop] = [
            photo("shanghai", hours: -3, 31.2304, 121.4737),
            photo("over-the-sea", hours: 2, 32.50, 127.50),
            photo("tokyo-morning", hours: 7, 35.6812, 139.7671),
            photo("tokyo-noon", hours: 12, 35.6586, 139.7454),
            photo("tokyo-evening", hours: 20, 35.6895, 139.6917),
            photo("over-the-pacific", hours: 26, 10.0, 145.0),
            photo("sydney", hours: 31, -33.8688, 151.2093),
        ]
        let journeys = InTransitPhotos().journeys(in: stops)
        XCTAssertEqual(journeys, [
            InTransitPhotos.Journey(stopIDs: ["over-the-sea"], fromStopID: "shanghai", toStopID: "tokyo-morning"),
            InTransitPhotos.Journey(stopIDs: ["over-the-pacific"], fromStopID: "tokyo-evening", toStopID: "sydney"),
        ], "A whole day in Tokyo is a visit, though the flights in and out are fast")
    }

    func testALongStopoverIsAVisit() {
        // Twenty-one hours in Dubai between Shanghai and Paris: off the
        // plane, the city, back at the gate.
        let stops: [PhotoStop] = [
            photo("shanghai", hours: 0, 31.2304, 121.4737),
            photo("over-china", hours: 4, 38.0, 95.0),
            photo("dubai-airport", hours: 9, 25.2532, 55.3657),
            photo("burj-khalifa", hours: 15, 25.1972, 55.2744),
            photo("dubai-gate", hours: 30, 25.2532, 55.3657),
            photo("over-turkey", hours: 35, 40.0, 30.0),
            photo("charles-de-gaulle", hours: 39.5, 49.0097, 2.5479),
        ]
        let journeys = InTransitPhotos().journeys(in: stops)
        XCTAssertEqual(journeys, [
            InTransitPhotos.Journey(stopIDs: ["over-china"], fromStopID: "shanghai", toStopID: "dubai-airport"),
            InTransitPhotos.Journey(stopIDs: ["over-turkey"], fromStopID: "dubai-gate", toStopID: "charles-de-gaulle"),
        ])
    }

    func testFiveHoursAtAnAirportIsAVisit() {
        // Shanghai to Tokyo by way of Beijing, five hours at Beijing's
        // airport: arrival, lunch, gate.
        let stops: [PhotoStop] = [
            photo("shanghai", hours: 8, 31.2304, 121.4737),
            photo("over-shandong", hours: 9.5, 35.5, 118.5),
            photo("beijing-arrival", hours: 11, 40.0799, 116.6031),
            photo("beijing-lunch", hours: 13, 40.0720, 116.5970),
            photo("beijing-gate", hours: 15.5, 40.0799, 116.6031),
            photo("over-the-sea", hours: 17, 37.5, 125.0),
            photo("tokyo", hours: 20, 35.6812, 139.7671),
        ]
        let journeys = InTransitPhotos().journeys(in: stops)
        XCTAssertEqual(journeys.map(\.stopIDs), [["over-shandong"], ["over-the-sea"]])
        XCTAssertEqual(journeys.map(\.toStopID), ["beijing-arrival", "tokyo"])
        XCTAssertEqual(journeys.map(\.fromStopID), ["shanghai", "beijing-gate"])
    }

    func testLunchOnTheWayIsAVisit() {
        // Shanghai to Beijing by fast train, off for lunch in Nanjing (an
        // hour and 48 minutes between its first and last photo).
        let stops: [PhotoStop] = [
            photo("hongqiao", hours: 9, 31.1979, 121.3270),
            photo("nanjing-south", hours: 10.2, 31.9686, 118.7978),
            photo("nanjing-lunch", hours: 11, 32.0603, 118.7969),
            photo("nanjing-south-again", hours: 12, 31.9686, 118.7978),
            photo("train", hours: 13, 34.5, 117.5),
            photo("beijing-south", hours: 16, 39.8652, 116.3786),
        ]
        let journeys = InTransitPhotos().journeys(in: stops)
        XCTAssertEqual(journeys, [
            InTransitPhotos.Journey(stopIDs: ["train"], fromStopID: "nanjing-south-again", toStopID: "beijing-south"),
        ], "Nanjing is a visit; only the photo from the train after it is on the way")
    }

    func testTwoPeopleInTwoCitiesAtOnceAreNoFlight() {
        // One in Shanghai, the other in Tokyo, their photos in one library
        // ten minutes apart: from one to the next would be faster than any
        // plane.
        let stops: [PhotoStop] = [
            photo("shanghai-1", hours: 10, 31.2304, 121.4737),
            photo("tokyo-1", hours: 10 + 10.0 / 60, 35.6812, 139.7671),
            photo("shanghai-2", hours: 10 + 20.0 / 60, 31.2304, 121.4737),
            photo("tokyo-2", hours: 10 + 30.0 / 60, 35.6812, 139.7671),
            photo("shanghai-3", hours: 10 + 40.0 / 60, 31.2304, 121.4737),
        ]
        XCTAssertTrue(InTransitPhotos().journeys(in: stops).isEmpty)
    }

    func testOnePhotoInTheMiddleOfADayBetweenTwoFlightsIsAVisit() {
        // Landed in Tokyo at seven, one photo at noon, off to Sydney that
        // night: hours on the ground on both sides of the photo.
        let stops: [PhotoStop] = [
            photo("shanghai", hours: -3, 31.2304, 121.4737),
            photo("over-the-sea", hours: 2, 32.50, 127.50),
            photo("tokyo", hours: 12, 35.6812, 139.7671),
            photo("over-the-pacific", hours: 26, 10.0, 145.0),
            photo("sydney", hours: 31, -33.8688, 151.2093),
        ]
        let journeys = InTransitPhotos().journeys(in: stops)
        XCTAssertFalse(journeys.flatMap(\.stopIDs).contains("tokyo"), "Tokyo is a visit")
        XCTAssertEqual(journeys, [
            InTransitPhotos.Journey(stopIDs: ["over-the-pacific"], fromStopID: "tokyo", toStopID: "sydney"),
        ], "Five hours after landing, Shanghai to the photo in Tokyo is too slow door to door to be sure of the one at sea")
    }

    func testTwoPeopleTakingTurnsInTwoCitiesAreNoFlight() {
        // One in Shanghai, the other in Beijing, a photo every hour and a
        // half: each step is as fast as a plane, but it keeps coming back.
        let stops: [PhotoStop] = [
            photo("shanghai-0", hours: 10, 31.2304, 121.4737),
            photo("beijing-0", hours: 11.5, 39.9042, 116.4074),
            photo("shanghai-1", hours: 13, 31.2304, 121.4737),
            photo("beijing-1", hours: 14.5, 39.9042, 116.4074),
            photo("shanghai-2", hours: 16, 31.2304, 121.4737),
            photo("beijing-2", hours: 17.5, 39.9042, 116.4074),
        ]
        XCTAssertTrue(InTransitPhotos().journeys(in: stops).isEmpty)
    }

    func testALonePhotoOutOfTheWindowOfALongFlightIsOnTheWay() {
        // The last photo at home the evening before, one over Kazakhstan in
        // the night, the next in Paris the morning after: long waits at both
        // ends, but the photo lies on the way.
        let stops: [PhotoStop] = [
            photo("home", hours: 0, 31.2304, 121.4737),
            photo("over-kazakhstan", hours: 19, 45.0, 75.0),
            photo("paris", hours: 38, 48.8566, 2.3522),
        ]
        XCTAssertEqual(InTransitPhotos().journeys(in: stops).map(\.stopIDs), [["over-kazakhstan"]])
    }

    func testTurnsBetweenTwoCitiesAfterAFlightAreNoJourney() {
        // From Guangzhou, then Shanghai and Beijing by turns: the row comes
        // back to Shanghai, so these are two people, not one trip.
        let stops: [PhotoStop] = [
            photo("guangzhou", hours: 0, 23.1291, 113.2644),
            photo("shanghai-0", hours: 3, 31.2304, 121.4737),
            photo("beijing-0", hours: 4.5, 39.9042, 116.4074),
            photo("shanghai-1", hours: 6, 31.2304, 121.4737),
            photo("beijing-1", hours: 7.5, 39.9042, 116.4074),
            photo("beijing-2", hours: 9, 39.9042, 116.4074),
        ]
        XCTAssertTrue(InTransitPhotos().journeys(in: stops).isEmpty)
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
