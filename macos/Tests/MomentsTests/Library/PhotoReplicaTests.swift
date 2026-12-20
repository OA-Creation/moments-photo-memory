import Foundation
import Observation
import SwiftData
import XCTest
@testable import Moments

/// The photo replica gives the search the same values the models give, read
/// off the main thread, follows every save, and never answers for a photo
/// it has not read since the photo changed. Synthetic data, in-memory
/// stores only.
@MainActor
final class PhotoReplicaTests: XCTestCase {
    private let base: Date = Date(timeIntervalSince1970: 1_715_947_200)
    /// Kept for the length of a test, so its main context stays valid.
    private var container: ModelContainer?
    private var wasEnabled: Bool = false

    override func setUp() async throws {
        wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        LibrarySearchIndex.reset()
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasEnabled
        LibrarySearchIndex.reset()
        container = nil
    }

    private func makeContext() throws -> ModelContext {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    private func makeStore(context: ModelContext) -> LibraryStore {
        let store: LibraryStore = LibraryStore()
        store.start(context: context)
        return store
    }

    private var calendar: Calendar {
        var calendar: Calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    /// The photo's place names as the replica answers them now, if it does.
    private func names(_ replica: PhotoReplica, _ id: String) -> PhotoPlaceNames? {
        replica.record(for: id).flatMap { (record: PhotoRecord) -> PhotoPlaceNames? in replica.placeNames(of: record) }
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// Every case the names and days have rules for: a named city, an area
    /// under it, a spot with only a placeholder name under the area, a
    /// renamed place, a photo's own override (and another person's, which
    /// does not count), a blank override, a corrected date, a recorded local
    /// day, a trip relation that differs from the stored trip id, no place.
    /// Also favorites (this Mac's, the partner's, an unfavorited one),
    /// memories (written, blank, the partner's), faces, tags (one or two a
    /// photo), photos from Apple Photos, the partner's photos and a capture
    /// time zone.
    @discardableResult
    private func makeLibrary(context: ModelContext, count: Int = 240) throws -> [MediaItem] {
        let city: Place = Place(id: "place-city", name: "Synthetic City", kind: .city)
        let area: Place = Place(id: "place-area", name: "Unknown area", kind: .area, parent: city)
        let spot: Place = Place(id: "place-spot-0a1b2c", name: "Spot 0a1b2c", kind: .spot, parent: area)
        let renamed: Place = Place(id: "place-renamed", name: "Synthetic Old Name", kind: .area, parent: city)
        let harbour: Place = Place(id: "place-harbour", name: "Synthetic Harbour", kind: .city)
        for place in [city, area, spot, renamed, harbour] { context.insert(place) }
        context.insert(PlaceOverride(nameOverride: "Synthetic New Name", place: renamed))
        let tripA: Trip = Trip(id: "trip-a", name: "Synthetic Trip A")
        let tripB: Trip = Trip(id: "trip-b", name: "Synthetic Trip B")
        context.insert(tripA)
        context.insert(tripB)
        tripB.overrideName = "Synthetic Trip B, as we call it"
        let sea: Tag = Tag(id: "tag-sea", displayName: "Synthetic Sea")
        let food: Tag = Tag(id: "tag-food", displayName: "Synthetic Food")
        context.insert(sea)
        context.insert(food)
        let places: [Place?] = [city, area, spot, renamed, harbour, nil]
        var photos: [MediaItem] = []
        for index in 0..<count {
            let photo: MediaItem = MediaItem(
                id: "photo-\(index)",
                captureDate: base.addingTimeInterval(Double(index) * 3_600 * 7),
                tripID: index % 5 == 0 ? tripA.id : nil,
                localDayKey: index % 3 == 0 ? "2024-05-\(10 + index % 9)" : nil,
                userCorrectedCaptureDateUTC: index % 11 == 0 ? base.addingTimeInterval(-86_400 * 40) : nil
            )
            context.insert(photo)
            photo.place = places[index % places.count]
            if index % 5 == 0 { photo.trip = index % 10 == 0 ? tripA : tripB }
            if index % 4 == 3 { photo.source = .photos }
            if index % 17 == 3 { photo.ownerAccountID = "synthetic-partner" }
            if index % 6 == 1 {
                photo.timeZoneIdentifier = "Asia/Tokyo"
                photo.localTimeZoneOffsetMinutes = 540
            }
            if index % 9 == 4 { photo.addTag(sea, context: context) }
            if index % 18 == 4 { photo.addTag(food, context: context) }
            if index % 7 == 0 {
                context.insert(PlaceOverride(mediaID: photo.id, nameOverride: index % 14 == 0 ? "Synthetic Corner \(index)" : "   ", mediaItem: photo))
            }
            if index % 13 == 0 {
                context.insert(PlaceOverride(mediaID: photo.id, accountID: "synthetic-partner", nameOverride: "Theirs", mediaItem: photo))
            }
            if index % 4 == 1 {
                let accountID: String = index % 8 == 1 ? MomentsAccount.localID : "synthetic-partner"
                context.insert(Favorite(mediaID: photo.id, accountID: accountID, isFavorite: index % 12 != 9, mediaItem: photo))
            }
            if index % 6 == 5 {
                let text: String = index % 12 == 11 ? "   " : "Synthetic memory \(index)"
                let author: MemoryAuthor = index % 18 == 5 ? .partner : .me
                context.insert(Memory(text: text, author: author, createdAt: base.addingTimeInterval(Double(index)), mediaItem: photo, mediaID: photo.id))
            }
            if index % 5 == 2 {
                context.insert(FaceObservation(
                    id: "face-\(index)",
                    mediaID: photo.id,
                    rect: (x: 0.1, y: 0.2, w: 0.3, h: 0.3),
                    embedding: Data([1, 2, 3]),
                    cropData: Data([4, 5]),
                    quality: 0.5,
                    personID: index % 10 == 2 ? "person-a" : nil
                ))
            }
            photos.append(photo)
        }
        try context.save()
        return photos
    }

    private func assertRecordsMatchModels(_ store: LibraryStore, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        for photo in store.items {
            guard let record = store.photoReplica.record(for: photo.id) else {
                XCTFail("\(label): no record for \(photo.id)", file: file, line: line)
                continue
            }
            let at: String = "\(label): \(photo.id)"
            // Read again from the model here, on the main context: every field.
            XCTAssertEqual(record, PhotoRecord(photo), at, file: file, line: line)
            // The Library's grouping facts read from it are the model's.
            let formatter: DateFormatter = LibraryRegroupEngine.makeMonthFormatter()
            XCTAssertEqual(LibraryPhotoFacts(record: record, monthFormatter: formatter), LibraryPhotoFacts(item: photo, monthFormatter: formatter), at, file: file, line: line)
            // And each field against the model property it stands for.
            XCTAssertEqual(record.kindRaw, photo.kindRaw, at, file: file, line: line)
            XCTAssertEqual(record.title, photo.title, at, file: file, line: line)
            XCTAssertEqual(record.width, photo.width, at, file: file, line: line)
            XCTAssertEqual(record.height, photo.height, at, file: file, line: line)
            XCTAssertEqual(record.duration, photo.duration, at, file: file, line: line)
            XCTAssertEqual(record.isScreenshot, photo.isScreenshot, at, file: file, line: line)
            XCTAssertEqual(record.updatedAt, photo.updatedAt, at, file: file, line: line)
            XCTAssertEqual(record.deletedAt, photo.deletedAt, at, file: file, line: line)
            XCTAssertEqual(record.captureDate, photo.captureDate, at, file: file, line: line)
            XCTAssertEqual(record.effectiveCaptureDate, photo.effectiveCaptureDate, at, file: file, line: line)
            XCTAssertEqual(record.localDayKey, photo.localDayKey, at, file: file, line: line)
            XCTAssertEqual(record.latitude, photo.latitude, at, file: file, line: line)
            XCTAssertEqual(record.longitude, photo.longitude, at, file: file, line: line)
            XCTAssertEqual(record.placeID, photo.place?.id, at, file: file, line: line)
            XCTAssertEqual(record.placeOverrideName, photo.placeOverrideName, at, file: file, line: line)
            // Its place names, with the place table.
            guard let names = store.photoReplica.placeNames(of: record) else {
                XCTFail("\(at): no place names while current", file: file, line: line)
                continue
            }
            XCTAssertEqual(record.placeRow, photo.place?.persistentModelID, at, file: file, line: line)
            XCTAssertEqual(names.effective, photo.effectivePlaceName, at, file: file, line: line)
            XCTAssertEqual(names.display, photo.displayPlaceName, at, file: file, line: line)
            XCTAssertEqual(names.named, photo.namedPlace, at, file: file, line: line)
            XCTAssertEqual(record.tripID, photo.tripID, at, file: file, line: line)
            XCTAssertEqual(record.tripRelationID, photo.trip?.id, at, file: file, line: line)
            XCTAssertEqual(record.isFavorite, photo.isFavorite, at, file: file, line: line)
            XCTAssertEqual(record.hasWrittenMemory, photo.hasWrittenMemory, at, file: file, line: line)
            XCTAssertEqual(record.perceptualHash, photo.perceptualHash, at, file: file, line: line)
            XCTAssertEqual(record.sourceRaw, photo.sourceRaw, at, file: file, line: line)
            XCTAssertEqual(record.ownerAccountID, photo.ownerAccountID, at, file: file, line: line)
            XCTAssertEqual(record.timeZoneIdentifier, photo.timeZoneIdentifier, at, file: file, line: line)
            XCTAssertEqual(record.localTimeZoneOffsetMinutes, photo.localTimeZoneOffsetMinutes, at, file: file, line: line)
            XCTAssertEqual(record.tagIDs, photo.tags.map(\.id).sorted(), at, file: file, line: line)
            XCTAssertEqual(record.dayKey, PhotoNoteDay.key(for: photo), at, file: file, line: line)
            XCTAssertTrue(LibrarySearchIndex.fieldsMatch(photo, record, names: names, calendar: calendar), at, file: file, line: line)
        }
    }

    /// The memory and face tables hold every row, each as its model reads,
    /// and a photo's memories are the ones its relationship lists.
    private func assertTablesMatchModels(_ store: LibraryStore, context: ModelContext, _ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        guard let snapshot = store.photoReplica.snapshot() else {
            XCTFail("\(label): no snapshot while current", file: file, line: line)
            return
        }
        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(snapshot.tables.memoryByRow.count, memories.count, label, file: file, line: line)
        for memory in memories {
            XCTAssertEqual(snapshot.tables.memoryByRow[memory.persistentModelID], MemoryRecord(memory), "\(label): \(memory.id)", file: file, line: line)
        }
        let faces: [FaceObservation] = try context.fetch(FetchDescriptor<FaceObservation>())
        XCTAssertEqual(snapshot.tables.faceByRow.count, faces.count, label, file: file, line: line)
        for face in faces {
            XCTAssertEqual(snapshot.tables.faceByRow[face.persistentModelID], FaceRecord(face), "\(label): \(face.id)", file: file, line: line)
        }
        for photo in store.items {
            let fromTables: Set<String> = Set(snapshot.tables.memories(ofPhoto: photo.id).map(\.id))
            XCTAssertEqual(fromTables, Set(photo.memories.map(\.id)), "\(label): memories of \(photo.id)", file: file, line: line)
            XCTAssertEqual(snapshot.tables.record(for: photo.id), store.photoReplica.record(for: photo.id), "\(label): \(photo.id)", file: file, line: line)
        }
        try assertSmallTablesMatchModels(snapshot.tables, context: context, label, file: file, line: line)
        XCTAssertEqual(store.photoReplica.places(), snapshot.tables.placeTable.byID, label, file: file, line: line)
        XCTAssertEqual(store.photoReplica.trips(), snapshot.tables.tripByID, label, file: file, line: line)
        XCTAssertEqual(store.photoReplica.tags(), snapshot.tables.tagByID, label, file: file, line: line)
    }

    /// Every place, chapter and tag is in its table, each field as the
    /// model property or name rule it stands for reads.
    private func assertSmallTablesMatchModels(_ tables: ReplicaTables, context: ModelContext, _ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let places: [Place] = try context.fetch(FetchDescriptor<Place>())
        XCTAssertEqual(tables.placeTable.byID.count, places.count, "\(label): places", file: file, line: line)
        XCTAssertEqual(tables.placeTable.byRow.count, places.count, "\(label): place rows", file: file, line: line)
        for place in places {
            let at: String = "\(label): \(place.id)"
            XCTAssertEqual(tables.placeTable.byRow[place.persistentModelID], tables.placeTable.byID[place.id], at, file: file, line: line)
            guard let record = tables.placeTable.byID[place.id] else {
                XCTFail("\(at): not in the place table", file: file, line: line)
                continue
            }
            XCTAssertEqual(record.name, place.name, at, file: file, line: line)
            XCTAssertEqual(record.kind, place.kind, at, file: file, line: line)
            XCTAssertEqual(record.parentID, place.parent?.id, at, file: file, line: line)
            XCTAssertEqual(record.latitude, place.latitude, at, file: file, line: line)
            XCTAssertEqual(record.longitude, place.longitude, at, file: file, line: line)
            XCTAssertEqual(record.correctedName, place.correctedName, at, file: file, line: line)
            XCTAssertEqual(record.ownName, PlaceDisplayName.ownName(of: place), at, file: file, line: line)
            XCTAssertEqual(record.resolvedName, PlaceDisplayName.resolvedName(of: place), at, file: file, line: line)
            XCTAssertEqual(record.displayName, place.displayName, at, file: file, line: line)
        }
        let trips: [Trip] = try context.fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(tables.tripByID.count, trips.count, "\(label): chapters", file: file, line: line)
        for trip in trips {
            let at: String = "\(label): \(trip.id)"
            XCTAssertEqual(tables.tripByID[trip.id], TripRecord(trip), at, file: file, line: line)
            XCTAssertEqual(tables.tripByID[trip.id]?.effectiveName, trip.effectiveName, at, file: file, line: line)
        }
        let tags: [Tag] = try context.fetch(FetchDescriptor<Tag>())
        XCTAssertEqual(tables.tagByID.count, tags.count, "\(label): tags", file: file, line: line)
        for tag in tags {
            XCTAssertEqual(tables.tagByID[tag.id], TagRecord(tag), "\(label): \(tag.id)", file: file, line: line)
            XCTAssertEqual(tables.tagByID[tag.id]?.displayName, tag.displayName, "\(label): \(tag.id)", file: file, line: line)
        }
    }

    func testRecordsGiveWhatTheModelsGive() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context)
        let store: LibraryStore = makeStore(context: context)

        let ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready, "the first full read never came in")
        assertRecordsMatchModels(store, "after the first read")
        try assertTablesMatchModels(store, context: context, "after the first read")
    }

