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

    private func fixedDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
        fixedCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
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

    func testReferenceDateParsesValidDebugLaunchArgument() {
        let parsed = YearRecapHintStore.referenceDate(
            arguments: ["Moments", YearRecapHintStore.testDateArgument, "2000-12-15"],
            calendar: fixedCalendar
        )
        let parts = fixedCalendar.dateComponents([.year, .month, .day], from: parsed)
        XCTAssertEqual(parts.year, 2000)
        XCTAssertEqual(parts.month, 12)
        XCTAssertEqual(parts.day, 15)

        let invalidHint = YearRecapHintStore.activeHint(
            availableYears: [2000],
            date: fixedDate(2000, 12, 15),
            calendar: fixedCalendar,
            store: makeDefaults()
        )
        XCTAssertEqual(invalidHint?.year, 2000)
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
    func testYearRecapLoaderBuildsRecapFromInMemoryStore() async throws {
        let container = try ModelContainer(
            for: MediaItem.self, Memory.self, Comment.self, Favorite.self, Place.self, Trip.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext

        let city = Place(id: "city-kyoto", name: "Kyoto", kind: .city, latitude: 35.01, longitude: 135.76)
        let p1 = MediaItem(
            id: "recap-p1", captureDate: fixedDate(2026, 10, 14),
            latitude: 35.01, longitude: 135.76, kind: .photo,
            width: 1200, height: 900, title: "Autumn Walk",
            place: city, localDayKey: "2026-10-14"
        )
        let p2 = MediaItem(
            id: "recap-p2", captureDate: fixedDate(2025, 1, 8),
            kind: .photo, width: 1200, height: 900, title: "Winter Snow",
            localDayKey: "2025-01-08"
        )
        let mem = Memory(id: "mem-1", text: "Warm tea by the river.", author: .me, mediaItem: p1)
        let reply = Comment(id: "c-1", memoryID: "mem-1", text: "Still remember that afternoon.", authorAccountID: "partner-1")
        let ownFav = Favorite(mediaID: p1.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: p1)
        let partnerFav = Favorite(mediaID: p1.id, accountID: "partner-1", isFavorite: true, mediaItem: p1)
        context.insert(city)
        context.insert(p1)
        context.insert(p2)
        context.insert(mem)
        context.insert(reply)
        context.insert(ownFav)
        context.insert(partnerFav)
        try context.save()

        let loaded = await YearRecapLoader.loadFromContainer(
            container: container,
            couple: RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner"),
            myPhotoIDs: ["recap-p1"], partnerPhotoIDs: ["recap-p1"],
            coverIDs: ["recap-p1"], calendar: fixedCalendar
        )

        XCTAssertEqual(loaded.availableYears, [2026, 2025])
        let recap2026 = YearRecapBuilder.build(
            year: 2026, from: loaded.moments, couple: loaded.couple, calendar: fixedCalendar
        )
        XCTAssertEqual(recap2026?.coverPhotoID, "recap-p1")
        XCTAssertEqual(recap2026?.summary.photoCount, 1)
        XCTAssertEqual(recap2026?.summary.cityCount, 1)
        XCTAssertEqual(recap2026?.summary.memoryCount, 1)
        XCTAssertEqual(recap2026?.summary.replyCount, 1)
        XCTAssertEqual(recap2026?.months.first?.highlightSnippet, "Warm tea by the river.")
        XCTAssertEqual(recap2026?.months.first?.placeName, "Kyoto")
    }
}
