import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Unit tests for Item 85 Wave 1 Package P5 (`A-19`):
/// Mac Library multi-person AND filtering and one-click Favorites filter parity
/// across `LibraryFilterKeys`, `LibraryFilterCriteria`, `LibraryFilterEngine`,
/// and `LibraryRegroupEngine`. All data is synthetic.
@MainActor
final class LibraryFilterParityP5Tests: XCTestCase {
    private var container: ModelContainer?

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    // MARK: - LibraryFilterKeys codec & badge count

    func testTypeAndFavoritesCompoundEncodingPreservesLegacyRetiredTypes() {
        // Plain types round-trip cleanly without favorites.
        XCTAssertEqual(LibraryFilterKeys.encodeType(mediaType: .all, favoritesOnly: false), "all")
        XCTAssertEqual(LibraryFilterKeys.encodeType(mediaType: .video, favoritesOnly: false), "video")

        let plainVideo = LibraryFilterKeys.decodeType("video")
        XCTAssertEqual(plainVideo.mediaType, .video)
        XCTAssertFalse(plainVideo.favoritesOnly)

        // Favorites-only and combined Type + Favorites round-trip cleanly.
        let favAllRaw = LibraryFilterKeys.encodeType(mediaType: .all, favoritesOnly: true)
        let favAll = LibraryFilterKeys.decodeType(favAllRaw)
        XCTAssertEqual(favAll.mediaType, .all)
        XCTAssertTrue(favAll.favoritesOnly)

        let favVideoRaw = LibraryFilterKeys.encodeType(mediaType: .video, favoritesOnly: true)
        let favVideo = LibraryFilterKeys.decodeType(favVideoRaw)
        XCTAssertEqual(favVideo.mediaType, .video)
        XCTAssertTrue(favVideo.favoritesOnly)

        // Retired bare values ("favorite", "screenshot") must remain inactive.
        for retired in [LibraryMediaTypeFilter.favorite.rawValue, LibraryMediaTypeFilter.screenshot.rawValue] {
            let decoded = LibraryFilterKeys.decodeType(retired)
            XCTAssertEqual(decoded.mediaType, .all)
            XCTAssertFalse(decoded.favoritesOnly)
        }
    }

    func testMultiPersonEncodingTogglingAndSinglePersonBackwardCompatibility() {
        XCTAssertEqual(LibraryFilterKeys.encodePersonIDs([]), "")
        XCTAssertEqual(LibraryFilterKeys.decodePersonIDs(""), [])

        // Single person encodes identically to legacy string storage.
        let single = LibraryFilterKeys.encodePersonIDs(["anna"])
        XCTAssertEqual(single, "anna")
        XCTAssertEqual(LibraryFilterKeys.decodePersonIDs(single), ["anna"])

        // Toggling adds a second person, then removes the first cleanly.
        let both = LibraryFilterKeys.togglingPerson("ben", in: single)
        XCTAssertEqual(LibraryFilterKeys.decodePersonIDs(both), ["anna", "ben"])

        let onlyBen = LibraryFilterKeys.togglingPerson("anna", in: both)
        XCTAssertEqual(onlyBen, "ben")
        XCTAssertEqual(LibraryFilterKeys.decodePersonIDs(onlyBen), ["ben"])

        let empty = LibraryFilterKeys.togglingPerson("ben", in: onlyBen)
        XCTAssertEqual(empty, "")
    }

    func testCriteriaAndActiveFilterCountSupportMultiPersonAndFavorites() {
        let typeRaw = LibraryFilterKeys.encodeType(mediaType: .video, favoritesOnly: true)
        let peopleRaw = LibraryFilterKeys.encodePersonIDs(["anna", "ben"])

        let criteria = LibraryFilterKeys.criteria(
            query: "",
            typeRaw: typeRaw,
            fromDateInterval: 0,
            toDateInterval: 0,
            placeFilterID: "",
            tripFilterKey: "",
            memoryFilterRaw: LibraryMemoryFilter.all.rawValue,
            personFilterID: peopleRaw
        )
        XCTAssertEqual(criteria.mediaType, .video)
        XCTAssertTrue(criteria.favoritesOnly)
        XCTAssertEqual(criteria.personIDs, ["anna", "ben"])
        XCTAssertTrue(criteria.isFiltered)

        // Type + Favorites + Multi-person = 3 active filter dimensions.
        let count = LibraryFilterKeys.activeFilterCount(
            typeRaw: typeRaw,
            fromDateInterval: 0,
            toDateInterval: 0,
            placeFilterID: "",
            tripFilterKey: "",
            memoryFilterRaw: LibraryMemoryFilter.all.rawValue,
            personFilterID: peopleRaw
        )
        XCTAssertEqual(count, 3)

        // Favorites alone = 1 active filter dimension.
        let favOnlyCount = LibraryFilterKeys.activeFilterCount(
            typeRaw: LibraryFilterKeys.encodeType(mediaType: .all, favoritesOnly: true),
            fromDateInterval: 0,
            toDateInterval: 0,
            placeFilterID: "",
            tripFilterKey: "",
            memoryFilterRaw: LibraryMemoryFilter.all.rawValue,
            personFilterID: ""
        )
        XCTAssertEqual(favOnlyCount, 1)
    }

