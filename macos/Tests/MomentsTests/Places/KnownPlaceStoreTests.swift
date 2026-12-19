import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The places the person named, kept with the library's decisions, and the
/// trips sorted again when they change. All coordinates are synthetic.
@MainActor
final class KnownPlaceStoreTests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suite = ""
    private let origin = Date(timeIntervalSince1970: 1_767_225_600)

    override func setUpWithError() throws {
        suite = "MomentsTests.KnownPlaces.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        container = nil
        super.tearDown()
    }

    /// Two months at home with four busy days somewhere else, found as one
    /// suggested trip.
    private func seed() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let trip = Trip(id: "away", name: "Trip", suggestionStatusRaw: "suggestion")
        context.insert(trip)
        for day in 0..<60 where !(30..<34).contains(day) {
            context.insert(MediaItem(id: "home-\(day)", captureDate: origin.addingTimeInterval(Double(day) * 86_400 + 43_200), latitude: 10.0, longitude: 20.0, title: "home"))
        }
        for day in 30..<34 {
            for index in 0..<6 {
                context.insert(MediaItem(
                    id: "away-\(day)-\(index)",
                    captureDate: origin.addingTimeInterval(Double(day) * 86_400 + Double(9 + index) * 3_600),
                    latitude: 15.0,
                    longitude: 25.0,
                    title: "away",
                    tripID: trip.id,
                    trip: trip
                ))
            }
        }
        try context.save()
        return context
    }

    func testNamingAPlaceSortsUntouchedTripsAgain() async throws {
        let context = try seed()
        let before = KnownPlaceStore.change(context: context, defaults: defaults) { book in
            book.add(KnownPlace(name: "Site", role: .work, centre: GeoPoint(latitude: 15.0, longitude: 25.0), addedAt: origin))
        }
        // Queued on the edit worker before `change` returns: edits asked
        // for now wait for it.
        XCTAssertFalse(BackgroundTripEdits.isIdle)
        // Found again on the edit worker; the main context sees its save.
        await KnownPlaceStore.lastRegroup?.value
        let settled: Bool = await eventually { () -> Bool in
            let trips: Int = (try? context.fetchCount(FetchDescriptor<Trip>())) ?? 1
            let items: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>())) ?? []
            return trips == 0 && items.allSatisfy { (item: MediaItem) -> Bool in item.tripID == nil && item.trip == nil }
        }
        XCTAssertTrue(settled)
        XCTAssertTrue(before.places.isEmpty)
        XCTAssertEqual(KnownPlaceStore.book(defaults: defaults).places.map(\.name), ["Site"])
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(items.allSatisfy { $0.tripID == nil && $0.trip == nil }, "time at a named work site is daily life")
        XCTAssertTrue(try context.fetch(FetchDescriptor<Trip>()).isEmpty)
    }

    func testAnswersThatChangeNoPlaceLeaveTripsAlone() throws {
        let context = try seed()
        let previous = KnownPlaceStore.lastRegroup
        KnownPlaceStore.change(context: context, defaults: defaults) { book in
            book.markAsked([GeoPoint(latitude: 15.0, longitude: 25.0)])
            book.decline(GeoPoint(latitude: 40.0, longitude: 40.0))
        }
        XCTAssertEqual(KnownPlaceStore.lastRegroup, previous, "nothing the trip finder reads changed")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>()).map(\.id), ["away"])
        XCTAssertEqual(KnownPlaceStore.book(defaults: defaults).asked.count, 1)
    }

    func testRememberingWithoutAContextOnlySaves() throws {
        let context = try seed()
        KnownPlaceStore.change(context: nil, defaults: defaults) { book in
            book.rememberNotTrip(name: "Away", centre: GeoPoint(latitude: 15.0, longitude: 25.0), now: origin)
        }
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>()).map(\.id), ["away"], "chapters already made stay")
        XCTAssertEqual(KnownPlaceStore.book(defaults: defaults).places.first?.role, .notTrip)
    }

    /// "Other…" › a usual place (owner, 2026-12-19, option A): the place is
    /// remembered, and an earlier chapter there stays through any later
    /// regrouping; one Undo takes the marks back.
    func testAUsualPlaceFromTheQuestionKeepsEarlierChapters() throws {
        let context = try seed()
        let session = TripEdits.Session(context: context, now: origin, defaults: defaults)
        let photos = try context.fetch(FetchDescriptor<MediaItem>())
        let before = KnownPlaceStore.rememberUsualPlace(
            .work, name: "Site", centre: GeoPoint(latitude: 15.0, longitude: 25.0),
            photos: photos, except: "asked", session: session, defaults: defaults
        )
        XCTAssertEqual(before?.places, [])
        XCTAssertEqual(KnownPlaceStore.book(defaults: defaults).places.map(\.role), [.work])
        XCTAssertEqual(TripAssignmentLocks.lockedIDs(defaults: defaults).count, 24, "the earlier chapter's photos are kept where they are")

        // A later change to the places groups untouched trips again.
        KnownPlaceStore.regroup(context: context, defaults: defaults, sharing: TripRegrouping.Sharing())
        let trips = try context.fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(trips.map(\.id), ["away"], "the earlier chapter stays")
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).filter { $0.tripID == "away" }.count, 24)

        TripEdits.undo(session.undo, context: context, defaults: defaults)
        XCTAssertTrue(TripAssignmentLocks.lockedIDs(defaults: defaults).isEmpty, "Undo takes the marks back")
    }

    func testOnlyTheOfferedRolesAreRemembered() throws {
        let context = try seed()
        let session = TripEdits.Session(context: context, now: origin, defaults: defaults)
        let before = KnownPlaceStore.rememberUsualPlace(
            .homeTown, name: "Site", centre: GeoPoint(latitude: 15.0, longitude: 25.0),
            photos: [], except: "asked", session: session, defaults: defaults
        )
        XCTAssertNil(before)
        XCTAssertTrue(KnownPlaceStore.book(defaults: defaults).places.isEmpty)
    }

    /// Waits up to two seconds for `condition`, letting the main run loop
    /// take in the edit worker's save meanwhile.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testStayLengthCountsAsAChange() {
        var longer = KnownPlaceBook()
        longer.setLivedThereDays(60)
        XCTAssertTrue(KnownPlaceStore.findsTripsDifferently(KnownPlaceBook(), longer))
        var asked = KnownPlaceBook()
        asked.markAsked([GeoPoint(latitude: 1, longitude: 1)])
        XCTAssertFalse(KnownPlaceStore.findsTripsDifferently(KnownPlaceBook(), asked))
    }

    func testFoundPlacesAreNamedAfterTheirCity() async throws {
        let context = try seed()
        let city = Place(id: "city", name: "Synthetic Town", kind: .city, latitude: 10.0, longitude: 20.0)
        context.insert(city)
        for item in try context.fetch(FetchDescriptor<MediaItem>()) where item.id.hasPrefix("home") {
            item.place = city
        }
        try context.save()
        let found = await KnownPlaceStore.findPlaces(items: try context.fetch(FetchDescriptor<MediaItem>()), book: KnownPlaceBook())
        let home = try XCTUnwrap(found.first { $0.candidate.centre.distance(to: GeoPoint(latitude: 10.0, longitude: 20.0)) < 25_000 })
        XCTAssertEqual(home.name, "Synthetic Town")
        XCTAssertEqual(home.candidate.suggestedRole, .home)
    }
}
