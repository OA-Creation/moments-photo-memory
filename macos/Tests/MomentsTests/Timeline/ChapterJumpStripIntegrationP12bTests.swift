import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class ChapterJumpStripIntegrationP12bTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(day offset: Int) -> Date {
        let base = Date(timeIntervalSince1970: 1_785_542_400) // 2026-08-01T00:00:00Z
        return utc.date(byAdding: .day, value: offset, to: base)!
    }

    private func makeDay(
        id: String,
        offset: Int,
        places: [(id: String, name: String?, city: String?, itemIDs: [String])]
    ) -> TimelineDay {
        let dayDate = date(day: offset)
        let events: [TimelineEvent] = places.map { entry in
            let items = entry.itemIDs.map { TimelineItemSnapshot(id: $0, date: dayDate) }
            return .place(TimelinePlace(
                id: entry.id,
                date: dayDate,
                name: entry.name,
                cityName: entry.city,
                items: items
            ))
        }
        return TimelineDay(id: id, date: dayDate, events: events, memoryKey: String(format: "2026-08-%02d", offset + 1))
    }

    func testShortTripWithMultipleLandmarksInOneCityHidesJumpStrip() {
        let days = [
            makeDay(id: "t1|day|1", offset: 0, places: [
                ("p1", "Alfama", "Lisbon", ["i1"]),
                ("p2", "Belem Tower", "Lisbon", ["i2"]),
            ]),
            makeDay(id: "t1|day|2", offset: 1, places: [
                ("p3", "Chiado", "Lisbon", ["i3"]),
                ("p4", "LX Factory", "Lisbon", ["i4"]),
            ]),
        ]
        let trip = TimelineTrip(id: "t1", name: "Lisbon Weekend", days: days, startDate: date(day: 0))
        let numbers = TripText.dayNumbers(trip, calendar: utc)

        XCTAssertNil(TripJumpStripAdapter.build(trip: trip, dayNumbers: numbers, locale: Locale(identifier: "en_US")))
    }

    func testMultiCityTripProducesChronologicalCityPillsMappedToFirstDayIDs() throws {
        let days = [
            makeDay(id: "t2|day|1", offset: 0, places: [("p1", "Alfama", "Lisbon", ["i1"])]),
            makeDay(id: "t2|day|2", offset: 1, places: [("p2", "Chiado", "Lisbon", ["i2"])]),
            makeDay(id: "t2|day|3", offset: 3, places: [("p3", "Ribeira", "Porto", ["i3"])]),
            makeDay(id: "t2|day|4", offset: 6, places: [("p4", "Pena Palace", "Sintra", ["i4"])]),
            makeDay(id: "t2|day|5", offset: 7, places: [("p5", "Airport", "Lisbon", ["i5"])]),
        ]
        let trip = TimelineTrip(id: "t2", name: "Portugal", days: days, startDate: date(day: 0))
        let numbers = TripText.dayNumbers(trip, calendar: utc)

        let strip = try XCTUnwrap(
            TripJumpStripAdapter.build(trip: trip, dayNumbers: numbers, locale: Locale(identifier: "en_US"))
        )
        XCTAssertEqual(strip.mode, .cities)
        XCTAssertEqual(strip.pills.map(\.title), ["Lisbon", "Porto", "Sintra"])
        XCTAssertEqual(strip.pills.map(\.targetDayID), ["t2|day|1", "t2|day|3", "t2|day|4"])
        XCTAssertEqual(strip.pills.map(\.dayNumber), [1, 4, 7])
    }

    func testTenDaySingleCityTripProducesDayJumpPills() throws {
        let days = (0..<10).map { offset in
            makeDay(id: "t3|day|\(offset + 1)", offset: offset, places: [
                ("p-\(offset)", "Spot \(offset + 1)", "Kyoto", ["i-\(offset)"])
            ])
        }
        let trip = TimelineTrip(id: "t3", name: "Kyoto Stay", days: days, startDate: date(day: 0))
        let numbers = TripText.dayNumbers(trip, calendar: utc)

        let strip = try XCTUnwrap(
            TripJumpStripAdapter.build(trip: trip, dayNumbers: numbers, locale: Locale(identifier: "en_US"))
        )
        XCTAssertEqual(strip.mode, .days)
        XCTAssertEqual(strip.pills.count, 10)
        XCTAssertEqual(strip.pills.first?.targetDayID, "t3|day|1")
        XCTAssertEqual(strip.pills.last?.targetDayID, "t3|day|10")
        XCTAssertEqual(strip.pills.last?.dayNumber, 10)
    }

    func testActiveFilterHidesStripWhenVisibleDaysDropBelowThreshold() {
        let days = [
            makeDay(id: "t4|day|1", offset: 0, places: [("p1", "Alfama", "Lisbon", ["i1"])]),
            makeDay(id: "t4|day|2", offset: 1, places: [("p2", "Ribeira", "Porto", ["i2"])]),
            makeDay(id: "t4|day|3", offset: 2, places: [("p3", "Pena", "Sintra", ["i3"])]),
        ]
        let trip = TimelineTrip(id: "t4", name: "Portugal", days: days, startDate: date(day: 0))
        let numbers = TripText.dayNumbers(trip, calendar: utc)

        XCTAssertNotNil(TripJumpStripAdapter.build(trip: trip, dayNumbers: numbers, passing: nil))
        XCTAssertNil(TripJumpStripAdapter.build(trip: trip, dayNumbers: numbers, passing: ["i1", "i2"]))
    }
}