    /// A renamed place, a new and a removed override, a moved photo and a
    /// deleted one each reach the records, without a full read.
    func testEverySaveReachesTheRecords() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 60)
        let store: LibraryStore = makeStore(context: context)
        var ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        #if DEBUG
        let fullReads: Int = store.photoReplica.fullReads
        #endif

        let city: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-city" })).first)
        city.name = "Synthetic City, renamed"
        try context.save()
        ready = await waitUntil { () -> Bool in names(store.photoReplica, "photo-6")?.effective == "Synthetic City, renamed" }
        XCTAssertTrue(ready, "a renamed place must reach its photos")
        assertRecordsMatchModels(store, "after a place rename")

        let plain: MediaItem = photos[4]
        context.insert(PlaceOverride(mediaID: plain.id, nameOverride: "Synthetic Bench", mediaItem: plain))
        try context.save()
        ready = await waitUntil { () -> Bool in names(store.photoReplica, plain.id)?.effective == "Synthetic Bench" }
        XCTAssertTrue(ready, "a new override must reach its photo")
        assertRecordsMatchModels(store, "after a new override")

        let overridden: MediaItem = photos[14]
        for override in overridden.placeOverrides { context.delete(override) }
        try context.save()
        ready = await waitUntil { () -> Bool in
            store.photoReplica.isCurrent && store.photoReplica.record(for: overridden.id)?.relatedRows.isEmpty == true
        }
        XCTAssertTrue(ready, "a removed override must reach its photo")
        assertRecordsMatchModels(store, "after a removed override")

        let harbour: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-harbour" })).first)
        context.insert(PlaceOverride(nameOverride: "Synthetic Harbour, as we call it", place: harbour))
        try context.save()
        ready = await waitUntil { () -> Bool in names(store.photoReplica, "photo-10")?.named == "Synthetic Harbour, as we call it" }
        XCTAssertTrue(ready, "a place's own override must reach the photos under it")
        assertRecordsMatchModels(store, "after a place's own override")

        photos[2].place = harbour
        photos[2].userCorrectedCaptureDateUTC = base.addingTimeInterval(86_400 * 3)
        try context.save()
        ready = await waitUntil { () -> Bool in store.photoReplica.record(for: photos[2].id)?.dateWasCorrected == true }
        XCTAssertTrue(ready, "a moved and redated photo must be read again")
        assertRecordsMatchModels(store, "after a moved photo")

        let gone: String = photos[3].id
        context.delete(photos[3])
        try context.save()
        ready = await waitUntil { () -> Bool in store.photoReplica.isCurrent && store.photoReplica.record(for: gone) == nil }
        XCTAssertTrue(ready, "a deleted photo leaves the records")
        #if DEBUG
        XCTAssertEqual(store.photoReplica.fullReads, fullReads, "saves are read row by row, not by a full read")
        #endif
    }

    /// A favorite, a memory written, edited, emptied and removed, and a face
    /// named and removed each reach the records and the tables, and the
    /// change log names the photos and faces they touched.
    func testFavoritesMemoriesAndFacesReachTheTables() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 60)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)

        // A favorite on a photo that had none.
        let liked: MediaItem = photos[2]
        var from: Int = replica.generation
        liked.setFavorite(true, context: context)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: liked.id)?.isFavorite == true }
        XCTAssertTrue(ready, "a new favorite must reach its photo")
        XCTAssertEqual(replica.changes(since: from)?.photoIDs, [liked.id])

        // A memory written on a photo that had none.
        let noted: MediaItem = photos[3]
        from = replica.generation
        let memory = Memory(text: "Synthetic words", mediaItem: noted, mediaID: noted.id)
        context.insert(memory)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: noted.id)?.hasWrittenMemory == true }
        XCTAssertTrue(ready, "a new memory must reach its photo")
        XCTAssertEqual(replica.snapshot()?.tables.memories(ofPhoto: noted.id).map(\.text), ["Synthetic words"])
        XCTAssertEqual(replica.changes(since: from)?.photoIDs, [noted.id])
        try assertTablesMatchModels(store, context: context, "after a new memory")

        // Its text changed: the photo's record stays, its memories change.
        from = replica.generation
        memory.text = "Synthetic words, changed"
        try context.save()
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.snapshot()?.tables.memories(ofPhoto: noted.id).first?.text == "Synthetic words, changed"
        }
        XCTAssertTrue(ready, "an edited memory must reach the table")
        XCTAssertEqual(replica.changes(since: from)?.photoIDs, [noted.id], "a photo whose memories changed is listed")

        // Moved to another photo: both photos change.
        let moved: MediaItem = photos[4]
        from = replica.generation
        memory.mediaItem = moved
        memory.mediaID = moved.id
        try context.save()
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.record(for: moved.id)?.hasWrittenMemory == true
                && replica.record(for: noted.id)?.hasWrittenMemory == false
        }
        XCTAssertTrue(ready, "a moved memory must reach both photos")
        XCTAssertEqual(replica.changes(since: from)?.photoIDs, [noted.id, moved.id])
        try assertTablesMatchModels(store, context: context, "after a memory moved")

        // Emptied: the photo has no written memory any more.
        memory.text = "  "
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: moved.id)?.hasWrittenMemory == false }
        XCTAssertTrue(ready, "an emptied memory must reach its photo")

        // Removed.
        context.delete(memory)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.snapshot()?.tables.memories(ofPhoto: moved.id).isEmpty == true }
        XCTAssertTrue(ready, "a removed memory must leave the table")
        assertRecordsMatchModels(store, "after memories")
        try assertTablesMatchModels(store, context: context, "after memories")

        // A face named, then removed.
        let face: FaceObservation = try XCTUnwrap(try context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate<FaceObservation> { $0.id == "face-7" })).first)
        from = replica.generation
        face.personID = "person-b"
        face.confirmed = true
        try context.save()
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.snapshot()?.tables.faceByRow[face.persistentModelID]?.facts.personID == "person-b"
        }
        XCTAssertTrue(ready, "a named face must reach the table")
        XCTAssertEqual(replica.changes(since: from), ReplicaChanges(photoIDs: [], faceIDs: ["face-7"]))
        let faceRow: PersistentIdentifier = face.persistentModelID
        context.delete(face)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.snapshot()?.tables.faceByRow[faceRow] == nil }
        XCTAssertTrue(ready, "a removed face must leave the table")
        try assertTablesMatchModels(store, context: context, "after faces")
    }

    /// Faces waiting to be read (as during a face scan) leave the photos
    /// current: a page that reads no face can still build from a snapshot.
    func testFacesWaitingLeaveThePhotosCurrent() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let face: FaceObservation = try XCTUnwrap(try context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate<FaceObservation> { $0.id == "face-7" })).first)

        replica.holdsReads = true
        let held: Int = replica.heldReads
        face.personID = "person-b"
        try context.save()
        ready = await waitUntil { () -> Bool in replica.heldReads > held }
        XCTAssertTrue(ready, "the face's read must be held")
        XCTAssertFalse(replica.isCurrent, "a face waits")
        XCTAssertNil(replica.snapshot())
        XCTAssertTrue(replica.photosAreCurrent, "only a face waits")
        XCTAssertNotNil(replica.photosSnapshot())

        // A photo saved while the face is read: the photos wait too.
        photos[3].title = "Synthetic retitled"
        try context.save()
        XCTAssertFalse(replica.photosAreCurrent, "a photo waits")
        XCTAssertNil(replica.photosSnapshot())
        replica.holdsReads = false
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.photosSnapshot()?.tables.faceByRow[face.persistentModelID]?.facts.personID == "person-b"
                && replica.record(for: photos[3].id)?.title == "Synthetic retitled"
        }
        XCTAssertTrue(ready, "the face and the photo must both be read")
        XCTAssertTrue(replica.photosAreCurrent)
    }

    /// Two rows with one string id (a live photo and a deleted copy): the
    /// live one's record and memories answer for the id.
    func testAPhotoIdSharedWithADeletedCopyAnswersTheLiveOne() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let live: MediaItem = photos[4]
        let copy: MediaItem = MediaItem(id: live.id, captureDate: base, title: "Synthetic deleted copy")
        context.insert(copy)
        copy.deletedAt = base
        context.insert(Memory(text: "Synthetic words on the copy", mediaItem: copy, mediaID: copy.id))
        context.insert(Memory(text: "Synthetic words on the live one", mediaItem: live, mediaID: live.id))
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        let ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let snapshot: ReplicaSnapshot = try XCTUnwrap(replica.snapshot())
        XCTAssertEqual(snapshot.tables.record(for: live.id)?.title, live.title)
        XCTAssertEqual(snapshot.tables.memories(ofPhoto: live.id).map(\.text), ["Synthetic words on the live one"])
        XCTAssertEqual(snapshot.tables.memories(ofPhotoRow: copy.persistentModelID).map(\.text), ["Synthetic words on the copy"])
        try assertTablesMatchModels(store, context: context, "with a deleted copy")
    }

    /// A memory linked to no photo still moves the generation, so a page
    /// that keys on it sees the table changed.
    func testAMemoryWithNoPhotoMovesTheGeneration() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context, count: 20)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let from: Int = replica.generation
        let orphan: Memory = Memory(text: "Synthetic words, no photo yet")
        context.insert(orphan)
        try context.save()
        let row: PersistentIdentifier = orphan.persistentModelID
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.snapshot()?.tables.memoryByRow[row] != nil }
        XCTAssertTrue(ready, "a memory with no photo must reach the table")
        XCTAssertGreaterThan(replica.generation, from)
        XCTAssertEqual(replica.changes(since: from), ReplicaChanges(), "no photo changed")
    }

    #if DEBUG
    /// The snapshot is there only while everything is current, and later
    /// saves do not change one already taken.
    func testASnapshotIsCurrentAndStaysAsItWas() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 20)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        XCTAssertNil(replica.snapshot(), "no snapshot before the first read")
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let taken: ReplicaSnapshot = try XCTUnwrap(replica.snapshot())
        let before: PhotoRecord? = taken.tables.record(for: photos[1].id)

        replica.holdsReads = true
        let held: Int = replica.heldReads
        photos[1].title = "Synthetic title"
        try context.save()
        ready = await waitUntil { () -> Bool in replica.heldReads > held }
        XCTAssertTrue(ready, "the read must be held")
        XCTAssertNil(replica.snapshot(), "no snapshot while a save waits to be read")
        replica.holdsReads = false
        ready = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertEqual(replica.snapshot()?.tables.record(for: photos[1].id)?.title, "Synthetic title")
        XCTAssertEqual(taken.tables.record(for: photos[1].id), before, "a snapshot taken earlier is not changed")
        XCTAssertEqual(replica.changes(since: taken.generation)?.photoIDs, [photos[1].id])

        // A new photo: no snapshot while its read is in flight (it is in no
        // table yet, so nothing else says it waits).
        replica.holdsReads = true
        let heldBefore: Int = replica.heldReads
        context.insert(MediaItem(id: "photo-new", captureDate: base))
        try context.save()
        ready = await waitUntil { () -> Bool in replica.heldReads > heldBefore }
        XCTAssertTrue(ready, "the read must be held")
        XCTAssertNil(replica.snapshot(), "no snapshot while a new photo is being read")
        replica.holdsReads = false
        ready = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertNotNil(replica.snapshot()?.tables.record(for: "photo-new"))
    }
    #endif

    /// Between a save and its read, the photo is answered with nil, so the
    /// search reads the model: never an older value.
    func testAPhotoWaitingToBeReadIsNotAnswered() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 20)
        let store: LibraryStore = makeStore(context: context)
        let ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertNotNil(store.photoReplica.record(for: photos[1].id))

        var changes: SavedChanges = SavedChanges()
        changes.updated = [photos[1].persistentModelID]
        changes.isKnown = true
        store.photoReplica.noteSave(changes)

        XCTAssertNil(store.photoReplica.record(for: photos[1].id), "a photo waiting to be read again is not answered")
        XCTAssertNotNil(store.photoReplica.record(for: photos[2].id), "the others still are")
        let readAgain: Bool = await waitUntil { () -> Bool in store.photoReplica.record(for: photos[1].id) != nil }
        XCTAssertTrue(readAgain)

        var unknown: SavedChanges = SavedChanges()
        unknown.isKnown = false
        let readsBeforeUnknown: Int = store.photoReplica.fullReads
        store.photoReplica.noteSave(unknown)
        XCTAssertNil(store.photoReplica.record(for: photos[2].id), "after a save that said nothing, no photo is answered until all are read")
        let fullReadFinished: Bool = await waitUntil { () -> Bool in
            store.photoReplica.isCurrent && store.photoReplica.fullReads > readsBeforeUnknown
        }
        XCTAssertTrue(fullReadFinished, "unknown changes still require a full read")
    }

    /// The search reads its photos from the records once they are in, and
    /// finds exactly what it finds from the models.
    func testTheSearchFindsTheSameFromTheRecords() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context, count: 120)
        let store: LibraryStore = makeStore(context: context)
        let ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        // The same library through a store whose replica is off: the search
        // reads the models there, as before.
        PhotoReplica.isEnabled = false
        let modelStore: LibraryStore = makeStore(context: context)
        PhotoReplica.isEnabled = true

        let queries: [String] = ["synthetic", "corner", "harbour", "new name", "2024-05", "May 2024", "theirs", "city", "trip a", "Synthetic Trip B"]
        for query in queries {
            LibrarySearchIndex.reset()
            let fromRecords: Set<String>? = LibrarySearchIndex.matchingIDs(
                query: query, store: store, people: [], personIndex: [:], context: context, calendar: calendar
            )
            #if DEBUG
            LibrarySearchIndex.finishReading()
            XCTAssertEqual(LibrarySearchIndex.photosFromReplica, LibrarySearchIndex.photosRead, "\(query): every photo read from the records")
            #endif
            let afterRecords: Set<String>? = LibrarySearchIndex.matchingIDs(
                query: query, store: store, people: [], personIndex: [:], context: context, calendar: calendar
            )

            LibrarySearchIndex.reset()
            _ = LibrarySearchIndex.matchingIDs(query: query, store: modelStore, people: [], personIndex: [:], context: context, calendar: calendar)
            #if DEBUG
            LibrarySearchIndex.finishReading()
            XCTAssertEqual(LibrarySearchIndex.photosFromReplica, 0, "\(query): no photo read from records with the replica off")
            #endif
            let afterModels: Set<String>? = LibrarySearchIndex.matchingIDs(
                query: query, store: modelStore, people: [], personIndex: [:], context: context, calendar: calendar
            )
            XCTAssertEqual(afterRecords, afterModels, "\(query): the same photos from the records as from the models")
            XCTAssertNotNil(fromRecords, query)

            // And what the Library shows matches its own word search, except
            // where the index also knows a photo's stored chapter (one that
            // differs from its chapter relation), which that search does not
            // read: a difference from before the replica.
            if !query.lowercased().contains("trip") {
                let criteria: LibraryFilterCriteria = LibraryFilterCriteria(searchText: query)
                let old: Set<String> = Set(LibraryFilterEngine.filteredItems(store.items, by: criteria, calendar: calendar).map(\.id))
                let shown: Set<String> = Set(LibraryFilterEngine.filteredItems(store.items, by: criteria, calendar: calendar, searchMatches: afterRecords).map(\.id))
                XCTAssertEqual(shown, old, query)
            }
        }
    }

    func testFaceBurstPreservesSearchAndSettlesEveryChangedFace() async throws {
        let context = try makeContext()
        let photos = try makeLibrary(context: context, count: 60)
        let store = makeStore(context: context)
        let replica = store.photoReplica
        var ready = await waitUntil { replica.isCurrent }
        XCTAssertTrue(ready)
        let faces = try context.fetch(FetchDescriptor<FaceObservation>())
        XCTAssertGreaterThan(faces.count, 3)
        let threshold = PhotoReplica.fullReadThreshold
        let limit = PhotoReplica.changeLogLimit
        PhotoReplica.fullReadThreshold = 3
        PhotoReplica.changeLogLimit = 3
        defer {
            PhotoReplica.fullReadThreshold = threshold
            PhotoReplica.changeLogLimit = limit
        }
        let from = replica.generation
        let reads = replica.fullReads
        photos[1].title = "Synthetic lighthouse"
        for face in faces { face.clusterID = "synthetic-burst" }
        try context.save()
        ready = await waitUntil { replica.isCurrent && replica.generation > from }
        XCTAssertTrue(ready)
        XCTAssertNil(replica.changes(since: from), "the complete face delta exceeds the history limit")
        XCTAssertEqual(replica.changedIDs(since: from), [photos[1].id])
        XCTAssertEqual(replica.fullReads, reads, "the face batch needs no full photo read")
        try assertTablesMatchModels(store, context: context, "after the face burst")
        let matches = LibrarySearchIndex.matchingIDs(
            query: "lighthouse", store: store, people: [], personIndex: [:], context: context, calendar: calendar
        )
        XCTAssertEqual(matches, [photos[1].id])
    }

    func testOverlappingFaceBatchesKeepTheLatestSaveAndDeletion() async throws {
        let context = try makeContext()
        try makeLibrary(context: context, count: 60)
        let store = makeStore(context: context)
        let replica = store.photoReplica
        var ready = await waitUntil { replica.isCurrent }
        XCTAssertTrue(ready)
        let faces = try context.fetch(FetchDescriptor<FaceObservation>())
        let threshold = PhotoReplica.fullReadThreshold
        PhotoReplica.fullReadThreshold = 3
        defer {
            PhotoReplica.fullReadThreshold = threshold
            replica.holdsReads = false
        }
        let reads = replica.fullReads
        let held = replica.heldReads
        let from = replica.generation
        let oldIDs = Set(faces.map(\.id))
        let removed = try XCTUnwrap(faces.first)
        let changed = try XCTUnwrap(faces.last)
        replica.holdsReads = true
        for face in faces { face.clusterID = "first" }
        try context.save()
        ready = await waitUntil { replica.heldReads > held }
        XCTAssertTrue(ready)
        context.delete(removed)
        for face in faces.dropFirst() { face.clusterID = "second" }
        try context.save()
        XCTAssertNil(replica.currentFaceRecord(at: changed.persistentModelID))
        XCTAssertNil(replica.snapshot())
        replica.holdsReads = false
        ready = await waitUntil { replica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertEqual(replica.fullReads, reads)
        XCTAssertEqual(replica.changes(since: from)?.faceIDs, oldIDs)
        XCTAssertEqual(replica.changedIDs(since: from), [])
        try assertTablesMatchModels(store, context: context, "after overlapping face batches")
    }

    /// The change log holds at most so many ids: asked from before what it
    /// let go, it says anything may have changed.
    func testTheChangeLogLetsGoPastItsLimit() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let limit: Int = PhotoReplica.changeLogLimit
        PhotoReplica.changeLogLimit = 3
        defer { PhotoReplica.changeLogLimit = limit }

        let from: Int = replica.generation
        var middle: Int = from
        for index in 1...4 {
            let corrected: Date = base.addingTimeInterval(Double(index) * 86_400 * 3)
            photos[index].userCorrectedCaptureDateUTC = corrected
            try context.save()
            let id: String = photos[index].id
            ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: id)?.effectiveCaptureDate == corrected }
            XCTAssertTrue(ready, "photo \(index) reached the records")
            if index == 2 {
                XCTAssertEqual(replica.changedIDs(since: from), [photos[1].id, photos[2].id], "within the limit")
                middle = replica.generation
            }
        }
        XCTAssertNil(replica.changedIDs(since: from), "past the limit, anything may have changed")
        XCTAssertEqual(replica.changedIDs(since: middle), [photos[3].id, photos[4].id], "what is still kept is answered")
    }

    #if DEBUG
    /// From the moment a save returns, the photos it wrote are not answered
    /// until they are read again, whichever thread saved them.
    func testASaveIsNotAnsweredFromTheMomentItReturns() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertNotNil(replica.record(for: photos[2].id))
        XCTAssertNotNil(replica.record(for: photos[3].id))

        replica.holdsReads = true
        let first: Date = base.addingTimeInterval(86_400 * 6)
        photos[2].userCorrectedCaptureDateUTC = first
        try context.save()
        XCTAssertNil(replica.record(for: photos[2].id), "a save on the main thread is noted inside the save")

        let container: ModelContainer = context.container
        let id: String = photos[3].id
        let second: Date = base.addingTimeInterval(-86_400 * 6)
        try await Task.detached { () throws -> Void in
            let background: ModelContext = ModelContext(container)
            let descriptor: FetchDescriptor<MediaItem> = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id })
            guard let photo = try background.fetch(descriptor).first else { return }
            photo.userCorrectedCaptureDateUTC = second
            try background.save()
        }.value
        XCTAssertNil(replica.record(for: id), "a save on another thread is noted before it returns")
        replica.holdsReads = false

        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.record(for: photos[2].id)?.effectiveCaptureDate == first
                && replica.record(for: id)?.effectiveCaptureDate == second
        }
        XCTAssertTrue(ready, "both saves must reach the records")
    }

    /// A memory or favorite moved to another photo is not answered for that
    /// photo until it is read: until then nothing says which photo it is
    /// under now, even when the save lists only the moved row.
    func testAMovedMemoryOrFavoriteIsNotAnsweredBeforeItIsRead() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let memory = Memory(text: "Synthetic words to move", mediaItem: photos[6], mediaID: photos[6].id)
        context.insert(memory)
        photos[8].setFavorite(true, context: context)
        let corner = PlaceOverride(mediaID: photos[16].id, nameOverride: "Synthetic Moving Corner", mediaItem: photos[16])
        context.insert(corner)
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertEqual(replica.record(for: photos[7].id)?.hasWrittenMemory, false)
        XCTAssertEqual(replica.record(for: photos[10].id)?.isFavorite, false)
        XCTAssertNil(replica.record(for: photos[17].id)?.placeOverrideName)
        let favorite: Favorite = try XCTUnwrap(photos[8].favorites.first)

        // Only the memory's own row is noted, as a sync that moves it might save it.
        replica.holdsReads = true
        var changes = SavedChanges()
        changes.isKnown = true
        changes.searchSourceSaved = [memory.persistentModelID]
        memory.mediaItem = photos[7]
        memory.mediaID = photos[7].id
        replica.noteSave(changes)
        XCTAssertNil(replica.record(for: photos[7].id), "the photo it moved to is not known yet")
        XCTAssertNil(replica.record(for: photos[20].id), "nor is any other")
        XCTAssertFalse(replica.answersRecords, "a caller reading many photos can tell once")

        replica.holdsReads = false
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: photos[7].id)?.hasWrittenMemory == true }
        XCTAssertTrue(ready, "the moved memory must reach the photo it is under now")
        XCTAssertEqual(replica.record(for: photos[6].id)?.hasWrittenMemory, false)

        // The same for a favorite moved to another photo, noted by its own row only.
        replica.holdsReads = true
        var favoriteChanges = SavedChanges()
        favoriteChanges.isKnown = true
        favoriteChanges.updated = [favorite.persistentModelID]
        favorite.mediaItem = photos[10]
        favorite.mediaID = photos[10].id
        replica.noteSave(favoriteChanges)
        XCTAssertNil(replica.record(for: photos[10].id), "the photo the favorite moved to is not known yet")
        XCTAssertNil(replica.record(at: photos[9].persistentModelID), "nothing is answered while a favorite waits to be read")
        replica.holdsReads = false
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: photos[10].id)?.isFavorite == true }
        XCTAssertTrue(ready, "the moved favorite must reach the photo it is under now")
        XCTAssertEqual(replica.record(for: photos[8].id)?.isFavorite, false)

        // And for a photo's own place name moved to another photo.
        replica.holdsReads = true
        var overrideChanges = SavedChanges()
        overrideChanges.isKnown = true
        overrideChanges.updated = [corner.persistentModelID]
        corner.mediaItem = photos[17]
        corner.mediaID = photos[17].id
        replica.noteSave(overrideChanges)
        XCTAssertNil(replica.record(for: photos[17].id), "the photo the name moved to is not known yet")
        XCTAssertFalse(replica.answersRecords)
        replica.holdsReads = false
        try context.save()
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.record(for: photos[17].id)?.placeOverrideName == "Synthetic Moving Corner"
        }
        XCTAssertTrue(ready, "the moved name must reach the photo it is under now")
        XCTAssertNil(replica.record(for: photos[16].id)?.placeOverrideName)
        XCTAssertTrue(replica.answersRecords)
        assertRecordsMatchModels(store, "after a memory, a favorite and a place name were read again")
    }

    /// The same while everything is read: a memory moved while a full read
    /// runs is not answered for any photo until that read is in.
    func testAMovedMemoryIsNotAnsweredWhileAFullReadRuns() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let memory = Memory(text: "Synthetic words to move", mediaItem: photos[6], mediaID: photos[6].id)
        context.insert(memory)
        try context.save()
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let threshold: Int = PhotoReplica.fullReadThreshold
        // The memory and the photo it was read with are two rows: more than this.
        PhotoReplica.fullReadThreshold = 1
        defer { PhotoReplica.fullReadThreshold = threshold }
        let fullReads: Int = replica.fullReads

        replica.holdsReads = true
        let held: Int = replica.heldReads
        var changes = SavedChanges()
        changes.isKnown = true
        changes.searchSourceSaved = [memory.persistentModelID]
        memory.mediaItem = photos[7]
        memory.mediaID = photos[7].id
        replica.noteSave(changes)
        ready = await waitUntil { () -> Bool in replica.heldReads > held }
        XCTAssertTrue(ready, "the full read must be held")
        XCTAssertNil(replica.record(for: photos[7].id), "the photo it moved to is not known yet")
        XCTAssertNil(replica.record(for: photos[20].id), "nor is any other")
        XCTAssertFalse(replica.answersRecords)

        replica.holdsReads = false
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: photos[7].id)?.hasWrittenMemory == true }
        XCTAssertTrue(ready, "the moved memory must reach the photo it is under now")
        XCTAssertGreaterThan(replica.fullReads, fullReads, "the memory was noted into a full read")
        assertRecordsMatchModels(store, "after a memory moved during a full read")
    }

    func testPhotoOnlyBurstDuringStartupRequiresAnotherFullRead() async throws {
        let context = try makeContext()
        let replica = PhotoReplica()
        replica.holdsReads = true
        defer { replica.holdsReads = false }
        replica.start(container: context.container)
        let held = await waitUntil { replica.heldReads == 1 }
        XCTAssertTrue(held)

        let ids = (0..<5_001).map { "startup-\($0)" }
        for id in ids { context.insert(MediaItem(id: id, captureDate: base)) }
        try context.save()
        XCTAssertNil(replica.snapshot())
        replica.holdsReads = false

        let settled = await waitUntil(timeout: 30) { replica.isCurrent }
        XCTAssertTrue(settled)
        XCTAssertEqual(replica.fullReads, 2)
        let snapshot = try XCTUnwrap(replica.snapshot())
        XCTAssertEqual(Set(snapshot.tables.recordByRow.map { $0.value.id }), Set(ids))
    }

    /// A full read may have fetched its identifiers before a large save
    /// commits. The rows must remain pending and be reconciled before the
    /// replica is current.
    func testLargeSaveDuringFullReadSettlesToAllSavedRows() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let cache = LibraryPhotoFactsCache()
        let memories = try context.fetch(FetchDescriptor<Memory>())
        let overrides = try context.fetch(FetchDescriptor<Moments.PlaceOverride>())
        _ = await cache.facts(store: store, memories: memories, overrides: overrides, favoritesMatter: false)
        let threshold: Int = PhotoReplica.fullReadThreshold
        PhotoReplica.fullReadThreshold = 5
        defer { PhotoReplica.fullReadThreshold = threshold }

        replica.holdsReads = true
        let held: Int = replica.heldReads
        var changes = SavedChanges()
        changes.isKnown = true
        changes.updated = photos.map(\.persistentModelID)
        replica.noteSave(changes)
        ready = await waitUntil { () -> Bool in replica.heldReads > held }
        XCTAssertTrue(ready, "the first full read must be held after it fetched its source rows")

        let additions: [MediaItem] = (0..<12).map { index in
            let photo = MediaItem(id: "mid-read-\(index)", captureDate: base.addingTimeInterval(Double(index)), title: "Midread souvenir \(index)")
            context.insert(photo)
            context.insert(FaceObservation(
                id: "face-mid-read-\(index)",
                mediaID: photo.id,
                rect: (x: 0.1, y: 0.1, w: 0.2, h: 0.2),
                embedding: Data([1, 2, 3]),
                cropData: Data([4, 5]),
                quality: 0.5,
                clusterID: "mid-read-group"
            ))
            return photo
        }
        try context.save()
        XCTAssertNil(replica.snapshot())
        XCTAssertFalse(replica.isCurrent, "the partially reconciled revision must not publish while the held read is running")
        XCTAssertTrue(additions.contains { replica.record(for: $0.id) == nil }, "the in-flight read predates at least some saved rows")
        // Hold the follow-up too, so the first swap alone cannot pass the test.
        withObservationTracking {
            _ = replica.generation
        } onChange: {
            MainActor.assumeIsolated { replica.holdsReads = true }
        }
        replica.holdsReads = false
        ready = await waitUntil { replica.heldReads > held + 1 }
        XCTAssertTrue(ready)
        XCTAssertFalse(replica.isCurrent)
        XCTAssertNil(replica.snapshot())
        XCTAssertNil(replica.photosSnapshot())
        replica.holdsReads = false
        ready = await waitUntil(timeout: 10) { () -> Bool in
            replica.isCurrent && additions.allSatisfy { replica.record(for: $0.id) != nil }
        }
        XCTAssertTrue(ready, "the post-read incremental or full reconciliation must include every committed row")
        XCTAssertEqual(replica.fullReads, 3, "startup, the held read and the oversized photo follow-up")
        assertRecordsMatchModels(store, "after a large save landed during a full read")
        XCTAssertEqual(store.items.count, photos.count + additions.count)
        let searchMatches: Set<String>? = LibrarySearchIndex.matchingIDs(
            query: "midread",
            store: store,
            people: [],
            personIndex: [:],
            context: context,
            calendar: calendar
        )
        XCTAssertEqual(searchMatches, Set(additions.map(\.id)), "search sees every committed row after the burst")
        let people: [PeopleStripEntry] = await PeopleStrip.row(store: store, people: [])
        let group: PeopleStripEntry? = people.first { $0.clusterID == "mid-read-group" }
        XCTAssertEqual(group?.mediaIDs, Set(additions.map(\.id)), "the people index includes the complete saved burst")

        let refreshed = await cache.facts(store: store, memories: memories, overrides: overrides, favoritesMatter: false)
        let facts = try XCTUnwrap(refreshed)
        let grouped = try XCTUnwrap(LibraryRegroupEngine.run(.init(
            items: facts.regular, screenshots: facts.screenshots, scopeIDs: group?.mediaIDs,
            criteria: .default, editingItemID: nil, personIDsByMediaID: [:], searchMatches: nil,
            places: cache.places, tripNames: [:], stackIndex: .empty, calendar: .current
        )))
        let expected = store.items.filter { group?.mediaIDs.contains($0.id) == true }
        XCTAssertEqual(grouped.unfolded, LibraryFilterEngine.sections(
            forVisibleItems: expected, by: .story, sortOrder: .newestFirst
        ))
    }

    /// Two live rows sharing a string id: `record(for:)` answers neither,
    /// and `record(at:)` answers the row asked for.
    func testARowIsAnsweredByItsOwnRecordWhenTwoShareAnID() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)

        let twin = MediaItem(id: photos[3].id, captureDate: base, kind: .video, title: "Synthetic twin")
        context.insert(twin)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(at: twin.persistentModelID) != nil }
        XCTAssertTrue(ready)
        XCTAssertNil(replica.record(for: photos[3].id), "two live rows share the id")
        XCTAssertEqual(replica.record(at: twin.persistentModelID)?.kindRaw, MediaKind.video.rawValue)
        XCTAssertEqual(replica.record(at: photos[3].persistentModelID)?.kindRaw, photos[3].kind.rawValue)
    }

    /// A save on another thread is read without anything asking the
    /// replica first: the note it posts reaches the main thread on its own.
    func testABackgroundSaveIsReadWithoutBeingAsked() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        let ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let rowsBefore: Int = replica.rowsRead
        let generationBefore: Int = replica.generation

        let container: ModelContainer = context.container
        let id: String = photos[4].id
        try await Task.detached { () throws -> Void in
            let background: ModelContext = ModelContext(container)
            let descriptor: FetchDescriptor<MediaItem> = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id })
            guard let photo = try background.fetch(descriptor).first else { return }
            photo.title = "Synthetic title from another thread"
            try background.save()
        }.value
        // Only counters are watched: every answering call takes the notes itself.
        let read: Bool = await waitUntil { () -> Bool in replica.generation != generationBefore }
        XCTAssertTrue(read, "the save was never read")
        XCTAssertGreaterThan(replica.rowsRead, rowsBefore)
        XCTAssertEqual(replica.record(for: id)?.title, "Synthetic title from another thread")
    }

    /// Saves to another container (each test, and each window's preview,
    /// can make one) are not noted: nothing is read and nothing waits.
    func testSavesToAnotherContainerAreNotNoted() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        let ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let rowsBefore: Int = replica.rowsRead
        let fullReadsBefore: Int = replica.fullReads

        let other: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        other.mainContext.insert(MediaItem(id: photos[5].id, captureDate: base))
        try other.mainContext.save()
        try await Task.detached { () throws -> Void in
            let background: ModelContext = ModelContext(other)
            background.insert(MediaItem(id: "photo-elsewhere", captureDate: Date(timeIntervalSince1970: 0)))
            try background.save()
        }.value
        XCTAssertTrue(replica.isCurrent, "a save to another container left something waiting")
        XCTAssertNotNil(replica.record(for: photos[5].id))
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(replica.isCurrent)
        XCTAssertEqual(replica.rowsRead, rowsBefore)
        XCTAssertEqual(replica.fullReads, fullReadsBefore)
    }

    /// A save notification with no context cannot say which store it saved
    /// to: everything is read again, and nothing is answered meanwhile.
    func testASaveWithNoContextReadsEverythingAgain() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let fullReadsBefore: Int = replica.fullReads

        NotificationCenter.default.post(name: ModelContext.didSave, object: nil, userInfo: nil)
        XCTAssertNil(replica.record(for: photos[1].id), "nothing is answered until everything is read again")
        ready = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertGreaterThan(replica.fullReads, fullReadsBefore)
        XCTAssertNotNil(replica.record(for: photos[1].id))
    }

    /// A favorite changed on its own (as sync does, without touching the
    /// photo): the photo is not answered while the save waits to be read,
    /// and then answers with the new value.
    func testAFavoriteChangedOnItsOwnReachesItsPhoto() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let liked: MediaItem = photos[1]
        XCTAssertEqual(replica.record(for: liked.id)?.isFavorite, true)
        let favorite: Favorite = try XCTUnwrap(liked.favorites.first { (row: Favorite) -> Bool in row.accountID == MomentsAccount.localID })

        replica.holdsReads = true
        let held: Int = replica.heldReads
        favorite.isFavorite = false
        try context.save()
        ready = await waitUntil { () -> Bool in replica.heldReads > held }
        XCTAssertTrue(ready, "the read must be held")
        XCTAssertNil(replica.record(for: liked.id), "not answered while the favorite waits to be read")
        replica.holdsReads = false
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: liked.id)?.isFavorite == false }
        XCTAssertTrue(ready, "the favorite's change must reach its photo")

        // Moved to another photo: both photos change.
        let other: MediaItem = photos[4]
        favorite.isFavorite = true
        favorite.mediaItem = other
        favorite.mediaID = other.id
        try context.save()
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.record(for: other.id)?.isFavorite == true && replica.record(for: liked.id)?.isFavorite == false
        }
        XCTAssertTrue(ready, "a moved favorite must reach both photos")
        assertRecordsMatchModels(store, "after a favorite moved")
    }

    /// A memory edited while another read is held reaches its table and its
    /// photo once the read is let go.
    func testAMemorySavedDuringAReadReachesTheTables() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let noted: MediaItem = photos[5]
        let memory: Memory = try XCTUnwrap(noted.memories.first)

        replica.holdsReads = true
        let held: Int = replica.heldReads
        photos[2].userCorrectedCaptureDateUTC = base.addingTimeInterval(86_400 * 4)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.heldReads > held }
        XCTAssertTrue(ready, "the first read must be held")
        memory.text = "Synthetic words, edited during a read"
        try context.save()
        XCTAssertNil(replica.snapshot(), "no snapshot while the memory waits")
        replica.holdsReads = false

        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.snapshot()?.tables.memories(ofPhoto: noted.id).first?.text == "Synthetic words, edited during a read"
        }
        XCTAssertTrue(ready, "the memory edited during a read must reach the table")
        try assertTablesMatchModels(store, context: context, "after a memory saved during a read")
    }

    /// A save from another context on another thread (as an import or the
    /// face scan makes) while a read is held reaches the records, and the
    /// photo is not answered from then until its new record is in.
    func testASaveFromAnotherContextDuringAReadReachesTheRecords() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)

        replica.holdsReads = true
        let held: Int = replica.heldReads
        photos[3].userCorrectedCaptureDateUTC = base.addingTimeInterval(86_400 * 2)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.heldReads > held }
        XCTAssertTrue(ready, "the first read must be held")

        let container: ModelContainer = context.container
        let id: String = photos[4].id
        let corrected: Date = base.addingTimeInterval(-86_400 * 9)
        try await Task.detached { () throws -> Void in
            let background: ModelContext = ModelContext(container)
            let descriptor: FetchDescriptor<MediaItem> = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id })
            guard let photo = try background.fetch(descriptor).first else { return }
            photo.userCorrectedCaptureDateUTC = corrected
            try background.save()
        }.value
        ready = await waitUntil { () -> Bool in replica.record(for: id) == nil }
        XCTAssertTrue(ready, "once the save is noted, the photo is not answered while its read waits")
        replica.holdsReads = false

        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: id)?.effectiveCaptureDate == corrected }
        XCTAssertTrue(ready, "the other context's save must reach the records")
        XCTAssertNotNil(replica.record(for: photos[3].id))
    }

    /// Renaming a place, by its name or by its own override, reads the
    /// place table again and no photo: every photo there, and under it,
    /// takes the new name from the table.
    func testARenamedPlaceReadsOnlyThePlaceTable() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context, count: 60)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        #if DEBUG
        let fullReads: Int = replica.fullReads
        let rowsRead: Int = replica.rowsRead
        #endif
        var from: Int = replica.generation

        let harbour: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-harbour" })).first)
        context.insert(PlaceOverride(nameOverride: "Synthetic Harbour, as we call it", place: harbour))
        try context.save()
        XCTAssertNil(replica.places(), "a renamed place is not answered before it is read")
        XCTAssertNil(replica.record(for: "photo-4").flatMap { (record: PhotoRecord) -> PhotoPlaceNames? in replica.placeNames(of: record) })
        ready = await waitUntil { () -> Bool in replica.isCurrent && names(replica, "photo-4")?.display == "Synthetic Harbour, as we call it" }
        XCTAssertTrue(ready, "the override must reach the photos at the place")
        XCTAssertEqual(replica.changes(since: from), ReplicaChanges(placesChanged: true), "no photo record changed")
        assertRecordsMatchModels(store, "after a place's own override")

        // A city renamed: its area and spot, and every photo under them.
        from = replica.generation
        let city: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-city" })).first)
        city.name = "Synthetic Metropolis"
        try context.save()
        XCTAssertNotNil(replica.record(for: "photo-2"), "a place renamed leaves its photos' records answered")
        XCTAssertNil(names(replica, "photo-2"), "only their names wait for the place table")
        ready = await waitUntil { () -> Bool in replica.isCurrent && names(replica, "photo-2")?.named == "Synthetic Metropolis" }
        XCTAssertTrue(ready, "a city's new name must reach the photos at the unnamed spot under it")
        XCTAssertEqual(replica.changes(since: from), ReplicaChanges(placesChanged: true), "no photo record changed")
        assertRecordsMatchModels(store, "after a city renamed")
        try assertTablesMatchModels(store, context: context, "after a city renamed")
        #if DEBUG
        XCTAssertEqual(replica.fullReads, fullReads, "no full read")
        XCTAssertEqual(replica.rowsRead, rowsRead, "no photo read again")
        #endif
    }

    /// A place renamed while a photo just moved to it is being read: the
    /// read may hold the old name, and the old links did not tie the photo
    /// to that place, so the photo must be read once more after it.
    func testAPlaceSavedWhileAMovedPhotoIsReadReachesIt() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 30)
        let store: LibraryStore = makeStore(context: context)
        var ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        let harbour: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-harbour" })).first)

        store.photoReplica.holdsReads = true
        let held: Int = store.photoReplica.heldReads
        photos[2].place = harbour
        try context.save()
        ready = await waitUntil { () -> Bool in store.photoReplica.heldReads > held }
        XCTAssertTrue(ready, "the moved photo's read must be held")
        harbour.name = "Synthetic Harbour, renamed"
        try context.save()
        store.photoReplica.holdsReads = false

        ready = await waitUntil { () -> Bool in
            store.photoReplica.isCurrent && names(store.photoReplica, photos[2].id)?.effective == "Synthetic Harbour, renamed"
        }
        XCTAssertTrue(ready, "the rename must reach the photo that moved there during the read")
        assertRecordsMatchModels(store, "after a rename during a read")
    }

    /// A full read started because many photos changed answers every
    /// other photo while it runs, and afterwards says which photos it
    /// changed, so the search reads only those again.
    func testAFullReadForManyChangesStillAnswersTheOthers() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 60)
        let store: LibraryStore = makeStore(context: context)
        var ready: Bool = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        let threshold: Int = PhotoReplica.fullReadThreshold
        PhotoReplica.fullReadThreshold = 5
        defer { PhotoReplica.fullReadThreshold = threshold }
        let fullReads: Int = store.photoReplica.fullReads
        let from: Int = store.photoReplica.generation

        store.photoReplica.holdsReads = true
        let held: Int = store.photoReplica.heldReads
        let changed: [MediaItem] = Array(photos[20..<30])
        for photo in changed { photo.userCorrectedCaptureDateUTC = base.addingTimeInterval(-86_400 * 400) }
        try context.save()
        ready = await waitUntil { () -> Bool in store.photoReplica.heldReads > held }
        XCTAssertTrue(ready, "the read must be held")
        for photo in changed { XCTAssertNil(store.photoReplica.record(for: photo.id), "a changed photo waits for the read") }
        XCTAssertNotNil(store.photoReplica.record(for: photos[1].id), "an unchanged photo is still answered during the full read")
        store.photoReplica.holdsReads = false

        ready = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertEqual(store.photoReplica.fullReads, fullReads + 1)
        XCTAssertEqual(store.photoReplica.changedIDs(since: from), Set(changed.map(\.id)), "the full read says which photos it changed")
        assertRecordsMatchModels(store, "after a full read for many changes")

        // A save that says nothing: no photo is answered until the read is in,
        // and the read finds nothing changed.
        let before: Int = store.photoReplica.generation
        store.photoReplica.noteUnknownSave()
        XCTAssertNil(store.photoReplica.record(for: photos[1].id))
        ready = await waitUntil { () -> Bool in store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertEqual(store.photoReplica.changedIDs(since: before), [], "nothing changed")
        XCTAssertNotNil(store.photoReplica.record(for: photos[1].id))
    }

    /// A place renamed and a place's own override added while the first
    /// full read is in flight reach every photo under them.
    func testSavesDuringTheFirstFullReadReachTheRecords() async throws {
        let context: ModelContext = try makeContext()
        try makeLibrary(context: context, count: 60)
        PhotoReplica.isEnabled = true
        let store: LibraryStore = LibraryStore()
        store.photoReplica.holdsReads = true
        store.start(context: context)
        var ready: Bool = await waitUntil { () -> Bool in store.photoReplica.heldReads > 0 }
        XCTAssertTrue(ready, "the first full read must be held")

        let harbour: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-harbour" })).first)
        harbour.name = "Synthetic Harbour, renamed"
        let city: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-city" })).first)
        context.insert(PlaceOverride(nameOverride: "Synthetic City, as we call it", place: city))
        try context.save()
        store.photoReplica.holdsReads = false

        ready = await waitUntil { () -> Bool in
            store.photoReplica.isCurrent
                && names(store.photoReplica, "photo-10")?.effective == "Synthetic Harbour, renamed"
        }
        XCTAssertTrue(ready, "saves during the first read must reach the records")
        assertRecordsMatchModels(store, "after saves during the first read")
    }
    #endif

    /// A tag added, removed, renamed and deleted, a place renamed through
    /// its own override, a chapter renamed and a new one, and a photo given
    /// to the partner from Apple Photos in another time zone: each reaches
    /// the records and the small tables, and none of them is answered from
    /// the moment its save returns until it is read.
    /// Renames of places by override: another person's (which renames
    /// nothing here), a blank one, and this person's, edited and taken
    /// back. And a tag link moved to another photo.
    func testPlaceOverridesAndAMovedTagLinkMatchTheModels() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 60)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        let city: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-city" })).first)
        let area: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-area" })).first)

        context.insert(PlaceOverride(accountID: "synthetic-partner", nameOverride: "Synthetic Their City", place: city))
        context.insert(PlaceOverride(nameOverride: "   ", place: area))
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertNil(replica.places()?["place-city"]?.correctedName, "another person's rename does not rename it here")
        assertRecordsMatchModels(store, "after another person's and a blank rename")
        try assertTablesMatchModels(store, context: context, "after another person's and a blank rename")

        let rename = PlaceOverride(nameOverride: "Synthetic Riverside", place: city)
        context.insert(rename)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.places()?["place-city"]?.correctedName == "Synthetic Riverside" }
        XCTAssertTrue(ready, "this person's rename must reach the place table")
        assertRecordsMatchModels(store, "after this person's rename")
        try assertTablesMatchModels(store, context: context, "after this person's rename")

        rename.nameOverride = "Synthetic Riverbank"
        try context.save()
        XCTAssertNil(replica.places(), "an edited rename is not answered before it is read")
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.places()?["place-city"]?.correctedName == "Synthetic Riverbank" }
        XCTAssertTrue(ready, "an edited rename must reach the place table")
        assertRecordsMatchModels(store, "after a rename edited")

        context.delete(rename)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.places()?["place-city"]?.correctedName == nil }
        XCTAssertTrue(ready, "a rename taken back must leave the place table")
        assertRecordsMatchModels(store, "after a rename taken back")
        try assertTablesMatchModels(store, context: context, "after a rename taken back")

        // A tag link moved from one photo to another reaches both.
        let link: MediaTag = try XCTUnwrap(photos[4].mediaTags.first { (link: MediaTag) -> Bool in link.tag?.id == "tag-sea" })
        XCTAssertTrue(photos[1].mediaTags.isEmpty)
        link.mediaItem = photos[1]
        link.mediaID = photos[1].id
        try context.save()
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.record(for: photos[1].id)?.tagIDs == ["tag-sea"]
                && replica.record(for: photos[4].id)?.tagIDs.contains("tag-sea") == false
        }
        XCTAssertTrue(ready, "a moved tag link must reach the photo it left and the one it joined")
        assertRecordsMatchModels(store, "after a tag link moved")
    }

    func testTagsPlacesAndChaptersReachTheirTables() async throws {
        let context: ModelContext = try makeContext()
        let photos: [MediaItem] = try makeLibrary(context: context, count: 60)
        let store: LibraryStore = makeStore(context: context)
        let replica: PhotoReplica = store.photoReplica
        var ready: Bool = await waitUntil { () -> Bool in replica.isCurrent }
        XCTAssertTrue(ready)
        try assertTablesMatchModels(store, context: context, "after the first read")
        #if DEBUG
        let fullReads: Int = replica.fullReads
        #endif
        let sea: Tag = try XCTUnwrap(try context.fetch(FetchDescriptor<Tag>(predicate: #Predicate<Tag> { $0.id == "tag-sea" })).first)
        let food: Tag = try XCTUnwrap(try context.fetch(FetchDescriptor<Tag>(predicate: #Predicate<Tag> { $0.id == "tag-food" })).first)

        // A tag added to a photo that had none.
        let plain: MediaItem = photos[1]
        XCTAssertTrue(plain.tags.isEmpty)
        plain.addTag(food, context: context)
        try context.save()
        XCTAssertNil(replica.record(for: plain.id), "a new tag link is not answered before it is read")
        ready = await waitUntil { () -> Bool in replica.record(for: plain.id)?.tagIDs == ["tag-food"] }
        XCTAssertTrue(ready, "a tag added must reach its photo")
        assertRecordsMatchModels(store, "after a tag added")

        // And taken off again.
        plain.removeTag(food, context: context)
        try context.save()
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.record(for: plain.id)?.tagIDs == [] }
        XCTAssertTrue(ready, "a tag removed must reach its photo")
        assertRecordsMatchModels(store, "after a tag removed")

        // A tag renamed: the tag table changes, no photo record does.
        var from: Int = replica.generation
        sea.name = "Synthetic Seaside"
        try context.save()
        XCTAssertNil(replica.tags(), "a renamed tag is not answered before it is read")
        XCTAssertNotNil(replica.record(for: photos[4].id), "a tag rename leaves the photos answered")
        ready = await waitUntil { () -> Bool in replica.isCurrent && replica.tags()?["tag-sea"]?.displayName == "Synthetic Seaside" }
        XCTAssertTrue(ready, "a renamed tag must reach the tag table")
        XCTAssertEqual(replica.changes(since: from), ReplicaChanges(tagsChanged: true), "only the tag table changed")
        try assertTablesMatchModels(store, context: context, "after a tag renamed")

        // A tag deleted: its photos are read again without it.
        let tagged: [String] = photos.filter { (photo: MediaItem) -> Bool in photo.tags.contains { (tag: Tag) -> Bool in tag.id == "tag-food" } }.map(\.id)
        XCTAssertFalse(tagged.isEmpty)
        context.delete(food)
        try context.save()
        XCTAssertNil(replica.tags(), "a deleted tag is not answered before it is read")
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.tags()?["tag-food"] == nil
                && tagged.allSatisfy { (id: String) -> Bool in replica.record(for: id)?.tagIDs.contains("tag-food") == false }
        }
        XCTAssertTrue(ready, "a deleted tag must leave the tag table and its photos")
        assertRecordsMatchModels(store, "after a tag deleted")
        try assertTablesMatchModels(store, context: context, "after a tag deleted")

        // A place renamed through its own override names the places under it.
        let area: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-area" })).first)
        from = replica.generation
        context.insert(PlaceOverride(nameOverride: "Synthetic Old Town", place: area))
        try context.save()
        XCTAssertNil(replica.places(), "a renamed place is not answered before it is read")
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.places()?["place-spot-0a1b2c"]?.resolvedName == "Synthetic Old Town"
        }
        XCTAssertTrue(ready, "a place's rename must reach the place table, the places under it too")
        XCTAssertEqual(replica.changes(since: from)?.placesChanged, true)
        assertRecordsMatchModels(store, "after a place renamed")
        try assertTablesMatchModels(store, context: context, "after a place renamed")

        // A chapter renamed, and a new one.
        let tripA: Trip = try XCTUnwrap(try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate<Trip> { $0.id == "trip-a" })).first)
        from = replica.generation
        tripA.overrideName = "Synthetic Spring"
        context.insert(Trip(id: "trip-c", name: "Synthetic Trip C"))
        try context.save()
        XCTAssertNil(replica.trips(), "a renamed chapter is not answered before it is read")
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.trips()?["trip-a"]?.effectiveName == "Synthetic Spring" && replica.trips()?["trip-c"] != nil
        }
        XCTAssertTrue(ready, "a renamed and a new chapter must reach the chapter table")
        XCTAssertEqual(replica.changes(since: from), ReplicaChanges(tripsChanged: true), "only the chapter table changed")
        try assertTablesMatchModels(store, context: context, "after chapters changed")

        // A place deleted: its photos are read again without it.
        let harbour: Place = try XCTUnwrap(try context.fetch(FetchDescriptor<Place>(predicate: #Predicate<Place> { $0.id == "place-harbour" })).first)
        let atHarbour: [String] = photos.filter { (photo: MediaItem) -> Bool in photo.place?.id == "place-harbour" }.map(\.id)
        XCTAssertFalse(atHarbour.isEmpty)
        context.delete(harbour)
        try context.save()
        XCTAssertNil(replica.places(), "a deleted place is not answered before it is read")
        ready = await waitUntil { () -> Bool in
            replica.isCurrent && replica.places()?["place-harbour"] == nil
                && atHarbour.allSatisfy { (id: String) -> Bool in replica.record(for: id).map { (record: PhotoRecord) -> Bool in record.placeID == nil } ?? false }
        }
        XCTAssertTrue(ready, "a deleted place must leave the place table and its photos")
        assertRecordsMatchModels(store, "after a place deleted")
        try assertTablesMatchModels(store, context: context, "after a place deleted")

        // A photo's source, owner and time zone.
        let moved: MediaItem = photos[2]
        moved.source = .photos
        moved.ownerAccountID = "synthetic-partner"
        moved.timeZoneIdentifier = "Europe/Berlin"
        moved.localTimeZoneOffsetMinutes = 60
        try context.save()
        ready = await waitUntil { () -> Bool in replica.record(for: moved.id)?.timeZoneIdentifier == "Europe/Berlin" }
        XCTAssertTrue(ready, "a photo's source, owner and time zone must reach its record")
        assertRecordsMatchModels(store, "after a photo's source, owner and time zone changed")
        #if DEBUG
        XCTAssertEqual(replica.fullReads, fullReads, "saves are read row by row, not by a full read")
        #endif
    }
}

final class ShardedTableTests: XCTestCase {
    /// It answers as a dictionary would, and a copy keeps what it had.
    func testItAnswersAsADictionaryAndCopiesStayApart() {
        var table = ShardedTable<String, Int>()
        var expected: [String: Int] = [:]
        for index in 0..<2_000 {
            table["key-\(index)"] = index
            expected["key-\(index)"] = index
        }
        let copy: ShardedTable<String, Int> = table
        for index in stride(from: 0, to: 2_000, by: 3) {
            table["key-\(index)"] = nil
            expected["key-\(index)"] = nil
        }
        table["key-1"] = 100
        expected["key-1"] = 100
        XCTAssertNil(table.removeValue(forKey: "missing"))
        XCTAssertEqual(table.removeValue(forKey: "key-2"), 2)
        expected["key-2"] = nil
        table.update("key-new", default: 7) { (value: inout Int) in value += 1 }
        table.update("key-4", default: 0) { (value: inout Int) in value += 1 }
        expected["key-new"] = 8
        expected["key-4"] = 5

        XCTAssertEqual(table.count, expected.count)
        var seen: [String: Int] = [:]
        for (key, value) in table { seen[key] = value }
        XCTAssertEqual(seen, expected)
        // Looked up, not only walked: a value moved into a removed one's
        // place must still be found by its key.
        for index in 0..<2_000 {
            let key: String = "key-\(index)"
            XCTAssertEqual(table[key], expected[key], key)
        }
        XCTAssertEqual(table["key-new"], 8)

        // Removing every key in turn removes keys that were just moved.
        var shrinking: ShardedTable<String, Int> = table
        var left: [String: Int] = expected
        for key in expected.keys.sorted() {
            XCTAssertEqual(shrinking.removeValue(forKey: key), left.removeValue(forKey: key), key)
            if let other = left.keys.first { XCTAssertEqual(shrinking[other], left[other], other) }
        }
        XCTAssertTrue(shrinking.isEmpty)
        XCTAssertEqual(table.count, expected.count, "a copy changed after it was made is not this table")
        XCTAssertEqual(table["key-1"], 100)

        XCTAssertEqual(copy.count, 2_000)
        for index in 0..<2_000 { XCTAssertEqual(copy["key-\(index)"], index) }
        XCTAssertNil(copy["key-new"])
    }

    func testAnEmptyTableAndOneMadeRoomFor() {
        var table = ShardedTable<Int, String>()
        XCTAssertTrue(table.isEmpty)
        XCTAssertEqual(table.count, 0)
        XCTAssertEqual(Array(table).count, 0)
        XCTAssertNil(table[3])
        XCTAssertNil(table.removeValue(forKey: 3))
        table[3] = nil
        XCTAssertEqual(table.count, 0)

        table.reserveCapacity(10_000)
        XCTAssertTrue(table.isEmpty)
        for key in 0..<10_000 { table[key] = "value-\(key)" }
        XCTAssertEqual(table.count, 10_000)
        XCTAssertFalse(table.isEmpty)
        XCTAssertEqual(Set(table.map { (entry: (key: Int, value: String)) -> Int in entry.key }), Set(0..<10_000))
        XCTAssertEqual(table[9_999], "value-9999")
    }
}
