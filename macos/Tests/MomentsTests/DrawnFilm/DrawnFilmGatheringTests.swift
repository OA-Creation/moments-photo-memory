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

    /// A name nobody signed may be the partner's, also in a chapter that
    /// stayed after sharing ended because it holds one's own photo. Typing a
    /// name signs it.
    func testANameNobodySignedStaysHomeUnlessTheChapterIsShared() throws {
        let library = try library()
        let context: ModelContext = library.container.mainContext
        XCTAssertFalse(try json(library, shared: false).contains("Synthetic trip"))
        XCTAssertTrue(try json(library, shared: true).contains("Synthetic trip"))
        let trip: Trip = try XCTUnwrap(context.fetch(FetchDescriptor<Trip>()).first { $0.id == self.tripID })
        for author in ["partner", nil] {
            trip.updatedBy = author
            try context.save()
            XCTAssertTrue(TripRenaming.rename(trip, to: "Synthetic trip", context: context))
            XCTAssertEqual(trip.updatedBy, author, "confirming a name is not typing it")
            XCTAssertFalse(try json(library, shared: false).contains("Synthetic trip"))
        }
        XCTAssertTrue(TripRenaming.rename(trip, to: "Typed here", context: context))
        XCTAssertTrue(try json(library, shared: false).contains("Typed here"))
    }

    /// The partner named the chapter, and this person's own edit then signed
    /// all of it. Sharing has ended.
    func testThePartnersNameStaysHomeAfterOnesOwnEditSignedTheChapter() throws {
        let library = try library()
        let context: ModelContext = library.container.mainContext
        let trip: Trip = try XCTUnwrap(context.fetch(FetchDescriptor<Trip>()).first { $0.id == self.tripID })
        trip.overrideName = "PARTNER-NAME"
        trip.updatedBy = "partner"
        let later: Date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2000, month: 3, day: 5, hour: 12)))
        context.insert(MediaItem(id: "own-later", captureDate: later, width: 1200, height: 800, title: "later.jpg", localDayKey: "2000-03-05"))
        try context.save()
        // `ShareExtensionInbox` and `DailyPromotionService` sign it the same way.
        let defaults: UserDefaults = try XCTUnwrap(temporaryDefaults("typed-names-\(UUID().uuidString)"))
        TripEdits.add(["own-later"], to: trip, session: TripEdits.Session(context: context, defaults: defaults))
        XCTAssertEqual(trip.updatedBy, MomentsAccount.localID, "the edit signs the whole chapter")
        XCTAssertFalse(try json(library, shared: false).contains("PARTNER-NAME"))
        XCTAssertTrue(try json(library, shared: true).contains("PARTNER-NAME"))
        // Confirming the name is not typing it.
        XCTAssertTrue(TripRenaming.rename(trip, to: "PARTNER-NAME", context: context))
        XCTAssertFalse(try json(library, shared: false).contains("PARTNER-NAME"))
    }

    /// Each way to name a chapter keeps the name as typed here, until the
    /// partner's own name arrives through sync.
    func testANameTypedHereGoesUntilThePartnerRenamesTheChapter() throws {
        let library = try library()
        let context: ModelContext = library.container.mainContext
        let trip: Trip = try XCTUnwrap(context.fetch(FetchDescriptor<Trip>()).first { $0.id == self.tripID })
        let defaults: UserDefaults = try XCTUnwrap(temporaryDefaults("typed-names-\(UUID().uuidString)"))
        func sent() throws -> String {
            try context.save()
            let chapter = try DrawnFilmGathering.chapter(
                library.trip, isShared: false, container: library.container, relations: PersonRelations(),
                knownPlaces: KnownPlaceBook(), typedNames: TypedChapterNameStore.names(defaults: defaults)
            )
            return try DrawnFilmPacket.make(chapter.source).json()
        }
        XCTAssertTrue(TripRenaming.rename(trip, to: "Typed one", context: context, defaults: defaults))
        XCTAssertTrue(try sent().contains("Typed one"))
        XCTAssertTrue(PhotoInfoEditing.renameTrip(trip, to: "Typed two", defaults: defaults))
        XCTAssertTrue(try sent().contains("Typed two"))
        trip.overrideName = "PARTNER-NAME"
        XCTAssertFalse(try sent().contains("PARTNER-NAME"))
        trip.overrideName = "Typed two"
        XCTAssertTrue(try sent().contains("Typed two"), "an Undo that puts the name back")
        defaults.set("not names", forKey: TypedChapterNameStore.defaultsKey)
        XCTAssertFalse(try sent().contains("Typed two"), "nothing readable is nothing known")

        let session = TripEdits.Session(context: context, defaults: defaults)
        let made: Trip = TripEdits.create(named: " Typed three ", start: .now, end: .now, session: session, locked: []).trip
        XCTAssertEqual(TypedChapterNameStore.names(defaults: defaults).own(made.overrideName, for: made.id), "Typed three")
        let found: Trip = TripEdits.create(named: "APP-NAME", isTyped: false, start: .now, end: .now, session: session, locked: []).trip
        XCTAssertEqual(found.overrideName, "APP-NAME")
        XCTAssertNil(TypedChapterNameStore.names(defaults: defaults).own(found.overrideName, for: found.id), "the app chose it")
    }

    /// A rename field opened on the partner's name and left as it was saves
    /// nothing, also when a sync brought another name meanwhile.
    func testAFieldLeftAsItWasIsNotTyping() {
        XCTAssertFalse(TripRenaming.isTyped("PARTNER-NAME", filled: "PARTNER-NAME"))
        XCTAssertFalse(TripRenaming.isTyped(" PARTNER-NAME ", filled: "PARTNER-NAME"))
        XCTAssertTrue(TripRenaming.isTyped("Typed", filled: "PARTNER-NAME"))
        XCTAssertTrue(TripRenaming.isTyped("", filled: "PARTNER-NAME"), "taking the name away")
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
