import Foundation
import XCTest
@testable import MomentsCore

/// Pure rules for stage 2 of the iPhone Recent page (mock-ups A1, B4, C4, C5):
/// day grouping, 1-big + 2-small collage with `+N`, writer dot resolution,
/// chapter chip attribution, people strip ordering/hiding, and photo
/// authorization states.
final class RecentStage2Tests: XCTestCase {
    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 10, minute: Int = 0) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testAuthorizationFlagsMatchApprovedStates() {
        XCTAssertTrue(RecentPhotoAuthorization.authorized.canShowPhotos)
        XCTAssertFalse(RecentPhotoAuthorization.authorized.showsLimitedNotice)
        XCTAssertFalse(RecentPhotoAuthorization.authorized.showsDeniedNotice)
        XCTAssertFalse(RecentPhotoAuthorization.authorized.showsSoftPrompt)

        XCTAssertTrue(RecentPhotoAuthorization.limited.canShowPhotos)
        XCTAssertTrue(RecentPhotoAuthorization.limited.showsLimitedNotice)
        XCTAssertFalse(RecentPhotoAuthorization.limited.showsDeniedNotice)
        XCTAssertFalse(RecentPhotoAuthorization.limited.showsSoftPrompt)

        XCTAssertFalse(RecentPhotoAuthorization.denied.canShowPhotos)
        XCTAssertFalse(RecentPhotoAuthorization.denied.showsLimitedNotice)
        XCTAssertTrue(RecentPhotoAuthorization.denied.showsDeniedNotice)
        XCTAssertFalse(RecentPhotoAuthorization.denied.showsSoftPrompt)

        XCTAssertFalse(RecentPhotoAuthorization.restricted.canShowPhotos)
        XCTAssertFalse(RecentPhotoAuthorization.restricted.showsLimitedNotice)
        XCTAssertTrue(RecentPhotoAuthorization.restricted.showsDeniedNotice)
        XCTAssertFalse(RecentPhotoAuthorization.restricted.showsSoftPrompt)

        XCTAssertTrue(RecentPhotoAuthorization.notDetermined.needsRequest)
        XCTAssertTrue(RecentPhotoAuthorization.notDetermined.showsSoftPrompt)
        XCTAssertFalse(RecentPhotoAuthorization.notDetermined.showsLimitedNotice)
        XCTAssertFalse(RecentPhotoAuthorization.notDetermined.showsDeniedNotice)
    }

    func testWriterDotResolvesNoneMePartnerAndBoth() {
        XCTAssertEqual(RecentPhotoWriter.resolve(hasOwnMemory: false, hasPartnerMemory: false), .none)
        XCTAssertEqual(RecentPhotoWriter.resolve(hasOwnMemory: true, hasPartnerMemory: false), .me)
        XCTAssertEqual(RecentPhotoWriter.resolve(hasOwnMemory: false, hasPartnerMemory: true), .partner)
        XCTAssertEqual(RecentPhotoWriter.resolve(hasOwnMemory: true, hasPartnerMemory: true), .both)
    }

    func testGroupByDayOrdersNewestFirstBuildsCollageAndOverflow() {
        let todayPhotos: [RecentLocalPhoto] = (1...6).map { (index: Int) in
            RecentLocalPhoto(
                id: "t-\(index)",
                localAssetID: "asset-t-\(index)",
                date: date(2026, 12, 3, hour: 9 + index),
                writers: index == 6 ? .both : (index == 5 ? .me : (index == 4 ? .partner : .none))
            )
        }
        let yesterdayPhotos: [RecentLocalPhoto] = [
            RecentLocalPhoto(
                id: "y-1",
                localAssetID: "asset-y-1",
                libraryPhotoID: "lib-1",
                date: date(2026, 12, 2, hour: 11),
                chapterID: "kyoto",
                chapterName: "Kyoto",
                writers: .partner
            ),
            RecentLocalPhoto(
                id: "y-2",
                localAssetID: "asset-y-2",
                libraryPhotoID: "lib-2",
                date: date(2026, 12, 2, hour: 15),
                chapterID: "kyoto",
                chapterName: "Kyoto",
                writers: .me
            ),
        ]
        let undated = RecentLocalPhoto(id: "undated", date: nil)

        let groups: [RecentDayGroup] = RecentStage2Feed.groupByDay(
            photos: yesterdayPhotos + [undated] + todayPhotos,
            dayMemories: ["2026-12-03": "  Warm afternoon walk.  ", "2026-12-02": "   "],
            calendar: utcCalendar
        )

        XCTAssertEqual(groups.count, 2)

        let today = groups[0]
        XCTAssertEqual(today.dayKey, "2026-12-03")
        XCTAssertEqual(today.totalCount, 6)
        XCTAssertEqual(today.collage.lead.id, "t-6")
        XCTAssertEqual(today.collage.lead.writers, .both)
        XCTAssertEqual(today.collage.secondaryTop?.id, "t-5")
        XCTAssertEqual(today.collage.secondaryTop?.writers, .me)
        XCTAssertEqual(today.collage.secondaryBottom?.id, "t-4")
        XCTAssertEqual(today.collage.secondaryBottom?.writers, .partner)
        XCTAssertEqual(today.collage.overflowCount, 3)
        XCTAssertNil(today.chapterID)
        XCTAssertEqual(today.dayMemory, "Warm afternoon walk.")

        let yesterday = groups[1]
        XCTAssertEqual(yesterday.dayKey, "2026-12-02")
        XCTAssertEqual(yesterday.totalCount, 2)
        XCTAssertEqual(yesterday.collage.lead.id, "y-2")
        XCTAssertEqual(yesterday.collage.secondaryTop?.id, "y-1")
        XCTAssertNil(yesterday.collage.secondaryBottom)
        XCTAssertEqual(yesterday.collage.overflowCount, 0)
        XCTAssertEqual(yesterday.chapterID, "kyoto")
        XCTAssertEqual(yesterday.chapterName, "Kyoto")
        XCTAssertNil(yesterday.dayMemory)
    }

    func testDominantChapterPicksMostFrequentAndTieBreaksToNewest() {
        let photos: [RecentLocalPhoto] = [
            RecentLocalPhoto(id: "a", date: date(2026, 12, 3, hour: 9), chapterID: "c1", chapterName: "Morning"),
            RecentLocalPhoto(id: "b", date: date(2026, 12, 3, hour: 12), chapterID: "c2", chapterName: "Afternoon"),
            RecentLocalPhoto(id: "c", date: date(2026, 12, 3, hour: 14), chapterID: "c1", chapterName: "Morning"),
        ]
        let groups = RecentStage2Feed.groupByDay(photos: photos, calendar: utcCalendar)
        XCTAssertEqual(groups.first?.chapterID, "c1")
        XCTAssertEqual(groups.first?.chapterName, "Morning")
    }

    func testHeadingKindClassifiesTodayYesterdaySameYearAndOtherYear() {
        let now = date(2026, 12, 3, hour: 18)
        XCTAssertEqual(RecentStage2Feed.headingKind(for: date(2026, 12, 3, hour: 8), relativeTo: now, calendar: utcCalendar), .today)
        XCTAssertEqual(RecentStage2Feed.headingKind(for: date(2026, 12, 2, hour: 23), relativeTo: now, calendar: utcCalendar), .yesterday)
        XCTAssertEqual(RecentStage2Feed.headingKind(for: date(2026, 11, 20, hour: 12), relativeTo: now, calendar: utcCalendar), .sameYear)
        XCTAssertEqual(RecentStage2Feed.headingKind(for: date(2025, 12, 3, hour: 12), relativeTo: now, calendar: utcCalendar), .otherYear)
    }

    func testPeopleStripHidesWhenEmptyAndOrdersByPhotoCount() {
        let empty = RecentPeopleStripModel.build(from: [RecentPersonItem(id: "blank", name: "   ", photoCount: 5)])
        XCTAssertFalse(empty.isVisible)
        XCTAssertFalse(empty.showsAllTile)
        XCTAssertEqual(empty.totalCount, 0)

        let model = RecentPeopleStripModel.build(
            from: [
                RecentPersonItem(id: "p1", name: "Beta", photoCount: 3),
                RecentPersonItem(id: "p2", name: "Alpha", photoCount: 10),
                RecentPersonItem(id: "p2", name: "Alpha Dup", photoCount: 99),
                RecentPersonItem(id: "p3", name: "Gamma", photoCount: 7),
            ],
            maxVisible: 2
        )
        XCTAssertTrue(model.isVisible)
        XCTAssertTrue(model.showsAllTile)
        XCTAssertEqual(model.totalCount, 3)
        XCTAssertEqual(model.visiblePeople.map(\.id), ["p2", "p3"])
    }

    func testFilterByPersonNarrowsDayGroups() {
        let photos: [RecentLocalPhoto] = [
            RecentLocalPhoto(id: "p1", date: date(2026, 12, 3, hour: 10), personIDs: ["alice"]),
            RecentLocalPhoto(id: "p2", date: date(2026, 12, 2, hour: 10), personIDs: ["bob"]),
        ]
        let filtered = RecentStage2Feed.groupByDay(photos: photos, filterPersonID: "alice", calendar: utcCalendar)
        XCTAssertEqual(filtered.map(\.dayKey), ["2026-12-03"])
    }
}
