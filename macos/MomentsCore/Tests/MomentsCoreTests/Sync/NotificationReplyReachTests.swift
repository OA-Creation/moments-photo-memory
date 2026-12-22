import XCTest
@testable import MomentsCore

final class NotificationReplyReachTests: XCTestCase {
    func testOwnPhotosReachOnlyFromASharedChapter() {
        let share = NotificationReplyReach.Share.chapters(["trip"])
        XCTAssertTrue(NotificationReplyReach.reaches(share: share, isOwnPhoto: true, chapterID: "trip"))
        XCTAssertFalse(NotificationReplyReach.reaches(share: share, isOwnPhoto: true, chapterID: "private"))
        XCTAssertFalse(NotificationReplyReach.reaches(share: share, isOwnPhoto: true, chapterID: nil))
        XCTAssertTrue(NotificationReplyReach.reaches(share: share, isOwnPhoto: false, chapterID: nil))
    }

    func testWhatCannotBeCheckedIsNotCalledGone() {
        XCTAssertTrue(NotificationReplyReach.reaches(share: .unknown, isOwnPhoto: true, chapterID: "private"))
        XCTAssertTrue(NotificationReplyReach.reaches(share: .chapters([]), isOwnPhoto: true, chapterID: "trip"))
        XCTAssertTrue(NotificationReplyReach.reaches(share: .unknown, isCouple: true, knowsCircle: false))
    }

    func testAnEndedShareReachesNobodyButTheCircles() {
        XCTAssertFalse(NotificationReplyReach.reaches(share: .ended, isOwnPhoto: false, chapterID: "trip"))
        XCTAssertFalse(NotificationReplyReach.reaches(share: .ended, isCouple: true, knowsCircle: true))
        XCTAssertTrue(NotificationReplyReach.reaches(share: .ended, isCouple: false, knowsCircle: true))
        XCTAssertFalse(NotificationReplyReach.reaches(share: .chapters(["trip"]), isCouple: false, knowsCircle: false))
    }
}
