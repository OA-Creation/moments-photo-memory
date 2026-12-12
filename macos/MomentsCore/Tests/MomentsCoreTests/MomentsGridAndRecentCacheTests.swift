import Foundation
import XCTest
@testable import MomentsCore

final class MomentsGridAndRecentCacheTests: XCTestCase {
    // MARK: - I1: MomentsGridSectionsCache & Search Normalization

    func testSearchQueryNormalizationTreatsWhitespaceCaseAndDiacriticsAsEquivalent() {
        let locale = Locale(identifier: "en_US_POSIX")
        XCTAssertEqual(
            MomentsGridSearchQuery.normalized(from: "  Café   Zürich  ", locale: locale),
            MomentsGridSearchQuery.normalized(from: "cafe zurich", locale: locale)
        )
        XCTAssertEqual(
            MomentsGridSearchQuery.normalized(from: "   \n\t  ", locale: locale),
            ""
        )
        XCTAssertEqual(
            MomentsGridSearchQuery.tokens(from: "  Kyoto  2024 "),
            ["Kyoto", "2024"]
        )
    }

    func testMomentsGridSectionsCacheReusesValueAndInvalidatesOnEveryKeyDimension() {
        let locale = Locale(identifier: "en_US_POSIX")
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        utcCalendar.locale = locale

        let cache = MomentsGridSectionsCache<[String]>()
        let baseKey = MomentsGridSectionsCacheKey(
            inputVersion: 1,
            filter: .none,
            searchQuery: "  Café  2024 ",
            calendar: utcCalendar,
            searchLocale: locale
        )

        let first = cache.value(for: baseKey) { ["s1"] }
        XCTAssertEqual(first, ["s1"])
        XCTAssertEqual(cache.computeCount, 1)
        XCTAssertEqual(cache.hitCount, 0)

        // Equivalent normalized query hits cache without recomputing.
        let equivalentKey = MomentsGridSectionsCacheKey(
            inputVersion: 1,
            filter: .none,
            searchQuery: "cafe 2024",
            calendar: utcCalendar,
            searchLocale: locale
        )
        XCTAssertEqual(baseKey, equivalentKey)
        for _ in 0..<10 {
            let hit = cache.value(for: equivalentKey) { ["should-not-run"] }
            XCTAssertEqual(hit, ["s1"])
        }
        XCTAssertEqual(cache.computeCount, 1)
        XCTAssertEqual(cache.hitCount, 10)

        // 1. Input version change invalidates.
        let versionKey = MomentsGridSectionsCacheKey(
            inputVersion: 2,
            filter: .none,
            searchQuery: "cafe 2024",
            calendar: utcCalendar,
            searchLocale: locale
        )
        XCTAssertEqual(cache.value(for: versionKey) { ["s2"] }, ["s2"])
        XCTAssertEqual(cache.computeCount, 2)

        // 2. Filter change invalidates.
        let filterKey = MomentsGridSectionsCacheKey(
            inputVersion: 2,
            filter: ChapterFilter(favoritesOnly: true),
            searchQuery: "cafe 2024",
            calendar: utcCalendar,
            searchLocale: locale
        )
        XCTAssertEqual(cache.value(for: filterKey) { ["s3"] }, ["s3"])
        XCTAssertEqual(cache.computeCount, 3)

        // 3. Search query change invalidates.
        let searchKey = MomentsGridSectionsCacheKey(
            inputVersion: 2,
            filter: ChapterFilter(favoritesOnly: true),
            searchQuery: "kyoto",
            calendar: utcCalendar,
            searchLocale: locale
        )
        XCTAssertEqual(cache.value(for: searchKey) { ["s4"] }, ["s4"])
        XCTAssertEqual(cache.computeCount, 4)

        // 4. Timezone change invalidates.
        var tokyoCalendar = utcCalendar
        tokyoCalendar.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        let tzKey = MomentsGridSectionsCacheKey(
            inputVersion: 2,
            filter: ChapterFilter(favoritesOnly: true),
            searchQuery: "kyoto",
            calendar: tokyoCalendar,
            searchLocale: locale
        )
        XCTAssertEqual(cache.value(for: tzKey) { ["s5"] }, ["s5"])
        XCTAssertEqual(cache.computeCount, 5)

        // 5. Calendar identifier change invalidates.
        var isoCalendar = Calendar(identifier: .iso8601)
        isoCalendar.timeZone = tokyoCalendar.timeZone
        isoCalendar.locale = locale
        let calKey = MomentsGridSectionsCacheKey(
            inputVersion: 2,
            filter: ChapterFilter(favoritesOnly: true),
            searchQuery: "kyoto",
            calendar: isoCalendar,
            searchLocale: locale
        )
        XCTAssertEqual(cache.value(for: calKey) { ["s6"] }, ["s6"])
        XCTAssertEqual(cache.computeCount, 6)

        // Explicit invalidate forces recompute on same key.
        cache.invalidate()
        XCTAssertEqual(cache.value(for: calKey) { ["s7"] }, ["s7"])
        XCTAssertEqual(cache.computeCount, 7)
    }

