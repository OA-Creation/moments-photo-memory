import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for the iPhone Moments tab (`MomentsGridProjection`, sectioning,
/// reverse-chronological ordering, full-text search, favorites/memory filters,
/// routing, and empty states). Synthetic in-memory data only.
@MainActor
final class MomentsTabTests: XCTestCase {
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    // MARK: Sectioning & ordering

    func testSectionsAndPhotosAreSortedNewestFirstIncludingDailyLife() {
        let calendar = Calendar(identifier: .gregorian)
        let d1 = makeDate(2025, 3, 10, hour: 9, calendar: calendar)
        let d2 = makeDate(2025, 3, 10, hour: 18, calendar: calendar)
        let d3 = makeDate(2025, 6, 1, hour: 12, calendar: calendar)
        let d4 = makeDate(2025, 6, 2, hour: 8, calendar: calendar)

        let older = MomentsSectionInput(
            id: "trip-old",
            chapterID: "trip-old",
            title: "Spring Walk",
            startDate: d1,
            endDate: d2,
            isShared: true,
            photos: [
                makeEntry(id: "p1", chapterID: "trip-old", chapterName: "Spring Walk", date: d1),
                makeEntry(id: "p-undated", chapterID: "trip-old", chapterName: "Spring Walk", date: nil),
                makeEntry(id: "p2", chapterID: "trip-old", chapterName: "Spring Walk", date: d2),
            ]
        )
        let daily = MomentsSectionInput(
            id: TimelineBuilder.unassignedTripID,
            chapterID: nil,
            title: "Daily life",
            startDate: d3,
            endDate: d4,
            isShared: false,
            photos: [
                makeEntry(id: "d1", chapterID: nil, chapterName: "Daily life", date: d3),
                makeEntry(id: "d2", chapterID: nil, chapterName: "Daily life", date: d4, isVideo: true),
            ]
        )

        let sections: [MomentsGridSection] = MomentsGridProjection.sections(
            from: [older, daily],
            calendar: calendar
        )
        XCTAssertEqual(sections.map(\.id), [TimelineBuilder.unassignedTripID, "trip-old"])
        XCTAssertNil(sections[0].chapterID)
        XCTAssertEqual(sections[0].photos.map(\.id), ["d2", "d1"])
        XCTAssertEqual(sections[0].photoCount, 1)
        XCTAssertEqual(sections[0].videoCount, 1)
        XCTAssertEqual(sections[1].chapterID, "trip-old")
        XCTAssertEqual(sections[1].photos.map(\.id), ["p2", "p1", "p-undated"])
        XCTAssertEqual(sections[1].photoCount, 3)
        XCTAssertEqual(sections[1].videoCount, 0)
    }

    // MARK: Search

    func testSearchMatchesMemoriesCommentsChaptersPlacesAndYear() {
        let calendar = Calendar(identifier: .gregorian)
        let d2024 = makeDate(2024, 11, 20, hour: 10, calendar: calendar)
        let d2025 = makeDate(2025, 4, 5, hour: 15, calendar: calendar)

        let section = MomentsSectionInput(
            id: "trip-a",
            chapterID: "trip-a",
            title: "Kyoto Autumn",
            startDate: d2024,
            endDate: d2025,
            isShared: true,
            photos: [
                makeEntry(
                    id: "p-memory",
                    chapterID: "trip-a",
                    chapterName: "Kyoto Autumn",
                    date: d2024,
                    writers: .me,
                    placeNames: ["Arashiyama", "Kyoto"],
                    memoryTexts: ["Warm matcha by the river"],
                    commentTexts: ["Wish we had stayed longer"]
                ),
                makeEntry(
                    id: "p-plain",
                    chapterID: "trip-a",
                    chapterName: "Kyoto Autumn",
                    date: d2025,
                    placeNames: ["Nara"]
                ),
            ]
        )

        // Memory body match (case-insensitive)
        let byMemory = MomentsGridProjection.sections(from: [section], searchQuery: "MATCHA", calendar: calendar)
        XCTAssertEqual(byMemory.flatMap(\.photos).map(\.id), ["p-memory"])

        // Comment match
        let byComment = MomentsGridProjection.sections(from: [section], searchQuery: "stayed longer", calendar: calendar)
        XCTAssertEqual(byComment.flatMap(\.photos).map(\.id), ["p-memory"])

        // Place match
        let byPlace = MomentsGridProjection.sections(from: [section], searchQuery: "nara", calendar: calendar)
        XCTAssertEqual(byPlace.flatMap(\.photos).map(\.id), ["p-plain"])

        // Chapter name match returns all photos in chapter
        let byChapter = MomentsGridProjection.sections(from: [section], searchQuery: "kyoto autumn", calendar: calendar)
        XCTAssertEqual(byChapter.flatMap(\.photos).map(\.id), ["p-plain", "p-memory"])

        // Multi-token AND across place + year
        let byYearAndPlace = MomentsGridProjection.sections(from: [section], searchQuery: "Kyoto 2024", calendar: calendar)
        XCTAssertEqual(byYearAndPlace.flatMap(\.photos).map(\.id), ["p-memory"])

        // No match yields empty sections
        let unmatched = MomentsGridProjection.sections(from: [section], searchQuery: "nonexistent-word", calendar: calendar)
        XCTAssertTrue(unmatched.isEmpty)
    }

    // MARK: Filters

    func testFavoritesOnlyAndMemoryFilterNarrowPhotosAndDropEmptySections() {
        let calendar = Calendar(identifier: .gregorian)
        let d1 = makeDate(2025, 5, 1, hour: 10, calendar: calendar)
        let d2 = makeDate(2025, 5, 2, hour: 10, calendar: calendar)

        let s1 = MomentsSectionInput(
            id: "trip-1",
            chapterID: "trip-1",
            title: "Coast",
            startDate: d1,
            endDate: d1,
            isShared: true,
            photos: [
                makeEntry(id: "fav-written", chapterID: "trip-1", chapterName: "Coast", date: d1, isFavorite: true, writers: .both),
                makeEntry(id: "plain-unwritten", chapterID: "trip-1", chapterName: "Coast", date: d1, isFavorite: false, writers: nil),
            ]
        )
        let s2 = MomentsSectionInput(
            id: "trip-2",
            chapterID: "trip-2",
            title: "Forest",
            startDate: d2,
            endDate: d2,
            isShared: true,
            photos: [
                makeEntry(id: "nonfav-partner", chapterID: "trip-2", chapterName: "Forest", date: d2, isFavorite: false, writers: .partner),
            ]
        )

        let favOnly = MomentsGridProjection.sections(
            from: [s1, s2],
            filter: ChapterFilter(favoritesOnly: true),
            calendar: calendar
        )
        XCTAssertEqual(favOnly.map(\.id), ["trip-1"])
        XCTAssertEqual(favOnly[0].photos.map(\.id), ["fav-written"])

        let unwrittenOnly = MomentsGridProjection.sections(
            from: [s1, s2],
            filter: ChapterFilter(memory: .unwritten),
            calendar: calendar
        )
        XCTAssertEqual(unwrittenOnly.flatMap(\.photos).map(\.id), ["plain-unwritten"])

        let writtenOnly = MomentsGridProjection.sections(
            from: [s1, s2],
            filter: ChapterFilter(memory: .written),
            calendar: calendar
        )
        XCTAssertEqual(writtenOnly.flatMap(\.photos).map(\.id), ["nonfav-partner", "fav-written"])
    }

    // MARK: Live in-memory session & routing

    func testProjectionFromSeededSessionSupportsFavoritesSearchAndEmptyLibrary() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await buildShelf(session)
        XCTAssertTrue(built)

        let initialInputs: [MomentsSectionInput] = MomentsGridProjection.inputs(from: session.shelf, actions: session.actions)
        let initialSections: [MomentsGridSection] = MomentsGridProjection.sections(from: initialInputs)
        XCTAssertEqual(initialSections.count, 3)
        let totalPhotos: Int = initialSections.reduce(0) { $0 + $1.totalCount }
        XCTAssertGreaterThan(totalPhotos, 0)

        // Toggle favorite on the first photo and confirm favoritesOnly filters to it.
        let targetPhotoID: String = try XCTUnwrap(initialSections.first?.photos.first?.id)
        XCTAssertTrue(session.actions.setFavorite(true, for: targetPhotoID))
        let updatedInputs: [MomentsSectionInput] = MomentsGridProjection.inputs(from: session.shelf, actions: session.actions)
        let favSections: [MomentsGridSection] = MomentsGridProjection.sections(
            from: updatedInputs,
            filter: ChapterFilter(favoritesOnly: true)
        )
        XCTAssertEqual(favSections.flatMap(\.photos).map(\.id), [targetPhotoID])

        // Filter entries match total photo count.
        let filterEntries: [ChapterFilterEntry] = MomentsGridProjection.filterEntries(from: updatedInputs)
        let favPreview: ChapterFilterResult = ChapterFilter(favoritesOnly: true).evaluate(entries: filterEntries)
        XCTAssertEqual(favPreview.matchingPhotoCount, 1)

        // Empty scenario produces zero sections cleanly.
        let emptySession: PhoneSession = try PhoneSession.openInMemory(scenario: .empty)
        let emptyBuilt: Bool = await buildShelf(emptySession)
        XCTAssertTrue(emptyBuilt)
        let emptyInputs: [MomentsSectionInput] = MomentsGridProjection.inputs(from: emptySession.shelf, actions: emptySession.actions)
        XCTAssertTrue(MomentsGridProjection.sections(from: emptyInputs).isEmpty)
    }

    func testRoutingPushesChapterAndPhotoOntoMomentsStack() {
        let router = PhoneRouter()
        MomentsGridProjection.openChapter("chapter-42", on: router)
        XCTAssertEqual(router.tab, .moments)
        XCTAssertEqual(router.momentsPath, [.chapter("chapter-42")])

        MomentsGridProjection.openPhoto("photo-99", on: router)
        XCTAssertEqual(router.momentsPath, [.chapter("chapter-42"), .photo("photo-99", memoryID: nil)])
    }

    func testAllGridPhotoIDsMatchesMomentsGridOrderAndPagingScopeFollowsEntryPoint() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await buildShelf(session)
        XCTAssertTrue(built)

        let inputs: [MomentsSectionInput] = MomentsGridProjection.inputs(from: session.shelf, actions: session.actions)
        let sections: [MomentsGridSection] = MomentsGridProjection.sections(from: inputs)
        let expectedIDs: [String] = sections.flatMap(\.photos).map(\.id)
        let allGridIDs: [String] = MomentsGridProjection.allGridPhotoIDs(from: session.shelf)
        XCTAssertEqual(allGridIDs, expectedIDs, "allGridPhotoIDs must match Moments grid order across all chapters")
        XCTAssertGreaterThan(sections.count, 1, "threeChapters should span multiple chapters")

        // Scope follows entry surface: direct Moments grid tap -> full library;
        // chapter reading or other tabs -> current chapter.
        XCTAssertEqual(
            WritingPagingScope.resolve(tab: .moments, path: [.photo("p1", memoryID: nil)]),
            .momentsGrid
        )
        XCTAssertEqual(
            WritingPagingScope.resolve(tab: .moments, path: [.chapter("c1"), .photo("p1", memoryID: nil)]),
            .chapter
        )
        XCTAssertEqual(
            WritingPagingScope.resolve(tab: .chapters, path: [.chapter("c1"), .photo("p1", memoryID: nil)]),
            .chapter
        )
        XCTAssertEqual(
            WritingPagingScope.resolve(tab: .recent, path: [.photo("p1", memoryID: nil)]),
            .chapter
        )

        // S6 regression: displayed Moments filter/search subset scopes paging
        // when shelfRevision matches and contains the opened photo.
        defer { MomentsGridProjection.clearDisplayedPhotoIDs() }
        let filteredSubset = Array(expectedIDs.prefix(4))
        MomentsGridProjection.recordDisplayedPhotoIDs(filteredSubset, shelfRevision: session.shelf.revision)
        XCTAssertEqual(
            MomentsGridProjection.displayedPhotoIDs(
                forShelfRevision: session.shelf.revision,
                containing: filteredSubset[1]
            ),
            filteredSubset
        )
        XCTAssertNil(
            MomentsGridProjection.displayedPhotoIDs(
                forShelfRevision: session.shelf.revision + 1,
                containing: filteredSubset[1]
            ),
            "stale shelf revision must fall back to full library order"
        )
        XCTAssertNil(
            MomentsGridProjection.displayedPhotoIDs(
                forShelfRevision: session.shelf.revision,
                containing: "outside-subset"
            )
        )
    }

    /// P2-7 regression: once `WritingPage` opens from a filtered Moments grid,
    /// bumping `shelf.revision` (e.g. writing a memory) or removing the active
    /// photo from the live filter (e.g. Unwritten/Favorites) must keep paging
    /// strictly inside the opened filtered subset instead of expanding back to
    /// the full library, while still pruning photos genuinely deleted from the
    /// shelf.
    func testFilteredMomentsPagingScopeSurvivesShelfRevisionBumpAndPrunesDeletedPhotos() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await buildShelf(session)
        XCTAssertTrue(built)

        let allGridIDs: [String] = MomentsGridProjection.allGridPhotoIDs(from: session.shelf)
        XCTAssertGreaterThan(allGridIDs.count, 5)
        let filteredSubset = Array(allGridIDs.prefix(3))
        let openedID: String = filteredSubset[0]
        let secondID: String = filteredSubset[1]
        let thirdID: String = filteredSubset[2]
        let outsideID: String = allGridIDs[4]

        defer { MomentsGridProjection.clearDisplayedPhotoIDs() }
        MomentsGridProjection.recordDisplayedPhotoIDs(filteredSubset, shelfRevision: session.shelf.revision)

        let cache = WritingMomentsPhotoIDsCache()
        var existingIDs = Set(allGridIDs)

        // Initial open locks the filtered Moments subset.
        let initial: [String]? = cache.resolve(
            revision: session.shelf.revision,
            cardCount: session.shelf.cards.count,
            isShelfBuilt: true,
            activePhotoID: openedID,
            displayedPhotoIDs: {
                MomentsGridProjection.displayedPhotoIDs(
                    forShelfRevision: session.shelf.revision,
                    containing: openedID
                )
            },
            photoExists: { existingIDs.contains($0) },
            allGridPhotoIDs: { allGridIDs }
        )
        XCTAssertEqual(initial, filteredSubset)

        // Writing a memory bumps `shelf.revision` so `displayedPhotoIDs` returns
        // nil: paging must stay locked to `filteredSubset`, never `allGridIDs`.
        let bumpedRevision: Int = session.shelf.revision + 1
        let afterMemorySave: [String]? = cache.resolve(
            revision: bumpedRevision,
            cardCount: session.shelf.cards.count,
            isShelfBuilt: true,
            activePhotoID: openedID,
            displayedPhotoIDs: {
                MomentsGridProjection.displayedPhotoIDs(
                    forShelfRevision: bumpedRevision,
                    containing: openedID
                )
            },
            photoExists: { existingIDs.contains($0) },
            allGridPhotoIDs: { allGridIDs }
        )
        XCTAssertEqual(afterMemorySave, filteredSubset, "writing a memory must not expand filtered paging back to full library")

        // Even if the underlying filter drops `openedID` (e.g. Unwritten filter
        // after saving, or Favorites filter after unfavoriting), paging stays in
        // the locked subset.
        MomentsGridProjection.recordDisplayedPhotoIDs([secondID, thirdID], shelfRevision: bumpedRevision + 1)
        let afterFilterDrop: [String]? = cache.resolve(
            revision: bumpedRevision + 1,
            cardCount: session.shelf.cards.count,
            isShelfBuilt: true,
            activePhotoID: openedID,
            displayedPhotoIDs: {
                MomentsGridProjection.displayedPhotoIDs(
                    forShelfRevision: bumpedRevision + 1,
                    containing: openedID
                )
            },
            photoExists: { existingIDs.contains($0) },
            allGridPhotoIDs: { allGridIDs }
        )
        XCTAssertEqual(afterFilterDrop, filteredSubset)

        // Deleting a neighbor photo from the library prunes only that deleted
        // photo while keeping paging strictly inside the filtered subset.
        existingIDs.remove(secondID)
        let afterNeighborDelete: [String]? = cache.resolve(
            revision: bumpedRevision + 2,
            cardCount: session.shelf.cards.count,
            isShelfBuilt: true,
            activePhotoID: openedID,
            displayedPhotoIDs: { nil },
            photoExists: { existingIDs.contains($0) },
            allGridPhotoIDs: { allGridIDs }
        )
        XCTAssertEqual(afterNeighborDelete, [openedID, thirdID])

        // If the active photo itself is deleted from the shelf, pin it rather
        // than leaking unfiltered library photos.
        existingIDs.remove(openedID)
        let afterActiveDelete: [String]? = cache.resolve(
            revision: bumpedRevision + 3,
            cardCount: session.shelf.cards.count,
            isShelfBuilt: true,
            activePhotoID: openedID,
            displayedPhotoIDs: { nil },
            photoExists: { existingIDs.contains($0) },
            allGridPhotoIDs: { allGridIDs }
        )
        XCTAssertEqual(afterActiveDelete, [openedID])

        // External jump to a photo outside the previous locked scope re-locks
        // against the current Moments scope when available.
        let newSubset = [outsideID, thirdID]
        MomentsGridProjection.recordDisplayedPhotoIDs(newSubset, shelfRevision: bumpedRevision + 4)
        let afterExternalJump: [String]? = cache.resolve(
            revision: bumpedRevision + 4,
            cardCount: session.shelf.cards.count,
            isShelfBuilt: true,
            activePhotoID: outsideID,
            displayedPhotoIDs: {
                MomentsGridProjection.displayedPhotoIDs(
                    forShelfRevision: bumpedRevision + 4,
                    containing: outsideID
                )
            },
            photoExists: { existingIDs.contains($0) },
            allGridPhotoIDs: { allGridIDs }
        )
        XCTAssertEqual(afterExternalJump, newSubset)

        // Without any recorded Moments scope (e.g. direct deep link), fall back
        // to full library grid order.
        let unrecordedCache = WritingMomentsPhotoIDsCache()
        let fallback: [String]? = unrecordedCache.resolve(
            revision: session.shelf.revision,
            cardCount: session.shelf.cards.count,
            isShelfBuilt: true,
            activePhotoID: outsideID,
            displayedPhotoIDs: { nil },
            photoExists: { existingIDs.contains($0) },
            allGridPhotoIDs: { allGridIDs }
        )
        XCTAssertEqual(fallback, allGridIDs)
    }

    func testDeactivateSearchControllersEndsFocusAndDeactivatesActiveSearch() {
        let host = UIViewController()
        let searchController = UISearchController(searchResultsController: nil)
        host.navigationItem.searchController = searchController
        host.navigationItem.hidesSearchBarWhenScrolling = false
        let nav = UINavigationController(rootViewController: host)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow()
        }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = nav
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        nav.view.layoutIfNeeded()
        searchController.isActive = true
        searchController.searchBar.text = "journeyC"
        _ = searchController.searchBar.searchTextField.becomeFirstResponder()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(searchController.isActive)

        MomentsSearchEditing.deactivateSearchControllers(in: window.rootViewController)
        window.endEditing(true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(searchController.isActive, "UISearchController remained active after entering selection")
        XCTAssertFalse(
            searchController.searchBar.searchTextField.isFirstResponder,
            "UISearchTextField kept first responder after entering selection"
        )
    }

    // MARK: Helpers

    private func makeDate(_ year: Int, _ month: Int, _ day: Int, hour: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? Date()
    }

    private func makeEntry(
        id: String,
        chapterID: String?,
        chapterName: String,
        date: Date?,
        isVideo: Bool = false,
        isFavorite: Bool = false,
        writers: PhoneWriters? = nil,
        placeNames: [String] = [],
        memoryTexts: [String] = [],
        commentTexts: [String] = []
    ) -> MomentsPhotoEntry {
        MomentsPhotoEntry(
            id: id,
            chapterID: chapterID,
            chapterName: chapterName,
            title: "",
            date: date,
            isVideo: isVideo,
            isFavorite: isFavorite,
            writers: writers,
            placeNames: placeNames,
            memoryTexts: memoryTexts,
            commentTexts: commentTexts
        )
    }

    private func buildShelf(_ session: PhoneSession) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            _ = await session.shelf.refresh()
            if session.shelf.isBuilt { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return session.shelf.isBuilt
    }

    func testSealedPartnerMemoryDoesNotLeakIntoIPhoneMomentsOrChaptersSearch() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let captureDate = Date(timeIntervalSince1970: 1_765_800_000)

        let trip = Trip(id: "trip-blind", name: "Quiet Harbor", startDate: captureDate, endDate: captureDate, updatedAt: captureDate)
        let photo = MediaItem(
            id: "photo-blind",
            captureDate: captureDate,
            width: 800,
            height: 600,
            trip: trip,
            localDayKey: "2025-12-15"
        )
        let partnerSealed = Memory(
            id: "mem-phone-sealed",
            text: "SecretIPhoneBlindBoxWord",
            author: .partner,
            authorAccountID: "_partner",
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        let partnerComment = Comment(
            id: "cmt-phone-sealed",
            memoryID: partnerSealed.id,
            text: "SecretIPhoneCommentWord",
            authorAccountID: "_partner"
        )
        context.insert(trip)
        context.insert(photo)
        context.insert(partnerSealed)
        context.insert(partnerComment)
        try context.save()

        // Verify MemoryRecord and TimelineItemSnapshot preserve isSealedUntilBothWritten.
        let directSnapshot = TimelineItemSnapshot(item: photo)
        XCTAssertEqual(directSnapshot.memories.first?.isSealedUntilBothWritten, true)
        XCTAssertTrue(directSnapshot.searchableMemories.isEmpty)

        let recordSnapshot = TimelineItemSnapshot(
            record: PhotoRecord(photo),
            memories: [MemoryRecord(partnerSealed)]
        )
        XCTAssertEqual(recordSnapshot.memories.first?.isSealedUntilBothWritten, true)
        XCTAssertTrue(recordSnapshot.searchableMemories.isEmpty)

        // 1. iPhone Moments tab search (MomentsGridProjection + PhotoSearchIndex) must not match sealed partner text or comment.
        let chapterTrip = TimelineTrip(
            id: trip.id,
            name: trip.effectiveName,
            days: [TimelineDay(
                id: "d1",
                date: captureDate,
                events: [.place(TimelinePlace(id: "pl1", date: captureDate, name: "Harbor", cityName: nil, items: [directSnapshot]))],
                memoryKey: "2025-12-15"
            )],
            startDate: captureDate
        )
        let card = ChapterCard(chapter: chapterTrip, isShared: true)
        let sealedSnapshot = MomentsProjectionSourceSnapshot(
            bundles: [.init(
                card: card,
                chapter: chapterTrip,
                offlinePlaceNames: [],
                chapterMemories: [],
                dayMemoriesByDayKey: [:]
            )],
            dailyLifeTitle: "Daily Life",
            commentsByMemory: [partnerSealed.id: [partnerComment.text]],
            favoritePhotoIDs: [],
            livePhotoIDs: [],
            personIDsByPhoto: [:],
            personTermsByID: [:],
            includeComments: true
        )
        let sealedInputs = MomentsGridProjection.buildInputs(from: sealedSnapshot)
        let sealedIndex = MomentsGridProjection.buildSearchIndex(from: sealedInputs)
        XCTAssertTrue(MomentsGridProjection.sections(from: sealedInputs, searchQuery: "SecretIPhoneBlindBoxWord", searchIndex: sealedIndex).isEmpty)
        XCTAssertTrue(MomentsGridProjection.sections(from: sealedInputs, searchQuery: "SecretIPhoneCommentWord", searchIndex: sealedIndex).isEmpty)
        XCTAssertEqual(sealedInputs.first?.photos.first?.writers, .partner, "Badge still reflects partner wrote")

        // 2. iPhone Chapters tab search (ChaptersPage.makeSearchDocument) must not match sealed partner text or comment.
        let sealedChapterDoc = ChaptersPage.makeSearchDocument(
            for: card,
            chapter: chapterTrip,
            commentsByMemory: [partnerSealed.id: [partnerComment.text]]
        )
        XCTAssertFalse(sealedChapterDoc.matches(query: "SecretIPhoneBlindBoxWord"))
        XCTAssertFalse(sealedChapterDoc.matches(query: "SecretIPhoneCommentWord"))

        // 3. Once the viewer writes an own memory, both Moments search and Chapters search match partner's memory and comment.
        let ownMemory = Memory(
            id: "mem-phone-own",
            text: "MyIPhoneOwnWords",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: photo
        )
        context.insert(ownMemory)
        try context.save()

        let openedSnapshot = TimelineItemSnapshot(item: photo)
        let openedTrip = TimelineTrip(
            id: trip.id,
            name: trip.effectiveName,
            days: [TimelineDay(
                id: "d1",
                date: captureDate,
                events: [.place(TimelinePlace(id: "pl1", date: captureDate, name: "Harbor", cityName: nil, items: [openedSnapshot]))],
                memoryKey: "2025-12-15"
            )],
            startDate: captureDate
        )
        let openedCard = ChapterCard(chapter: openedTrip, isShared: true)
        let openedSource = MomentsProjectionSourceSnapshot(
            bundles: [.init(
                card: openedCard,
                chapter: openedTrip,
                offlinePlaceNames: [],
                chapterMemories: [],
                dayMemoriesByDayKey: [:]
            )],
            dailyLifeTitle: "Daily Life",
            commentsByMemory: [partnerSealed.id: [partnerComment.text]],
            favoritePhotoIDs: [],
            livePhotoIDs: [],
            personIDsByPhoto: [:],
            personTermsByID: [:],
            includeComments: true
        )
        let openedInputs = MomentsGridProjection.buildInputs(from: openedSource)
        let openedIndex = MomentsGridProjection.buildSearchIndex(from: openedInputs)
        XCTAssertEqual(
            MomentsGridProjection.sections(from: openedInputs, searchQuery: "SecretIPhoneBlindBoxWord", searchIndex: openedIndex).flatMap(\.photos).map(\.id),
            ["photo-blind"]
        )
        XCTAssertEqual(
            MomentsGridProjection.sections(from: openedInputs, searchQuery: "SecretIPhoneCommentWord", searchIndex: openedIndex).flatMap(\.photos).map(\.id),
            ["photo-blind"]
        )
        let openedChapterDoc = ChaptersPage.makeSearchDocument(
            for: openedCard,
            chapter: openedTrip,
            commentsByMemory: [partnerSealed.id: [partnerComment.text]]
        )
        XCTAssertTrue(openedChapterDoc.matches(query: "SecretIPhoneBlindBoxWord"))
        XCTAssertTrue(openedChapterDoc.matches(query: "SecretIPhoneCommentWord"))
    }
}
