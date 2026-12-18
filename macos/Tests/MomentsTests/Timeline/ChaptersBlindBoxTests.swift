import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Falsifiable unit tests for CA1c Step 1 (Chapters / Timeline blind-box masking).
/// All data is synthetic in an in-memory SwiftData store; never touches user data.
@MainActor
final class ChaptersBlindBoxTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_781_517_600.425)
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    // MARK: - MemoryRecord & TimelineItemSnapshot.snippets

    func testMemoryRecordAndTimelineItemSnapshotPreserveSealedStateEqually() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "snap-1", captureDate: baseDate, title: "Synthetic harbor")
        let partnerSealed = Memory(
            id: "mem-partner-sealed",
            text: "Secret pier proposal note",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: baseDate,
            mediaItem: item,
            sealedUntilBothWritten: true
        )
        let partnerOpen = Memory(
            id: "mem-partner-open",
            text: "Windy ferry deck",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: baseDate.addingTimeInterval(60),
            mediaItem: item,
            sealedUntilBothWritten: false
        )
        context.insert(item)
        context.insert(partnerSealed)
        context.insert(partnerOpen)
        try context.save()

        let photoRecord = PhotoRecord(item)
        let memoryRecords = item.memories.map(MemoryRecord.init)
        XCTAssertEqual(memoryRecords.first(where: { $0.id == "mem-partner-sealed" })?.isSealedUntilBothWritten, true)
        XCTAssertEqual(memoryRecords.first(where: { $0.id == "mem-partner-open" })?.isSealedUntilBothWritten, false)

        let fromModel = TimelineItemSnapshot(item: item, placeHint: nil)
        let fromRecord = TimelineItemSnapshot(record: photoRecord, memories: memoryRecords)
        XCTAssertEqual(fromRecord, fromModel)
        XCTAssertEqual(fromRecord.memories.first(where: { $0.memoryID == "mem-partner-sealed" })?.isSealedUntilBothWritten, true)
        XCTAssertEqual(fromRecord.memories.first(where: { $0.memoryID == "mem-partner-open" })?.isSealedUntilBothWritten, false)

        // Flag off: byte-identical to main (nothing masked).
        XCTAssertEqual(fromRecord.unmaskedMemories(surface: .chapterRead, enabled: false), fromRecord.memories)
        XCTAssertFalse(fromRecord.isMasked(fromRecord.memories[0], surface: .chapterRead, enabled: false))

        // Flag on: sealed partner memory masked; unsealed partner memory visible.
        let unmasked = fromRecord.unmaskedMemories(surface: .chapterRead, enabled: true)
        XCTAssertEqual(unmasked.map(\.memoryID), ["mem-partner-open"])

        // Whitespace-only own memory must NOT unseal partner's blind-box memory.
        let whitespaceOwn = TimelineItemSnapshot(
            id: "snap-1",
            date: baseDate,
            memories: fromRecord.memories + [
                TimelineMemorySnippet(id: "snap-1-own", text: "   \n ", authorRaw: MemoryAuthor.me.rawValue, isOwn: true, memoryID: "mem-own-blank")
            ]
        )
        XCTAssertEqual(whitespaceOwn.unmaskedMemories(surface: .chapterRead, enabled: true).map(\.memoryID), ["mem-partner-open", "mem-own-blank"])

        // Non-empty saved own memory unseals partner's blind-box memory.
        let unlocked = TimelineItemSnapshot(
            id: "snap-1",
            date: baseDate,
            memories: fromRecord.memories + [
                TimelineMemorySnippet(id: "snap-1-own", text: "My own memory", authorRaw: MemoryAuthor.me.rawValue, isOwn: true, memoryID: "mem-own-real")
            ]
        )
        XCTAssertEqual(unlocked.unmaskedMemories(surface: .chapterRead, enabled: true).count, 3)
    }

    // MARK: - TripsScreen featuredMemoryColumn & ChapterEpigraphStore

    func testFeaturedMemoryDisplayAndEpigraphMaskSealedPartnerMemoryWhenFlagOn() {
        let secret = "Sealed secret text for chapter read"
        let sealedPartner = TimelineMemorySnippet(
            id: "p1-memory-0",
            text: secret,
            authorRaw: MemoryAuthor.partner.rawValue,
            isOwn: false,
            memoryID: "mem-sealed",
            isSealedUntilBothWritten: true
        )
        let ownSealed = TimelineMemorySnippet(
            id: "p2-memory-0",
            text: "My own waiting blind-box note",
            authorRaw: MemoryAuthor.me.rawValue,
            isOwn: true,
            memoryID: "mem-own-sealed",
            isSealedUntilBothWritten: true
        )
        let ownUnlock = TimelineMemorySnippet(
            id: "p1-memory-1",
            text: "Now I wrote mine too",
            authorRaw: MemoryAuthor.me.rawValue,
            isOwn: true,
            memoryID: "mem-own-unlock"
        )

        // Flag off: byte-identical to main.
        let flagOff = ChapterFeaturedMemoryDisplay.resolve(sealedPartner, among: [sealedPartner], ritualsEnabled: false)
        XCTAssertFalse(flagOff.isMasked)
        XCTAssertEqual(flagOff.text, secret)
        XCTAssertTrue(flagOff.showsComments)
        XCTAssertTrue(flagOff.allowsEpigraph)

        // Flag on, viewer hasn't written: masked placeholder, no comments, no epigraph.
        let masked = ChapterFeaturedMemoryDisplay.resolve(sealedPartner, among: [sealedPartner], ritualsEnabled: true)
        XCTAssertTrue(masked.isMasked)
        XCTAssertEqual(masked.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(masked.text.contains(secret))
        XCTAssertFalse(masked.showsComments)
        XCTAssertFalse(masked.allowsEpigraph)

        // Flag on, own sealed memory is never masked to its own writer.
        let ownDisplay = ChapterFeaturedMemoryDisplay.resolve(ownSealed, among: [ownSealed], ritualsEnabled: true)
        XCTAssertFalse(ownDisplay.isMasked)
        XCTAssertEqual(ownDisplay.text, ownSealed.text)

        // Flag on, viewer wrote own memory -> partner memory unseals.
        let unlocked = ChapterFeaturedMemoryDisplay.resolve(sealedPartner, among: [sealedPartner, ownUnlock], ritualsEnabled: true)
        XCTAssertFalse(unlocked.isMasked)
        XCTAssertEqual(unlocked.text, secret)
        XCTAssertTrue(unlocked.showsComments)
        XCTAssertTrue(unlocked.allowsEpigraph)

        // ChapterEpigraphStore.resolve must not leak sealed partner text when flag on.
        let sealedSnap = TimelineItemSnapshot(id: "p1", date: baseDate, memories: [sealedPartner])
        let sealedTrip = makeTrip(id: "trip-1", items: [sealedSnap])
        let ref = ChapterEpigraphStore.photoRef("mem-sealed")

        XCTAssertEqual(ChapterEpigraphStore.resolve(ref: ref, trip: sealedTrip, collectionMemories: [], ritualsEnabled: false)?.text, secret)
        XCTAssertNil(ChapterEpigraphStore.resolve(ref: ref, trip: sealedTrip, collectionMemories: [], ritualsEnabled: true))

        let unlockedSnap = TimelineItemSnapshot(id: "p1", date: baseDate, memories: [sealedPartner, ownUnlock])
        let unlockedTrip = makeTrip(id: "trip-1", items: [unlockedSnap])
        XCTAssertEqual(ChapterEpigraphStore.resolve(ref: ref, trip: unlockedTrip, collectionMemories: [], ritualsEnabled: true)?.text, secret)
    }

    func testCollapsedBurstStackNeverCrossUnmasksSealedPartnerMemoryOnSiblingFrame() throws {
        let secretOnB = "Burst frame B sealed partner secret"
        let ownOnA = TimelineMemorySnippet(
            id: "frame-a-memory-0",
            text: "My own memory on burst frame A",
            authorRaw: MemoryAuthor.me.rawValue,
            isOwn: true,
            memoryID: "mem-own-a"
        )
        let sealedOnB = TimelineMemorySnippet(
            id: "frame-b-memory-0",
            text: secretOnB,
            authorRaw: MemoryAuthor.partner.rawValue,
            isOwn: false,
            memoryID: "mem-sealed-b",
            isSealedUntilBothWritten: true
        )
        let frameA = TimelineItemSnapshot(id: "frame-a", date: baseDate, memories: [ownOnA])
        let frameB = TimelineItemSnapshot(id: "frame-b", date: baseDate.addingTimeInterval(0.3), memories: [sealedOnB])

        let blocks = ChapterEditorialLayout.blocks(
            shownItems: [(item: frameA, count: 2)],
            allPlaceItems: [frameA, frameB],
            stackMembers: { _ in ["frame-a", "frame-b"] }
        )
        guard case let .featured(entry) = try XCTUnwrap(blocks.first) else {
            return XCTFail("Expected a featured block for the collapsed burst stack")
        }
        XCTAssertEqual(entry.memories.map(\.memoryID), ["mem-own-a", "mem-sealed-b"])

        // Flag off: byte-identical to main (frame B text visible).
        let offDisplayB = entry.display(for: sealedOnB, ritualsEnabled: false)
        XCTAssertFalse(offDisplayB.isMasked)
        XCTAssertEqual(offDisplayB.text, secretOnB)

        // Flag on: own memory on frame A MUST NOT unseal partner memory on frame B.
        let onDisplayA = entry.display(for: ownOnA, ritualsEnabled: true)
        XCTAssertFalse(onDisplayA.isMasked)
        XCTAssertEqual(onDisplayA.text, ownOnA.text)

        let onDisplayB = entry.display(for: sealedOnB, ritualsEnabled: true)
        XCTAssertTrue(onDisplayB.isMasked, "own memory on burst frame A must never unmask sealed partner memory on frame B")
        XCTAssertEqual(onDisplayB.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(onDisplayB.text.contains(secretOnB))
        XCTAssertFalse(onDisplayB.showsComments)
        XCTAssertFalse(onDisplayB.allowsEpigraph)
    }

    // MARK: - Mac Chapter Slideshow (Must-Fix #3)

    func testChapterSlideshowMasksSealedPartnerCaptionAndEndQuoteWhenFlagOn() throws {
        let secret = "SlideshowSecretBlindBoxCaption"
        let openText = "SlideshowOpenPartnerCaption"
        let unlockedPartnerText = "SlideshowUnlockedPartnerCaption"
        let ownUnlockText = "SlideshowViewerOwnCaption"

        let sealedSnap = TimelineItemSnapshot(
            id: "slide-sealed",
            date: baseDate,
            memories: [
                TimelineMemorySnippet(
                    id: "slide-sealed-0",
                    text: secret,
                    authorRaw: MemoryAuthor.partner.rawValue,
                    isOwn: false,
                    memoryID: "sm-sealed",
                    isSealedUntilBothWritten: true
                ),
            ]
        )
        let openSnap = TimelineItemSnapshot(
            id: "slide-open",
            date: baseDate.addingTimeInterval(60),
            memories: [
                TimelineMemorySnippet(
                    id: "slide-open-0",
                    text: openText,
                    authorRaw: MemoryAuthor.partner.rawValue,
                    isOwn: false,
                    memoryID: "sm-open",
                    isSealedUntilBothWritten: false
                ),
            ]
        )
        let unlockedSnap = TimelineItemSnapshot(
            id: "slide-unlocked",
            date: baseDate.addingTimeInterval(120),
            memories: [
                TimelineMemorySnippet(
                    id: "slide-unlocked-0",
                    text: unlockedPartnerText,
                    authorRaw: MemoryAuthor.partner.rawValue,
                    isOwn: false,
                    memoryID: "sm-unlocked",
                    isSealedUntilBothWritten: true
                ),
                TimelineMemorySnippet(
                    id: "slide-unlocked-1",
                    text: ownUnlockText,
                    authorRaw: MemoryAuthor.me.rawValue,
                    isOwn: true,
                    memoryID: "sm-own"
                ),
            ]
        )

        let sealedOnlyTrip = makeTrip(id: "trip-slide-sealed-only", items: [sealedSnap])
        let mixedTrip = makeTrip(id: "trip-slide-mixed", items: [sealedSnap, openSnap, unlockedSnap])

        // Flag off: byte-identical to main (sealed text enters partnerCaption and endQuote).
        let offInputs = MacChapterSlideshowModel.buildInputs(
            trip: sealedOnlyTrip, coverID: nil, itemByID: [:], collectionMemories: [],
            shortlistIDs: [], personIDsByPhoto: [:], relations: PersonRelations(),
            stackIDForPhoto: { _ in nil }, ritualsEnabled: false
        )
        XCTAssertEqual(offInputs.entriesByID["slide-sealed"]?.partnerCaption, secret)
        XCTAssertEqual(offInputs.entriesByID["slide-sealed"]?.hasMaskedPartnerMemory, false)
        XCTAssertEqual(offInputs.candidates.first?.partnerCaption, secret)
        XCTAssertEqual(offInputs.endQuote, secret)

        // Flag on (sealed-only chapter): partnerCaption nil (never sent to TranslatedTextBlock),
        // hasMaskedPartnerMemory true, and endQuote is nil (never exposes secret or placeholder).
        let onSealedOnly = MacChapterSlideshowModel.buildInputs(
            trip: sealedOnlyTrip, coverID: nil, itemByID: [:], collectionMemories: [],
            shortlistIDs: [], personIDsByPhoto: [:], relations: PersonRelations(),
            stackIDForPhoto: { _ in nil }, ritualsEnabled: true
        )
        XCTAssertNil(onSealedOnly.entriesByID["slide-sealed"]?.partnerCaption)
        XCTAssertEqual(onSealedOnly.entriesByID["slide-sealed"]?.hasMaskedPartnerMemory, true)
        XCTAssertNil(onSealedOnly.candidates.first?.partnerCaption)
        XCTAssertNil(onSealedOnly.endQuote)

        // Flag on (mixed chapter): sealed slide stays masked, open & unlocked slides show captions,
        // and endQuote skips the sealed photo and picks the next unmasked photo quote.
        let onMixed = MacChapterSlideshowModel.buildInputs(
            trip: mixedTrip, coverID: nil, itemByID: [:], collectionMemories: [],
            shortlistIDs: [], personIDsByPhoto: [:], relations: PersonRelations(),
            stackIDForPhoto: { _ in nil }, ritualsEnabled: true
        )
        XCTAssertNil(onMixed.entriesByID["slide-sealed"]?.partnerCaption)
        XCTAssertEqual(onMixed.entriesByID["slide-sealed"]?.hasMaskedPartnerMemory, true)
        XCTAssertEqual(onMixed.entriesByID["slide-open"]?.partnerCaption, openText)
        XCTAssertEqual(onMixed.entriesByID["slide-open"]?.hasMaskedPartnerMemory, false)
        XCTAssertEqual(onMixed.entriesByID["slide-unlocked"]?.partnerCaption, unlockedPartnerText)
        XCTAssertEqual(onMixed.entriesByID["slide-unlocked"]?.ownCaption, ownUnlockText)
        XCTAssertEqual(onMixed.entriesByID["slide-unlocked"]?.hasMaskedPartnerMemory, false)
        XCTAssertEqual(onMixed.endQuote, openText)
    }

    // MARK: - TripMemoryLines Translation Queue & ChapterCoverPicking

    func testChapterTranslationQueueAndCoverWordsSkipSealedPartnerMemoriesWhenFlagOn() {
        let sealedText = "Never send sealed partner words to translation or cover AI"
        let openText = "Open partner memory text"
        let unlockedText = "Partner memory already unlocked by both writing"

        let sealedPhoto = TimelineItemSnapshot(
            id: "photo-sealed",
            date: baseDate,
            memories: [
                TimelineMemorySnippet(
                    id: "photo-sealed-0",
                    text: sealedText,
                    authorRaw: MemoryAuthor.partner.rawValue,
                    isOwn: false,
                    memoryID: "m-sealed",
                    isSealedUntilBothWritten: true
                ),
            ]
        )
        let openPhoto = TimelineItemSnapshot(
            id: "photo-open",
            date: baseDate.addingTimeInterval(60),
            memories: [
                TimelineMemorySnippet(
                    id: "photo-open-0",
                    text: openText,
                    authorRaw: MemoryAuthor.partner.rawValue,
                    isOwn: false,
                    memoryID: "m-open",
                    isSealedUntilBothWritten: false
                ),
            ]
        )
        let unlockedPhoto = TimelineItemSnapshot(
            id: "photo-unlocked",
            date: baseDate.addingTimeInterval(120),
            memories: [
                TimelineMemorySnippet(
                    id: "photo-unlocked-0",
                    text: unlockedText,
                    authorRaw: MemoryAuthor.partner.rawValue,
                    isOwn: false,
                    memoryID: "m-unlocked",
                    isSealedUntilBothWritten: true
                ),
                TimelineMemorySnippet(
                    id: "photo-unlocked-1",
                    text: "My own reply memory",
                    authorRaw: MemoryAuthor.me.rawValue,
                    isOwn: true,
                    memoryID: "m-own"
                ),
            ]
        )
        let trip = makeTrip(id: "trip-trans", items: [sealedPhoto, openPhoto, unlockedPhoto])

        // 1. Translation queue (`ChapterTranslationSupport.prewarmItems`)
        let flagOffQueue = ChapterTranslationSupport.prewarmItems(trip: trip, memories: [], isReceived: false, ritualsEnabled: false)
        XCTAssertEqual(Set(flagOffQueue.map(\.id)), ["m-sealed", "m-open", "m-unlocked"])

        let flagOnQueue = ChapterTranslationSupport.prewarmItems(trip: trip, memories: [], isReceived: false, ritualsEnabled: true)
        XCTAssertEqual(Set(flagOnQueue.map(\.id)), ["m-open", "m-unlocked"])
        XCTAssertFalse(flagOnQueue.contains { $0.text.contains(sealedText) })

        // 2. Chapter cover word extraction (`ChapterCoverRunner.words`)
        let flagOffWords = ChapterCoverRunner.words(on: trip, memories: [], ritualsEnabled: false).map(\.text)
        XCTAssertTrue(flagOffWords.contains(sealedText))
        XCTAssertTrue(flagOffWords.contains(openText))
        XCTAssertTrue(flagOffWords.contains(unlockedText))

        let flagOnWords = ChapterCoverRunner.words(on: trip, memories: [], ritualsEnabled: true).map(\.text)
        XCTAssertFalse(flagOnWords.contains(sealedText))
        XCTAssertTrue(flagOnWords.contains(openText))
        XCTAssertTrue(flagOnWords.contains(unlockedText))
        XCTAssertTrue(flagOnWords.contains("My own reply memory"))
    }

    // MARK: - ChapterShelf Cross-Partner Duplicate Folding

    func testChapterShelfFoldingPreservesSealedPartnerMemoryAndUnsealsWhenOwnExists() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let trip = Trip(id: "trip-fold-bb", name: "Synthetic Harbor", startDate: baseDate, endDate: baseDate)
        context.insert(trip)

        // Pair 1: Partner wrote a sealed memory on partner copy, viewer has NOT written -> stays sealed after fold.
        let ownA = MediaItem(
            id: "own-a",
            captureDate: baseDate,
            latitude: 35.01,
            longitude: 135.76,
            width: 4032,
            height: 3024,
            tripID: trip.id,
            trip: trip,
            perceptualHash: "0123456789abcdef"
        )
        ownA.sourceRaw = MediaSource.photos.rawValue
        ownA.ownerAccountID = MomentsAccount.localID

        let partnerA = MediaItem(
            id: "partner-a",
            captureDate: baseDate.addingTimeInterval(0.02),
            latitude: 35.01001,
            longitude: 135.76,
            width: 2048,
            height: 1536,
            tripID: trip.id,
            trip: trip
        )
        partnerA.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerA.ownerAccountID = "partner-account"

        // Pair 2: Partner wrote sealed memory on partner copy, viewer wrote own memory on own copy -> unseals after fold.
        let ownB = MediaItem(
            id: "own-b",
            captureDate: baseDate.addingTimeInterval(300),
            latitude: 35.02,
            longitude: 135.77,
            width: 4032,
            height: 3024,
            tripID: trip.id,
            trip: trip,
            perceptualHash: "fedcba9876543210"
        )
        ownB.sourceRaw = MediaSource.photos.rawValue
        ownB.ownerAccountID = MomentsAccount.localID

        let partnerB = MediaItem(
            id: "partner-b",
            captureDate: baseDate.addingTimeInterval(300.02),
            latitude: 35.02001,
            longitude: 135.77,
            width: 2048,
            height: 1536,
            tripID: trip.id,
            trip: trip
        )
        partnerB.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerB.ownerAccountID = "partner-account"

        for item in [ownA, partnerA, ownB, partnerB] { context.insert(item) }

        context.insert(Memory(
            id: "mem-partner-a-sealed",
            text: "Sealed partner memory on duplicate A",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: baseDate.addingTimeInterval(10),
            mediaItem: partnerA,
            sealedUntilBothWritten: true
        ))
        context.insert(Memory(
            id: "mem-partner-b-sealed",
            text: "Sealed partner memory on duplicate B",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: baseDate.addingTimeInterval(310),
            mediaItem: partnerB,
            sealedUntilBothWritten: true
        ))
        context.insert(Memory(
            id: "mem-own-b",
            text: "Own memory on duplicate B",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: baseDate.addingTimeInterval(320),
            mediaItem: ownB
        ))
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let shelf = ChapterShelf(store: store)
        let deadline = Date().addingTimeInterval(5)
        while !(await shelf.refresh()) || !shelf.isBuilt, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(shelf.isBuilt)

        let mergedA = try XCTUnwrap(shelf.photo(id: "own-a"))
        let snippetA = try XCTUnwrap(mergedA.memories.first(where: { $0.memoryID == "mem-partner-a-sealed" }))
        XCTAssertTrue(snippetA.isSealedUntilBothWritten)
        XCTAssertTrue(mergedA.isMasked(snippetA, surface: .chapterRead, enabled: true))
        XCTAssertFalse(mergedA.isMasked(snippetA, surface: .chapterRead, enabled: false))

        let mergedB = try XCTUnwrap(shelf.photo(id: "own-b"))
        let snippetB = try XCTUnwrap(mergedB.memories.first(where: { $0.memoryID == "mem-partner-b-sealed" }))
        XCTAssertTrue(snippetB.isSealedUntilBothWritten)
        XCTAssertFalse(mergedB.isMasked(snippetB, surface: .chapterRead, enabled: true), "own memory folded onto primary unseals partner memory")

        withExtendedLifetime(container) {}
    }

    // MARK: - Helpers

    private func makeTrip(id: String, items: [TimelineItemSnapshot]) -> TimelineTrip {
        let source = TimelineSourceTrip(id: id, name: "Synthetic Trip", itemIDs: items.map(\.id))
        let doc = TimelineBuilder(calendar: Calendar(identifier: .gregorian)).build(items: items, trips: [source])
        return doc.trips.first { $0.id == id }!
    }
}
