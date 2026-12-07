import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// What a chapter film's package says about the chapter's days. Synthetic
/// photos and dates only.
final class FilmPackagerTests: XCTestCase {
    /// Photos on March 2 and 4, none on the 3rd: the film's days and its
    /// photos are on day 1 and day 3, as the chapter's page numbers them, so
    /// its script never calls the 4th "Day 2".
    @MainActor
    func testTheFilmNumbersItsDaysAsTheChaptersPageDoes() throws {
        let calendar: Calendar = .current
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        let keys: [String] = ["2026-03-02", "2026-03-04"]
        var items: [TimelineItemSnapshot] = []
        for (index, key) in keys.enumerated() {
            let parts: [Int] = key.split(separator: "-").compactMap { (part: Substring) -> Int? in Int(part) }
            let noon: Date = try XCTUnwrap(calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)))
            let id: String = "synthetic-photo-\(index)"
            context.insert(MediaItem(id: id, captureDate: noon, width: 1200, height: 800, localDayKey: key))
            items.append(TimelineItemSnapshot(id: id, date: noon, tripID: "synthetic-trip", dayKey: key))
        }
        try context.save()
        let source = TimelineSourceTrip(id: "synthetic-trip", name: "Synthetic trip", itemIDs: items.map(\.id))
        let document: TimelineDocument = TimelineBuilder(calendar: calendar).build(items: items, trips: [source])
        let chapter: TimelineTrip = try XCTUnwrap(document.trips.first { (trip: TimelineTrip) -> Bool in trip.id == "synthetic-trip" })

        let prepared: FilmPackager.Prepared = try FilmPackager.prepare(
            chapter, title: "Synthetic trip", kind: "trip", isRelayOwner: true, character: nil,
            container: container, relations: PersonRelations(), knownPlaces: KnownPlaceBook()
        )

        XCTAssertEqual(prepared.input.days.map(\.day), [1, 3], "the day after one without photos is day 3, as on the chapter's page")
        XCTAssertEqual(prepared.input.photos.map(\.day), [1, 3])
        XCTAssertEqual(prepared.input.days.map(\.day), TripText.dayNumbers(chapter, calendar: calendar).values.sorted())
    }
}
