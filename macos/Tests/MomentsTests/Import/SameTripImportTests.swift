import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Review item 16: photos of a trip already in Moments, imported later (a
/// camera's card after the phone's photos), go into that trip's chapter.
/// An import saves them in chapters of its own; then a chapter nobody
/// touched takes them in, with Undo; a touched one only offers them; one
/// whose dates the person set is offered only the photos inside them.
/// Imports save with contexts of their own and join on the edit worker's,
/// so their checks read the store afresh (`ModelContext(container)`); the
/// join itself is also checked on one context, step by step. Synthetic
/// photos, coordinates and paths only.
@MainActor
final class SameTripImportTests: XCTestCase {
    /// 2026-01-01 00:00 UTC.
    private let origin = Date(timeIntervalSince1970: 1_767_225_600)
    /// The phone's chapter of the trip, as an earlier import made it.
    private let tripID = "synthetic-trip"
    private let cameraTripID = "synthetic-camera-trip"
    private var folders: [URL] = []
    private var logURL: URL?

    override func setUp() {
        super.setUp()
        // Setting dates writes the correction log: a temporary one, and no
        // real geocoding folder is read.
        let url: URL = FileManager.default.temporaryDirectory
            .appending(path: "same-trip-corrections-\(UUID().uuidString).jsonl")
        logURL = url
        TripCorrectionRecorder.log = TripCorrectionLog(fileURL: url)
        TripCorrectionRecorder.countryLookup = { (_: GeoPoint) -> String? in nil }
    }

    override func tearDown() {
        TripCorrectionRecorder.log = .shared
        TripCorrectionRecorder.countryLookup = { (coordinate: GeoPoint) -> String? in
            GeocodeFileCache.result(for: coordinate)?.countryName
        }
        if let logURL { try? FileManager.default.removeItem(at: logURL) }
        for folder in folders { SyntheticMediaFixture.removeFolder(folder) }
        folders = []
        super.tearDown()
    }

    // MARK: - Untouched chapter

    func testAnUntouchedChapterTakesTheCamerasPhotosAndUndoGivesThemBack() async throws {
        let container: ModelContainer = try makeContainer()
        let decisions: UserDefaults = try makeDecisions()

        let summary: ImportSummary = try await importCamera(days: 30...33, into: container, decisions: decisions)

        XCTAssertEqual(Set(summary.joined.map(\.chapterID)), [tripID])
        XCTAssertEqual(Set(summary.joined.flatMap(\.photoIDs)).count, 8)
        XCTAssertEqual(summary.joined.first?.chapterName, "Synthetic Trip")
        XCTAssertEqual(summary.tripCount, 0, "The camera's photos made a chapter of their own as well")
        XCTAssertTrue(summary.trips.isEmpty, "The summary lists a chapter the joins emptied")
        XCTAssertEqual(
            FolderImportStatusRows.summary([], count: 8, alreadyThere: 0, joined: summary.joined),
            expectedSummary(
                en: "Imported 8 photos, 8 of them joined “Synthetic Trip”",
                de: "8 Fotos importiert, davon 8 zu „Synthetic Trip“ hinzugefügt",
                zh: "导入了 8 张，其中 8 张并进了「Synthetic Trip」"
            )
        )
        let joined = ModelContext(container)
        let camera: [MediaItem] = try cameraPhotos(in: joined)
        XCTAssertEqual(camera.count, 8)
        XCTAssertTrue(camera.allSatisfy { (item: MediaItem) -> Bool in item.tripID == tripID && item.trip?.id == tripID })
        XCTAssertEqual(try joined.fetch(FetchDescriptor<Trip>()).map(\.id), [tripID], "The camera's emptied chapter stayed")
        let chapter: Trip = try trip(tripID, in: joined)
        XCTAssertEqual(chapter.startDate, day(30, hour: 9), "The chapter's first day moved without need")
        XCTAssertEqual(chapter.endDate, day(33, hour: 14.5), "The chapter's dates don't hold its new photos")
        XCTAssertNil(chapter.updatedBy, "Joining counted as the person's own edit")

        let undo: Task<Void, Never> = try XCTUnwrap(SameTripImport.undoLater(summary.joined, container: container, defaults: decisions))
        await undo.value

        let undone = ModelContext(container)
        let ownIDs = Set(summary.joined.map(\.ownChapterID))
        let own: [Trip] = try undone.fetch(FetchDescriptor<Trip>()).filter { (trip: Trip) -> Bool in ownIDs.contains(trip.id) }
        XCTAssertEqual(own.count, ownIDs.count, "Undo did not make the camera's chapter again")
        XCTAssertTrue(own.allSatisfy { (trip: Trip) -> Bool in trip.isSuggestion && trip.startDate != nil })
        XCTAssertEqual(Set(own.map(\.name)), Set(summary.joined.map(\.ownChapterName)))
        let back: [MediaItem] = try cameraPhotos(in: undone)
        XCTAssertEqual(back.count, 8)
        XCTAssertTrue(back.allSatisfy { (item: MediaItem) -> Bool in ownIDs.contains(item.tripID ?? "") && item.trip?.id == item.tripID })
        let after: Trip = try trip(tripID, in: undone)
        XCTAssertEqual(after.items.filter { (item: MediaItem) -> Bool in item.deletedAt == nil }.count, 24, "The phone's photos left their chapter")
        XCTAssertEqual(after.endDate, day(33, hour: 14), "The chapter kept the dates the camera's photos gave it")
    }

    func testAPhotoPlacedByHandStaysOutOfTheJoinAndOutOfItsUndo() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        let camera: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [30, 31, 32, 33], in: context)
        try context.save()

        // Before the join's turn: the person takes one photo out of the
        // camera's chapter by hand.
        let before = TripEdits.Session(context: context, defaults: decisions)
        let early: MediaItem = try XCTUnwrap(before.items(withIDs: [camera.photos[0].id]).first)
        before.move(early, to: nil, lock: true)
        before.save()

        let joined: [SameTripJoin.Joined] = join([camera], context: context, decisions: decisions)

        XCTAssertEqual(Set(joined.flatMap(\.photoIDs)).count, 7)
        XCTAssertNil(early.tripID, "The join moved a photo the person had placed by hand")
        XCTAssertFalse(try context.fetch(FetchDescriptor<Trip>()).contains { (trip: Trip) -> Bool in trip.id == cameraTripID })

        // After it: one more, out of the trip's chapter.
        let afterwards = TripEdits.Session(context: context, defaults: decisions)
        let late: MediaItem = try XCTUnwrap(afterwards.items(withIDs: [camera.photos[1].id]).first)
        XCTAssertEqual(late.tripID, tripID)
        afterwards.move(late, to: nil, lock: true)
        afterwards.save()

        SameTripImport.undo(joined, context: context, defaults: decisions)

        XCTAssertNil(early.tripID, "Undo moved a photo the person had placed by hand")
        XCTAssertNil(late.tripID, "Undo moved a photo the person had placed by hand")
        let back: [MediaItem] = try cameraPhotos(in: context).filter { (item: MediaItem) -> Bool in item.tripID != nil }
        XCTAssertEqual(back.count, 6)
        XCTAssertTrue(back.allSatisfy { (item: MediaItem) -> Bool in item.tripID == cameraTripID && item.trip?.id == cameraTripID })
    }

    func testPhotosOfOtherDaysKeepTheImportsChapterWithTheirOwnDates() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        // Days 45–46 are nearer a later chapter the person named than the
        // trip: that chapter is only asked about them, so they stay where
        // the import put them. (Next to the trip alone, the import's chapter
        // would join it whole: `SameTripJoinTests`, a chapter that goes on
        // past the old one.)
        let laterID = "synthetic-later-trip"
        let later = Trip(id: laterID, name: "Later Trip", startDate: day(44, hour: 9), endDate: day(47, hour: 14), suggestionStatusRaw: "suggestion")
        later.overrideName = "Our Weekend"
        context.insert(later)
        for index in 44...47 {
            context.insert(MediaItem(
                id: "later-\(index)",
                captureDate: day(index, hour: 11),
                latitude: 16,
                longitude: 26,
                title: "later-\(index)",
                tripID: laterID,
                trip: later
            ))
        }
        let camera: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [30, 31, 32, 33, 45, 46], in: context)
        try context.save()

        let joined: [SameTripJoin.Joined] = join([camera], context: context, decisions: decisions)

        XCTAssertEqual(Set(joined.flatMap(\.photoIDs)).count, 8)
        XCTAssertEqual(Set(joined.map(\.chapterID)), [tripID])
        XCTAssertEqual(offers(in: context, decisions: decisions)[laterID]?.count, 4, "The named chapter is not asked about the photos of its days")
        let own: Trip = try trip(cameraTripID, in: context)
        XCTAssertEqual(own.items.count, 4)
        XCTAssertEqual(own.startDate, day(45, hour: 10.5), "The import's chapter kept the dates of photos that left it")
        XCTAssertEqual(own.endDate, day(46, hour: 14.5))

        SameTripImport.undo(joined, context: context, defaults: decisions)

        XCTAssertEqual(own.items.count, 12)
        XCTAssertEqual(own.startDate, day(30, hour: 10.5))
        XCTAssertEqual(own.endDate, day(46, hour: 14.5))
        XCTAssertEqual(try trip(tripID, in: context).endDate, day(33, hour: 14))
    }

    func testTwoImportsJoiningOneChapterAreUndoneEachOnItsOwn() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        let firstID = "synthetic-camera-a"
        let secondID = "synthetic-camera-b"
        let first: SameTripJoin.NewChapter = seedCameraChapter(firstID, days: [30, 31], in: context)
        try context.save()
        let joinedFirst: [SameTripJoin.Joined] = join([first], context: context, decisions: decisions)
        let second: SameTripJoin.NewChapter = seedCameraChapter(secondID, days: [32, 33], in: context)
        try context.save()
        let joinedSecond: [SameTripJoin.Joined] = join([second], context: context, decisions: decisions)

        XCTAssertEqual(joinedFirst.flatMap(\.photoIDs).count, 4)
        XCTAssertEqual(joinedSecond.flatMap(\.photoIDs).count, 4)
        let chapter: Trip = try trip(tripID, in: context)
        XCTAssertEqual(chapter.items.count, 32)
        XCTAssertEqual(chapter.endDate, day(33, hour: 14.5))

        SameTripImport.undo(joinedFirst, context: context, defaults: decisions)

        let firstPhotos = Set(first.photos.map(\.id))
        let photos: [MediaItem] = try cameraPhotos(in: context)
        XCTAssertTrue(photos.filter { (item: MediaItem) -> Bool in firstPhotos.contains(item.id) }.allSatisfy { (item: MediaItem) -> Bool in item.tripID == firstID })
        XCTAssertTrue(
            photos.filter { (item: MediaItem) -> Bool in !firstPhotos.contains(item.id) }.allSatisfy { (item: MediaItem) -> Bool in item.tripID == tripID },
            "Undoing one import took the other's photos out"
        )
        XCTAssertEqual(chapter.endDate, day(33, hour: 14.5), "Undoing the first import undid the dates the second gave")

        SameTripImport.undo(joinedSecond, context: context, defaults: decisions)

        XCTAssertTrue(try cameraPhotos(in: context).filter { (item: MediaItem) -> Bool in !firstPhotos.contains(item.id) }.allSatisfy { (item: MediaItem) -> Bool in item.tripID == secondID })
        XCTAssertEqual(chapter.items.count, 24)
        XCTAssertEqual(chapter.endDate, day(33, hour: 14))
    }

    func testAPhotoDatedOnlyByItsFileStaysInTheImportsChapter() async throws {
        let container: ModelContainer = try makeContainer()
        let decisions: UserDefaults = try makeDecisions()

        let summary: ImportSummary = try await importCamera(days: 30...33, into: container, decisions: decisions, undatedOn: 31)

        XCTAssertEqual(Set(summary.joined.flatMap(\.photoIDs)).count, 8)
        XCTAssertEqual(summary.tripCount, 1, "The photos dated by their files lost their chapter")
        let undated: [MediaItem] = try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).filter { (item: MediaItem) -> Bool in
            item.title.hasPrefix("undated-")
        }
        XCTAssertEqual(undated.count, 2)
        XCTAssertTrue(
            undated.allSatisfy { (item: MediaItem) -> Bool in item.tripID != nil && item.tripID != tripID },
            "A photo dated only by its file joined the trip's chapter"
        )
    }

    func testAnImportsChapterOfFileDatedPhotosIsNeverTakenForOneAlreadyThere() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        // One import made two chapters on days 45–46, far from the trip: the
        // camera's, and one of photos dated only by their files.
        let camera: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [45, 46], in: context)
        let undatedID = "synthetic-undated-trip"
        // Its files' dates span both days, as a copy's might.
        let undated = Trip(id: undatedID, name: "Undated", startDate: day(45, hour: 0), endDate: day(46, hour: 23), suggestionStatusRaw: "suggestion")
        context.insert(undated)
        context.insert(MediaItem(id: "undated-0", captureDate: day(45, hour: 12), title: "undated-0", tripID: undatedID, trip: undated))
        try context.save()
        let unjudged = SameTripJoin.NewChapter(id: undatedID, name: undated.name, photos: [])

        let joined: [SameTripJoin.Joined] = join([camera, unjudged], context: context, decisions: decisions)

        XCTAssertTrue(joined.isEmpty, "The import's own chapter took its other photos")
        XCTAssertTrue(try cameraPhotos(in: context).allSatisfy { (item: MediaItem) -> Bool in item.tripID == cameraTripID })
        XCTAssertTrue(offers(in: context, decisions: decisions).isEmpty)
    }

    func testWithoutTheSwitchAnImportLeavesTheChaptersAsTheyAre() async throws {
        let container: ModelContainer = try makeContainer()
        let decisions: UserDefaults = try makeDecisions()

        // The import controller gives the importer a setting only while
        // `SameTripImport.switchKey` is on.
        let summary: ImportSummary = try await importCamera(days: 30...33, into: container, decisions: nil)

        XCTAssertTrue(summary.joined.isEmpty)
        XCTAssertEqual(summary.tripCount, 1)
        let look = ModelContext(container)
        XCTAssertTrue(try cameraPhotos(in: look).allSatisfy { (item: MediaItem) -> Bool in item.tripID != nil && item.tripID != tripID })
        XCTAssertEqual(try trip(tripID, in: look).endDate, day(33, hour: 14))
        XCTAssertNil(decisions.string(forKey: SameTripImport.offersKey))
    }

    func testTheSwitchIsOnUnlessSetOff() throws {
        let defaults: UserDefaults = try makeDecisions()
        XCTAssertTrue(SameTripImport.isOn(in: defaults), "Not set, the switch is off")
        // A launch argument comes as text: `-MomentsJoinsSameTrip NO`.
        defaults.set("NO", forKey: SameTripImport.switchKey)
        XCTAssertFalse(SameTripImport.isOn(in: defaults), "-MomentsJoinsSameTrip NO left it on")
        defaults.set("YES", forKey: SameTripImport.switchKey)
        XCTAssertTrue(SameTripImport.isOn(in: defaults), "-MomentsJoinsSameTrip YES left it off")
        defaults.set(false, forKey: SameTripImport.switchKey)
        XCTAssertFalse(SameTripImport.isOn(in: defaults), "Set off, it is on")
    }

    // MARK: - Touched chapter

    func testATouchedChapterOnlyOffersThePhotosUntilMoveThemHere() async throws {
        let container: ModelContainer = try makeContainer()
        let decisions: UserDefaults = try makeDecisions()
        let setup = ModelContext(container)
        let named: Trip = try trip(tripID, in: setup)
        named.overrideName = "Our Trip"
        try setup.save()
        let cover: String = try XCTUnwrap(named.items.first?.id)
        decisions.set(TripCoverChoice.encode([tripID: cover]), forKey: TripCoverChoice.defaultsKey)

        let summary: ImportSummary = try await importCamera(days: 30...33, into: container, decisions: decisions)

        XCTAssertTrue(summary.joined.isEmpty, "A touched chapter took photos without asking")
        let context = ModelContext(container)
        let camera: [MediaItem] = try cameraPhotos(in: context)
        XCTAssertEqual(camera.count, 8)
        let ownIDs = Set(camera.compactMap(\.tripID))
        XCTAssertFalse(ownIDs.isEmpty, "The camera's photos are in no chapter")
        XCTAssertFalse(ownIDs.contains(tripID))
        XCTAssertEqual(summary.tripCount, ownIDs.count)
        let offer: SameTripImport.Offer = try XCTUnwrap(offers(in: context, decisions: decisions)[tripID], "The touched chapter offers nothing")
        XCTAssertEqual(offer.count, 8)

        // Move them here: the chapter keeps its name and cover.
        let session = TripEdits.Session(context: context, defaults: decisions)
        let chapter: Trip = try XCTUnwrap(session.trip(id: tripID))
        XCTAssertEqual(SameTripImport.join(offer, into: chapter, session: session), 8)
        XCTAssertTrue(try cameraPhotos(in: context).allSatisfy { (item: MediaItem) -> Bool in item.tripID == tripID })
        XCTAssertEqual(chapter.overrideName, "Our Trip")
        XCTAssertEqual(TripCoverChoice.decode(decisions.string(forKey: TripCoverChoice.defaultsKey) ?? "")[tripID], cover)
        XCTAssertFalse(try context.fetch(FetchDescriptor<Trip>()).contains { (trip: Trip) -> Bool in ownIDs.contains(trip.id) }, "An emptied chapter stayed")
        XCTAssertTrue(offers(in: context, decisions: decisions).isEmpty)

        // Undo puts them back, and the offer with them.
        TripEdits.undo(session.undo, context: context, defaults: decisions)
        XCTAssertTrue(try cameraPhotos(in: context).allSatisfy { (item: MediaItem) -> Bool in ownIDs.contains(item.tripID ?? "") })
        XCTAssertEqual(offers(in: context, decisions: decisions)[tripID]?.count, 8)

        // No thanks: not offered again.
        SameTripImport.decline(offer, defaults: decisions)
        XCTAssertTrue(offers(in: context, decisions: decisions).isEmpty)
        XCTAssertTrue(try cameraPhotos(in: context).allSatisfy { (item: MediaItem) -> Bool in ownIDs.contains(item.tripID ?? "") }, "No thanks moved photos")
    }

    func testNoThanksLeavesThePhotosOfALaterImport() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        try trip(tripID, in: context).overrideName = "Our Trip"
        let first: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [30, 31], in: context)
        try context.save()
        XCTAssertTrue(join([first], context: context, decisions: decisions).isEmpty)
        let shown: SameTripImport.Offer = try XCTUnwrap(offers(in: context, decisions: decisions)[tripID])
        XCTAssertEqual(shown.count, 4)

        // Another import's photos of these days come while the row shows.
        let laterID = "synthetic-later-camera-trip"
        let later: SameTripJoin.NewChapter = seedCameraChapter(laterID, days: [32, 33], in: context)
        try context.save()
        XCTAssertTrue(join([later], context: context, decisions: decisions).isEmpty)

        SameTripImport.decline(shown, defaults: decisions)

        let left: SameTripImport.Offer = try XCTUnwrap(offers(in: context, decisions: decisions)[tripID], "No thanks dropped photos the row never showed")
        XCTAssertEqual(Array(left.photos.keys), [laterID])
        XCTAssertEqual(left.count, 4)
        SameTripImport.decline(left, defaults: decisions)
        XCTAssertTrue(offers(in: context, decisions: decisions).isEmpty)
    }

    func testAChapterTouchedBeforeTheJoinsTurnIsAskedInstead() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        let camera: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [30, 31, 32, 33], in: context)
        // The person names the trip's chapter while the import saves.
        let named: Trip = try trip(tripID, in: context)
        named.overrideName = "Our Trip"
        try context.save()

        let joined: [SameTripJoin.Joined] = join([camera], context: context, decisions: decisions)

        XCTAssertTrue(joined.isEmpty, "A chapter named meanwhile took photos without asking")
        XCTAssertTrue(try cameraPhotos(in: context).allSatisfy { (item: MediaItem) -> Bool in item.tripID == cameraTripID })
        XCTAssertEqual(offers(in: context, decisions: decisions)[tripID]?.count, 8)
    }

    func testAChapterEditQueuedBeforeTheJoinIsSeenByIt() async throws {
        let container: ModelContainer = try makeContainer()
        let setup = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        let camera: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [30, 31, 32, 33], in: setup)
        try setup.save()
        // The person names the trip's chapter; that edit is queued on the
        // edit worker before the import's join.
        let named: String = tripID
        BackgroundTripEdits.perform(container: container) { (context: ModelContext) -> Void in
            let descriptor = FetchDescriptor<Trip>(predicate: #Predicate { $0.id == named })
            guard let chapter = try? context.fetch(descriptor).first else { return }
            chapter.overrideName = "Our Trip"
            context.saveOrReport()
        }

        let joined: [SameTripJoin.Joined] = await SameTripImport.joinNewChapters(
            [camera],
            container: container,
            setting: SameTripImport.Setting(decisions: decisions),
            configuration: ImportConfiguration()
        )

        XCTAssertTrue(joined.isEmpty, "The join ran before the edit queued ahead of it")
        let look = ModelContext(container)
        XCTAssertTrue(try cameraPhotos(in: look).allSatisfy { (item: MediaItem) -> Bool in item.tripID == cameraTripID })
        XCTAssertEqual(offers(in: look, decisions: decisions)[tripID]?.count, 8)
    }

    func testAnImportsChapterTheyTouchedMeanwhileStaysAsItIs() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        let camera: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [30, 31, 32, 33], in: context)
        // The person names the chapter the import made, before the join's turn.
        let own: Trip = try trip(cameraTripID, in: context)
        own.overrideName = "Camera roll"
        try context.save()

        let joined: [SameTripJoin.Joined] = join([camera], context: context, decisions: decisions)

        XCTAssertTrue(joined.isEmpty)
        XCTAssertTrue(offers(in: context, decisions: decisions).isEmpty, "A chapter they named is offered away")
        XCTAssertTrue(try cameraPhotos(in: context).allSatisfy { (item: MediaItem) -> Bool in item.tripID == cameraTripID })
    }

    // MARK: - Dates set by hand

    func testSharingEverythingLeavesTheImportsOwnChaptersToJudge() {
        let taken = TripRegrouping.Sharing(tripIDs: ["shared-before"])
        let made: [String] = ["new-a", "new-b"]
        // Sharing everything shares the import's chapters as they come.
        let everything = TripRegrouping.Sharing(tripIDs: ["shared-before", "older", "new-a"], sharesEverything: true)
        XCTAssertEqual(SameTripImport.sharing(taken, now: everything, made: made).tripIDs, ["shared-before", "older"])
        // A chapter of the import the person shared by hand is theirs.
        let byHand = TripRegrouping.Sharing(tripIDs: ["new-a"], receivesShares: true)
        let judged: TripRegrouping.Sharing = SameTripImport.sharing(taken, now: byHand, made: made)
        XCTAssertEqual(judged.tripIDs, ["shared-before", "new-a"])
        XCTAssertTrue(judged.receivesShares)
    }

    func testAChapterWhoseDatesWereSetByHandIsOfferedOnlyThePhotosInsideThem() async throws {
        let container: ModelContainer = try makeContainer()
        let decisions: UserDefaults = try makeDecisions()
        // The person sets the chapter to days 30–32; day 33's photos leave it.
        // Noon, so the days are the same in the Mac's own time zone.
        let setup = ModelContext(container)
        let dates = TripEdits.Session(context: setup, defaults: decisions)
        let set: Trip = try trip(tripID, in: setup)
        _ = TripEdits.changeDates(of: set, start: day(30, hour: 12), end: day(32, hour: 12), session: dates, locked: [])
        XCTAssertTrue(SameTripImport.datesByHand(defaults: decisions).contains(tripID))

        let summary: ImportSummary = try await importCamera(days: 30...33, into: container, decisions: decisions)

        XCTAssertTrue(summary.joined.isEmpty)
        let context = ModelContext(container)
        let offer: SameTripImport.Offer = try XCTUnwrap(offers(in: context, decisions: decisions)[tripID], "The chapter offers nothing")
        let offered = Set(offer.photos.values.joined())
        let inside = Set(try cameraPhotos(in: context).filter { (item: MediaItem) -> Bool in
            guard let date = item.captureDate else { return false }
            return date < day(33, hour: 0)
        }.map(\.id))
        XCTAssertEqual(inside.count, 6)
        XCTAssertEqual(offered, inside, "Photos outside the dates the person set were offered")

        // Move them here: day 33's photos keep a chapter of their own.
        let session = TripEdits.Session(context: context, defaults: decisions)
        let chapter: Trip = try XCTUnwrap(session.trip(id: tripID))
        XCTAssertEqual(SameTripImport.join(offer, into: chapter, session: session), 6)
        let camera: [MediaItem] = try cameraPhotos(in: context)
        XCTAssertTrue(camera.filter { (item: MediaItem) -> Bool in inside.contains(item.id) }.allSatisfy { (item: MediaItem) -> Bool in item.tripID == tripID })
        let left: [MediaItem] = camera.filter { (item: MediaItem) -> Bool in !inside.contains(item.id) }
        XCTAssertEqual(left.count, 2)
        XCTAssertTrue(left.allSatisfy { (item: MediaItem) -> Bool in item.tripID != nil && item.tripID != tripID }, "Day 33's photos lost their chapter")
    }

    func testMoveThemHereKeepsTheDatesThePersonSet() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        let dates = TripEdits.Session(context: context, defaults: decisions)
        let chapter: Trip = try trip(tripID, in: context)
        _ = TripEdits.changeDates(of: chapter, start: day(30, hour: 12), end: day(32, hour: 12), session: dates, locked: [])
        let start: Date? = chapter.startDate
        let end: Date? = chapter.endDate
        // The camera's chapter: days 30–32, and day 35's photos, deleted since.
        let camera: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [30, 31, 32, 35], in: context)
        for photo in try cameraPhotos(in: context) where photo.id.contains("-35-") { photo.deletedAt = day(36, hour: 12) }
        try context.save()
        XCTAssertTrue(join([camera], context: context, decisions: decisions).isEmpty)
        let offer: SameTripImport.Offer = try XCTUnwrap(offers(in: context, decisions: decisions)[tripID])
        XCTAssertEqual(offer.count, 6)

        // Every photo left in the camera's chapter is offered: it merges in.
        let session = TripEdits.Session(context: context, defaults: decisions)
        XCTAssertEqual(SameTripImport.join(offer, into: chapter, session: session), 6)

        XCTAssertFalse(try context.fetch(FetchDescriptor<Trip>()).contains { (trip: Trip) -> Bool in trip.id == cameraTripID })
        XCTAssertEqual(chapter.startDate, start, "Move them here changed the dates the person set")
        XCTAssertEqual(chapter.endDate, end, "Move them here stretched the dates the person set")
    }

    func testMoveThemHereAfterTheDatesNarrowedTakesOnlyThePhotosStillInside() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        let chapter: Trip = try trip(tripID, in: context)
        _ = TripEdits.changeDates(of: chapter, start: day(30, hour: 12), end: day(32, hour: 12), session: TripEdits.Session(context: context, defaults: decisions), locked: [])
        let camera: SameTripJoin.NewChapter = seedCameraChapter(cameraTripID, days: [30, 31, 32], in: context)
        try context.save()
        XCTAssertTrue(join([camera], context: context, decisions: decisions).isEmpty)
        let offer: SameTripImport.Offer = try XCTUnwrap(offers(in: context, decisions: decisions)[tripID])
        XCTAssertEqual(offer.count, 6)

        // While the row shows, the person narrows the dates to days 30–31.
        _ = TripEdits.changeDates(of: chapter, start: day(30, hour: 12), end: day(31, hour: 12), session: TripEdits.Session(context: context, defaults: decisions), locked: [])
        let start: Date? = chapter.startDate
        let end: Date? = chapter.endDate

        let session = TripEdits.Session(context: context, defaults: decisions)
        XCTAssertEqual(SameTripImport.join(offer, into: chapter, session: session), 4)

        XCTAssertEqual(chapter.startDate, start)
        XCTAssertEqual(chapter.endDate, end, "Move them here stretched the dates the person narrowed")
        let left: [MediaItem] = try cameraPhotos(in: context).filter { (item: MediaItem) -> Bool in item.tripID != tripID }
        XCTAssertEqual(left.map(\.id).sorted(), ["camera-\(cameraTripID)-32-10", "camera-\(cameraTripID)-32-14"])
        XCTAssertTrue(left.allSatisfy { (item: MediaItem) -> Bool in item.tripID == cameraTripID }, "Day 32's photos lost their chapter")
    }

    func testUndoingDatesSetByHandForgetsThem() throws {
        let container: ModelContainer = try makeContainer()
        let context = ModelContext(container)
        let decisions: UserDefaults = try makeDecisions()
        let session = TripEdits.Session(context: context, defaults: decisions)
        let chapter: Trip = try trip(tripID, in: context)
        let outcome = TripEdits.changeDates(of: chapter, start: day(30, hour: 12), end: day(32, hour: 12), session: session, locked: [])
        XCTAssertEqual(SameTripImport.datesByHand(defaults: decisions), [tripID])

        TripEdits.undo(outcome.undo, context: context, defaults: decisions)

        XCTAssertTrue(SameTripImport.datesByHand(defaults: decisions).isEmpty)
    }

    func testDatesSetByHandBeforeMomentsKeptThemAreReadFromTheLogOnce() throws {
        let decisions: UserDefaults = try makeDecisions()
        let folder: URL = try SyntheticMediaFixture.makeFolder()
        folders.append(folder)
        let log: URL = folder.appending(path: "corrections.jsonl")
        let undone: TripCorrectionLog.Entry = entry(.changeDates, id: "synthetic-undone")
        let lines: [TripCorrectionLog.Entry] = [
            entry(.changeDates, id: "synthetic-dates"),
            entry(.create, id: "synthetic-made"),
            undone,
            entry(.undo, id: "synthetic-undone", reverses: undone.id),
            entry(.changeDates, id: "synthetic-chapter", kind: "chapter"),
            entry(.rename, id: "synthetic-renamed")
        ]
        try write(lines, to: log)

        SameTripImport.readDatesByHand(fromLog: log, defaults: decisions)

        XCTAssertEqual(SameTripImport.datesByHand(defaults: decisions), ["synthetic-dates", "synthetic-made"])

        // Read once: later dates are kept as the person sets them.
        try write(lines + [entry(.changeDates, id: "synthetic-later")], to: log)
        SameTripImport.readDatesByHand(fromLog: log, defaults: decisions)
        XCTAssertEqual(SameTripImport.datesByHand(defaults: decisions), ["synthetic-dates", "synthetic-made"])
    }

    // MARK: - Apple Photos

    func testAnImportFromApplePhotosThePersonStartsJoinsAnUntouchedChapter() async throws {
        let container: ModelContainer = try makeContainer()
        let decisions: UserDefaults = try makeDecisions()
        let assets: [PhotosAssetDescriptor] = (30...33).flatMap { (dayIndex: Int) -> [PhotosAssetDescriptor] in
            [10.5, 14.5].map { (hour: Double) -> PhotosAssetDescriptor in
                PhotosAssetDescriptor(
                    localIdentifier: "synthetic-camera-\(dayIndex)-\(Int(hour))",
                    creationDate: day(dayIndex, hour: hour),
                    mediaType: .image,
                    pixelWidth: 100,
                    pixelHeight: 80
                )
            }
        }
        var importer = PhotosImporter(source: SameTripPhotosSource(assets: assets), geocoder: SameTripGeocoder(), geocodeCache: ImportGeocodeCache())
        importer.sameTrip = SameTripImport.Setting(decisions: decisions)

        let summary: ImportSummary = try await importer.importPhotos(selection: .all, container: container)

        XCTAssertEqual(summary.joined.first?.chapterID, tripID)
        XCTAssertEqual(summary.joined.first?.photoIDs.count, 8)
        XCTAssertTrue(summary.trips.isEmpty)
        let imported: [MediaItem] = try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).filter { (item: MediaItem) -> Bool in
            item.photosLocalIdentifier != nil
        }
        XCTAssertEqual(imported.count, 8)
        XCTAssertTrue(imported.allSatisfy { (item: MediaItem) -> Bool in item.tripID == tripID })
        XCTAssertEqual(
            PhotosImportStatusRows.finishedText(importedCount: 8, skippedCount: 0, joined: summary.joined),
            expectedSummary(
                en: "8 imported · 0 already present · 8 joined “Synthetic Trip”",
                de: "8 importiert · 0 bereits vorhanden · 8 zu „Synthetic Trip“ hinzugefügt",
                zh: "已导入 8 张 · 0 张已存在 · 8 张并进了「Synthetic Trip」"
            )
        )
    }

    // MARK: - Words

    // The app bundle can select a different language from the region's default.
    private func expectedSummary(en: String, de: String, zh: String) -> String {
        switch Bundle.main.preferredLocalizations.first {
        case "zh-Hans": zh
        case "de": de
        default: en
        }
    }

    func testTheSummarySaysHowManyJoinedWhichChapters() {
        let first: SameTripJoin.Joined = joinedRecord(chapterID: "a", name: "Synthetic A", photoIDs: ["1", "2"])
        let second: SameTripJoin.Joined = joinedRecord(chapterID: "b", name: "Synthetic B", photoIDs: ["3"])
        XCTAssertNil(FolderImportStatusRows.joinedPart([]))
        XCTAssertEqual(
            FolderImportStatusRows.joinedPart([first]),
            expectedSummary(
                en: "2 of them joined “Synthetic A”",
                de: "davon 2 zu „Synthetic A“ hinzugefügt",
                zh: "其中 2 张并进了「Synthetic A」"
            )
        )
        XCTAssertEqual(
            FolderImportStatusRows.joinedPart([first, second]),
            expectedSummary(
                en: "3 of them joined 2 chapters",
                de: "davon 3 zu 2 Kapiteln hinzugefügt",
                zh: "其中 3 张并进了 2 个篇章"
            )
        )
        XCTAssertEqual(
            PhotosImportStatusRows.finishedText(importedCount: 5, skippedCount: 1, joined: []),
            expectedSummary(
                en: "5 imported · 1 already present",
                de: "5 importiert · 1 bereits vorhanden",
                zh: "已导入 5 张 · 1 张已存在"
            )
        )
        XCTAssertEqual(
            PhotosImportStatusRows.finishedText(importedCount: 5, skippedCount: 1, joined: [first]),
            expectedSummary(
                en: "5 imported · 1 already present · 2 joined “Synthetic A”",
                de: "5 importiert · 1 bereits vorhanden · 2 zu „Synthetic A“ hinzugefügt",
                zh: "已导入 5 张 · 1 张已存在 · 2 张并进了「Synthetic A」"
            )
        )
        XCTAssertEqual(
            PhotosImportStatusRows.finishedText(importedCount: 5, skippedCount: 1, joined: [first, second]),
            expectedSummary(
                en: "5 imported · 1 already present · 3 joined 2 chapters",
                de: "5 importiert · 1 bereits vorhanden · 3 zu 2 Kapiteln hinzugefügt",
                zh: "已导入 5 张 · 1 张已存在 · 3 张并进了 2 个篇章"
            )
        )

        // Several folders: the joins follow on their own, so they don't read
        // as the last folder's.
        var line = ImportController.Line()
        let weekend = ImportController.Job.folder(URL(fileURLWithPath: "/tmp/synthetic-weekend", isDirectory: true))
        let camera = ImportController.Job.folder(URL(fileURLWithPath: "/tmp/synthetic-camera", isDirectory: true))
        _ = line.add([(job: weekend, name: "Weekend"), (job: camera, name: "Camera")])
        _ = line.finish(count: 5, alreadyThere: 0, itemIDs: [])
        _ = line.finish(count: 3, alreadyThere: 0, itemIDs: [], joined: [first])
        XCTAssertEqual(line.imported.count, 2)
        XCTAssertEqual(
            FolderImportStatusRows.summary(line.imported, count: line.importedCount, alreadyThere: 0, joined: line.joined),
            expectedSummary(
                en: "Imported 8 photos: 5 from “Weekend”, 3 from “Camera” · 2 joined “Synthetic A”",
                de: "8 Fotos importiert: 5 aus „Weekend“, 3 aus „Camera“ · 2 zu „Synthetic A“ hinzugefügt",
                zh: "导入了 8 张：「Weekend」5 张，「Camera」3 张 · 2 张并进了「Synthetic A」"
            )
        )
        XCTAssertEqual(
            FolderImportStatusRows.summary(Array(line.imported.suffix(1)), count: 3, alreadyThere: 0, joined: [first]),
            expectedSummary(
                en: "Imported 3 photos, 2 of them joined “Synthetic A”",
                de: "3 Fotos importiert, davon 2 zu „Synthetic A“ hinzugefügt",
                zh: "导入了 3 张，其中 2 张并进了「Synthetic A」"
            )
        )
    }

    // MARK: - Helpers

    private func joinedRecord(chapterID: String, name: String, photoIDs: [String]) -> SameTripJoin.Joined {
        SameTripJoin.Joined(
            chapterID: chapterID,
            chapterName: name,
            photoIDs: photoIDs,
            ownChapterID: "own",
            ownChapterName: "Own",
            startBefore: nil,
            endBefore: nil,
            startAfter: nil,
            endAfter: nil
        )
    }

    private func day(_ index: Int, hour: Double) -> Date {
        origin.addingTimeInterval(Double(index) * 86_400 + hour * 3_600)
    }

    /// An in-memory store with two months at home (synthetic coordinates)
    /// and four days away in the middle: the phone's photos of those days,
    /// six a day from 9:00 to 14:00, in one chapter as an import made it.
    private func makeContainer() throws -> ModelContainer {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let chapter = Trip(id: tripID, name: "Synthetic Trip", startDate: day(30, hour: 9), endDate: day(33, hour: 14), suggestionStatusRaw: "suggestion")
        context.insert(chapter)
        for index in 0..<60 where !(30...33).contains(index) {
            context.insert(MediaItem(id: "home-\(index)", captureDate: day(index, hour: 12), latitude: 10, longitude: 20, title: "home-\(index)"))
        }
        for index in 30...33 {
            for photo in 0..<6 {
                context.insert(MediaItem(
                    id: "phone-\(index)-\(photo)",
                    captureDate: day(index, hour: 9 + Double(photo)),
                    latitude: 15,
                    longitude: 25,
                    title: "phone-\(index)-\(photo)",
                    tripID: tripID,
                    trip: chapter
                ))
            }
        }
        try context.save()
        return container
    }

    /// The chapter a camera's import made and saved: two photos a day
    /// without a location. Returns what the join is told about it.
    @discardableResult
    private func seedCameraChapter(_ id: String, days: [Int], in context: ModelContext) -> SameTripJoin.NewChapter {
        let first: Int = days.min() ?? 0
        let last: Int = days.max() ?? 0
        let chapter = Trip(id: id, name: "Camera \(id)", startDate: day(first, hour: 10.5), endDate: day(last, hour: 14.5), suggestionStatusRaw: "suggestion")
        context.insert(chapter)
        var photos: [PhotoStop] = []
        for index in days {
            for hour in [10.5, 14.5] {
                let photoID = "camera-\(id)-\(index)-\(Int(hour))"
                let date: Date = day(index, hour: hour)
                context.insert(MediaItem(id: photoID, captureDate: date, title: photoID, tripID: id, trip: chapter))
                photos.append(PhotoStop(id: photoID, date: date))
            }
        }
        return SameTripJoin.NewChapter(id: id, name: chapter.name, photos: photos)
    }

    private func join(_ chapters: [SameTripJoin.NewChapter], context: ModelContext, decisions: UserDefaults) -> [SameTripJoin.Joined] {
        SameTripImport.joinNewChapters(chapters, context: context, setting: SameTripImport.Setting(decisions: decisions), rules: SameTripJoin.Rules())
    }

    /// A camera's card: two photos a day without a location, and with
    /// `undatedOn` two more without a date, their files last changed that
    /// day. Without `decisions`, imported as with the switch off.
    private func importCamera(
        days: ClosedRange<Int>,
        into container: ModelContainer,
        decisions: UserDefaults?,
        undatedOn undatedDay: Int? = nil
    ) async throws -> ImportSummary {
        let folder: URL = try SyntheticMediaFixture.makeFolder()
        folders.append(folder)
        var marker = 0
        for index in days {
            for hour in [10.5, 14.5] {
                marker += 1
                try SyntheticMediaFixture.writeJPEG(
                    at: folder.appendingPathComponent("camera-\(index)-\(Int(hour)).jpg"),
                    date: day(index, hour: hour),
                    offset: "+00:00",
                    marker: marker
                )
            }
        }
        if let undatedDay {
            // Far apart colours: without a date, nothing else tells them apart.
            for (index, colour) in [60, 200].enumerated() {
                let url: URL = folder.appendingPathComponent("undated-\(index).jpg")
                try SyntheticMediaFixture.writeJPEG(at: url, marker: colour)
                try FileManager.default.setAttributes([.modificationDate: day(undatedDay, hour: 12)], ofItemAtPath: url.path)
            }
        }
        var importer = FolderImporter(
            geocoder: SameTripGeocoder(),
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { true },
            timeZoneDelay: {},
            resumeStore: ImportResumeStore(directory: nil)
        )
        importer.sameTrip = decisions.map { (defaults: UserDefaults) -> SameTripImport.Setting in SameTripImport.Setting(decisions: defaults) }
        return try await importer.importFolder(folder, container: container)
    }

    private func trip(_ id: String, in context: ModelContext) throws -> Trip {
        let descriptor = FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })
        return try XCTUnwrap(try context.fetch(descriptor).first, "No chapter \(id)")
    }

    private func cameraPhotos(in context: ModelContext) throws -> [MediaItem] {
        try context.fetch(FetchDescriptor<MediaItem>()).filter { (item: MediaItem) -> Bool in item.title.hasPrefix("camera-") }
    }

    private func offers(in context: ModelContext, decisions: UserDefaults) -> [String: SameTripImport.Offer] {
        let trips: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let items: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>())) ?? []
        let tripByID: [String: Trip] = Dictionary(trips.map { (trip: Trip) -> (String, Trip) in (trip.id, trip) }, uniquingKeysWith: { (first: Trip, _: Trip) -> Trip in first })
        let itemByID: [String: MediaItem] = Dictionary(
            items.map { (item: MediaItem) -> (String, MediaItem) in (item.id, item) },
            uniquingKeysWith: { (first: MediaItem, _: MediaItem) -> MediaItem in first }
        )
        return SameTripImport.offers(
            trip: { (id: String) -> Trip? in tripByID[id] },
            item: { (id: String) -> MediaItem? in itemByID[id] },
            defaults: decisions
        )
    }

    /// One line of a correction log about one trip (or chapter).
    private func entry(_ action: TripCorrectionLog.Entry.Action, id: String, kind: String = "trip", reverses: UUID? = nil) -> TripCorrectionLog.Entry {
        TripCorrectionLog.Entry(
            at: "2026-01-31T12:00:00Z",
            editor: "",
            appVersion: "1.0",
            rulesVersion: 1,
            action: action,
            after: action == .undo ? [] : [snapshot(id, kind: kind)],
            reverses: reverses
        )
    }

    private func snapshot(_ id: String, kind: String) -> TripCorrectionSnapshot {
        TripCorrectionSnapshot(
            id: id,
            kind: kind,
            chapterType: nil,
            name: id,
            overrideName: nil,
            status: nil,
            confirmed: false,
            start: "2026-01-31",
            end: "2026-02-03",
            dayCount: 4,
            photoCount: 0,
            videoCount: 0,
            cities: [],
            countries: [],
            centreLatitude: nil,
            centreLongitude: nil,
            homeLatitude: nil,
            homeLongitude: nil,
            distanceFromHomeKmMedian: nil,
            distanceFromHomeKmMax: nil,
            photoDayShare: 0,
            medianPhotosPerPhotoDay: 0,
            screenshotShare: 0,
            noLocationShare: 0,
            weekdayPhotoDayShare: 0,
            weekendPhotoDayShare: 0,
            days: []
        )
    }

    private func write(_ entries: [TripCorrectionLog.Entry], to url: URL) throws {
        let encoder = JSONEncoder()
        let lines: [String] = try entries.map { (entry: TripCorrectionLog.Entry) -> String in
            String(decoding: try encoder.encode(entry), as: UTF8.self)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeDecisions() throws -> UserDefaults {
        let name = "Moments-SameTripImportTests-\(UUID().uuidString)"
        let defaults: UserDefaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }
}

private struct SameTripGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: MomentsCore.GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}

private final class SameTripPhotosSource: PhotosAssetSource {
    let assets: [PhotosAssetDescriptor]

    init(assets: [PhotosAssetDescriptor]) {
        self.assets = assets
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }

    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }

    func fetchAlbums() async throws -> [PhotosAlbumDescriptor] { [] }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        switch selection {
        case .identifiers(let ids):
            let wanted = Set(ids)
            return assets.filter { (asset: PhotosAssetDescriptor) -> Bool in wanted.contains(asset.localIdentifier) }
        default:
            return assets
        }
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        SameTripObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        nil
    }
}

private final class SameTripObservation: PhotosChangeObservation {
    func invalidate() {}
}
