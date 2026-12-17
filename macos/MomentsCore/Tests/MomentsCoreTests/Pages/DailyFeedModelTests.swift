import Foundation
import XCTest
@testable import MomentsCore

final class DailyFeedModelTests: XCTestCase {
    private let t1 = Date(timeIntervalSince1970: 1_700_000_000)
    private let t2 = Date(timeIntervalSince1970: 1_700_001_000)
    private let t3 = Date(timeIntervalSince1970: 1_700_002_000)

    func testOwnItemsAreNeverUnreadWhileOthersRespectReadMarkersAndCircleTimestamps() {
        let own = DailyFeedItemSummary(
            id: "own-1", circleID: DailyFeedModel.coupleCircleID, isCoupleCircle: true,
            isOwn: true, createdAt: t3, displayDate: t3
        )
        let partnerUnread = DailyFeedItemSummary(
            id: "partner-1", circleID: DailyFeedModel.coupleCircleID, isCoupleCircle: true,
            isOwn: false, createdAt: t2, displayDate: t2
        )
        let friendOld = DailyFeedItemSummary(
            id: "friend-1", circleID: "circle-a", isCoupleCircle: false,
            isOwn: false, createdAt: t1, displayDate: t1
        )
        let friendNew = DailyFeedItemSummary(
            id: "friend-2", circleID: "circle-a", isCoupleCircle: false,
            isOwn: false, createdAt: t3, displayDate: t3
        )

        XCTAssertFalse(DailyFeedModel.isUnread(own, lastReadByCircleID: [:], readMomentIDs: []))
        XCTAssertTrue(DailyFeedModel.isUnread(partnerUnread, lastReadByCircleID: [:], readMomentIDs: []))
        XCTAssertFalse(DailyFeedModel.isUnread(partnerUnread, lastReadByCircleID: [:], readMomentIDs: ["partner-1"]))
        XCTAssertFalse(DailyFeedModel.isUnread(friendOld, lastReadByCircleID: ["circle-a": t2], readMomentIDs: []))
        XCTAssertTrue(DailyFeedModel.isUnread(friendNew, lastReadByCircleID: ["circle-a": t2], readMomentIDs: []))
    }

    func testPreviewTakesNewestTwoAndCountsAllUnread() {
        let items = [
            DailyFeedItemSummary(id: "m1", circleID: "c1", isCoupleCircle: false, isOwn: false, createdAt: t1, displayDate: t1),
            DailyFeedItemSummary(id: "m2", circleID: DailyFeedModel.coupleCircleID, isCoupleCircle: true, isOwn: false, createdAt: t2, displayDate: t2),
            DailyFeedItemSummary(id: "m3", circleID: DailyFeedModel.coupleCircleID, isCoupleCircle: true, isOwn: true, createdAt: t3, displayDate: t3),
        ]

        let preview = DailyFeedModel.preview(items: items, lastReadByCircleID: [:], readMomentIDs: [])
        XCTAssertEqual(preview.itemIDs, ["m3", "m2"])
        XCTAssertEqual(preview.unreadCount, 2)
        XCTAssertEqual(preview.totalCount, 3)
        XCTAssertTrue(preview.hasUnread)

        let afterReading = DailyFeedModel.preview(items: items, lastReadByCircleID: [:], readMomentIDs: ["m1", "m2"])
        XCTAssertEqual(afterReading.unreadCount, 0)
        XCTAssertFalse(afterReading.hasUnread)
    }

    func testFilterChipsOrderAllThenCoupleThenMostRecentCircle() {
        let circles = [
            DailyFeedCircleInfo(id: "circle-family", name: "Family", isCouple: false),
            DailyFeedCircleInfo(id: "circle-friends", name: "Good Friends", isCouple: false),
        ]
        let items = [
            DailyFeedItemSummary(id: "m1", circleID: "circle-family", isCoupleCircle: false, isOwn: false, createdAt: t1, displayDate: t1),
            DailyFeedItemSummary(id: "m2", circleID: DailyFeedModel.coupleCircleID, isCoupleCircle: true, isOwn: false, createdAt: t2, displayDate: t2),
            DailyFeedItemSummary(id: "m3", circleID: "circle-friends", isCoupleCircle: false, isOwn: false, createdAt: t3, displayDate: t3),
        ]

        let chips = DailyFeedModel.chips(items: items, circles: circles, lastReadByCircleID: [:], readMomentIDs: [])
        XCTAssertEqual(chips.map(\.filter), [.all, .couple, .circle(id: "circle-friends"), .circle(id: "circle-family")])
        XCTAssertEqual(chips.map(\.unreadCount), [3, 1, 1, 1])

        let onlyFriends = DailyFeedModel.filtered(items, by: .circle(id: "circle-friends")) { $0 }
        XCTAssertEqual(onlyFriends.map(\.id), ["m3"])
        let onlyCouple = DailyFeedModel.filtered(items, by: .couple) { $0 }
        XCTAssertEqual(onlyCouple.map(\.id), ["m2"])
    }

    func testFilteredAndPreviewShareNewestCreatedAtOrderWhenCaptureDateIsOlder() {
        let earlierShareNewerCapture = DailyFeedItemSummary(
            id: "earlier-share", circleID: DailyFeedModel.coupleCircleID, isCoupleCircle: true,
            isOwn: false, createdAt: t2, displayDate: t2
        )
        let newerShareOlderCapture = DailyFeedItemSummary(
            id: "newer-share", circleID: DailyFeedModel.coupleCircleID, isCoupleCircle: true,
            isOwn: false, createdAt: t3, displayDate: t1
        )
        let items = [earlierShareNewerCapture, newerShareOlderCapture]

        let preview = DailyFeedModel.preview(items: items, lastReadByCircleID: [:], readMomentIDs: [])
        let filteredAll = DailyFeedModel.filtered(items, by: .all) { $0 }
        let filteredCouple = DailyFeedModel.filtered(items, by: .couple) { $0 }

        XCTAssertEqual(preview.itemIDs, ["newer-share", "earlier-share"])
        XCTAssertEqual(filteredAll.map(\.id), ["newer-share", "earlier-share"])
        XCTAssertEqual(filteredCouple.map(\.id), ["newer-share", "earlier-share"])
    }

    func testFilterChipsBreakCaseOnlyNameTiesDeterministicallyByID() {
        let circles = [
            DailyFeedCircleInfo(id: "circle-b", name: "Friends", isCouple: false),
            DailyFeedCircleInfo(id: "circle-a", name: "friends", isCouple: false),
        ]
        let chips = DailyFeedModel.chips(items: [], circles: circles, lastReadByCircleID: [:], readMomentIDs: [])
        XCTAssertEqual(chips.map(\.filter), [.all, .circle(id: "circle-a"), .circle(id: "circle-b")])
    }
}
