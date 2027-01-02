import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// A library change reads the photos for the chapter cards once, off the
/// main thread; names, marks and covers go onto the built cards without
/// reading them again. The cards must be the ones a full count would give.
@MainActor
final class PhoneShelfRefreshTests: XCTestCase {
    private var wasReplicaEnabled = false
    private var aliases: [String: String] = [:]

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        aliases = [:]
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    /// Fails when names and marks are put on the cards by counting every
    /// photo again: that is the work a library change did before the build.
    func testNamesAndMarksGoOnTheCardsWithoutCountingThePhotosAgain() async throws {
        let (shelf, _) = try makeShelf(chapters: 100, photosPerChapter: 200)
        let built = await waitUntil(timeout: 120) { await shelf.refresh() && shelf.cards.count == 100 }
        XCTAssertTrue(built, "The shelf did not build")
        for card in shelf.cards { aliases[card.id] = "Mine \(card.id)" }
        shelf.reapplyPrivateChapterNames()
        assertCardsAreAsCounted(shelf)

        var cards: [ChapterCard] = []
        let counting: Duration = fastest { cards = self.countedCards(shelf) }
        let naming: Duration = fastest { shelf.reapplyPrivateChapterNames() }
        XCTAssertEqual(cards.count, 100)
        print("SHELF-REFRESH 20000 photos: counting \(counting), names and marks \(naming)")
        XCTAssertLessThan(naming * 4, counting, "Names and marks must not read the photos")
    }

