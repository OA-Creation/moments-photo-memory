import Foundation
import XCTest
@testable import MomentsCore

/// Pure-logic tests for `ChapterFilter` and `ChapterCardPresentation`.
final class ChapterFilterTests: XCTestCase {
    private let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private func sampleEntries() -> [ChapterFilterEntry] {
        [
            ChapterFilterEntry(
                id: "kyoto",
                startDate: date(2026, 11, 27),
                endDate: date(2026, 12, 1),
                places: ["Kyoto", "Osaka"],
                photos: [
                    ChapterPhotoFilterFact(id: "p1", date: date(2026, 11, 27), places: ["Kyoto"], hasWrittenMemory: true, isFavorite: true),
                    ChapterPhotoFilterFact(id: "p2", date: date(2026, 11, 28), places: ["Kyoto"], hasWrittenMemory: false, isFavorite: false),
                    ChapterPhotoFilterFact(id: "p3", date: date(2026, 12, 1), places: ["Osaka"], hasWrittenMemory: false, isFavorite: true),
                ]
            ),
            ChapterFilterEntry(
                id: "birthday",
                startDate: date(2026, 11, 8),
                endDate: date(2026, 11, 8),
                places: ["Shanghai"],
                photos: [
                    ChapterPhotoFilterFact(id: "p4", date: date(2026, 11, 8), places: ["Shanghai"], hasWrittenMemory: true, isFavorite: false),
                ]
            ),
            ChapterFilterEntry(
                id: "undated",
                startDate: nil,
                endDate: nil,
                places: [],
                photos: [
                    ChapterPhotoFilterFact(id: "p5", date: nil, places: [], hasWrittenMemory: false, isFavorite: false),
                ]
            ),
        ]
    }

    func testInactiveFilterKeepsAllChaptersAndCountsAllPhotos() {
        let entries: [ChapterFilterEntry] = sampleEntries()
        let result: ChapterFilterResult = ChapterFilter.none.evaluate(entries: entries, calendar: utcCalendar)

        XCTAssertFalse(ChapterFilter.none.isActive)
        XCTAssertEqual(ChapterFilter.none.activeCount, 0)
        XCTAssertEqual(result.matchingChapterIDs, ["kyoto", "birthday", "undated"])
        XCTAssertEqual(result.matchingPhotoCount, 5)
        XCTAssertEqual(result.matchingPhotoCountByChapterID, ["kyoto": 3, "birthday": 1, "undated": 1])
    }

    func testMemoryFilterWrittenAndUnwritten() {
        let entries: [ChapterFilterEntry] = sampleEntries()

        let unwritten = ChapterFilter(memory: .unwritten)
        XCTAssertEqual(unwritten.activeCount, 1)
        let unwrittenResult: ChapterFilterResult = unwritten.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(unwrittenResult.matchingChapterIDs, ["kyoto", "undated"])
        XCTAssertEqual(unwrittenResult.matchingPhotoCount, 3)
        XCTAssertEqual(unwrittenResult.matchingPhotoCountByChapterID, ["kyoto": 2, "undated": 1])

        let written = ChapterFilter(memory: .written)
        XCTAssertEqual(written.activeCount, 1)
        let writtenResult: ChapterFilterResult = written.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(writtenResult.matchingChapterIDs, ["kyoto", "birthday"])
        XCTAssertEqual(writtenResult.matchingPhotoCount, 2)
        XCTAssertEqual(writtenResult.matchingPhotoCountByChapterID, ["kyoto": 1, "birthday": 1])
    }

    func testFavoritesOnlyFilter() {
        let entries: [ChapterFilterEntry] = sampleEntries()
        let filter = ChapterFilter(favoritesOnly: true)
        XCTAssertEqual(filter.activeCount, 1)

        let result: ChapterFilterResult = filter.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(result.matchingChapterIDs, ["kyoto"])
        XCTAssertEqual(result.matchingPhotoCount, 2)
        XCTAssertEqual(result.matchingPhotoCountByChapterID, ["kyoto": 2])
    }

    func testDateFilterMatchesSpecificMonthAndExcludesUndated() {
        let entries: [ChapterFilterEntry] = sampleEntries()
        let nov = ChapterFilter(date: ChapterDateScope(year: 2026, month: 11))
        let novResult: ChapterFilterResult = nov.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(novResult.matchingChapterIDs, ["kyoto", "birthday"])
        XCTAssertEqual(novResult.matchingPhotoCount, 3)
        XCTAssertEqual(novResult.matchingPhotoCountByChapterID, ["kyoto": 2, "birthday": 1])

        let dec = ChapterFilter(date: ChapterDateScope(year: 2026, month: 12))
        let decResult: ChapterFilterResult = dec.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(decResult.matchingChapterIDs, ["kyoto"])
        XCTAssertEqual(decResult.matchingPhotoCount, 1)
    }

