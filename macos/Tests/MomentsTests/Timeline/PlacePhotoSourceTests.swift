import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The long-stay finder, the search for home places and the chapter judge's
/// first look read the photos from the photo replica's records and give
/// what the models give. Synthetic data, in-memory stores.
@MainActor
final class PlacePhotoSourceTests: XCTestCase {
    private let base: Date = Date(timeIntervalSince1970: 1_700_000_000)
    private var container: ModelContainer?
    private var wasEnabled: Bool = false

    override func setUp() async throws {
        wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasEnabled
        container = nil
    }

    /// 90 days at home under a named area and city, a 40-day stay
    /// elsewhere, two trips, photos from the other Mac, a deleted photo, a
    /// screenshot, corrected dates, time zone offsets and photos without a
    /// place.
    private func makeContext() throws -> ModelContext {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        let city: Place = Place(id: "city-home", name: "Synthetic Town", kind: .city, latitude: 10.0, longitude: 20.0)
        let area: Place = Place(id: "area-home", name: "Synthetic Quarter", kind: .area, latitude: 10.0, longitude: 20.0, parent: city)
        let spot: Place = Place(id: "spot-home", name: "Unknown place", kind: .spot, latitude: 10.0, longitude: 20.0, parent: area)
        let stayCity: Place = Place(id: "city-stay", name: "Synthetic Port", kind: .city, latitude: 30.0, longitude: 40.0)
        for place in [city, area, spot, stayCity] { context.insert(place) }
        let trips: [Trip] = [Trip(id: "trip-a", name: "Synthetic trip A"), Trip(id: "trip-b", name: "Synthetic trip B")]
        for trip in trips { context.insert(trip) }
        var index = 0
        func add(day: Int, hour: Int, latitude: Double?, longitude: Double?, place: Place?, trip: Trip?) {
            let photo: MediaItem = MediaItem(
                id: "photo-\(String(format: "%04d", index))",
                captureDate: index % 37 == 0 ? nil : base.addingTimeInterval(Double(day) * 86_400 + Double(hour) * 3_600),
                latitude: latitude,
                longitude: longitude,
                isScreenshot: index % 41 == 3,
                title: "Synthetic \(index)",
                place: place,
                trip: trip,
                localTimeZoneOffsetMinutes: index % 5 == 0 ? nil : 60 * (index % 3),
                userCorrectedCaptureDateUTC: index % 23 == 0 ? base.addingTimeInterval(Double(day) * 86_400 - 7_200) : nil
            )
            photo.tripID = trip?.id
            if index % 19 == 7 { photo.sourceRaw = SyncModelCoding.sharedSourceRaw }
            if index % 53 == 11 { photo.deletedAt = base }
            context.insert(photo)
            index += 1
        }
        for day in 0..<90 where !(40..<45).contains(day) {
            for hour in [9, 13, 19] {
                let hasPlace: Bool = (day + hour) % 7 != 0
                add(day: day, hour: hour, latitude: hasPlace ? 10.0 : nil, longitude: hasPlace ? 20.0 : nil, place: hasPlace ? (hour == 13 ? area : spot) : nil, trip: nil)
            }
        }
        for day in 40..<45 {
            for hour in 8..<14 {
                add(day: day, hour: hour, latitude: 15.0, longitude: 25.0, place: nil, trip: day < 42 ? trips[0] : trips[1])
            }
        }
        for day in 90..<130 {
            for hour in [10, 18] {
                add(day: day, hour: hour, latitude: 30.0, longitude: 40.0, place: stayCity, trip: nil)
            }
        }
        try context.save()
        return context
    }

    private func makeStore(_ context: ModelContext) -> LibraryStore {
        let store: LibraryStore = LibraryStore()
        store.start(context: context)
        return store
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func readyStore() async throws -> (LibraryStore, ModelContext) {
        let context: ModelContext = try makeContext()
        let store: LibraryStore = makeStore(context)
        let ready: Bool = await waitUntil { store.photoReplica.photosAreCurrent }
        XCTAssertTrue(ready)
        return (store, context)
    }

    func testCityNamesFromRecordsMatchTheModels() async throws {
        let (store, context) = try await readyStore()
        let snapshot: ReplicaSnapshot = try XCTUnwrap(store.photoReplica.photosSnapshot())
        let items: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>())
        var named = 0
        for item in items where item.deletedAt == nil {
            guard let record: PhotoRecord = snapshot.tables.record(for: item.id) else { continue }
            let fromRecord: String? = PlacePhotoSource.cityName(of: record, places: snapshot.tables.placeTable)
            XCTAssertEqual(fromRecord, KnownPlaceStore.cityName(of: item), item.id)
            if fromRecord != nil { named += 1 }
        }
        XCTAssertGreaterThan(named, 0)
        let ids: [String] = store.regularIDs
        XCTAssertEqual(
            PlacePhotoSource.cityName(ofPhotoIDs: ids, tables: snapshot.tables),
            KnownPlaceStore.cityName(of: store.regularItems)
        )
    }

    func testHomePlacesFromTheReplicaMatchTheModels() async throws {
        let (store, _) = try await readyStore()
        let fromReplica: [FoundPlace] = await KnownPlaceStore.findPlaces(store: store, book: KnownPlaceBook())
        XCTAssertEqual(PlacePhotoSource.lastAnswered, true)
        let fromModels: [FoundPlace] = await KnownPlaceStore.findPlaces(items: store.regularItems, book: KnownPlaceBook())
        XCTAssertEqual(fromReplica, fromModels)
        XCTAssertFalse(fromReplica.isEmpty)
        XCTAssertTrue(fromReplica.contains { (place: FoundPlace) -> Bool in place.name == "Synthetic Town" })
    }