    /// What one library change costs the main thread, for the PR's numbers.
    /// Only the log is read: this Mac's load moves it too much for a limit.
    func testMeasureTheMainThreadDuringALibraryChange() async throws {
        let (shelf, context) = try makeShelf(chapters: 100, photosPerChapter: 200)
        let built = await waitUntil(timeout: 120) { await shelf.refresh() && shelf.cards.count == 100 }
        XCTAssertTrue(built, "The shelf did not build")
        for round in 1...5 {
            let trip = try XCTUnwrap(try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == "t-0" })).first)
            trip.name = "Round \(round)"
            try context.save()
            let stretch = LongestStretch()
            let ticker = Task { @MainActor in
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    await Task.yield()
                    let now = ContinuousClock.now
                    stretch.longest = max(stretch.longest, now - last)
                    last = now
                }
            }
            let shown = await waitUntil(timeout: 60) {
                // As PhoneRootView does on every library change.
                shelf.reapplyPrivateChapterNames()
                await shelf.refresh()
                return shelf.chapter(id: "t-0")?.name == "Round \(round)"
            }
            ticker.cancel()
            XCTAssertTrue(shown)
            print("SHELF-REFRESH 20000 photos, round \(round): longest main-thread stretch \(stretch.longest)")
        }
        assertCardsAreAsCounted(shelf)
    }

    func testMarksAndNamesChangedDuringABuildAreOnTheNewCards() async throws {
        let (shelf, context) = try makeShelf(chapters: 3, photosPerChapter: 40)
        let built = await waitUntil { await shelf.refresh() && shelf.cards.count == 3 }
        XCTAssertTrue(built)
        let before = shelf.fullBuildCount

        try addPhoto(id: "late", to: "t-1", context: context)
        let arrived = await waitUntil {
            async let refreshed = shelf.refresh()
            await Task.yield()
            self.aliases = ["t-1": "Ours"]
            shelf.sharedChapterIDs = ["t-1"]
            _ = await refreshed
            return shelf.photo(id: "late") != nil
        }
        XCTAssertTrue(arrived)
        XCTAssertGreaterThan(shelf.fullBuildCount, before)
        let card = try XCTUnwrap(shelf.cards.first { $0.id == "t-1" })
        XCTAssertEqual(card.name, "Ours")
        XCTAssertEqual(card.realName, "Chapter 1")
        XCTAssertEqual(card.photoCount, 41)
        XCTAssertEqual(shelf.cards.filter(\.isShared).map(\.id), ["t-1"])
        XCTAssertEqual(shelf.chapterID(containingPhoto: "late"), "t-1")
        assertCardsAreAsCounted(shelf)

        // Both taken back, with no photo saved.
        aliases = [:]
        shelf.sharedChapterIDs = nil
        XCTAssertEqual(shelf.cards.first { $0.id == "t-1" }?.name, "Chapter 1")
        XCTAssertTrue(shelf.cards.allSatisfy(\.isShared))
        assertCardsAreAsCounted(shelf)
    }

    func testAChapterLeavesWithItsLastPhotoAndTheLibraryCanBecomeEmpty() async throws {
        let (shelf, context) = try makeShelf(chapters: 2, photosPerChapter: 1)
        let built = await waitUntil { await shelf.refresh() && shelf.cards.count == 2 }
        XCTAssertTrue(built)

        try delete("t-0-0", context: context)
        let oneLeft = await waitUntil {
            shelf.reapplyPrivateChapterNames()
            XCTAssertFalse(shelf.cards.isEmpty, "No empty moment while the shelf is built again")
            await shelf.refresh()
            return shelf.cards.map(\.id) == ["t-1"]
        }
        XCTAssertTrue(oneLeft)
        XCTAssertNil(shelf.photo(id: "t-0-0"))
        XCTAssertNil(shelf.chapter(id: "t-0"))
        assertCardsAreAsCounted(shelf)

        try delete("t-1-0", context: context)
        let empty = await waitUntil { await shelf.refresh() && shelf.cards.isEmpty }
        XCTAssertTrue(empty)
        XCTAssertFalse(shelf.mayHoldChapters)
        shelf.reapplyPrivateChapterNames()
        XCTAssertTrue(shelf.cards.isEmpty)
    }

    // MARK: Helpers

    @MainActor
    private final class LongestStretch {
        var longest: Duration = .zero
    }

    /// The cards as a full count of every chapter's photos gives them.
    private func countedCards(_ shelf: ChapterShelf) -> [ChapterCard] {
        shelf.cards.compactMap { (card: ChapterCard) -> ChapterCard? in
            guard let chapter: TimelineTrip = shelf.chapter(id: card.id) else { return nil }
            return ChapterCard(
                chapter: chapter,
                isShared: shelf.sharedChapterIDs?.contains(card.id) ?? true,
                realName: shelf.realChapterName(for: card.id)
            )
        }
    }

    private func assertCardsAreAsCounted(_ shelf: ChapterShelf, line: UInt = #line) {
        XCTAssertEqual(shelf.cards, countedCards(shelf), line: line)
    }

    private func fastest(_ work: () -> Void) -> Duration {
        let clock = ContinuousClock()
        return (0..<7).map { (_: Int) -> Duration in clock.measure(work) }.min() ?? .zero
    }

    private func makeShelf(chapters: Int, photosPerChapter: Int) throws -> (ChapterShelf, ModelContext) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        for chapter in 0..<chapters {
            let trip = Trip(id: "t-\(chapter)", name: "Chapter \(chapter)")
            context.insert(trip)
            for index in 0..<photosPerChapter {
                insertPhoto(id: "t-\(chapter)-\(index)", at: Double(chapter * 864_000 + index * 600), in: trip, context: context)
            }
        }
        try context.save()
        let store = LibraryStore()
        store.start(context: context)
        let defaults = try XCTUnwrap(temporaryDefaults("PhoneShelfRefreshTests-\(UUID().uuidString)"))
        let shelf = ChapterShelf(store: store, decisions: defaults)
        shelf.privateChapterNames = ChapterShelf.PrivateChapterNameBridge(
            canSetAlias: { [weak self] in self?.aliases[$0] != nil },
            ledger: { [weak self] in
                PrivateChapterNameLedger(entries: (self?.aliases ?? [:]).mapValues { .init(alias: $0, updatedAt: .distantPast) })
            },
            setAlias: { _, _, _ in false }
        )
        return (shelf, context)
    }

    private func insertPhoto(id: String, at offset: Double, in trip: Trip, context: ModelContext) {
        let item = MediaItem(
            id: id, captureDate: Date(timeIntervalSinceReferenceDate: 700_000_000 + offset),
            latitude: 0.01, longitude: 0.02, tripID: trip.id, trip: trip
        )
        context.insert(item)
        if offset.truncatingRemainder(dividingBy: 2_400) == 0 {
            context.insert(Memory(text: "Synthetic words", mediaItem: item))
        }
    }

    private func addPhoto(id: String, to tripID: String, context: ModelContext) throws {
        let trip = try XCTUnwrap(try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == tripID })).first)
        insertPhoto(id: id, at: 864_000 + 30, in: trip, context: context)
        try context.save()
    }

    private func delete(_ photoID: String, context: ModelContext) throws {
        let item = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == photoID })).first)
        item.deletedAt = .now
        try context.save()
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }
}
