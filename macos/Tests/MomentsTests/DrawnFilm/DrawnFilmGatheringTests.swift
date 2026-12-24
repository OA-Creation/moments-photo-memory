import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// What a drawn film's packet takes from the store. Synthetic library only.
@MainActor
final class DrawnFilmGatheringTests: XCTestCase {
    private let tripID = "synthetic-trip"
    private let day = "2000-03-02"

    private func library(change: (ModelContext, MediaItem) throws -> Void = { _, _ in }) throws -> (container: ModelContainer, trip: TimelineTrip) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        let noon: Date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2000, month: 3, day: 2, hour: 12)))
        let item = MediaItem(id: "PHOTO-SECRET", captureDate: noon, width: 1200, height: 800, title: "FILE-SECRET.jpg", localDayKey: day)
        item.latitude = 0.412345
        item.longitude = 0.417654
        item.originalFileName = "FILE-SECRET.jpg"
        let city = Place(name: "Harbourtown", kind: .city)
        let spot = Place(name: "SPOT-SECRET", kind: .spot, parent: city)
        context.insert(city)
        context.insert(spot)
        context.insert(item)
        item.place = spot
        let trip = Trip(id: tripID, name: "AUTO-SECRET", overrideName: "Synthetic trip")
        context.insert(trip)
        context.insert(Memory(text: "Mine", authorAccountID: MomentsAccount.localID, mediaItem: item))
        try change(context, item)
        try context.save()
        let snapshot = TimelineItemSnapshot(id: item.id, date: noon, tripID: tripID, dayKey: day)
        let source = TimelineSourceTrip(id: tripID, name: "PRIVATE-NAME", itemIDs: [item.id])
        let document: TimelineDocument = TimelineBuilder(calendar: .current).build(items: [snapshot], trips: [source])
        return (container, try XCTUnwrap(document.trips.first { $0.id == tripID }))
    }

    private func json(_ library: (container: ModelContainer, trip: TimelineTrip), shared: Bool = true, relations: PersonRelations = PersonRelations()) throws -> String {
        let chapter = try DrawnFilmGathering.chapter(library.trip, isShared: shared, container: library.container, relations: relations, knownPlaces: KnownPlaceBook())
        return try DrawnFilmPacket.make(chapter.source).json()
    }

    func testTheTownTheWordsAndTheSharedTitleGoAndNothingThatNamesTheFile() throws {
        let text = try json(try library { context, item in
            let memory = try XCTUnwrap(item.memories.first)
            context.insert(Comment(memoryID: memory.id, text: "Theirs", authorAccountID: "partner"))
            context.insert(CollectionMemory(scope: .day, scopeKey: self.day, text: "Rain"))
            context.insert(CollectionMemory(scope: .trip, scopeKey: self.tripID, text: "Again"))
            context.insert(CollectionMemory(scope: .trip, scopeKey: "another-trip", text: "OTHER-SECRET"))
        })
        for word in ["Synthetic trip", "Harbourtown", "Mine", "Theirs", "Rain", "Again", "p1", day] { XCTAssertTrue(text.contains(word), word) }
        for word in ["SECRET", "PRIVATE-NAME", "0.41", "12:00"] { XCTAssertFalse(text.contains(word), word) }
    }

    /// Renaming a chapter does not write down who did it, so in a library that
    /// receives chapters the name may be the partner's.
    func testANameNobodySignedStaysHomeWhileSharingIsNotKnown() throws {
        let library = try library()
        func sends(isShared: Bool, receivesShares: Bool) throws -> Bool {
            let chapter = try DrawnFilmGathering.chapter(
                library.trip, isShared: isShared, receivesShares: receivesShares, container: library.container,
                relations: PersonRelations(), knownPlaces: KnownPlaceBook()
            )
            return try DrawnFilmPacket.make(chapter.source).json().contains("Synthetic trip")
        }
        XCTAssertFalse(try sends(isShared: false, receivesShares: true))
        XCTAssertTrue(try sends(isShared: true, receivesShares: true))
        XCTAssertTrue(try sends(isShared: false, receivesShares: false))
        for trip in try library.container.mainContext.fetch(FetchDescriptor<Trip>()) { trip.updatedBy = MomentsAccount.localID }
        try library.container.mainContext.save()
        XCTAssertTrue(try sends(isShared: false, receivesShares: true), "one's own")
        for trip in try library.container.mainContext.fetch(FetchDescriptor<Trip>()) { trip.updatedBy = "partner" }
        try library.container.mainContext.save()
        XCTAssertFalse(try sends(isShared: false, receivesShares: false), "the partner's")
    }

    func testANameTheAppMadeStaysHome() throws {
        // The spot the person named, with its day, as `EventSuggestions` names an event.
        let library = try library { context, _ in
            for trip in try context.fetch(FetchDescriptor<Trip>()) { trip.overrideName = nil }
        }
        XCTAssertFalse(try json(library).contains("SECRET"))

        let group = UserGroup(id: "synthetic-event", name: "SPOT-SECRET · Mar 2", kind: .chapter)
        library.container.mainContext.insert(group)
        try library.container.mainContext.save()
        let source = TimelineSourceTrip(id: "chapter.synthetic-event", name: group.name, itemIDs: ["PHOTO-SECRET"])
        let noon: Date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2000, month: 3, day: 2, hour: 12)))
        let snapshot = TimelineItemSnapshot(id: "PHOTO-SECRET", date: noon, tripID: source.id, dayKey: day)
        let document: TimelineDocument = TimelineBuilder(calendar: .current).build(items: [snapshot], trips: [source])
        let event: TimelineTrip = try XCTUnwrap(document.trips.first { $0.id == source.id })
        XCTAssertFalse(try json((library.container, event)).contains("SECRET"))
    }

    func testNoTownIsNamedWhileOnesOwnPlacesCannotBeRead() throws {
        let defaults: UserDefaults = try XCTUnwrap(temporaryDefaults("drawn-film-\(UUID().uuidString)"))
        XCTAssertNil(DrawnFilmGathering.ownPlaces(defaults: defaults))
        defaults.set("not a book", forKey: KnownPlaceStore.key)
        XCTAssertNil(DrawnFilmGathering.ownPlaces(defaults: defaults))
        defaults.set(KnownPlaceBook().encoded(), forKey: KnownPlaceStore.key)
        XCTAssertNotNil(DrawnFilmGathering.ownPlaces(defaults: defaults))

        let library = try library()
        let chapter = try DrawnFilmGathering.chapter(library.trip, isShared: true, container: library.container, relations: PersonRelations(), knownPlaces: nil)
        let text: String = try DrawnFilmPacket.make(chapter.source).json()
        XCTAssertFalse(text.contains("Harbourtown"))
        XCTAssertTrue(text.contains("Mine"))
    }

    func testACopyOfSomebodyElsesDailyMomentIsNotSent() throws {
        let copy = try library { _, item in item.dailySourceJSON = "{}" }
        XCTAssertFalse(try json(copy).contains("p1"))
    }

    func testLettersNotesAndSealedWordsAreNotRead() throws {
        let text = try json(try library { context, item in
            let memory = try XCTUnwrap(item.memories.first)
            memory.text = "SEALED-SECRET"
            memory.sealedUntilBothWritten = true
            context.insert(TimeCapsule(mediaID: item.id, tripID: self.tripID, title: "LETTER-SECRET", text: "LETTER-SECRET", unlockDayKey: "2999-01-01"))
            context.insert(PhotoNote(mediaID: item.id, text: "NOTE-SECRET", status: .failed))
        })
        XCTAssertFalse(text.contains("SECRET"), text)
    }

    func testThePartnersPhotoStaysHomeWhenTheChapterIsNotShared() throws {
        let theirs = try library { _, item in item.ownerAccountID = "partner" }
        XCTAssertFalse(try json(theirs, shared: false).contains("p1"))
        XCTAssertTrue(try json(theirs, shared: true).contains("p1"))
    }

    func testThePagesCountAndShowOnlyTheWordsThatAreSent() async throws {
        let (container, _) = try library { context, item in
            item.tripID = self.tripID
            context.insert(Memory(text: "Theirs", authorAccountID: "partner", mediaItem: item))
        }
        let item: MediaItem = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<MediaItem>()).first)
        let snapshot = TimelineItemSnapshot(item: item)
        let trip: TimelineTrip = try XCTUnwrap(TimelineBuilder(calendar: .current).build(
            items: [snapshot], trips: [TimelineSourceTrip(id: tripID, name: "Synthetic trip", itemIDs: [item.id])]
        ).trips.first { $0.id == tripID })
        for (isShared, expected) in [(true, ["Mine", "Theirs"]), (false, ["Mine"])] {
            let packet = DrawnFilmPacket.make(try DrawnFilmGathering.chapter(trip, isShared: isShared, container: container, knownPlaces: KnownPlaceBook()).source)
            let shelf = DrawnFilmShelf(library: FileManager.default.temporaryDirectory.appending(path: "gathering-\(UUID().uuidString)"))
            let unused: @MainActor (String, AIEndpoint) -> DrawnFilmDrawing.Tools = { _, _ in fatalError("nothing is drawn") }
            let maker = DrawnFilmMaker(shelf: shelf, app: .init(
                endpoint: { nil }, packet: { _ in packet }, tools: unused, ended: { _, _ in },
                defaults: try XCTUnwrap(UserDefaults(suiteName: "DrawnFilmGatheringTests"))
            ))
            let offer: DrawnFilmOffer = await maker.offer(for: tripID)
            XCTAssertEqual(packet.facts.words.map(\.text).sorted(), expected)
            XCTAssertEqual(offer.memories, expected.count)
            XCTAssertEqual(DrawnFilmWords.quotes(from: trip, isShared: isShared).sorted(), expected)
        }
    }

    /// An empty memory of the other's is no answer: the words stay sealed here as in the packet.
    func testSealedWordsAreNotShownWhenTheOtherMemoryIsEmpty() throws {
        for sealedIsOwn in [true, false] {
            let (container, _) = try library { context, item in
                item.tripID = self.tripID
                let own = try XCTUnwrap(item.memories.first)
                let theirs = Memory(text: "Theirs", authorAccountID: "partner", mediaItem: item)
                context.insert(theirs)
                (sealedIsOwn ? own : theirs).sealedUntilBothWritten = true
                (sealedIsOwn ? theirs : own).text = " "
            }
            let item: MediaItem = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<MediaItem>()).first)
            let trip: TimelineTrip = try XCTUnwrap(TimelineBuilder(calendar: .current).build(
                items: [TimelineItemSnapshot(item: item)], trips: [TimelineSourceTrip(id: tripID, name: "Synthetic trip", itemIDs: [item.id])]
            ).trips.first { $0.id == tripID })
            XCTAssertEqual(DrawnFilmWords.quotes(from: trip, isShared: true), [])
        }
    }

    func testAPhotoDeletedAfterThePageWasBuiltStaysHome() throws {
        let deleted = try library { _, item in item.deletedAt = Date() }
        let text = try json(deleted)
        for word in ["p1", "Mine", "Harbourtown"] { XCTAssertFalse(text.contains(word), word) }
    }

    func testAPhotoThatCannotBeReadIsLeftOutAndAReadableOneIsSmallAndClean() async throws {
        let library = try library()
        let chapter = try DrawnFilmGathering.chapter(library.trip, isShared: true, container: library.container, relations: PersonRelations(), knownPlaces: KnownPlaceBook())
        let none = try await DrawnFilmGathering.pack(chapter) { _ in nil }
        XCTAssertTrue(none.packet.facts.photos.isEmpty)
        XCTAssertTrue(none.pictures.isEmpty)

        let packed = try await DrawnFilmGathering.pack(chapter) { _ in
            CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }
        let picture: DrawnFilmPicture = try XCTUnwrap(packed.pictures["p1"])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(picture.jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), "still a picture after the cleaning")
        XCTAssertEqual(max(image.width, image.height), 512)
        XCTAssertNil(picture.jpeg.range(of: Data("Exif".utf8)))
    }
}