    func testLongStaysFromTheReplicaMatchTheModels() async throws {
        let (store, context) = try await readyStore()
        let book: KnownPlaceBook = KnownPlaceBook()
        let replicaFinds: PlaceChapterFinds? = await LongStayFinder.find(store: store, key: 9_000_001, book: book)
        let fromReplica: PlaceChapterFinds = try XCTUnwrap(replicaFinds)
        XCTAssertEqual(PlacePhotoSource.lastAnswered, true)
        // The same library through a store without the replica: the models.
        PhotoReplica.isEnabled = false
        let modelsStore: LibraryStore = makeStore(context)
        let modelFinds: PlaceChapterFinds? = await LongStayFinder.find(store: modelsStore, key: 9_000_002, book: book)
        let fromModels: PlaceChapterFinds = try XCTUnwrap(modelFinds)
        XCTAssertEqual(PlacePhotoSource.lastAnswered, false)
        XCTAssertEqual(fromReplica.stays, fromModels.stays)
        XCTAssertEqual(fromReplica.frequentPlaceIDs, fromModels.frequentPlaceIDs)
        XCTAssertEqual(fromReplica.home, fromModels.home)
        XCTAssertEqual(fromReplica.receivedIDs, fromModels.receivedIDs)
        XCTAssertFalse(fromReplica.receivedIDs.isEmpty)
    }

    func testTripFactsFromRecordsMatchTheModels() async throws {
        let (store, context) = try await readyStore()
        let snapshot: ReplicaSnapshot = try XCTUnwrap(store.photoReplica.photosSnapshot())
        let facts: [String: TripPhotoFacts] = ChapterEvidenceBuilder.tripFacts(snapshot.tables)
        let trips: [Trip] = try context.fetch(FetchDescriptor<Trip>())
        XCTAssertEqual(Set(facts.keys), Set(trips.filter { (trip: Trip) -> Bool in !trip.items.isEmpty }.map(\.id)))
        for trip in trips {
            let items: [MediaItem] = trip.orderedItems
            let fact: TripPhotoFacts = try XCTUnwrap(facts[trip.id], trip.id)
            XCTAssertEqual(fact.stops, ChapterEvidenceBuilder.stops(of: items), trip.id)
            // A chapter's time zone is its photos' most common one (#519),
            // as `calendar(for:)` works it out from the models.
            XCTAssertEqual(
                fact.timeZoneOffsetMinutes,
                ChapterEvidenceBuilder.modeTimeZoneOffset(of: items.compactMap(\.localTimeZoneOffsetMinutes)),
                trip.id
            )
            XCTAssertEqual(
                ChapterEvidenceBuilder.calendar(timeZoneOffsetMinutes: fact.timeZoneOffsetMinutes).timeZone,
                ChapterEvidenceBuilder.calendar(for: items).timeZone,
                trip.id
            )
        }
        // The fixture tells the most common offset from the first photo's,
        // so the check above would catch the records going back to the first.
        let tripA: Trip = try XCTUnwrap(trips.first { (trip: Trip) -> Bool in trip.id == "trip-a" })
        XCTAssertNotEqual(
            facts["trip-a"]?.timeZoneOffsetMinutes,
            tripA.orderedItems.lazy.compactMap(\.localTimeZoneOffsetMinutes).first
        )

        // A photo moved to the other trip: once read, the facts follow.
        // A dated photo, so it is a stop the facts must move.
        let moved: MediaItem = try XCTUnwrap(trips.first { (trip: Trip) -> Bool in trip.id == "trip-a" }?.orderedItems.first { (item: MediaItem) -> Bool in item.effectiveCaptureDate != nil })
        let other: Trip = try XCTUnwrap(trips.first { (trip: Trip) -> Bool in trip.id == "trip-b" })
        moved.trip = other
        moved.tripID = other.id
        try context.save()
        XCTAssertNil(store.photoReplica.photosSnapshot(), "a photo save waits to be read")
        let caughtUp: Bool = await waitUntil { store.photoReplica.photosAreCurrent }
        XCTAssertTrue(caughtUp)
        let after: [String: TripPhotoFacts] = ChapterEvidenceBuilder.tripFacts(try XCTUnwrap(store.photoReplica.photosSnapshot()).tables)
        XCTAssertEqual(after[other.id]?.stops, ChapterEvidenceBuilder.stops(of: other.orderedItems))
        let first: Trip = try XCTUnwrap(trips.first { (trip: Trip) -> Bool in trip.id == "trip-a" })
        XCTAssertEqual(after[first.id]?.stops, ChapterEvidenceBuilder.stops(of: first.orderedItems))
        XCTAssertFalse(after[first.id]?.stops.contains { (stop: PhotoStop) -> Bool in stop.id == moved.id } ?? true)
        XCTAssertTrue(after[other.id]?.stops.contains { (stop: PhotoStop) -> Bool in stop.id == moved.id } ?? false)
    }

    /// Replica off: the place searches answer from the models, as before.
    func testReplicaOffReadsTheModels() async throws {
        PhotoReplica.isEnabled = false
        let context: ModelContext = try makeContext()
        let store: LibraryStore = makeStore(context)
        let found: [FoundPlace] = await KnownPlaceStore.findPlaces(store: store, book: KnownPlaceBook())
        XCTAssertEqual(PlacePhotoSource.lastAnswered, false)
        let fromModels: [FoundPlace] = await KnownPlaceStore.findPlaces(items: store.regularItems, book: KnownPlaceBook())
        XCTAssertEqual(found, fromModels)
    }
}
