import Foundation
import MomentsCore
import XCTest

final class ChapterSearchMatchTests: XCTestCase {
    func testCaseInsensitiveMatchAndHighlight() {
        let photos = [
            ChapterSearchPhotoInput(
                id: "p1",
                placeName: "Pontocho",
                memories: [
                    ChapterSearchMemoryInput(id: "m1", memoryID: "mem-1", text: "Warm Yuzu Ramen after the rain.", isOwn: true),
                ]
            ),
            ChapterSearchPhotoInput(
                id: "p2",
                placeName: "Gion",
                memories: [
                    ChapterSearchMemoryInput(id: "m2", memoryID: "mem-2", text: "Quiet alley at dusk.", isOwn: true),
                ]
            ),
        ]

        let result = ChapterSearchMatch.match(photos: photos, query: "RAMEN")
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.hits.map(\.photoID), ["p1"])
        XCTAssertEqual(result.hits[0].snippet?.memoryID, "mem-1")
        XCTAssertEqual(result.hits[0].snippet?.segments, [
            ChapterSearchHighlightSegment(text: "Warm Yuzu ", isHighlighted: false),
            ChapterSearchHighlightSegment(text: "Ramen", isHighlighted: true),
            ChapterSearchHighlightSegment(text: " after the rain.", isHighlighted: false),
        ])
    }

    func testDiacriticInsensitiveMatchPreservesOriginalCharacters() {
        let decomposed = "Morning at Cafe\u{0301} in Ke\u{0301}nitra."
        let precomposed = "Stopped by Café for croissants."
        let photos = [
            ChapterSearchPhotoInput(
                id: "p1",
                memories: [ChapterSearchMemoryInput(id: "m1", text: decomposed, isOwn: true)]
            ),
            ChapterSearchPhotoInput(
                id: "p2",
                memories: [ChapterSearchMemoryInput(id: "m2", text: precomposed, isOwn: false)]
            ),
        ]

        let result = ChapterSearchMatch.match(photos: photos, query: "cafe")
        XCTAssertEqual(result.hits.map(\.photoID), ["p1", "p2"])
        XCTAssertEqual(
            result.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["Cafe\u{0301}"]
        )
        XCTAssertEqual(
            result.hits[1].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["Café"]
        )
        XCTAssertEqual(result.hits[1].snippet?.isOwn, false)

        let cityResult = ChapterSearchMatch.match(photos: photos, query: "kenitra")
        XCTAssertEqual(cityResult.hits.map(\.photoID), ["p1"])
        XCTAssertEqual(
            cityResult.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["Ke\u{0301}nitra"]
        )
    }

    func testCJKTraditionalSimplifiedAndFullWidthMatching() {
        let photos = [
            ChapterSearchPhotoInput(
                id: "p1",
                placeName: "先斗町",
                memories: [
                    ChapterSearchMemoryInput(id: "m1", text: "雨夜排了半小时的柚子拉面，热汤一口暖透。", isOwn: true),
                ]
            ),
            ChapterSearchPhotoInput(
                id: "p2",
                placeName: "鴨川",
                memories: [
                    ChapterSearchMemoryInput(id: "m2", text: "回程順路買了兩盒同款拉麵帶回家。", isOwn: false),
                ]
            ),
            ChapterSearchPhotoInput(
                id: "p3",
                memories: [
                    ChapterSearchMemoryInput(id: "m3", text: "ＡＢＣ coffee stop", isOwn: true),
                ]
            ),
        ]

        let ramenResult = ChapterSearchMatch.match(photos: photos, query: "拉面")
        XCTAssertEqual(ramenResult.hits.map(\.photoID), ["p1", "p2"])
        XCTAssertEqual(
            ramenResult.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["拉面"]
        )
        XCTAssertEqual(
            ramenResult.hits[1].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["拉麵"]
        )

        let fullWidthResult = ChapterSearchMatch.match(photos: photos, query: "abc")
        XCTAssertEqual(fullWidthResult.hits.map(\.photoID), ["p3"])
        XCTAssertEqual(
            fullWidthResult.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["ＡＢＣ"]
        )
    }

    func testMultipleHitsInOneTextAndAcrossPhotos() {
        let photos = [
            ChapterSearchPhotoInput(
                id: "p1",
                memories: [
                    ChapterSearchMemoryInput(id: "m1", text: "吃完拉面又打包了两盒拉面回家。", isOwn: true),
                ]
            ),
            ChapterSearchPhotoInput(
                id: "p2",
                memories: [
                    ChapterSearchMemoryInput(id: "m2", text: "Cafe next to another café on the corner.", isOwn: true),
                ]
            ),
        ]

        let ramen = ChapterSearchMatch.match(photos: photos, query: "拉面")
        XCTAssertEqual(ramen.count, 1)
        XCTAssertEqual(
            ramen.hits[0].snippet?.segments,
            [
                ChapterSearchHighlightSegment(text: "吃完", isHighlighted: false),
                ChapterSearchHighlightSegment(text: "拉面", isHighlighted: true),
                ChapterSearchHighlightSegment(text: "又打包了两盒", isHighlighted: false),
                ChapterSearchHighlightSegment(text: "拉面", isHighlighted: true),
                ChapterSearchHighlightSegment(text: "回家。", isHighlighted: false),
            ]
        )

        let cafe = ChapterSearchMatch.match(photos: photos, query: "cafe")
        XCTAssertEqual(
            cafe.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["Cafe", "café"]
        )
    }

    func testTranslatedMemoryMatchesAndPrefersDisplayedTranslation() {
        let photos = [
            ChapterSearchPhotoInput(
                id: "p1",
                memories: [
                    ChapterSearchMemoryInput(
                        id: "m1",
                        memoryID: "mem-partner",
                        text: "Nach dem Regen gab es heiße Nudelsuppe.",
                        displayedTranslation: "雨后吃了一碗热腾腾的拉面。",
                        translatedTexts: ["雨后吃了一碗热腾腾的拉面。"],
                        isOwn: false
                    ),
                ]
            ),
        ]

        let zhResult = ChapterSearchMatch.match(photos: photos, query: "拉面")
        XCTAssertEqual(zhResult.count, 1)
        XCTAssertEqual(zhResult.hits[0].snippet?.isTranslated, true)
        XCTAssertEqual(zhResult.hits[0].snippet?.isOwn, false)
        XCTAssertEqual(zhResult.hits[0].snippet?.memoryID, "mem-partner")
        XCTAssertEqual(
            zhResult.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["拉面"]
        )

        let deResult = ChapterSearchMatch.match(photos: photos, query: "Nudelsuppe")
        XCTAssertEqual(deResult.count, 1)
        XCTAssertEqual(deResult.hits[0].snippet?.isTranslated, false)
        XCTAssertEqual(
            deResult.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["Nudelsuppe"]
        )
    }

    func testNoMatchAndEmptyQueryAndPolicy() {
        let photos = [
            ChapterSearchPhotoInput(
                id: "p1",
                placeName: "Kamogawa",
                memories: [ChapterSearchMemoryInput(id: "m1", text: "Evening walk.", isOwn: true)]
            ),
        ]

        let none = ChapterSearchMatch.match(photos: photos, query: "ramen")
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(none.count, 0)
        XCTAssertFalse(ChapterSearchMatch.Policy.shouldShowLocateMode(query: "ramen", hitCount: none.count))

        let empty = ChapterSearchMatch.match(photos: photos, query: "   \n  ")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertNil(ChapterSearchMatch.Policy.normalizedQuery("   "))
        XCTAssertFalse(ChapterSearchMatch.Policy.shouldShowLocateMode(query: "   ", hitCount: 3))
        XCTAssertTrue(ChapterSearchMatch.Policy.shouldShowLocateMode(query: "walk", hitCount: 1))
    }

    func testPlaceMatchHighlightsPlaceNameAndLongMemoryExcerptsAroundHit() {
        let longPrefix = String(repeating: "沿途慢慢走着看风景，", count: 10)
        let longMemory = longPrefix + "最后拐进小巷吃了柚子拉面。"
        let photos = [
            ChapterSearchPhotoInput(
                id: "p1",
                placeName: "先斗町",
                memories: []
            ),
            ChapterSearchPhotoInput(
                id: "p2",
                placeName: "鸭川",
                memories: [ChapterSearchMemoryInput(id: "m2", text: longMemory, isOwn: true)]
            ),
        ]

        let placeResult = ChapterSearchMatch.match(photos: photos, query: "先斗町")
        XCTAssertEqual(placeResult.hits.map(\.photoID), ["p1"])
        XCTAssertNil(placeResult.hits[0].snippet)
        XCTAssertEqual(
            placeResult.hits[0].matchedPlaceSegments,
            [ChapterSearchHighlightSegment(text: "先斗町", isHighlighted: true)]
        )

        let excerptResult = ChapterSearchMatch.match(photos: photos, query: "拉面")
        XCTAssertEqual(excerptResult.hits.map(\.photoID), ["p2"])
        let rendered = excerptResult.hits[0].snippet?.segments.map(\.text).joined() ?? ""
        XCTAssertTrue(rendered.hasPrefix("…"), "Expected long memory excerpt to trim leading context: \(rendered)")
        XCTAssertTrue(rendered.contains("拉面"))
        XCTAssertEqual(
            excerptResult.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["拉面"]
        )
    }

    func testFilteringResultIntersectsWithAllowedPhotoIDs() {
        let photos = [
            ChapterSearchPhotoInput(id: "p1", memories: [ChapterSearchMemoryInput(id: "m1", text: "ramen 1", isOwn: true)]),
            ChapterSearchPhotoInput(id: "p2", memories: [ChapterSearchMemoryInput(id: "m2", text: "ramen 2", isOwn: false)]),
        ]
        let matched = ChapterSearchMatch.match(photos: photos, query: "ramen")
        let narrowed = matched.filtering(by: ["p2"])
        XCTAssertEqual(narrowed.count, 1)
        XCTAssertEqual(narrowed.hitPhotoIDs, ["p2"])
    }

    func testStopwordsAreNotHighlightedAndBlankDisplayedTranslationFallsBackToOriginal() {
        let photos = [
            ChapterSearchPhotoInput(
                id: "p1",
                placeName: "Kyoto",
                memories: [
                    ChapterSearchMemoryInput(
                        id: "m1",
                        text: "In the evening we ate ramen.",
                        displayedTranslation: "   \n  ",
                        isOwn: false
                    ),
                ]
            ),
        ]

        let ramenHit = ChapterSearchMatch.match(photos: photos, query: "in ramen")
        XCTAssertEqual(ramenHit.count, 1)
        XCTAssertEqual(
            ramenHit.hits[0].snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["ramen"],
            "Connector stopwords stripped by NaturalSearchQueryParser must not be highlighted"
        )

        let placeHit = ChapterSearchMatch.match(photos: photos, query: "Kyoto")
        XCTAssertEqual(placeHit.count, 1)
        XCTAssertEqual(placeHit.hits[0].snippet?.text, "In the evening we ate ramen.")
        XCTAssertEqual(placeHit.hits[0].snippet?.isTranslated, false)
    }
}