    // MARK: - I2: RecentPageDerivedCache Layered Invalidation

    func testRecentPageDerivedCacheIsolatesStagesAndCascadesInputChanges() {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let calKey = MomentsGridCalendarKey(utcCalendar)

        let cache = RecentPageDerivedCache<String, String, String, [String]>()
        let mediaV1 = RecentMediaIndexVersion(serial: 1, photoPlaceRevision: 0, liveItemsGeneration: 0, mediaSaveGeneration: 0)
        let activityV1 = RecentActionsActivityVersion(commentsRevision: 0, writtenTextRevision: 0, chapterSourcesRevision: 0, saveGeneration: 0)
        let readV1 = RecentActionsReadStateVersion(writtenTextRevision: 0, recentSyncRevision: 0, saveGeneration: 0)
        let draftV1 = RecentActionsDayDraftVersion(writtenTextRevision: 0, chapterSourcesRevision: 0, recentSyncRevision: 0, saveGeneration: 0)

        let inputsKey1 = RecentPageInputsCacheKey(
            shelfRevision: 1,
            cardCount: 3,
            activityVersion: activityV1,
            mediaIndexVersion: mediaV1,
            partnerBindingCount: 0
        )

        let in1 = cache.inputs(for: inputsKey1) { "inputs-1" }
        let feedKey1 = RecentPageFeedCacheKey(inputsVersion: in1.version, dayMemoryStoreRevision: 0, readStateVersion: readV1)
        let f1 = cache.feed(for: feedKey1) { "feed-1" }
        let dayKey1 = RecentPageDayGroupsCacheKey<[String]>(
            inputsVersion: in1.version,
            isActive: true,
            authorization: .authorized,
            assetsKey: ["a1", "a2"],
            dayMemoryStoreRevision: 0,
            dayDraftVersion: draftV1,
            peopleRevision: 0,
            selectedPersonID: nil,
            calendarKey: calKey
        )
        let d1 = cache.dayGroups(for: dayKey1) { "days-1" }
        XCTAssertEqual(in1.value, "inputs-1")
        XCTAssertEqual(f1, "feed-1")
        XCTAssertEqual(d1, "days-1")

        // Unrelated re-evaluations hit all three caches.
        for _ in 0..<5 {
            let inHit = cache.inputs(for: inputsKey1) { "bad" }
            XCTAssertEqual(inHit.version, in1.version)
            XCTAssertEqual(cache.feed(for: feedKey1) { "bad" }, "feed-1")
            XCTAssertEqual(cache.dayGroups(for: dayKey1) { "bad" }, "days-1")
        }
        XCTAssertEqual(cache.inputsComputeCount, 1)
        XCTAssertEqual(cache.feedComputeCount, 1)
        XCTAssertEqual(cache.dayGroupsComputeCount, 1)
        XCTAssertEqual(cache.inputsHitCount, 5)
        XCTAssertEqual(cache.feedHitCount, 5)
        XCTAssertEqual(cache.dayGroupsHitCount, 5)

        // Selecting a person recomputes ONLY dayGroups, never inputs or feed.
        let dayKeyPerson = RecentPageDayGroupsCacheKey<[String]>(
            inputsVersion: in1.version,
            isActive: true,
            authorization: .authorized,
            assetsKey: ["a1", "a2"],
            dayMemoryStoreRevision: 0,
            dayDraftVersion: draftV1,
            peopleRevision: 0,
            selectedPersonID: "person-1",
            calendarKey: calKey
        )
        XCTAssertEqual(cache.dayGroups(for: dayKeyPerson) { "days-person-1" }, "days-person-1")
        XCTAssertEqual(cache.inputsComputeCount, 1)
        XCTAssertEqual(cache.feedComputeCount, 1)
        XCTAssertEqual(cache.dayGroupsComputeCount, 2)

        // Media import/delete bumps mediaIndexVersion -> cascades through inputsVersion to feed & dayGroups.
        let mediaV2 = RecentMediaIndexVersion(serial: 1, photoPlaceRevision: 1, liveItemsGeneration: 1, mediaSaveGeneration: 1)
        let inputsKey2 = RecentPageInputsCacheKey(
            shelfRevision: 1,
            cardCount: 3,
            activityVersion: activityV1,
            mediaIndexVersion: mediaV2,
            partnerBindingCount: 0
        )
        let in2 = cache.inputs(for: inputsKey2) { "inputs-2" }
        XCTAssertNotEqual(in2.version, in1.version)
        let feedKey2 = RecentPageFeedCacheKey(inputsVersion: in2.version, dayMemoryStoreRevision: 0, readStateVersion: readV1)
        let dayKey2 = RecentPageDayGroupsCacheKey<[String]>(
            inputsVersion: in2.version,
            isActive: true,
            authorization: .authorized,
            assetsKey: ["a1", "a2"],
            dayMemoryStoreRevision: 0,
            dayDraftVersion: draftV1,
            peopleRevision: 0,
            selectedPersonID: "person-1",
            calendarKey: calKey
        )
        XCTAssertEqual(cache.feed(for: feedKey2) { "feed-2" }, "feed-2")
        XCTAssertEqual(cache.dayGroups(for: dayKey2) { "days-2" }, "days-2")
        XCTAssertEqual(cache.inputsComputeCount, 2)
        XCTAssertEqual(cache.feedComputeCount, 2)
        XCTAssertEqual(cache.dayGroupsComputeCount, 3)
    }

