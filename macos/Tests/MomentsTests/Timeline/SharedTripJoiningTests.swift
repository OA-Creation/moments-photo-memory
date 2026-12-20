import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Her own photos and a trip he shared with her, on her Mac, with synthetic
/// data near 0,0: which trips came from his Mac, her photos joining it with
/// Undo, "No thanks", taking hers back out, and edits that never move his.
@MainActor
final class SharedTripJoiningTests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// 2026-08-`day` at `hour` UTC.
    private func day(_ day: Int, hour: Int = 12) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 8, day: day, hour: hour))!
    }

    override func setUp() {
        super.setUp()
        suiteName = "SharedTripJoiningTests-\(UUID().uuidString)"
        defaults = temporaryDefaults(suiteName)
    }

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    private func session(_ context: ModelContext) -> TripEdits.Session {
        TripEdits.Session(context: context, calendar: utc, defaults: defaults)
    }

    /// A photo near 0,0 on 2026-08-`on`; `his` marks one from the other Mac.
    @discardableResult
    private func photo(_ id: String, on date: Int, hour: Int = 12, trip: Trip?, his: Bool = false, in context: ModelContext) -> MediaItem {
        let item = MediaItem(
            id: id, captureDate: day(date, hour: hour), latitude: 0.01, longitude: 0.01,
            width: 4000, height: 3000, title: id, tripID: trip?.id, trip: trip, localDayKey: String(format: "2026-08-%02d", date)
        )
        if his { item.sourceRaw = SyncModelCoding.sharedSourceRaw }
        context.insert(item)
        return item
    }

    private func items(_ context: ModelContext) throws -> [MediaItem] {
        try context.fetch(FetchDescriptor<MediaItem>())
    }

    private func tripID(of id: String, in context: ModelContext) throws -> String? {
        try items(context).first { $0.id == id }?.tripID
    }

    private func trips(_ context: ModelContext) throws -> [Trip] {
        try context.fetch(FetchDescriptor<Trip>())
    }

    /// The offers on her Mac, worked out as the Trips page does: from what
    /// is saved, in a context of their own.
    private func offers(_ context: ModelContext) async throws -> [String: JoinSuggestion] {
        try context.save()
        let container = try XCTUnwrap(self.container)
        let declined = SharedTripJoining.declined(defaults: defaults)
        let found = await SharedTripJoining.find(in: container, sharedOut: [], declined: declined)
        XCTAssertEqual(found?.received, ["t1"])
        return found?.offers ?? [:]
    }

    /// His trip t1 (10th–12th, two photos) and her own trip with three
    /// photos of the same days.
    private func seed(_ context: ModelContext) throws -> (his: Trip, hers: Trip) {
        let his = Trip(id: "t1", name: "Seaside", startDate: day(10, hour: 0), endDate: day(12, hour: 23))
        let hers = Trip(id: "her-trip", name: "Beach", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        context.insert(his)
        context.insert(hers)
        photo("m1", on: 10, trip: his, his: true, in: context)
        photo("m2", on: 12, trip: his, his: true, in: context)
        photo("h1", on: 10, hour: 14, trip: hers, in: context)
        photo("h2", on: 11, trip: hers, in: context)
        photo("h3", on: 11, hour: 15, trip: hers, in: context)
        try context.save()
        return (his, hers)
    }

    // MARK: Received trips and offers

    func testNothingIsReceivedOrOfferedWhenThisMacSharesTheTrip() async throws {
        let context = try makeContext()
        _ = try seed(context)
        let container = try XCTUnwrap(self.container)
        let found = await SharedTripJoining.find(in: container, sharedOut: ["t1"], declined: [:])
        XCTAssertEqual(found, SharedTripJoining.Found())
    }

    func testATripHoldingHisPhotosIsReceivedUnlessThisMacSharesIt() throws {
        let context = try makeContext()
        let trips = try seed(context)
        let all = try items(context)
        let tripsList: [Trip] = [trips.his, trips.hers]
        XCTAssertEqual(SharedTripJoining.receivedTripIDs(items: all, trips: tripsList, sharedOut: []), ["t1"])
        XCTAssertEqual(SharedTripJoining.receivedTripIDs(items: all, trips: tripsList, sharedOut: ["t1"]), [], "on his Mac his own shared trip is not received")
    }

    func testHerPhotosOfTheSameDaysAreOfferedForHisTrip() async throws {
        let context = try makeContext()
        _ = try seed(context)
        let found = try await offers(context)
        XCTAssertEqual(found["t1"]?.photoIDs, ["h1", "h2", "h3"])
        XCTAssertEqual(found["t1"]?.emptiedTripIDs, ["her-trip"])
    }

    func testNoThanksIsRememberedForThesePhotos() async throws {
        let context = try makeContext()
        _ = try seed(context)
        let first = try await offers(context)
        let offer = try XCTUnwrap(first["t1"])
        SharedTripJoining.decline(offer, defaults: defaults)
        let again = try await offers(context)
        XCTAssertNil(again["t1"])
    }

    func testHerPhotosAlreadyInHisTripDoNotWidenWhatIsOffered() async throws {
        let context = try makeContext()
        let trips = try seed(context)
        // Her photo from the 9th is in his trip already; her loose photo of
        // the 9th is not offered because of it: his photos start on the 10th.
        photo("early", on: 9, trip: trips.his, in: context)
        photo("loose", on: 9, hour: 15, trip: nil, in: context)
        try context.save()
        let found = try await offers(context)
        XCTAssertEqual(found["t1"]?.photoIDs, ["h1", "h2", "h3"])
    }

    func testOnlyPhotosNearHisDaysAndTheirWholeTripsAreGathered() throws {
        let context = try makeContext()
        _ = try seed(context)
        let far = Trip(id: "far-trip", name: "Spring", startDate: day(1, hour: 0), endDate: day(2, hour: 23))
        context.insert(far)
        photo("spring", on: 1, trip: far, in: context)
        photo("later", on: 25, trip: nil, in: context)
        // A trip of hers that starts on his last day counts whole.
        let long = Trip(id: "long-trip", name: "Road", startDate: day(12, hour: 0), endDate: day(20, hour: 23))
        context.insert(long)
        photo("road-1", on: 12, hour: 18, trip: long, in: context)
        photo("road-2", on: 20, trip: long, in: context)
        try context.save()
        let live: [MediaItem] = try items(context)
        let all: [Trip] = try trips(context)
        let gathered = SharedTripJoining.inputs(items: live, trips: all, received: ["t1"])
        XCTAssertEqual(gathered.shared.map(\.tripID), ["t1"])
        XCTAssertEqual(Set(gathered.shared[0].photos.map(\.id)), ["m1", "m2"], "his photos only")
        XCTAssertEqual(Set(gathered.mine.map(\.id)), ["h1", "h2", "h3", "road-1", "road-2"])
    }

    func testPhotosSheTookOutAreNotOfferedAgain() async throws {
        let context = try makeContext()
        let trips = try seed(context)
        let found = try await offers(context)
        let offer = try XCTUnwrap(found["t1"])
        SharedTripJoining.join(offer, into: trips.his, session: session(context))
        SharedTripJoining.takeOutOwnPhotos(from: trips.his, session: session(context), defaults: defaults)
        let again = try await offers(context)
        XCTAssertNil(again["t1"])
    }

    func testADayOfHersTakenOutOfHisTripIsNotOfferedAgain() async throws {
        let context = try makeContext()
        let trips = try seed(context)
        TripEdits.add(["h1"], to: trips.his, session: session(context), keepsTarget: true)
        SharedTripJoining.removeDay("2026-08-10", from: trips.his, session: session(context), defaults: defaults)
        XCTAssertNil(try tripID(of: "h1", in: context))
        XCTAssertEqual(try tripID(of: "m1", in: context), "t1", "his photo of that day stays")
        XCTAssertEqual(trips.his.startDate, day(10, hour: 0), "his trip keeps its dates")
        let again = try await offers(context)
        XCTAssertEqual(again["t1"]?.photoIDs, ["h2", "h3"])
    }

    // MARK: Joining

    func testJoiningMergesHerTripIntoHisAndUndoBringsItBack() async throws {
        let context = try makeContext()
        let trips = try seed(context)
        let edit = session(context)
        let found = try await offers(context)
        let offer = try XCTUnwrap(found["t1"])
        let joined = SharedTripJoining.join(offer, into: trips.his, session: edit)

        XCTAssertEqual(joined, 3)
        for id in ["h1", "h2", "h3", "m1", "m2"] {
            XCTAssertEqual(try tripID(of: id, in: context), "t1", id)
        }
        XCTAssertFalse(try self.trips(context).contains { $0.id == "her-trip" }, "her trip merged into his")

        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        for id in ["h1", "h2", "h3"] {
            XCTAssertEqual(try tripID(of: id, in: context), "her-trip", id)
        }
        XCTAssertEqual(try tripID(of: "m1", in: context), "t1")
    }

    func testJoiningLeavesHerDeletedPhotosAndScreenshotsOutOfHisTrip() async throws {
        let context = try makeContext()
        let trips = try seed(context)
        let deleted = photo("deleted", on: 11, hour: 16, trip: trips.hers, in: context)
        deleted.deletedAt = day(13)
        let screenshot = photo("screenshot", on: 11, hour: 17, trip: trips.hers, in: context)
        screenshot.isScreenshot = true
        try context.save()
        let edit = session(context)
        let found = try await offers(context)
        let offer = try XCTUnwrap(found["t1"])
        XCTAssertEqual(offer.emptiedTripIDs, ["her-trip"])
        let joined = SharedTripJoining.join(offer, into: trips.his, session: edit)

        XCTAssertEqual(joined, 3, "the notice counts only the photos offered")
        XCTAssertNil(try tripID(of: "deleted", in: context), "never shared")
        XCTAssertNil(try tripID(of: "screenshot", in: context), "never shared")
        XCTAssertFalse(try self.trips(context).contains { $0.id == "her-trip" })

        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        XCTAssertEqual(try tripID(of: "deleted", in: context), "her-trip")
        XCTAssertEqual(try tripID(of: "screenshot", in: context), "her-trip")
    }

    func testAPhotoAddedToHerTripAfterTheOfferKeepsHerTrip() async throws {
        let context = try makeContext()
        let trips = try seed(context)
        let found = try await offers(context)
        let offer = try XCTUnwrap(found["t1"])
        photo("new", on: 11, hour: 18, trip: trips.hers, in: context)
        try context.save()
        let joined = SharedTripJoining.join(offer, into: trips.his, session: session(context))

        XCTAssertEqual(joined, 3)
        XCTAssertEqual(try tripID(of: "new", in: context), "her-trip", "only offered photos move")
        XCTAssertTrue(try self.trips(context).contains { $0.id == "her-trip" })
    }

    func testJoiningKeepsHisTripsNameAndDatesAndUndoKeepsHisLaterRename() async throws {
        let context = try makeContext()
        let trips = try seed(context)
        // Her photo of the 9th joins with the rest of her trip.
        photo("h0", on: 9, trip: trips.hers, in: context)
        try context.save()
        let edit = session(context)
        let found = try await offers(context)
        let offer = try XCTUnwrap(found["t1"])
        XCTAssertTrue(offer.photoIDs.contains("h0"))
        SharedTripJoining.join(offer, into: trips.his, session: edit)

        XCTAssertEqual(trips.his.name, "Seaside")
        XCTAssertEqual(trips.his.startDate, day(10, hour: 0), "his dates are his")
        XCTAssertEqual(trips.his.endDate, day(12, hour: 23))
        XCTAssertNil(trips.his.updatedBy)

        // He renames it on his Mac; then she undoes the join.
        trips.his.overrideName = "Our seaside"
        try context.save()
        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        XCTAssertEqual(trips.his.overrideName, "Our seaside")
    }

    func testTakingHerPhotosOutLeavesHisAndMakesATripOfHerOwn() throws {
        let context = try makeContext()
        let trips = try seed(context)
        TripEdits.add(["h1", "h2"], to: trips.his, session: session(context), keepsTarget: true)

        let own = SharedTripJoining.takeOutOwnPhotos(from: trips.his, session: session(context), defaults: defaults)
        let ownID = try XCTUnwrap(own?.id)
        XCTAssertEqual(try tripID(of: "h1", in: context), ownID)
        XCTAssertEqual(try tripID(of: "h2", in: context), ownID)
        XCTAssertEqual(try tripID(of: "m1", in: context), "t1")
        XCTAssertEqual(try tripID(of: "m2", in: context), "t1")
    }

    // MARK: His photos never move here

    func testNewDatesNeverMoveHisPhotos() throws {
        let context = try makeContext()
        let trips = try seed(context)
        // Narrowed to the 10th: his photo on the 12th stays.
        _ = TripEdits.changeDates(of: trips.his, start: day(10), end: day(10), session: session(context), locked: [])
        XCTAssertEqual(try tripID(of: "m2", in: context), "t1")
    }

    func testTakingADayOutLeavesHisPhotosOfThatDay() throws {
        let context = try makeContext()
        let trips = try seed(context)
        TripEdits.add(["h1"], to: trips.his, session: session(context))
        TripEdits.removeDay("2026-08-10", from: trips.his, session: session(context))
        XCTAssertNil(try tripID(of: "h1", in: context), "her photo of that day leaves")
        XCTAssertEqual(try tripID(of: "m1", in: context), "t1", "his stays")
    }

    func testSplittingNeverLeavesTheOtherPersonsPhotosBehind() throws {
        let context = try makeContext()
        let trips = try seed(context)
        TripEdits.add(["h2"], to: trips.his, session: session(context))
        XCTAssertNil(TripEdits.split(trips.his, at: "2026-08-11", session: session(context)), "his photo of the 12th would be cut off")
        XCTAssertEqual(try tripID(of: "h2", in: context), "t1")

        photo("h9", on: 13, trip: trips.his, in: context)
        try context.save()
        let part = TripEdits.split(trips.his, at: "2026-08-13", session: session(context))
        XCTAssertEqual(try tripID(of: "h9", in: context), part?.id, "after his last day a split is fine")
        XCTAssertEqual(try tripID(of: "m2", in: context), "t1")
    }

    func testTheDaysHoldingWhosePhotos() throws {
        let context = try makeContext()
        let trips = try seed(context)
        TripEdits.add(["h2"], to: trips.his, session: session(context), keepsTarget: true)
        let days = SharedTripJoining.days(of: trips.his)
        XCTAssertEqual(days.own, ["2026-08-11"])
        XCTAssertEqual(days.othersLast, "2026-08-12")
    }
}