    func testPlaceFilterAndWhitespacePlaceIgnored() {
        let entries: [ChapterFilterEntry] = sampleEntries()
        let osaka = ChapterFilter(place: "Osaka")
        XCTAssertEqual(osaka.activeCount, 1)
        let osakaResult: ChapterFilterResult = osaka.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(osakaResult.matchingChapterIDs, ["kyoto"])
        XCTAssertEqual(osakaResult.matchingPhotoCount, 1)

        let blankPlace = ChapterFilter(place: "   ")
        XCTAssertFalse(blankPlace.isActive)
        XCTAssertEqual(blankPlace.activeCount, 0)
    }

    func testCombinedCriteriaAndClear() {
        let entries: [ChapterFilterEntry] = sampleEntries()
        var filter = ChapterFilter(
            memory: .unwritten,
            favoritesOnly: true,
            date: ChapterDateScope(year: 2026, month: 12),
            place: "Osaka"
        )
        XCTAssertEqual(filter.activeCount, 4)

        let result: ChapterFilterResult = filter.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(result.matchingChapterIDs, ["kyoto"])
        XCTAssertEqual(result.matchingPhotoCount, 1)

        filter.place = "Shanghai"
        let emptyResult: ChapterFilterResult = filter.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(emptyResult.matchingChapterIDs, [])
        XCTAssertEqual(emptyResult.matchingPhotoCount, 0)

        filter.clear()
        XCTAssertEqual(filter, .none)
        XCTAssertFalse(filter.isActive)
    }

    func testAvailableDatesAreDistinctAndNewestFirst() {
        let entries: [ChapterFilterEntry] = sampleEntries()
        let dates: [ChapterDateScope] = ChapterFilter.availableDates(in: entries, calendar: utcCalendar)
        XCTAssertEqual(dates, [
            ChapterDateScope(year: 2026, month: 12),
            ChapterDateScope(year: 2026, month: 11),
        ])
    }

    func testAvailableDatesFallsBackToChapterStartDateWhenPhotosUndated() {
        let fallback = ChapterFilterEntry(
            id: "start-only",
            startDate: date(2025, 5, 1),
            endDate: nil,
            places: [],
            photos: [ChapterPhotoFilterFact(id: "x", date: nil)]
        )
        let dates: [ChapterDateScope] = ChapterFilter.availableDates(in: [fallback], calendar: utcCalendar)
        XCTAssertEqual(dates, [ChapterDateScope(year: 2025, month: 5)])
    }

    func testAvailablePlacesAreDistinctInFirstSeenOrder() {
        let entries: [ChapterFilterEntry] = sampleEntries()
        let places: [String] = ChapterFilter.availablePlaces(in: entries)
        XCTAssertEqual(places, ["Kyoto", "Osaka", "Shanghai"])
    }

    func testCitiesLineJoinsDistinctNonEmptyCities() {
        XCTAssertNil(ChapterCardPresentation.citiesLine([]))
        XCTAssertNil(ChapterCardPresentation.citiesLine(["", "  "]))
        XCTAssertEqual(ChapterCardPresentation.citiesLine(["Shanghai"]), "Shanghai")
        XCTAssertEqual(ChapterCardPresentation.citiesLine(["Kyoto", "Osaka", "Kyoto"]), "Kyoto → Osaka")
    }

    func testPrintPlacementsForZeroToThreeCovers() {
        XCTAssertEqual(ChapterCardPresentation.printPlacements(count: 0), [])
        XCTAssertEqual(ChapterCardPresentation.printPlacements(count: 1).map(\.coverIndex), [0])
        XCTAssertEqual(ChapterCardPresentation.printPlacements(count: 2).map(\.coverIndex), [1, 0])
        let three: [ChapterCardPresentation.PrintPlacement] = ChapterCardPresentation.printPlacements(count: 3)
        XCTAssertEqual(three.map(\.coverIndex), [1, 2, 0])
        XCTAssertNotEqual(three[0].rotationDegrees, three[1].rotationDegrees)
        XCTAssertEqual(three.last?.coverIndex, 0)
    }

    func testMultiPersonFilterMatchesOnlyPhotosContainingAllSelectedPeople() {
        let entries = [
            ChapterFilterEntry(
                id: "ch-1",
                photos: [
                    ChapterPhotoFilterFact(id: "p1", personIDs: ["alex"]),
                    ChapterPhotoFilterFact(id: "p2", personIDs: ["alex", "sam"]),
                    ChapterPhotoFilterFact(id: "p3", personIDs: ["sam"]),
                ]
            ),
            ChapterFilterEntry(
                id: "ch-2",
                photos: [
                    ChapterPhotoFilterFact(id: "p4", personIDs: []),
                ]
            ),
        ]

        let single = ChapterFilter(personIDs: ["alex"])
        XCTAssertEqual(single.activeCount, 1)
        let singleResult = single.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(singleResult.matchingChapterIDs, ["ch-1"])
        XCTAssertEqual(singleResult.matchingPhotoCount, 2)

        let both = ChapterFilter(personIDs: ["alex", "sam"])
        XCTAssertEqual(both.activeCount, 1)
        let bothResult = both.evaluate(entries: entries, calendar: utcCalendar)
        XCTAssertEqual(bothResult.matchingChapterIDs, ["ch-1"])
        XCTAssertEqual(bothResult.matchingPhotoCountByChapterID["ch-1"], 1)
        XCTAssertEqual(bothResult.matchingPhotoCount, 1)
    }
}
