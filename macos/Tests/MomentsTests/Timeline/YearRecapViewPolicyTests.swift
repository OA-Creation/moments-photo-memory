import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

final class YearRecapViewPolicyTests: XCTestCase {
    private var fixedCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    private func fixedDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        fixedCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "moments.test.recapHint.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testHintWindowShowsInDecemberAndJanuaryOnlyOnChaptersShelf() {
        let store = makeDefaults()
        let available: Set<Int> = [2025, 2026, 2027]

        for day in [1, 16, 31] {
            let dec = fixedDate(2026, 12, day)
            let shelf = YearRecapHintStore.activeHint(
                availableYears: available, surface: .chaptersShelf,
                date: dec, calendar: fixedCalendar, store: store
            )
            XCTAssertEqual(shelf?.year, 2026)
            XCTAssertNil(YearRecapHintStore.activeHint(
                availableYears: available, surface: .recentTodayCard,
                date: dec, calendar: fixedCalendar, store: store
            ))
        }

        for day in [1, 15, 31] {
            let jan = fixedDate(2027, 1, day)
            let shelf = YearRecapHintStore.activeHint(
                availableYears: available, surface: .chaptersShelf,
                date: jan, calendar: fixedCalendar, store: store
            )
            XCTAssertEqual(shelf?.year, 2026)
            XCTAssertNil(YearRecapHintStore.activeHint(
                availableYears: available, surface: .recentTodayCard,
                date: jan, calendar: fixedCalendar, store: store
            ))
        }

