import Foundation
import XCTest
@testable import MomentsCore

final class SearchMapPeopleP3CoreTests: XCTestCase {
    // MARK: - A-08: Multi-signal relevance scoring

    func testRelevanceScoringRanksPrimaryOverMemoryOverCommentAndBoostsFavorites() throws {
        var index = SearchIndex(chunkSize: 16)
        index.updateWithMeta([
            // Core Chongqing trip photo: exact place match + favorite + authored memory
            "core-fav": (
                texts: ["重庆", "2026年重庆之旅", "洪崖洞夜景太美了"],
                meta: SearchPhotoMeta(
                    dayKey: "2026-05-02",
                    isFavorite: true,
                    hasWrittenMemory: true,
                    primaryTextCount: 2,
                    memoryTextCount: 1
                )
            ),
            // Core Chongqing trip photo (not favorite)
            "core-plain": (
                texts: ["重庆", "在解放碑散步"],
                meta: SearchPhotoMeta(
                    dayKey: "2026-05-01",
                    isFavorite: false,
                    hasWrittenMemory: true,
                    primaryTextCount: 1,
                    memoryTextCount: 1
                )
            ),
            // Memory body mention only
            "memory-mention": (
                texts: ["上海", "周末吃了很地道的重庆火锅"],
                meta: SearchPhotoMeta(
                    dayKey: "2026-09-10",
                    isFavorite: false,
                    hasWrittenMemory: true,
                    primaryTextCount: 1,
                    memoryTextCount: 1
                )
            ),
            // Comment mention only (most recent date, lowest relevance)
            "comment-mention": (
                texts: ["北京", "冬天的胡同", "明年春天好想去重庆玩"],
                meta: SearchPhotoMeta(
                    dayKey: "2026-12-01",
                    isFavorite: false,
                    hasWrittenMemory: false,
                    primaryTextCount: 1,
                    memoryTextCount: 1
                )
            ),
        ])

        let scores = try XCTUnwrap(index.scoredIDs(matching: "重庆"))
        XCTAssertEqual(Set(scores.keys), ["core-fav", "core-plain", "memory-mention", "comment-mention"])

        let favScore = try XCTUnwrap(scores["core-fav"])
        let plainScore = try XCTUnwrap(scores["core-plain"])
        let memoryScore = try XCTUnwrap(scores["memory-mention"])
        let commentScore = try XCTUnwrap(scores["comment-mention"])

        XCTAssertGreaterThan(favScore, plainScore, "Favorite core match should outrank non-favorite core match")
        XCTAssertGreaterThan(plainScore, memoryScore, "Primary place/title match should outrank memory body match")
        XCTAssertGreaterThan(memoryScore, commentScore, "Memory body match should outrank comment-only mention")
    }

    func testWrittenTextBookTieredTextsSeparatesTitlesMemoriesAndComments() {
        var book = WrittenTextIndex.Book()
        _ = book.set([
            "Trip/t1": .tripName(tripID: "t1", name: "Chongqing Autumn"),
            "Memory/m1": .photo(id: "m1", mediaID: "p1", text: "Evening walk along the river"),
            "Comment/c1": .comment(memoryID: "m1", text: "Let's go back next year"),
        ])

        let tiered = book.tieredTexts(for: WrittenTextIndex.Photo(id: "p1", chapterKeys: ["t1"]))
        XCTAssertEqual(tiered.titles, ["Chongqing Autumn"])
        XCTAssertEqual(tiered.memories, ["Evening walk along the river"])
        XCTAssertEqual(tiered.comments, ["Let's go back next year"])
    }

    // MARK: - C-08: Restrained entity autocomplete (max 4 pills)

    func testAutocompleteCapsAtFourAndSupportsPinyinAndTraditionalFolding() {
        let candidates: [SearchAutocomplete.Candidate] = [
            .init(id: "p1", kind: .person, title: "林小雨", subtitle: "闺蜜", queryText: "林小雨", weight: 80, personID: "p1"),
            .init(id: "p2", kind: .person, title: "林小晴", subtitle: "朋友", queryText: "林小晴", weight: 40, personID: "p2"),
            .init(id: "r1", kind: .relation, title: "家人", queryText: "家人", matchTerms: ["family", "妈妈"], weight: 50),
            .init(id: "pl1", kind: .place, title: "重庆", queryText: "重庆", matchTerms: ["Chongqing"], weight: 60),
            .init(id: "pl2", kind: .place, title: "重庆洪崖洞", queryText: "重庆洪崖洞", weight: 20),
            .init(id: "pl3", kind: .place, title: "重庆南山", queryText: "重庆南山", weight: 15),
            .init(id: "pl4", kind: .place, title: "重庆鹅岭", queryText: "重庆鹅岭", weight: 10),
            .init(id: "ch1", kind: .chapter, title: "重庆之行", queryText: "重庆之行", weight: 30),
            .init(id: "ch2", kind: .chapter, title: "重庆火锅周末", queryText: "重庆火锅周末", weight: 25),
        ]

        // Empty query produces nothing
        XCTAssertTrue(SearchAutocomplete.suggestions(for: "   ", candidates: candidates).isEmpty)

        // Traditional Chinese prefix matches simplified places & chapters, strictly capped at 4
        let cqSuggestions = SearchAutocomplete.suggestions(for: "重", candidates: candidates)
        XCTAssertEqual(cqSuggestions.count, 4)
        XCTAssertEqual(cqSuggestions.first?.title, "重庆")

        // Exact completed query omits itself so clicking a pill dismisses it cleanly
        let afterClick = SearchAutocomplete.suggestions(for: "重庆", candidates: candidates)
        XCTAssertFalse(afterClick.contains(where: { $0.queryText == "重庆" }))
        XCTAssertLessThanOrEqual(afterClick.count, 4)

        // Pinyin initials match person cleanly
        let pinyinSuggestions = SearchAutocomplete.suggestions(for: "lxy", candidates: candidates)
        XCTAssertEqual(pinyinSuggestions.first?.title, "林小雨")

        // English term matches relation pill
        let familySuggestions = SearchAutocomplete.suggestions(for: "fam", candidates: candidates)
        XCTAssertEqual(familySuggestions.first?.kind, .relation)
        XCTAssertEqual(familySuggestions.first?.title, "家人")
    }