    // MARK: - I3: MomentsGridPrefetchPolicy

    func testPrefetchConcurrencyClampsToBoundedRange() {
        XCTAssertEqual(MomentsGridPrefetchPolicy.clampedConcurrency(0), 2)
        XCTAssertEqual(MomentsGridPrefetchPolicy.clampedConcurrency(1), 2)
        XCTAssertEqual(MomentsGridPrefetchPolicy.clampedConcurrency(2), 2)
        XCTAssertEqual(MomentsGridPrefetchPolicy.clampedConcurrency(3), 3)
        XCTAssertEqual(MomentsGridPrefetchPolicy.clampedConcurrency(4), 4)
        XCTAssertEqual(MomentsGridPrefetchPolicy.clampedConcurrency(16), 4)
        XCTAssertTrue((2...4).contains(MomentsGridPrefetchPolicy.defaultConcurrency))
    }

    func testNineColumnPrefetchWindowSelectsStrictlyTwoRowsBeforeAndAfterVisible() {
        // 10 rows x 9 columns = 90 photos
        let photos = (0..<90).map { "p\($0)" }
        // Visible rows: 4 and 5 (indices 36..<54)
        let visible = Set(photos[36..<54])

        let candidates = MomentsGridPrefetchPolicy.candidatePhotoIDs(
            sectionPhotoIDs: [photos],
            visiblePhotoIDs: visible,
            columnCount: 9
        )

        // Expected order: row 6 (+1), row 3 (-1), row 7 (+2), row 2 (-2)
        let row6 = Array(photos[54..<63])
        let row3 = Array(photos[27..<36])
        let row7 = Array(photos[63..<72])
        let row2 = Array(photos[18..<27])
        XCTAssertEqual(candidates, row6 + row3 + row7 + row2)
        XCTAssertEqual(candidates.count, 36)
        XCTAssertTrue(Set(candidates).isDisjoint(with: visible))
    }

    func testPrefetchWindowRespectsSectionRowBoundariesAndEdgeClamping() {
        // Section 0: 11 photos at 9 columns -> row 0 (0..8), row 1 (9..10)
        // Section 1: 12 photos at 9 columns -> row 2 (s1_0..s1_8), row 3 (s1_9..s1_11)
        // Section 2: 5 photos at 9 columns  -> row 4 (s2_0..s2_4)
        let s0 = (0..<11).map { "s0_\($0)" }
        let s1 = (0..<12).map { "s1_\($0)" }
        let s2 = (0..<5).map { "s2_\($0)" }

        // Only row 0 is visible -> trailing rows 1 (2 items) and 2 (9 items), no leading rows
        let topCandidates = MomentsGridPrefetchPolicy.candidatePhotoIDs(
            sectionPhotoIDs: [s0, s1, s2],
            visiblePhotoIDs: Set(s0[0..<9]),
            columnCount: 9
        )
        XCTAssertEqual(topCandidates, Array(s0[9..<11]) + Array(s1[0..<9]))

        // Only last row (row 4) is visible -> leading rows 3 and 2 only
        let bottomCandidates = MomentsGridPrefetchPolicy.candidatePhotoIDs(
            sectionPhotoIDs: [s0, s1, s2],
            visiblePhotoIDs: Set(s2),
            columnCount: 9
        )
        XCTAssertEqual(bottomCandidates, Array(s1[9..<12]) + Array(s1[0..<9]))

        // Empty visibility yields empty candidates
        XCTAssertEqual(
            MomentsGridPrefetchPolicy.candidatePhotoIDs(
                sectionPhotoIDs: [s0],
                visiblePhotoIDs: [],
                columnCount: 9
            ),
            []
        )
    }
}
