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

    // MARK: - Dual-author memory filters, cold-start reset, duration format & MainWindow strings

    func testDualAuthorMemoryFiltersParityBetweenMainAndRegroupEngine() throws {
        let context = try makeContext()
        let baseDate = Date(timeIntervalSince1970: 1_730_000_000)

        let pNone = MediaItem(id: "m-none", captureDate: baseDate, kind: .photo)
        let pOwnOnly = MediaItem(id: "m-own", captureDate: baseDate.addingTimeInterval(60), kind: .photo)
        let pPartnerOnly = MediaItem(id: "m-partner", captureDate: baseDate.addingTimeInterval(120), kind: .photo)
        let pBoth = MediaItem(id: "m-both", captureDate: baseDate.addingTimeInterval(180), kind: .photo)
        let pBlankPartner = MediaItem(id: "m-blank", captureDate: baseDate.addingTimeInterval(240), kind: .photo)

        let items = [pNone, pOwnOnly, pPartnerOnly, pBoth, pBlankPartner]
        for item in items { context.insert(item) }

        let mOwn = Memory(text: "Sunny walk", author: .me, mediaItem: pOwnOnly)
        let mPartner = Memory(text: "Loved the breeze", author: .partner, mediaItem: pPartnerOnly)
        let mBothOwn = Memory(text: "Best ramen", author: .me, mediaItem: pBoth)
        let mBothPartner = Memory(text: "Still dreaming of it", author: .partner, mediaItem: pBoth)
        let mBlank = Memory(text: "   \n ", author: .partner, mediaItem: pBlankPartner)
        let allMemories = [mOwn, mPartner, mBothOwn, mBothPartner, mBlank]
        for memory in allMemories { context.insert(memory) }
        try context.save()

        let formatter = LibraryRegroupEngine.makeMonthFormatter()
        let modelFacts = items.map { LibraryPhotoFacts(item: $0, monthFormatter: formatter) }
        // Simulate PhotoRecord-backed facts (only `hasWrittenMemory` is populated on the struct).
        let recordLikeFacts = items.map { item in
            LibraryPhotoFacts(
                id: item.id,
                captureDate: item.effectiveCaptureDate,
                hasWrittenMemory: item.hasWrittenMemory,
                monthKey: "2024-10"
            )
        }
        let authorIDs = LibraryRegroupEngine.authorMemoryMediaIDs(from: allMemories)

        func assertMemoryFilter(_ filter: LibraryMemoryFilter, expectedIDs: Set<String>, file: StaticString = #filePath, line: UInt = #line) {
            let criteria = LibraryFilterCriteria(memoryFilter: filter)
            let mainIDs = Set(LibraryFilterEngine.filteredItems(items, by: criteria).map(\.id))
            XCTAssertEqual(mainIDs, expectedIDs, "LibraryFilterEngine mismatch for \(filter)", file: file, line: line)

            let modelInput = LibraryRegroupEngine.Input(
                items: modelFacts, screenshots: [], scopeIDs: nil, criteria: criteria,
                editingItemID: nil, personIDsByMediaID: [:], searchMatches: nil,
                places: [:], tripNames: [:], stackIndex: .empty, calendar: .current,
                ownMemoryMediaIDs: filter.needsAuthorSplit ? authorIDs.own : nil,
                partnerMemoryMediaIDs: filter.needsAuthorSplit ? authorIDs.partner : nil
            )
            XCTAssertEqual(LibraryRegroupEngine.publishedIDs(modelInput), expectedIDs, "Model-facts regroup mismatch for \(filter)", file: file, line: line)

            let recordInput = LibraryRegroupEngine.Input(
                items: recordLikeFacts, screenshots: [], scopeIDs: nil, criteria: criteria,
                editingItemID: nil, personIDsByMediaID: [:], searchMatches: nil,
                places: [:], tripNames: [:], stackIndex: .empty, calendar: .current,
                ownMemoryMediaIDs: filter.needsAuthorSplit ? authorIDs.own : nil,
                partnerMemoryMediaIDs: filter.needsAuthorSplit ? authorIDs.partner : nil
            )
            XCTAssertEqual(LibraryRegroupEngine.publishedIDs(recordInput), expectedIDs, "Record-facts regroup mismatch for \(filter)", file: file, line: line)
        }

        assertMemoryFilter(.all, expectedIDs: ["m-none", "m-own", "m-partner", "m-both", "m-blank"])
        assertMemoryFilter(.hasMemory, expectedIDs: ["m-own", "m-partner", "m-both"])
        assertMemoryFilter(.noMemory, expectedIDs: ["m-none", "m-blank"])
        assertMemoryFilter(.partnerWrote, expectedIDs: ["m-partner"])
        assertMemoryFilter(.bothWrote, expectedIDs: ["m-both"])

        // Editing an item in `partnerWrote` keeps it visible while typing own memory.
        let kept = LibraryFilterEngine.filteredItems(
            items,
            by: LibraryFilterCriteria(memoryFilter: .partnerWrote),
            preservingEditingItemID: "m-both"
        )
        XCTAssertEqual(Set(kept.map(\.id)), ["m-partner", "m-both"])

        // Active filter count and regrouping flags recognize both new cases.
        for filter in [LibraryMemoryFilter.partnerWrote, .bothWrote] {
            XCTAssertTrue(filter.needsAuthorSplit)
            XCTAssertTrue(LibraryView.regroupsOnMemories(memoryFilterRaw: filter.rawValue))
            XCTAssertEqual(
                LibraryFilterKeys.activeFilterCount(
                    typeRaw: LibraryMediaTypeFilter.all.rawValue,
                    fromDateInterval: 0, toDateInterval: 0,
                    placeFilterID: "", tripFilterKey: "",
                    memoryFilterRaw: filter.rawValue, personFilterID: ""
                ),
                1
            )
        }
    }

    func testColdStartResetClearsPersistedFiltersAndSyncsState() throws {
        let suiteName = "moments.test.filterReset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = LibraryFilterState(defaults: defaults)
        state.query = "Lisbon"
        state.typeRaw = LibraryFilterKeys.encodeType(mediaType: .video, favoritesOnly: true)
        state.memoryFilterRaw = LibraryMemoryFilter.partnerWrote.rawValue
        state.personFilterID = LibraryFilterKeys.encodePersonIDs(["anna", "ben"])
        state.placeFilterID = "place:lisbon"

        // clearFilters(includingSearch: false) clears chips while keeping search text.
        state.clearFilters(includingSearch: false)
        XCTAssertEqual(state.query, "Lisbon")
        XCTAssertEqual(state.typeRaw, LibraryMediaTypeFilter.all.rawValue)
        XCTAssertEqual(state.memoryFilterRaw, LibraryMemoryFilter.all.rawValue)
        XCTAssertEqual(state.personFilterID, "")
        XCTAssertEqual(state.placeFilterID, "")

        // Re-populate persisted filters to simulate leftover state from an earlier session.
        state.memoryFilterRaw = LibraryMemoryFilter.bothWrote.rawValue
        state.tripFilterKey = "trip-1"
        XCTAssertEqual(defaults.string(forKey: LibraryFilterKeys.memory), LibraryMemoryFilter.bothWrote.rawValue)

        LibraryFilterState.resetOnLaunch(defaults: defaults, state: state)
        XCTAssertEqual(state.query, "")
        XCTAssertEqual(state.memoryFilterRaw, LibraryMemoryFilter.all.rawValue)
        XCTAssertEqual(state.tripFilterKey, "")
        XCTAssertNil(defaults.object(forKey: LibraryFilterKeys.memory))
        XCTAssertNil(defaults.object(forKey: LibraryFilterKeys.trip))
        XCTAssertNil(defaults.object(forKey: LibraryFilterKeys.query))
    }

    func testLibraryMediaDurationFormatHandlesSecondsMinutesAndHours() {
        XCTAssertNil(LibraryMediaDurationFormat.text(for: nil))
        XCTAssertNil(LibraryMediaDurationFormat.text(for: 0))
        XCTAssertNil(LibraryMediaDurationFormat.text(for: -5))
        XCTAssertNil(LibraryMediaDurationFormat.text(for: .nan))
        XCTAssertEqual(LibraryMediaDurationFormat.text(for: 0.4), "0:01")
        XCTAssertEqual(LibraryMediaDurationFormat.text(for: 14), "0:14")
        XCTAssertEqual(LibraryMediaDurationFormat.text(for: 83.2), "1:23")
        XCTAssertEqual(LibraryMediaDurationFormat.text(for: 3_723), "1:02:03")
    }

    func testMainWindowStringTableResolvesWave1EP2KeysInThreeLanguages() throws {
        let appBundle = Bundle.main
        let expected: [(key: String, zh: String, de: String)] = [
            ("Partner wrote a few words", "对方写了几句", "Partner hat etwas geschrieben"),
            ("Both wrote", "两个人都写了", "Beide haben geschrieben"),
            ("Remove filter: %@", "移除筛选：%@", "Filter entfernen: %@"),
            ("Video", "视频", "Video"),
        ]
        for (lang, pick): (String, ((key: String, zh: String, de: String)) -> String) in [
            ("en", { $0.key }),
            ("zh-Hans", { $0.zh }),
            ("de", { $0.de }),
        ] {
            let lprojPath = try XCTUnwrap(appBundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try XCTUnwrap(Bundle(path: lprojPath))
            for item in expected {
                let resolved = L10nTable.mainWindow.localized(item.key, bundle: langBundle)
                XCTAssertEqual(resolved, pick(item), "Unexpected \(lang) value for \(item.key)")
            }
        }
    }
}