    // MARK: - C-02: Zero-size Vision scene taxonomy

    func testVisualSceneTagsFiltersConfidenceExcludesScreensAndExpandsTrilingually() {
        XCTAssertGreaterThanOrEqual(VisualSceneTags.catalogCount, 150)

        let observations: [(identifier: String, confidence: Float)] = [
            ("screenshot", 0.99),
            ("document", 0.95),
            ("beach", 0.92),
            ("sunset", 0.88),
            ("ocean", 0.80),
            ("cat", 0.72),
            ("food", 0.68),
            ("mountain", 0.66),
            ("snow", 0.40), // below 0.65 threshold
        ]

        let selected = VisualSceneTags.selectIdentifiers(from: observations)
        XCTAssertEqual(selected, ["beach", "sunset", "ocean", "cat", "food"], "Should exclude screens, honor 0.65 floor, and cap at top 5")

        let terms = VisualSceneTags.searchTerms(for: ["beach", "cat", "sunset"])
        XCTAssertTrue(terms.contains("beach"))
        XCTAssertTrue(terms.contains("海滩"))
        XCTAssertTrue(terms.contains("Strand"))
        XCTAssertTrue(terms.contains("猫"))
        XCTAssertTrue(terms.contains("Katze"))
        XCTAssertTrue(terms.contains("日落"))
        XCTAssertTrue(terms.contains("Sonnenuntergang"))
    }

    // MARK: - A-09: MapPinGrid multi-city merged label info

    func testMapPinGridMergedLabelInfoPicksTopCityAndCountsDistinctOthers() {
        let origin = Date(timeIntervalSince1970: 1_750_000_000)
        let rabat = PlaceCluster(id: "c1", level: .city, stopIDs: ["1", "2"], center: GeoPoint(latitude: 34.0, longitude: -6.8), firstDate: origin, name: "Rabat")
        let casa = PlaceCluster(id: "c2", level: .city, stopIDs: ["3", "4", "5", "6"], center: GeoPoint(latitude: 33.5, longitude: -7.6), firstDate: origin, name: "Casablanca")
        let marrakesh = PlaceCluster(id: "c3", level: .city, stopIDs: ["7"], center: GeoPoint(latitude: 31.6, longitude: -8.0), firstDate: origin, name: "Marrakesh")
        let casaDup = PlaceCluster(id: "c4", level: .city, stopIDs: ["8"], center: GeoPoint(latitude: 33.6, longitude: -7.5), firstDate: origin, name: "casablanca")
        let unknown = PlaceCluster(id: "c5", level: .city, stopIDs: ["9"], center: GeoPoint(latitude: 32.0, longitude: -7.0), firstDate: origin, name: "Unknown place")

        let info = MapPinGrid.mergedLabelInfo(
            members: [rabat, casa, marrakesh, casaDup, unknown],
            nameOf: { $0.name },
            unknownName: "Unknown place"
        )
        XCTAssertEqual(info.primaryName, "Casablanca", "Largest city by photo count wins as primary label")
        XCTAssertEqual(info.extraPlaceCount, 2, "Only distinct named other cities (Rabat, Marrakesh) count")

        let singleCity = MapPinGrid.mergedLabelInfo(
            members: [casa, casaDup],
            nameOf: { $0.name },
            unknownName: "Unknown place"
        )
        XCTAssertEqual(singleCity, MapPinGrid.MergedLabelInfo(primaryName: "Casablanca", extraPlaceCount: 0))
    }

    // MARK: - C-09 & B-10: Relation filter threshold & derived membership

    func testPersonRelationFilterThresholdAndMembershipDerivation() {
        XCTAssertFalse(PersonRelationFilter.shouldShow(namedPeopleCount: 0))
        XCTAssertFalse(PersonRelationFilter.shouldShow(namedPeopleCount: 14))
        XCTAssertTrue(PersonRelationFilter.shouldShow(namedPeopleCount: 15))
        XCTAssertTrue(PersonRelationFilter.shouldShow(namedPeopleCount: 42))

        let relations = PersonRelations([
            "p-me": .kind(.me),
            "p-partner": .kind(.partner),
            "p-mom": .kind(.mother),
            "p-bro": .kind(.olderBrother),
            "p-bestie": .kind(.bestFriend),
            "p-coworker": .kind(.colleague),
            "p-custom-friend": .custom("室友"),
        ])

        XCTAssertEqual(relations.members(matching: .meAndPartner), ["p-me", "p-partner"])
        XCTAssertEqual(relations.members(matching: .family), ["p-mom", "p-bro"])
        XCTAssertEqual(relations.members(matching: .friends), ["p-bestie", "p-coworker", "p-custom-friend"])
        XCTAssertEqual(relations.members(matching: .all).count, 7)
    }
}
