import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Falsifiable unit tests for CA1c Step 2 (Year Recap & Exports blind-box masking).
/// Guarantees sealed partner memories (and their comments / supplemental partner
/// `PhotoNote`s) never leave the device in any export when `CoupleRitualsFlag` is on,
/// while keeping flag-off behavior byte-identical to `main`.
@MainActor
final class ExportsBlindBoxTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_781_517_600) // 2026-06-15
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    // MARK: - YearRecapLoader (Container & Replica Snapshot paths)

    func testYearRecapLoaderMasksSealedPartnerMemoriesOnBothContainerAndReplicaPaths() async throws {
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer {
            PhotoReplica.isEnabled = wasReplicaEnabled
            YearRecapLoader.resetCache()
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let secret = "Sealed year recap partner text"
        let openText = "Open year recap partner text"
        let unlockedText = "Unlocked year recap partner text"

        let sealedItem = MediaItem(id: "yr-sealed", captureDate: baseDate, title: "Sealed")
        sealedItem.localDayKey = "2026-06-15"
        let openItem = MediaItem(id: "yr-open", captureDate: baseDate.addingTimeInterval(60), title: "Open")
        openItem.localDayKey = "2026-06-15"
        let unlockedItem = MediaItem(id: "yr-unlocked", captureDate: baseDate.addingTimeInterval(120), title: "Unlocked")
        unlockedItem.localDayKey = "2026-06-15"
        for item in [sealedItem, openItem, unlockedItem] { context.insert(item) }

        let sealedMem = Memory(
            id: "yr-mem-sealed",
            text: secret,
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: baseDate,
            mediaItem: sealedItem,
            sealedUntilBothWritten: true
        )
        let sealedComment = Comment(
            id: "yr-cmt-sealed",
            memoryID: sealedMem.id,
            text: "Secret reply clue",
            authorAccountID: "partner-account",
            createdAt: baseDate.addingTimeInterval(10)
        )
        let openMem = Memory(
            id: "yr-mem-open",
            text: openText,
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: baseDate.addingTimeInterval(60),
            mediaItem: openItem,
            sealedUntilBothWritten: false
        )
        let unlockedPartnerMem = Memory(
            id: "yr-mem-unlocked-p",
            text: unlockedText,
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: baseDate.addingTimeInterval(120),
            mediaItem: unlockedItem,
            sealedUntilBothWritten: true
        )
        let unlockedOwnMem = Memory(
            id: "yr-mem-unlocked-own",
            text: "My own memory unlocks it",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: baseDate.addingTimeInterval(130),
            mediaItem: unlockedItem
        )
        for m in [sealedMem, openMem, unlockedPartnerMem, unlockedOwnMem] { context.insert(m) }
        context.insert(sealedComment)
        try context.save()

        // 1. Container path: flag off = byte-identical to main.
        let containerOff = await YearRecapLoader.loadFromContainer(
            container: container, calendar: calendar, ritualsEnabled: false
        )
        let offByID = Dictionary(uniqueKeysWithValues: containerOff.moments.map { ($0.id, $0) })
        XCTAssertEqual(offByID["yr-sealed"]?.featuredMemoryText, secret)
        XCTAssertEqual(offByID["yr-sealed"]?.partnerReplyCount, 1)

        // 2. Container path: flag on = sealed partner text & reply counts hidden; open & unlocked visible.
        let containerOn = await YearRecapLoader.loadFromContainer(
            container: container, calendar: calendar, ritualsEnabled: true
        )
        let onByID = Dictionary(uniqueKeysWithValues: containerOn.moments.map { ($0.id, $0) })
        XCTAssertNil(onByID["yr-sealed"]?.featuredMemoryText)
        XCTAssertEqual(onByID["yr-sealed"]?.partnerReplyCount, 0)
        XCTAssertEqual(onByID["yr-open"]?.featuredMemoryText, openText)
        XCTAssertEqual(onByID["yr-unlocked"]?.featuredMemoryText, unlockedText)

        // 3. Replica snapshot path via LibraryStore + YearRecapLoader.loadPage.
        let store = LibraryStore()
        store.start(context: context)
        let deadline = Date().addingTimeInterval(5)
        while !store.photoReplica.isReady, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(store.photoReplica.isReady)

        YearRecapLoader.resetCache()
        let replicaOn = await YearRecapLoader.loadPage(
            refreshKey: 1, requestedYear: 2026, store: store, container: container,
            coverIDs: [], calendar: calendar, ritualsEnabled: true
        )
        let monthSnippets = replicaOn.page?.recap.months.compactMap(\.highlightSnippet) ?? []
        let seasonalSnippets = replicaOn.page?.recap.seasonalHighlights.compactMap(\.highlightSnippet) ?? []
        let recapTexts = monthSnippets + seasonalSnippets
        XCTAssertFalse(recapTexts.contains(where: { $0.contains(secret) }), "sealed partner text must never appear in Year Recap replica load")

        withExtendedLifetime(container) {}
    }

    // MARK: - MemoryBookCollector (Chapter Book & Text Archive) + YearRecapPDFSheet (R3 Year Book) + FilmPackager + Postcard

    func testExportsNeverLeakSealedPartnerMemoriesWhenFlagOnAndMatchMainWhenFlagOff() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let secret = "TopSecretBlindBoxMemoryText"
        let secretComment = "TopSecretBlindBoxCommentText"
        let secretPartnerNote = "TopSecretPartnerPhotoNoteText"
        let openText = "Open partner memory visible everywhere"
        let unlockedPartnerText = "Partner memory unsealed after viewer wrote"
        let ownUnlockText = "Viewer own memory unlocking the pair"
        let ownSealedText = "Viewer own sealed memory still visible to viewer"

        let trip = Trip(id: "trip-exp", name: "Synthetic Coast", startDate: baseDate, endDate: baseDate)
        context.insert(trip)

        let sealedPhoto = MediaItem(
            id: "exp-sealed", captureDate: baseDate, width: 1600, height: 1200,
            title: "Pier", tripID: trip.id, trip: trip
        )
        sealedPhoto.localDayKey = "2026-06-15"
        let openPhoto = MediaItem(
            id: "exp-open", captureDate: baseDate.addingTimeInterval(60), width: 1600, height: 1200,
            title: "Ferry", tripID: trip.id, trip: trip
        )
        openPhoto.localDayKey = "2026-06-15"
        let unlockedPhoto = MediaItem(
            id: "exp-unlocked", captureDate: baseDate.addingTimeInterval(120), width: 1600, height: 1200,
            title: "Hill", tripID: trip.id, trip: trip
        )
        unlockedPhoto.localDayKey = "2026-06-15"
        let ownSealedPhoto = MediaItem(
            id: "exp-own-sealed", captureDate: baseDate.addingTimeInterval(180), width: 1600, height: 1200,
            title: "Tea", tripID: trip.id, trip: trip
        )
        ownSealedPhoto.localDayKey = "2026-06-15"
        for item in [sealedPhoto, openPhoto, unlockedPhoto, ownSealedPhoto] { context.insert(item) }

        let sealedMem = Memory(
            id: "exp-m-sealed", text: secret, author: .partner, authorAccountID: "partner-account",
            createdAt: baseDate, mediaItem: sealedPhoto, sealedUntilBothWritten: true
        )
        context.insert(sealedMem)
        context.insert(Comment(
            id: "exp-c-sealed", memoryID: sealedMem.id, text: secretComment,
            authorAccountID: "partner-account", createdAt: baseDate.addingTimeInterval(5)
        ))
        // Raw partner PhotoNote on the same photo must ALSO not leak when partner has a sealed memory.
        context.insert(PhotoNote(
            id: "exp-note-sealed", mediaID: sealedPhoto.id, authorAccountID: "partner-account",
            text: secretPartnerNote, createdAt: baseDate.addingTimeInterval(1), status: .waiting
        ))

        context.insert(Memory(
            id: "exp-m-open", text: openText, author: .partner, authorAccountID: "partner-account",
            createdAt: baseDate.addingTimeInterval(60), mediaItem: openPhoto, sealedUntilBothWritten: false
        ))
        context.insert(Memory(
            id: "exp-m-unlocked-p", text: unlockedPartnerText, author: .partner, authorAccountID: "partner-account",
            createdAt: baseDate.addingTimeInterval(120), mediaItem: unlockedPhoto, sealedUntilBothWritten: true
        ))
        context.insert(Memory(
            id: "exp-m-unlocked-own", text: ownUnlockText, author: .me, authorAccountID: MomentsAccount.localID,
            createdAt: baseDate.addingTimeInterval(125), mediaItem: unlockedPhoto
        ))
        context.insert(Memory(
            id: "exp-m-own-sealed", text: ownSealedText, author: .me, authorAccountID: MomentsAccount.localID,
            createdAt: baseDate.addingTimeInterval(180), mediaItem: ownSealedPhoto, sealedUntilBothWritten: true
        ))
        try context.save()

        let snapshots = [sealedPhoto, openPhoto, unlockedPhoto, ownSealedPhoto].map { TimelineItemSnapshot(item: $0) }
        let source = TimelineSourceTrip(id: trip.id, name: trip.effectiveName, itemIDs: snapshots.map(\.id))
        let builtTrip = try XCTUnwrap(TimelineBuilder(calendar: calendar).build(items: snapshots, trips: [source]).trips.first)

        // 1. Chapter Memory Book (`MemoryBookCollector.book`)
        let bookOff = try MemoryBookCollector.book(
            builtTrip, title: trip.effectiveName, startDate: baseDate, endDate: baseDate,
            container: container, collapseBursts: false, ritualsEnabled: false
        )
        let bookOffPhotos: [MemoryBookPhoto] = bookOff.document.days.flatMap(\.photos)
        let bookOffTexts: [String] = bookOffPhotos.flatMap(\.memories).map(\.text)
        XCTAssertTrue(bookOffTexts.contains(secret), "flag off must remain byte-identical to main")

        let bookOn = try MemoryBookCollector.book(
            builtTrip, title: trip.effectiveName, startDate: baseDate, endDate: baseDate,
            container: container, collapseBursts: false, ritualsEnabled: true
        )
        let bookOnPhotos: [MemoryBookPhoto] = bookOn.document.days.flatMap(\.photos)
        let bookOnMemories: [MemoryBookMemory] = bookOnPhotos.flatMap(\.memories)
        let bookOnAllText = bookOnMemories.map(\.text) + bookOnMemories.flatMap(\.comments).map(\.text)
        XCTAssertFalse(bookOnAllText.contains(secret))
        XCTAssertFalse(bookOnAllText.contains(secretComment))
        XCTAssertTrue(bookOnAllText.contains(openText))
        XCTAssertTrue(bookOnAllText.contains(unlockedPartnerText))
        XCTAssertTrue(bookOnAllText.contains(ownUnlockText))
        XCTAssertTrue(bookOnAllText.contains(ownSealedText))

        // 2. Text Archive (`MemoryBookCollector.archive`)
        let archiveOff = try MemoryBookCollector.archive(container: container, ritualsEnabled: false)
        let archiveOffTexts: [String] = archiveOff.photos.flatMap(\.photo.memories).map(\.text)
        XCTAssertTrue(archiveOffTexts.contains(secret))

        let archiveOn = try MemoryBookCollector.archive(container: container, ritualsEnabled: true)
        let archiveOnMemories: [MemoryBookMemory] = archiveOn.photos.flatMap(\.photo.memories)
        let archiveOnAllText = archiveOnMemories.map(\.text) + archiveOnMemories.flatMap(\.comments).map(\.text)
        XCTAssertFalse(archiveOnAllText.contains(secret))
        XCTAssertFalse(archiveOnAllText.contains(secretComment))
        XCTAssertFalse(archiveOnAllText.contains(secretPartnerNote))
        XCTAssertTrue(archiveOnAllText.contains(openText))
        XCTAssertTrue(archiveOnAllText.contains(unlockedPartnerText))
        XCTAssertTrue(archiveOnAllText.contains(ownSealedText))

        // 3. R3 Year Memory Book (`YearRecapPDFModel.collectYearData`)
        let yearOffLoaded = await YearRecapPDFModel.collectYearData(
            year: 2026, container: container, calendar: calendar, ritualsEnabled: false
        )
        let yearOff = try XCTUnwrap(yearOffLoaded)
        XCTAssertTrue(yearOff.photosByID["exp-sealed"]?.memories.contains(where: { $0.text == secret }) == true)

        let yearOnLoaded = await YearRecapPDFModel.collectYearData(
            year: 2026, container: container, calendar: calendar, ritualsEnabled: true
        )
        let yearOn = try XCTUnwrap(yearOnLoaded)
        let yearOnPhotoMemories: [MemoryBookMemory] = yearOn.photosByID.values.flatMap(\.memories)
        let yearOnCommentTexts: [String] = yearOnPhotoMemories.flatMap(\.comments).map(\.text)
        let yearOnFeaturedTexts: [String] = yearOn.moments.compactMap(\.featuredMemoryText)
        let yearOnAllText = yearOnPhotoMemories.map(\.text) + yearOnCommentTexts + yearOnFeaturedTexts
        XCTAssertFalse(yearOnAllText.contains(where: { $0.contains(secret) }))
        XCTAssertFalse(yearOnAllText.contains(where: { $0.contains(secretComment) }))
        XCTAssertTrue(yearOnAllText.contains(openText))
        XCTAssertTrue(yearOnAllText.contains(unlockedPartnerText))
        XCTAssertTrue(yearOnAllText.contains(ownSealedText))

        // 4. Chapter Film Package (`FilmPackager.prepare`)
        let filmOff = try FilmPackager.prepare(
            builtTrip, title: trip.effectiveName, kind: "trip", isRelayOwner: true,
            character: nil, container: container, ritualsEnabled: false
        )
        XCTAssertTrue(filmOff.input.memories.contains(where: { $0.text == secret }))

        let filmOn = try FilmPackager.prepare(
            builtTrip, title: trip.effectiveName, kind: "trip", isRelayOwner: true,
            character: nil, container: container, ritualsEnabled: true
        )
        let filmOnTexts: [String] = filmOn.input.memories.map(\.text)
        let filmOnCommentTexts: [String] = filmOn.input.memories.flatMap(\.comments).map(\.text)
        let filmOnAllText = filmOnTexts + filmOnCommentTexts
        XCTAssertFalse(filmOnAllText.contains(where: { $0.contains(secret) }))
        XCTAssertFalse(filmOnAllText.contains(where: { $0.contains(secretComment) }))
        XCTAssertFalse(filmOnAllText.contains(where: { $0.contains(secretPartnerNote) }))
        XCTAssertTrue(filmOnAllText.contains(openText))
        XCTAssertTrue(filmOnAllText.contains(unlockedPartnerText))
        XCTAssertTrue(filmOnAllText.contains(ownSealedText))

        // 5. Postcard PDF default message (`PostcardSheet.defaultMessage`)
        XCTAssertEqual(PostcardSheet.defaultMessage(for: sealedPhoto, ritualsEnabled: false), secret)
        XCTAssertEqual(PostcardSheet.defaultMessage(for: sealedPhoto, ritualsEnabled: true), "")
        XCTAssertTrue(PostcardSheet.defaultMessage(for: unlockedPhoto, ritualsEnabled: true).contains(unlockedPartnerText))
        XCTAssertEqual(PostcardSheet.defaultMessage(for: ownSealedPhoto, ritualsEnabled: true), ownSealedText)

        withExtendedLifetime(container) {}
    }
}