        for month in 2...11 {
            let date = fixedDate(2026, month, 15)
            XCTAssertNil(
                YearRecapHintStore.activeHint(
                    availableYears: available, surface: .chaptersShelf,
                    date: date, calendar: fixedCalendar, store: store
                ),
                "Expected no shelf hint in month \(month)"
            )
            XCTAssertNil(YearRecapHintStore.activeHint(
                availableYears: available, surface: .recentTodayCard,
                date: date, calendar: fixedCalendar, store: store
            ))
        }
    }

    func testDismissalPersistsAcrossDecAndJanAndDoesNotHideNextYear() {
        let store = makeDefaults()
        let available: Set<Int> = [2026, 2027]

        XCTAssertTrue(YearRecapHintStore.dismissedYears(from: store).isEmpty)
        let after = YearRecapHintStore.dismiss(year: 2026, in: store)
        XCTAssertEqual(after, [2026])
        XCTAssertEqual(YearRecapHintStore.dismissedYears(from: store), [2026])

        XCTAssertNil(YearRecapHintStore.activeHint(
            availableYears: available, date: fixedDate(2026, 12, 20), calendar: fixedCalendar, store: store
        ))
        XCTAssertNil(YearRecapHintStore.activeHint(
            availableYears: available, date: fixedDate(2027, 1, 5), calendar: fixedCalendar, store: store
        ))
        XCTAssertEqual(
            YearRecapHintStore.activeHint(
                availableYears: available, date: fixedDate(2027, 12, 2), calendar: fixedCalendar, store: store
            )?.year,
            2027
        )
    }

    func testHintHiddenWhenTargetYearIsUnavailableAndCheapToFlipPolicy() {
        let store = makeDefaults()
        XCTAssertNil(YearRecapHintStore.activeHint(
            availableYears: [2024, 2025], date: fixedDate(2026, 12, 18), calendar: fixedCalendar, store: store
        ))

        var custom = YearRecapHintPolicy.default
        custom.activeMonths = [6]
        custom.allowedSurfaces = [.chaptersShelf, .recentTodayCard]
        let june = fixedDate(2026, 6, 10)
        XCTAssertEqual(
            YearRecapHintStore.activeHint(
                availableYears: [2026], surface: .chaptersShelf, date: june,
                calendar: fixedCalendar, policy: custom, store: store
            )?.year,
            2026
        )
        XCTAssertEqual(
            YearRecapHintStore.activeHint(
                availableYears: [2026], surface: .recentTodayCard, date: june,
                calendar: fixedCalendar, policy: custom, store: store
            )?.year,
            2026
        )
    }

    func testReferenceDateParsesValidDebugLaunchArgumentAndRejectsInvalidOnes() {
        let parsed = YearRecapHintStore.referenceDate(
            arguments: ["Moments", YearRecapHintStore.testDateArgument, "2000-12-15"],
            calendar: fixedCalendar
        )
        let parts = fixedCalendar.dateComponents([.year, .month, .day], from: parsed)
        XCTAssertEqual(parts.year, 2000)
        XCTAssertEqual(parts.month, 12)
        XCTAssertEqual(parts.day, 15)

        let before = Date().addingTimeInterval(-5)
        for bad in ["2000-02-30", "bad", ""] {
            let fallback = YearRecapHintStore.referenceDate(
                arguments: ["Moments", YearRecapHintStore.testDateArgument, bad],
                calendar: fixedCalendar
            )
            XCTAssertGreaterThanOrEqual(fallback, before, "Malformed date '\(bad)' should fall back to now")
        }
    }

    func testAvailableYearsExtractedFromTimelineDocument() {
        let items = [
            TimelineItemSnapshot(id: "p1", date: fixedDate(2024, 4, 1), dayKey: "2024-04-01"),
            TimelineItemSnapshot(id: "p2", date: fixedDate(2026, 10, 12), dayKey: "2026-10-12"),
            TimelineItemSnapshot(id: "p3", date: fixedDate(2025, 12, 30), dayKey: "2025-12-30")
        ]
        let document = TimelineBuilder(calendar: fixedCalendar).build(items: items, trips: [])
        XCTAssertEqual(YearRecapHintStore.availableYears(in: document, calendar: fixedCalendar), [2026, 2025, 2024])
    }

    @MainActor
    func testYearRecapLoaderBuildsPrebuiltPageWithResolvedDayOrdersAndDeterministicMemories() async throws {
        let container = try ModelContainer(
            for: MediaItem.self, Memory.self, Comment.self, Favorite.self, Place.self, Trip.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext

        let city = Place(id: "city-kyoto", name: "Kyoto", kind: .city, latitude: 35.01, longitude: 135.76)
        let pLater = MediaItem(
            id: "recap-p2-late", captureDate: fixedDate(2026, 10, 14, hour: 18),
            latitude: 35.01, longitude: 135.76, kind: .photo,
            width: 1200, height: 900, title: "Evening Walk",
            place: city, localDayKey: "2026-10-14"
        )
        let pEarlyNoDayKey = MediaItem(
            id: "recap-p1-nodk", captureDate: fixedDate(2026, 10, 14, hour: 9),
            latitude: 35.01, longitude: 135.76, kind: .photo,
            width: 1200, height: 900, title: "Morning Tea",
            place: city, localDayKey: nil
        )
        let pOtherYear = MediaItem(
            id: "recap-p3-2025", captureDate: fixedDate(2025, 1, 8),
            kind: .photo, width: 1200, height: 900, title: "Winter Snow",
            localDayKey: "2025-01-08"
        )
        let laterMem = Memory(
            id: "mem-b", text: "Second note.", author: .partner,
            createdAt: fixedDate(2026, 10, 14, hour: 20), mediaItem: pLater
        )
        let earlierMem = Memory(
            id: "mem-a", text: "Warm tea by the river.", author: .me,
            createdAt: fixedDate(2026, 10, 14, hour: 19), mediaItem: pLater
        )
        let reply = Comment(id: "c-1", memoryID: "mem-a", text: "Still remember that afternoon.", authorAccountID: "partner-1")
        let ownFav = Favorite(mediaID: pLater.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: pLater)
        let partnerFav = Favorite(mediaID: pLater.id, accountID: "partner-1", isFavorite: true, mediaItem: pLater)
        context.insert(city)
        context.insert(pLater)
        context.insert(pEarlyNoDayKey)
        context.insert(pOtherYear)
        context.insert(laterMem)
        context.insert(earlierMem)
        context.insert(reply)
        context.insert(ownFav)
        context.insert(partnerFav)
        try context.save()

        let loaded = await YearRecapLoader.loadPageFromContainer(
            container: container,
            requestedYear: 2026,
            couple: RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner"),
            myPhotoIDs: [pLater.id], partnerPhotoIDs: [pLater.id],
            coverIDs: [pLater.id], calendar: fixedCalendar
        )

        XCTAssertEqual(loaded.availableYears, [2026, 2025])
        let page = try XCTUnwrap(loaded.page)
        XCTAssertEqual(page.year, 2026)
        XCTAssertEqual(page.recap.coverPhotoID, pLater.id)
        XCTAssertEqual(page.recap.summary.photoCount, 2)
        XCTAssertEqual(page.recap.summary.cityCount, 1)
        XCTAssertEqual(page.recap.summary.memoryCount, 2)
        XCTAssertEqual(page.recap.summary.replyCount, 1)
        if OfflinePlaces.shipped != nil {
            XCTAssertEqual(page.recap.summary.countryCount, 1)
        }
        XCTAssertEqual(page.recap.months.first?.highlightSnippet, "Warm tea by the river.")
        XCTAssertEqual(page.recap.months.first?.placeName, "Kyoto")
        XCTAssertEqual(page.yearOrder, [pEarlyNoDayKey.id, pLater.id])
        XCTAssertEqual(page.dayOrders["2026-10-14"], [pEarlyNoDayKey.id, pLater.id])
    }

    func testBuildPageResolvesLocalDayKeyNilFromCaptureDate() throws {
        let mNoKey = RecapMomentInput(
            id: "m-capture-only",
            captureDate: fixedDate(2026, 3, 5, hour: 8),
            localDayKey: nil
        )
        let mKeyedLater = RecapMomentInput(
            id: "m-keyed",
            captureDate: fixedDate(2026, 3, 5, hour: 15),
            localDayKey: "2026-03-05"
        )
        let snapshot = YearRecapLibrarySnapshot(
            moments: [mKeyedLater, mNoKey],
            couple: RecapCouplePeople(),
            availableYears: [2026]
        )
        let page = try XCTUnwrap(YearRecapLoader.buildPage(year: 2026, from: snapshot, calendar: fixedCalendar))
        XCTAssertEqual(page.yearOrder, ["m-capture-only", "m-keyed"])
        XCTAssertEqual(page.dayOrders["2026-03-05"], ["m-capture-only", "m-keyed"])
    }

    func testSingularAndPluralCountWordingInEnglishGermanAndChinese() throws {
        let en = Locale(identifier: "en")
        let de = Locale(identifier: "de")
        let zh = Locale(identifier: "zh-Hans")

        func buildSummary(_ moments: [RecapMomentInput]) throws -> YearRecapSummary {
            try XCTUnwrap(YearRecapBuilder.build(year: 2026, from: moments, calendar: fixedCalendar)?.summary)
        }

        // Monthly card count
        XCTAssertEqual(YearRecapView.momentCountText(1, locale: en), "1 moment")
        XCTAssertEqual(YearRecapView.momentCountText(3, locale: en), "3 moments")
        XCTAssertEqual(YearRecapView.momentCountText(1, locale: de), "1 Moment")
        XCTAssertEqual(YearRecapView.momentCountText(3, locale: de), "3 Momente")
        XCTAssertEqual(YearRecapView.momentCountText(1, locale: zh), "1 个时刻")

        // Moments only (no cities, no memories)
        let oneMoment = try buildSummary([
            RecapMomentInput(id: "m1", localDayKey: "2026-04-01")
        ])
        XCTAssertEqual(YearRecapView.summarySentence(oneMoment, locale: en), "1 moment this year.")
        XCTAssertEqual(YearRecapView.summarySentence(oneMoment, locale: de), "Dieses Jahr: 1 Moment.")
        XCTAssertEqual(YearRecapView.summarySentence(oneMoment, locale: zh), "这一年留下了 1 个时刻。")

        // Moments + memories, no cities (singular vs plural)
        let oneEach = try buildSummary([
            RecapMomentInput(id: "m1", localDayKey: "2026-04-01", hasOwnMemory: true)
        ])
        XCTAssertEqual(YearRecapView.summarySentence(oneEach, locale: en), "1 moment and 1 memory this year.")
        XCTAssertEqual(YearRecapView.summarySentence(oneEach, locale: de), "Dieses Jahr: 1 Moment und 1 Erinnerung.")

        // Cities with 0 memories omits "0 memories" / "0 Erinnerungen"
        let cityNoMemories = try buildSummary([
            RecapMomentInput(id: "m1", localDayKey: "2026-04-01", cityName: "Kyoto")
        ])
        XCTAssertEqual(YearRecapView.summarySentence(cityNoMemories, locale: en), "1 moment across 1 city this year.")
        XCTAssertEqual(YearRecapView.summarySentence(cityNoMemories, locale: de), "Dieses Jahr: 1 Moment in 1 Stadt.")
        XCTAssertEqual(YearRecapView.summarySentence(cityNoMemories, locale: zh), "这一年在 1 座城市留下了 1 个时刻。")

        // Route with 0 memories omits "0 memories"
        let routeNoMemories = try buildSummary([
            RecapMomentInput(id: "m1", localDayKey: "2026-04-01", cityName: "Kyoto"),
            RecapMomentInput(id: "m2", localDayKey: "2026-04-02", cityName: "Kyoto"),
            RecapMomentInput(id: "m3", localDayKey: "2026-05-01", cityName: "Tokyo"),
            RecapMomentInput(id: "m4", localDayKey: "2026-05-02", cityName: "Tokyo")
        ])
        XCTAssertEqual(YearRecapView.summarySentence(routeNoMemories, locale: en), "From Kyoto to Tokyo, 4 moments across 2 cities.")
        XCTAssertEqual(YearRecapView.summarySentence(routeNoMemories, locale: de), "Von Kyoto bis Tokyo: 4 Momente in 2 Städten.")

        // Route with singular/plural memories and cities
        let routeAllSingularMemory = try buildSummary([
            RecapMomentInput(id: "m1", localDayKey: "2026-04-01", hasOwnMemory: true, cityName: "Kyoto"),
            RecapMomentInput(id: "m2", localDayKey: "2026-05-01", isVideo: true, cityName: "Tokyo")
        ])
        XCTAssertEqual(
            YearRecapView.summarySentence(routeAllSingularMemory, locale: en),
            "From Kyoto to Tokyo, 2 moments and 1 memory across 2 cities."
        )
        XCTAssertEqual(
            YearRecapView.summarySentence(routeAllSingularMemory, locale: de),
            "Von Kyoto bis Tokyo: 2 Momente und 1 Erinnerung in 2 Städten."
        )
        XCTAssertEqual(
            YearRecapView.summarySentence(routeAllSingularMemory, locale: zh),
            "从Kyoto到Tokyo，这一年在 2 座城市留下了 2 个时刻和 1 段回忆。"
        )
    }
}
