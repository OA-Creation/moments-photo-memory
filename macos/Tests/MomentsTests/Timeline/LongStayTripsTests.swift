import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// "It was one trip" on a long stay's card: the stay becomes a trip with the
/// trips made from it merged in, a shared trip stays as it is, and one Undo
/// takes it all back. Synthetic photos only.
@MainActor
final class LongStayTripsTests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Midday UTC on 2026-08-`day`.
    private func day(_ day: Int) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 8, day: day, hour: 12))!
    }

    override func setUp() {
        super.setUp()
        suiteName = "LongStayTripsTests-\(UUID().uuidString)"
        defaults = temporaryDefaults(suiteName)
    }

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    func testOneTripTakesTheStayAndItsTripsAndUndoTakesItBack() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        let outing = Trip(id: "outing", name: "Outing", startDate: day(14), endDate: day(15))
        let shared = Trip(id: "shared", name: "Shared", startDate: day(17), endDate: day(17))
        context.insert(outing)
        context.insert(shared)
        func photo(_ id: String, on date: Date, trip: Trip?) {
            context.insert(MediaItem(id: id, captureDate: date, title: id, tripID: trip?.id, trip: trip))
        }
        photo("stay-1", on: day(10), trip: nil)
        photo("stay-2", on: day(12), trip: nil)
        photo("outing-1", on: day(14), trip: outing)
        photo("outing-2", on: day(15), trip: outing)
        photo("shared-1", on: day(17), trip: shared)
        photo("after", on: day(25), trip: nil)
        try context.save()

        let document: TimelineDocument = TimelineBuilder(calendar: utc).build(
            items: [TimelineItemSnapshot(id: "stay-1", date: day(10), latitude: nil, longitude: nil, tripID: "stay.x")],
            trips: [TimelineSourceTrip(id: "stay.x", name: "Stay", itemIDs: ["stay-1"])]
        )
        let built: TimelineTrip = try XCTUnwrap(document.trips.first { (trip: TimelineTrip) -> Bool in trip.id == "stay.x" })
        let stay = LongStayChapter(
            id: "stay.x",
            trip: built,
            placeName: "Eastvale",
            outings: [
                LongStayOuting(id: "shared", name: "Shared", startDate: day(17), endDate: day(17), photoCount: 1),
                LongStayOuting(id: "outing", name: "Outing", startDate: day(14), endDate: day(15), photoCount: 2)
            ],
            outingPhotoIDs: ["shared-1", "outing-1", "outing-2"],
            weeks: [],
            looksLikeTravel: true,
            firstDate: day(10),
            lastDate: day(20)
        )
        let session = TripEdits.Session(context: context, calendar: utc, defaults: defaults)

        LongStayFinder.makeTrips(
            of: [stay],
            tripsByID: ["outing": outing, "shared": shared],
            sharing: TripRegrouping.Sharing(tripIDs: ["shared"]),
            session: session,
            locked: []
        )

        func tripIDs() throws -> [String: String] {
            var found: [String: String] = [:]
            for item in try context.fetch(FetchDescriptor<MediaItem>()) {
                found[item.id] = item.tripID ?? "none"
            }
            return found
        }
        let after: [String: String] = try tripIDs()
        let made: String = try XCTUnwrap(after["stay-1"])
        XCTAssertNotEqual(made, "none")
        XCTAssertEqual(after["stay-2"], made)
        XCTAssertEqual(after["outing-1"], made, "the trip made from the stay is part of it now")
        XCTAssertEqual(after["outing-2"], made)
        XCTAssertEqual(after["shared-1"], "shared", "a shared trip stays as it is")
        XCTAssertEqual(after["after"], "none")
        let names: Set<String> = Set(try context.fetch(FetchDescriptor<Trip>()).map(\.id))
        XCTAssertFalse(names.contains("outing"))
        XCTAssertTrue(names.contains("shared"))

        TripEdits.undo(session.undo, context: context, defaults: defaults)
        let undone: [String: String] = try tripIDs()
        XCTAssertEqual(undone["stay-1"], "none")
        XCTAssertEqual(undone["stay-2"], "none")
        XCTAssertEqual(undone["outing-1"], "outing")
        XCTAssertEqual(undone["outing-2"], "outing")
        XCTAssertEqual(undone["shared-1"], "shared")
        let left: Set<String> = Set(try context.fetch(FetchDescriptor<Trip>()).map(\.id))
        XCTAssertEqual(left, ["outing", "shared"])
    }

    /// Regrouping, imports and the judge leave it alone, as one shared with
    /// the partner; its being shared with friends says nothing about them.
    @MainActor
    func testAChapterSharedWithFriendsCountsAsTouched() {
        let trip = Trip(id: "friends", name: "Friends", updatedAt: .now, suggestionStatusRaw: "suggestion")
        func isTouched(_ sharing: TripRegrouping.Sharing) -> Bool {
            TripRegrouping.isTouched(trip, items: [], remembered: [], covered: [], locked: [], sharing: sharing)
        }
        XCTAssertFalse(isTouched(TripRegrouping.Sharing()))
        let sharing = TripRegrouping.Sharing(friendsTripIDs: ["friends"])
        XCTAssertTrue(isTouched(sharing))
        XCTAssertFalse(TripRegrouping.isShared(trip, items: [], sharing: sharing))
    }
}
