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
}