    // MARK: - LibraryFilterEngine & LibraryRegroupEngine parity

    func testMultiPersonAndFavoritesFilterParityBetweenMainAndRegroupEngine() throws {
        let context = try makeContext()
        let baseDate = Date(timeIntervalSince1970: 1_730_000_000)

        let pAnna = MediaItem(id: "p-anna", captureDate: baseDate, kind: .photo)
        let pBothFav = MediaItem(id: "p-both-fav", captureDate: baseDate.addingTimeInterval(60), kind: .photo)
        let pBothVideo = MediaItem(id: "p-both-video", captureDate: baseDate.addingTimeInterval(120), kind: .video)
        let pBenFav = MediaItem(id: "p-ben-fav", captureDate: baseDate.addingTimeInterval(180), kind: .photo)

        let items = [pAnna, pBothFav, pBothVideo, pBenFav]
        for item in items { context.insert(item) }
        pBothFav.setFavorite(true, context: context)
        pBenFav.setFavorite(true, context: context)
        try context.save()

        let personIndex: [String: Set<String>] = [
            "p-anna": ["anna"],
            "p-both-fav": ["anna", "ben"],
            "p-both-video": ["anna", "ben"],
            "p-ben-fav": ["ben"],
        ]

        let facts: [LibraryPhotoFacts] = items.map { (item: MediaItem) in
            LibraryPhotoFacts(
                id: item.id,
                captureDate: item.effectiveCaptureDate,
                isScreenshot: item.isScreenshot,
                kindRaw: item.kind.rawValue,
                isFavorite: item.isFavorite,
                tripID: item.tripID,
                placeID: item.place?.id,
                placeOverrideName: item.placeOverrideName,
                hasWrittenMemory: item.hasWrittenMemory,
                dayKey: PhotoNoteDay.key(for: item),
                monthKey: "2024-10"
            )
        }

        func assertParity(_ criteria: LibraryFilterCriteria, expectedIDs: Set<String>, file: StaticString = #filePath, line: UInt = #line) {
            let mainIDs = Set(LibraryFilterEngine.filteredItems(items, by: criteria, personIDsByMediaID: personIndex).map(\.id))
            XCTAssertEqual(mainIDs, expectedIDs, "LibraryFilterEngine mismatch", file: file, line: line)

            let input = LibraryRegroupEngine.Input(
                items: facts,
                screenshots: [],
                scopeIDs: nil,
                criteria: criteria,
                editingItemID: nil,
                personIDsByMediaID: personIndex,
                searchMatches: nil,
                places: [:],
                tripNames: [:],
                stackIndex: .empty,
                calendar: .current
            )
            let regroupIDs = LibraryRegroupEngine.publishedIDs(input)
            XCTAssertEqual(regroupIDs, expectedIDs, "LibraryRegroupEngine mismatch", file: file, line: line)
        }

        // Single person still matches everyone containing Anna.
        assertParity(LibraryFilterCriteria(personID: "anna"), expectedIDs: ["p-anna", "p-both-fav", "p-both-video"])

        // Multi-person AND matches ONLY photos containing BOTH Anna and Ben.
        assertParity(LibraryFilterCriteria(personIDs: ["anna", "ben"]), expectedIDs: ["p-both-fav", "p-both-video"])

        // Favorites alone matches only starred items.
        assertParity(LibraryFilterCriteria(favoritesOnly: true), expectedIDs: ["p-both-fav", "p-ben-fav"])

        // Combined Multi-person + Favorites narrows to starred photos with both Anna and Ben.
        assertParity(
            LibraryFilterCriteria(favoritesOnly: true, personIDs: ["anna", "ben"]),
            expectedIDs: ["p-both-fav"]
        )

        // Combined Multi-person + Video narrows to videos with both Anna and Ben.
        assertParity(
            LibraryFilterCriteria(mediaType: .video, personIDs: ["anna", "ben"]),
            expectedIDs: ["p-both-video"]
        )
    }
}
