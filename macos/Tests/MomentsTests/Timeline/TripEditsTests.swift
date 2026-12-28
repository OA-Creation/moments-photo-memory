import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class TripEditsTests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Midday UTC on 2026-08-`day`.
    private func day(_ day: Int, hour: Int = 12) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 8, day: day, hour: hour))!
    }

    override func setUp() {
        super.setUp()
        suiteName = "TripEditsTests-\(UUID().uuidString)"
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

    @discardableResult
    private func photo(_ id: String, on date: Date?, trip: Trip?, in context: ModelContext) -> MediaItem {
        let item = MediaItem(id: id, captureDate: date, title: id, tripID: trip?.id, trip: trip)
        context.insert(item)
        return item
    }

    private func session(_ context: ModelContext, continuing undo: TripEdits.Undo = TripEdits.Undo()) -> TripEdits.Session {
        TripEdits.Session(context: context, calendar: utc, defaults: defaults, continuing: undo)
    }

    private func tripID(of id: String, in context: ModelContext) throws -> String? {
        try context.fetch(FetchDescriptor<MediaItem>()).first { $0.id == id }?.tripID
    }

    private func relatedTripID(of id: String, in context: ModelContext) throws -> String? {
        try context.fetch(FetchDescriptor<MediaItem>()).first { $0.id == id }?.trip?.id
    }

    // MARK: Plan

    func testPlanJoinsFreePhotosLeavesOutsideOnesAndOffersOtherTrips() {
        let plan = TripEdits.plan(tripID: "t", first: "2026-08-10", last: "2026-08-12", members: [
            .init(id: "in-free", dayKey: "2026-08-11", tripID: nil, isLocked: false),
            .init(id: "in-mine", dayKey: "2026-08-10", tripID: "t", isLocked: false),
            .init(id: "out-mine", dayKey: "2026-08-13", tripID: "t", isLocked: false),
            .init(id: "in-other", dayKey: "2026-08-12", tripID: "o", isLocked: false),
            .init(id: "locked-out", dayKey: "2026-08-20", tripID: "t", isLocked: true),
            .init(id: "locked-free", dayKey: "2026-08-11", tripID: nil, isLocked: true),
            .init(id: "undated", dayKey: nil, tripID: "t", isLocked: false),
        ])
        XCTAssertEqual(plan.joining, ["in-free"])
        XCTAssertEqual(plan.leaving, ["out-mine"])
        XCTAssertEqual(plan.elsewhere, ["o": ["in-other"]])
    }

    /// Days follow the photo's own local day, not the Mac's time zone.
    func testDaysFollowThePhotosLocalDay() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        context.insert(trip)
        let late = photo("late", on: day(11, hour: 23), trip: trip, in: context)
        late.localDayKey = "2026-08-12"
        photo("a", on: day(10), trip: trip, in: context)
        try context.save()

        TripEdits.removeDay("2026-08-12", from: trip, session: session(context))
        XCTAssertNil(try tripID(of: "late", in: context))
        XCTAssertEqual(try tripID(of: "a", in: context), "t")
    }

    func testPhotosOfAVanishedTripCountAsFree() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10), endDate: day(10))
        context.insert(trip)
        let stray = photo("stray", on: day(11), trip: nil, in: context)
        stray.tripID = "gone"
        try context.save()
        let outcome = TripEdits.changeDates(of: trip, start: day(10), end: day(11), session: session(context), locked: [])
        XCTAssertEqual(outcome.joined, 1)
        XCTAssertTrue(outcome.elsewhere.isEmpty)
    }

    // MARK: Old screenshots

    /// Screenshots imported before they were skipped on import are shown
    /// nowhere: an edit neither counts nor moves them.
    func testEditsLeaveOldScreenshotsAlone() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        context.insert(trip)
        photo("a", on: day(10), trip: trip, in: context)
        photo("shot-in-trip", on: day(10), trip: trip, in: context).isScreenshot = true
        photo("free", on: day(12), trip: nil, in: context)
        photo("shot-free", on: day(12), trip: nil, in: context).isScreenshot = true
        try context.save()

        let outcome = TripEdits.changeDates(of: trip, start: day(11), end: day(12), session: session(context), locked: [])
        XCTAssertEqual(outcome.joined, 1)
        XCTAssertEqual(outcome.left, 1)
        XCTAssertEqual(try tripID(of: "free", in: context), "t")
        XCTAssertNil(try tripID(of: "shot-free", in: context))
        XCTAssertEqual(try tripID(of: "shot-in-trip", in: context), "t", "an old screenshot is not moved")

        let group = TripEdits.createChapter(named: "Chapter", type: .celebration, symbol: nil, start: day(10), end: day(12), session: session(context))
        let memberIDs = TripEdits.memberIDs(of: group, context: context)
        XCTAssertFalse(memberIDs.contains("shot-free"))
        XCTAssertFalse(memberIDs.contains("shot-in-trip"))
        XCTAssertTrue(memberIDs.contains("free"))
    }

    // MARK: Dates

    func testChangingDatesResortsPhotosAndUndoPutsEverythingBack() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "Trip 2026-08-10", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        let other = Trip(id: "o", name: "Other", startDate: day(13), endDate: day(14))
        context.insert(trip)
        context.insert(other)
        photo("a", on: day(10), trip: trip, in: context)
        photo("b", on: day(11), trip: trip, in: context)
        photo("free", on: day(12), trip: nil, in: context)
        photo("theirs", on: day(13), trip: other, in: context)
        photo("far", on: day(20), trip: nil, in: context)
        try context.save()

        let outcome = TripEdits.changeDates(of: trip, start: day(11), end: day(13), session: session(context), locked: [])
        XCTAssertEqual(outcome.joined, 1)
        XCTAssertEqual(outcome.left, 1)
        XCTAssertEqual(outcome.elsewhere.map(\.tripID), ["o"])
        XCTAssertNil(try tripID(of: "a", in: context))
        XCTAssertEqual(try tripID(of: "free", in: context), "t")
        XCTAssertEqual(try tripID(of: "theirs", in: context), "o", "Another trip's photos stay until asked")
        XCTAssertNil(try tripID(of: "far", in: context))
        XCTAssertEqual(trip.startDate, day(11, hour: 0))

        // "Move them here", then one Undo for both.
        let adopting = session(context, continuing: outcome.undo)
        TripEdits.add(outcome.elsewhere.flatMap(\.itemIDs), to: trip, session: adopting)
        XCTAssertEqual(try tripID(of: "theirs", in: context), "t")

        TripEdits.undo(adopting.undo, context: context, defaults: defaults)
        XCTAssertEqual(try tripID(of: "a", in: context), "t")
        XCTAssertNil(try tripID(of: "free", in: context))
        XCTAssertEqual(try tripID(of: "theirs", in: context), "o")
        XCTAssertEqual(trip.startDate, day(10, hour: 0))
        XCTAssertEqual(trip.name, "Trip 2026-08-10")
        XCTAssertFalse(TripAssignmentLocks.isLocked("theirs", defaults: defaults), "Undo also forgets the lock it added")
    }

    func testLockedPhotosNeverMoveWithTheDates() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10), endDate: day(11))
        context.insert(trip)
        photo("placed", on: day(10), trip: trip, in: context)
        photo("kept-out", on: day(11), trip: nil, in: context)
        try context.save()

        _ = TripEdits.changeDates(of: trip, start: day(11), end: day(12), session: session(context), locked: ["placed", "kept-out"])
        XCTAssertEqual(try tripID(of: "placed", in: context), "t")
        XCTAssertNil(try tripID(of: "kept-out", in: context))
    }

    func testATypedNameStaysWhenTheDatesChange() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "auto", startDate: day(10), endDate: day(11), overrideName: "Our honeymoon")
        context.insert(trip)
        photo("a", on: day(10), trip: trip, in: context)
        try context.save()
        _ = TripEdits.changeDates(of: trip, start: day(9), end: day(11), session: session(context), locked: [])
        XCTAssertEqual(trip.effectiveName, "Our honeymoon")
    }

    // MARK: By hand

    func testSplitStartsANewTripAndUndoRemovesIt() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(13, hour: 23))
        context.insert(trip)
        for (index, date) in [day(10), day(11), day(12), day(13)].enumerated() {
            photo("p\(index)", on: date, trip: trip, in: context)
        }
        try context.save()

        let edit = session(context)
        let part = try XCTUnwrap(TripEdits.split(trip, at: "2026-08-12", session: edit))
        XCTAssertEqual(try tripID(of: "p1", in: context), "t")
        XCTAssertEqual(try tripID(of: "p2", in: context), part.id)
        XCTAssertEqual(try tripID(of: "p3", in: context), part.id)
        XCTAssertEqual(trip.endDate, TripEdits.endOfDay(day(11), calendar: utc))
        XCTAssertEqual(part.startDate, day(12, hour: 0))

        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>()).map(\.id), ["t"])
        XCTAssertEqual(try tripID(of: "p3", in: context), "t")
        XCTAssertEqual(try relatedTripID(of: "p3", in: context), "t", "The photo's trip relationship came back too")
        XCTAssertEqual(trip.endDate, day(13, hour: 23))
    }

    /// The chapters the words about a day belong to now.
    private func chapters(_ memory: CollectionMemory) -> [String] { SourceNotes.trips(memory.sourceNoteID) }

    func testWordsTypedAboutADayFollowASplitAndADelete() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        context.insert(trip)
        photo("a", on: day(10), trip: trip, in: context)
        photo("b", on: day(11), trip: trip, in: context)
        let words: [CollectionMemory] = ["2026-08-10", "2026-08-11"].map { (key: String) -> CollectionMemory in
            CollectionMemory(scope: .day, scopeKey: key, text: "Rain", sourceNoteID: SourceNotes.chapters(["t"]))
        }
        for memory in words { context.insert(memory) }
        try context.save()
        XCTAssertEqual(TripRegrouping.rememberedTripIDs(context: context), ["t"], "Regrouping leaves their chapter alone")

        let splitting = session(context)
        let part = try XCTUnwrap(TripEdits.split(trip, at: "2026-08-11", session: splitting))
        XCTAssertEqual(words.map(chapters), [["t"], [part.id]])
        TripEdits.undo(splitting.undo, context: context, defaults: defaults)
        XCTAssertEqual(words.map(chapters), [["t"], ["t"]])

        // Changed in the new part before Undo: the new words stay with the writer.
        let again = session(context)
        let second = try XCTUnwrap(TripEdits.split(trip, at: "2026-08-11", session: again))
        words[1].rewrite("Rain, secret", inChapter: second.id)
        TripEdits.undo(again.undo, context: context, defaults: defaults)
        XCTAssertEqual(words.map(chapters), [["t"], ["t", second.id].sorted()])
        words[1].sourceNoteID = SourceNotes.chapters(["t"])

        let deleting = session(context)
        TripEdits.delete(trip, session: deleting)
        XCTAssertEqual(words.map { SourceNotes.ids($0.sourceNoteID) }, [["deleted"], ["deleted"]])
        TripEdits.undo(deleting.undo, context: context, defaults: defaults)
        XCTAssertEqual(words.map(chapters), [["t"], ["t"]])
    }

    func testSplitOnTheFirstDayDoesNothing() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t")
        context.insert(trip)
        photo("a", on: day(10), trip: trip, in: context)
        photo("b", on: day(11), trip: trip, in: context)
        try context.save()
        XCTAssertNil(TripEdits.split(trip, at: "2026-08-10", session: session(context)))
    }

    func testMergeMovesPhotosAndMemoriesAndUndoBringsTheTripBack() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10), endDate: day(11))
        let other = Trip(id: "o", name: "Other", startDate: day(14), endDate: day(15), overrideName: "Lisbon")
        context.insert(trip)
        context.insert(other)
        photo("a", on: day(10), trip: trip, in: context)
        photo("b", on: day(15), trip: other, in: context)
        let memory = CollectionMemory(scope: .trip, scopeKey: "o", text: "Tram 28")
        context.insert(memory)
        let day15 = CollectionMemory(scope: .day, scopeKey: "2026-05-15", text: "Rain", sourceNoteID: SourceNotes.chapters(["o"]))
        context.insert(day15)
        try context.save()

        let edit = session(context)
        TripEdits.merge(other, into: trip, session: edit)
        XCTAssertEqual(day15.sourceNoteID, "kept:2*trip:o>trip:t", "Words about a day follow the chapter they were typed in")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>()).map(\.id), ["t"])
        XCTAssertEqual(try tripID(of: "b", in: context), "t")
        XCTAssertEqual(try relatedTripID(of: "b", in: context), "t", "Deleting the merged trip kept the photo's new trip")
        XCTAssertEqual(memory.scopeKey, "t")
        XCTAssertEqual(trip.endDate, day(15))

        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        let restored = try XCTUnwrap(try context.fetch(FetchDescriptor<Trip>()).first { $0.id == "o" })
        XCTAssertEqual(restored.effectiveName, "Lisbon")
        XCTAssertEqual(try tripID(of: "b", in: context), "o")
        XCTAssertEqual(memory.scopeKey, "o")
        XCTAssertEqual(day15.sourceNoteID, "kept:3*trip:o", "Back in its chapter, and a copy from before the Undo does not undo it")
        XCTAssertEqual(trip.endDate, day(11))
    }

    func testRemovingTheLastDayShrinksTheTripAndLocksItsPhotos() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(12, hour: 23))
        context.insert(trip)
        photo("a", on: day(10), trip: trip, in: context)
        photo("b", on: day(11), trip: trip, in: context)
        photo("c", on: day(12), trip: trip, in: context)
        try context.save()

        TripEdits.removeDay("2026-08-12", from: trip, session: session(context))
        XCTAssertNil(try tripID(of: "c", in: context))
        XCTAssertEqual(trip.endDate, TripEdits.endOfDay(day(11), calendar: utc))
        XCTAssertTrue(TripAssignmentLocks.isLocked("c", defaults: defaults), "A day taken out by hand stays out")
    }

    func testAddingADayStretchesTheDates() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        context.insert(trip)
        photo("a", on: day(10), trip: trip, in: context)
        photo("before", on: day(8), trip: nil, in: context)
        try context.save()

        TripEdits.add(["before"], to: trip, session: session(context))
        XCTAssertEqual(try tripID(of: "before", in: context), "t")
        XCTAssertEqual(trip.startDate, day(8, hour: 0))
    }

    /// Many photos added at once are all locked; Undo takes off only the
    /// locks this edit added.
    func testAddingManyPhotosLocksEachAndUndoKeepsOlderLocks() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        let other = Trip(id: "o", name: "o", startDate: day(14, hour: 0), endDate: day(15, hour: 23))
        context.insert(trip)
        context.insert(other)
        photo("a", on: day(10), trip: trip, in: context)
        let ids: [String] = (0..<30).map { (index: Int) -> String in "m\(index)" }
        for id in ids { photo(id, on: day(14), trip: other, in: context) }
        photo("shot", on: day(14), trip: other, in: context).isScreenshot = true
        try context.save()
        TripAssignmentLocks.lock("m0", defaults: defaults)

        let edit = session(context)
        TripEdits.add(ids + ["shot", "missing"], to: trip, session: edit)
        for id in ids {
            XCTAssertEqual(try tripID(of: id, in: context), "t")
            XCTAssertEqual(try relatedTripID(of: id, in: context), "t")
        }
        XCTAssertEqual(try tripID(of: "shot", in: context), "o", "an old screenshot is not moved")
        XCTAssertEqual(TripAssignmentLocks.lockedIDs(defaults: defaults), Set(ids))
        XCTAssertEqual(edit.undo.newLocks, Set(ids.dropFirst()))
        XCTAssertEqual(trip.endDate, TripEdits.endOfDay(day(14, hour: 0), calendar: utc))

        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        for id in ids { XCTAssertEqual(try tripID(of: id, in: context), "o") }
        XCTAssertEqual(TripAssignmentLocks.lockedIDs(defaults: defaults), ["m0"])
    }

    /// The name follows the photos the trip holds after the edit, before it
    /// is saved: photos that joined count, photos that left do not.
    func testTheNameFollowsUnsavedMoves() throws {
        let context = try makeContext()
        let lisbon = Place(id: "lisbon", name: "Lisbon", kind: .city, latitude: 38.72, longitude: -9.14)
        let porto = Place(id: "porto", name: "Porto", kind: .city, latitude: 41.15, longitude: -8.61)
        let faro = Place(id: "faro", name: "Faro", kind: .city, latitude: 37.02, longitude: -7.93)
        for place in [lisbon, porto, faro] { context.insert(place) }
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(12, hour: 23))
        let other = Trip(id: "o", name: "o", startDate: day(11, hour: 0), endDate: day(11, hour: 23))
        context.insert(trip)
        context.insert(other)
        photo("a", on: day(10), trip: trip, in: context).place = lisbon
        photo("c", on: day(12), trip: trip, in: context).place = faro
        photo("b", on: day(11), trip: other, in: context).place = porto
        try context.save()

        TripEdits.add(["b"], to: trip, session: session(context))
        XCTAssertTrue(trip.name.contains("Lisbon"), trip.name)
        XCTAssertTrue(trip.name.contains("Porto"), trip.name)
        XCTAssertTrue(trip.name.contains("Faro"), trip.name)

        TripEdits.removeDay("2026-08-12", from: trip, session: session(context))
        XCTAssertTrue(trip.name.contains("Lisbon"), trip.name)
        XCTAssertTrue(trip.name.contains("Porto"), trip.name)
        XCTAssertFalse(trip.name.contains("Faro"), trip.name)
    }

    /// Photos from two trips and from no trip move into a third, each trip's
    /// list changed at once; the lists and the relation agree, before and
    /// after Undo.
    func testMovingFromSeveralTripsKeepsListsAndRelationsTogether() throws {
        let context = try makeContext()
        let first = Trip(id: "first", name: "first", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        let second = Trip(id: "second", name: "second", startDate: day(14, hour: 0), endDate: day(15, hour: 23))
        let target = Trip(id: "target", name: "target", startDate: day(20, hour: 0), endDate: day(21, hour: 23))
        context.insert(first)
        context.insert(second)
        context.insert(target)
        for index in 0..<4 { photo("f\(index)", on: day(10), trip: first, in: context) }
        for index in 0..<4 { photo("s\(index)", on: day(14), trip: second, in: context) }
        photo("free", on: day(12), trip: nil, in: context)
        photo("t0", on: day(20), trip: target, in: context)
        try context.save()

        let moving: [String] = ["f0", "f1", "s0", "free", "t0"]
        let edit = session(context)
        TripEdits.add(moving, to: target, session: edit)
        func members(_ trip: Trip) -> Set<String> { Set(trip.items.map(\.id)) }
        XCTAssertEqual(members(first), ["f2", "f3"])
        XCTAssertEqual(members(second), ["s1", "s2", "s3"])
        XCTAssertEqual(members(target), ["f0", "f1", "s0", "free", "t0"])
        for id in moving {
            XCTAssertEqual(try tripID(of: id, in: context), "target")
            XCTAssertEqual(try relatedTripID(of: id, in: context), "target")
        }

        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        XCTAssertEqual(members(first), ["f0", "f1", "f2", "f3"])
        XCTAssertEqual(members(second), ["s0", "s1", "s2", "s3"])
        XCTAssertEqual(members(target), ["t0"])
        XCTAssertNil(try relatedTripID(of: "free", in: context))
        XCTAssertNil(try tripID(of: "free", in: context))
        XCTAssertEqual(try relatedTripID(of: "s0", in: context), "second")
        XCTAssertEqual(try tripID(of: "f1", in: context), "first")
    }

    /// A chapter (not a trip) takes many photos at once; ones taken out by
    /// hand come back when added again.
    func testAddingManyPhotosToAChapter() throws {
        let context = try makeContext()
        for index in 0..<20 { photo("p\(index)", on: day(10 + index % 3), trip: nil, in: context) }
        try context.save()
        let group = TripEdits.createChapter(named: "Chapter", type: .celebration, symbol: nil, start: day(10), end: day(10), session: session(context))
        XCTAssertEqual(TripEdits.memberIDs(of: group, context: context).count, 7)
        TripEdits.removeDay("2026-08-10", from: group, session: session(context))
        XCTAssertTrue(TripEdits.memberIDs(of: group, context: context).isEmpty)

        let all: [String] = (0..<20).map { (index: Int) -> String in "p\(index)" }
        TripEdits.add(all, to: group, session: session(context))
        XCTAssertEqual(TripEdits.memberIDs(of: group, context: context), Set(all))
        XCTAssertEqual(TripEdits.memberships(of: group, context: context).count, 20, "an excluded row is reused, not doubled")
        XCTAssertEqual(group.chapterInfo.endDate, TripEdits.endOfDay(day(12, hour: 0), calendar: utc))
    }

    /// An edit made on the edit worker, off the main thread, reaches the
    /// main context once saved, and its Undo (also on the worker) too.
    func testAnEditOnTheWorkerReachesTheMainContext() async throws {
        let context = try makeContext()
        let container: ModelContainer = try XCTUnwrap(self.container)
        let trip = Trip(id: "t", name: "t", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        let other = Trip(id: "o", name: "o", startDate: day(14, hour: 0), endDate: day(15, hour: 23))
        context.insert(trip)
        context.insert(other)
        photo("a", on: day(10), trip: trip, in: context)
        let ids: [String] = (0..<12).map { (index: Int) -> String in "w\(index)" }
        for id in ids { photo(id, on: day(14), trip: other, in: context) }
        try context.save()

        let defaults: UserDefaults = self.defaults
        let undo: TripEdits.Undo = await BackgroundTripEdits.edit(container: container, defaults: defaults) { (session: TripEdits.Session) -> Void in
            guard let target = session.trip(id: "t") else { return }
            TripEdits.add(ids, to: target, session: session)
        }
        XCTAssertEqual(Set(undo.items.keys), Set(ids))
        let moved: Bool = await eventually { (try? self.tripID(of: "w0", in: context)) == "t" }
        XCTAssertTrue(moved, "the main context sees the worker's save")
        for id in ids { XCTAssertEqual(try tripID(of: id, in: context), "t") }

        XCTAssertEqual(TripAssignmentLocks.lockedIDs(defaults: defaults), Set(ids))
        await BackgroundTripEdits.undo(undo, container: container, defaults: defaults)
        XCTAssertTrue(TripAssignmentLocks.lockedIDs(defaults: defaults).isEmpty)
        let back: Bool = await eventually { (try? self.tripID(of: "w0", in: context)) == "o" }
        XCTAssertTrue(back, "Undo on the worker reaches the main context")
        for id in ids { XCTAssertEqual(try tripID(of: id, in: context), "o") }
    }

    /// Edits queued one after another without waiting run in that order,
    /// and the page's own edits wait for them; an edit whose trip is gone
    /// changes nothing.
    func testWorkerEditsRunInTheOrderAsked() async throws {
        let context = try makeContext()
        let container: ModelContainer = try XCTUnwrap(self.container)
        let first = Trip(id: "first", name: "first", startDate: day(10, hour: 0), endDate: day(11, hour: 23))
        let second = Trip(id: "second", name: "second", startDate: day(20, hour: 0), endDate: day(21, hour: 23))
        context.insert(first)
        context.insert(second)
        let ids: [String] = (0..<6).map { (index: Int) -> String in "q\(index)" }
        for id in ids { photo(id, on: day(14), trip: nil, in: context) }
        try context.save()

        let defaults: UserDefaults = self.defaults
        let toFirst = Task { @MainActor () -> TripEdits.Undo in
            await BackgroundTripEdits.edit(container: container, defaults: defaults) { (session: TripEdits.Session) -> Void in
                guard let trip = session.trip(id: "first") else { return }
                TripEdits.add(ids, to: trip, session: session)
            }
        }
        let toSecond = Task { @MainActor () -> TripEdits.Undo in
            await BackgroundTripEdits.edit(container: container, defaults: defaults) { (session: TripEdits.Session) -> Void in
                guard let trip = session.trip(id: "second") else { return }
                TripEdits.add(ids, to: trip, session: session)
            }
        }
        var ranWhenIdle = false
        await Task.yield()
        BackgroundTripEdits.whenIdle { ranWhenIdle = true }
        let firstUndo: TripEdits.Undo = await toFirst.value
        let secondUndo: TripEdits.Undo = await toSecond.value
        XCTAssertTrue(ranWhenIdle)
        XCTAssertTrue(BackgroundTripEdits.isIdle)
        XCTAssertEqual(firstUndo.items["q0"], .some(nil), "the first edit found the photos in no trip")
        XCTAssertEqual(secondUndo.items["q0"], .some("first"), "the second edit found them in the first trip")
        let landed: Bool = await eventually { (try? self.tripID(of: "q0", in: context)) == "second" }
        XCTAssertTrue(landed)

        let none: TripEdits.Undo = await BackgroundTripEdits.edit(container: container, defaults: defaults) { (session: TripEdits.Session) -> Void in
            guard let trip = session.trip(id: "gone") else { return }
            TripEdits.add(ids, to: trip, session: session)
        }
        XCTAssertTrue(none.isEmpty)
    }

    /// Waits up to two seconds for `condition`, letting the main run loop
    /// take in other contexts' saves meanwhile.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testCreatingATripGathersFreePhotosAndUndoRemovesIt() throws {
        let context = try makeContext()
        let other = Trip(id: "o", name: "Other", startDate: day(12), endDate: day(12))
        context.insert(other)
        photo("free", on: day(11), trip: nil, in: context)
        photo("theirs", on: day(12), trip: other, in: context)
        photo("far", on: day(20), trip: nil, in: context)
        try context.save()

        let edit = session(context)
        let created = TripEdits.create(named: "  Weekend  ", start: day(11), end: day(12), session: edit, locked: [])
        XCTAssertEqual(created.trip.effectiveName, "Weekend")
        XCTAssertEqual(try tripID(of: "free", in: context), created.trip.id)
        XCTAssertEqual(try tripID(of: "theirs", in: context), "o")
        XCTAssertEqual(created.outcome.elsewhere.map(\.tripID), ["o"])

        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>()).map(\.id), ["o"])
        XCTAssertNil(try tripID(of: "free", in: context))
    }

    func testWorldOutlineShipsWithTheApp() {
        let outline = WorldOutline.shared
        XCTAssertGreaterThan(outline.rings.count, 100, "The base map file is missing from the app bundle")
        let morocco = outline.rings(longitudes: -8 ... -4, latitudes: 31...34)
        XCTAssertFalse(morocco.isEmpty)
        for ring in outline.rings {
            for (previous, next) in zip(ring.points, ring.points.dropFirst()) {
                XCTAssertLessThanOrEqual(abs(next.x - previous.x), 180, "A ring jumps across the 180° meridian")
            }
        }
        // Northern Iceland must not catch a band of Russia's far east.
        let iceland = outline.rings(longitudes: -20 ... -16, latitudes: 64...67)
        XCTAssertFalse(iceland.contains { $0.maxLongitude - $0.minLongitude > 300 })
        XCTAssertFalse(outline.rings(longitudes: -179 ... -172, latitudes: 64...70).isEmpty, "Chukotka still shows west of the line")
    }

    // MARK: Chapters that are not trips

    func testAChapterSharesPhotosWithATripAndKeepsHandRemovalsOut() throws {
        let context = try makeContext()
        let trip = Trip(id: "t", name: "t", startDate: day(10), endDate: day(14))
        context.insert(trip)
        photo("a", on: day(11), trip: trip, in: context)
        photo("b", on: day(12), trip: trip, in: context)
        photo("c", on: day(13), trip: nil, in: context)
        try context.save()

        let edit = session(context)
        let birthday = TripEdits.createChapter(named: "Birthday", type: .celebration, symbol: nil, start: day(11), end: day(12), session: edit)
        XCTAssertTrue(birthday.isChapter)
        XCTAssertEqual(birthday.chapterType, .celebration)
        XCTAssertEqual(TripEdits.memberIDs(of: birthday, context: context), ["a", "b"])
        XCTAssertEqual(try tripID(of: "a", in: context), "t", "The photo stays in its trip too")

        TripEdits.removeDay(PhotoNoteDay.key(for: day(12)), from: birthday, session: session(context))
        XCTAssertEqual(TripEdits.memberIDs(of: birthday, context: context), ["a"])
        let widened = TripEdits.changeDates(of: birthday, start: day(11), end: day(13), session: session(context))
        XCTAssertEqual(widened.joined, 1)
        XCTAssertEqual(TripEdits.memberIDs(of: birthday, context: context), ["a", "c"], "A day taken out by hand stays out")

        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        XCTAssertTrue(try context.fetch(FetchDescriptor<UserGroup>()).filter(\.isChapter).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<UserGroupItem>()).isEmpty, "No rows left for a chapter that is gone")
    }

    func testDeletingAChapterCanBeUndone() throws {
        let context = try makeContext()
        photo("a", on: day(11), trip: nil, in: context)
        try context.save()
        let group = TripEdits.createChapter(named: "", type: .custom("Moving house"), symbol: "house", start: day(10), end: day(12), session: session(context))
        XCTAssertTrue(group.name.hasPrefix("Moving house"))
        XCTAssertEqual(group.chapterSymbol, "house")
        let groupID = group.id

        let edit = session(context)
        TripEdits.delete(group, session: edit)
        XCTAssertTrue(try context.fetch(FetchDescriptor<UserGroup>()).isEmpty)
        TripEdits.undo(edit.undo, context: context, defaults: defaults)
        let restored = try XCTUnwrap(try context.fetch(FetchDescriptor<UserGroup>()).first { $0.id == groupID })
        XCTAssertEqual(restored.chapterType, .custom("Moving house"))
        XCTAssertEqual(TripEdits.memberIDs(of: restored, context: context), ["a"])
    }

    func testChapterKindsRoundTrip() {
        for type in ChapterType.presets + [.custom("Exams")] {
            XCTAssertEqual(ChapterType(raw: type.raw), type)
        }
        let info = ChapterInfo(type: "event", symbol: "star", startDate: day(1), endDate: day(2))
        XCTAssertEqual(ChapterInfo.decode(info.encoded()), info)
        XCTAssertNil(ChapterInfo.decode(Data("{\"mode\":\"all\",\"rules\":[]}".utf8)), "Smart-group rules are never read as a chapter")
    }

    // MARK: Route map

    func testRouteMapKeepsStopsInsideTheBoxAndInOrder() {
        let stops = [
            TripRouteStop(name: "Lisbon", latitude: 38.72, longitude: -9.14),
            TripRouteStop(name: "Porto", latitude: 41.15, longitude: -8.61),
            TripRouteStop(name: "Madrid", latitude: 40.42, longitude: -3.70),
        ]
        let box = CGRect(x: 20, y: 20, width: 160, height: 100)
        let points = TripRouteMap.layout(stops, in: box)
        XCTAssertEqual(points.count, 3)
        for point in points {
            XCTAssertTrue(box.insetBy(dx: -0.5, dy: -0.5).contains(point), "\(point) is outside \(box)")
        }
        XCTAssertLessThan(points[1].y, points[0].y, "North is up")
        XCTAssertGreaterThan(points[2].x, points[1].x, "East is right")
        let single = TripRouteMap.layout([stops[0]], in: box)
        XCTAssertEqual(single.count, 1)
        XCTAssertEqual(single[0].x, box.midX, accuracy: 0.01)
        XCTAssertEqual(single[0].y, box.midY, accuracy: 0.01)
        XCTAssertNotNil(TripRouteMap.projection(stops, in: box), "Cities apart get a base map")
        let nearby = [TripRouteStop(name: "A", latitude: 31.2, longitude: 121.4), TripRouteStop(name: "B", latitude: 31.25, longitude: 121.5)]
        XCTAssertNil(TripRouteMap.projection(nearby, in: box), "Spots in one city are spread out instead")
    }
}
