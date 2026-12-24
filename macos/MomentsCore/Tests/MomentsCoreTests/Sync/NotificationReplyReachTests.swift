import XCTest
@testable import MomentsCore

final class NotificationReplyReachTests: XCTestCase {
    func testOwnPhotosReachOnlyFromASharedChapter() {
        let share = NotificationReplyReach.Share.chapters(["trip"], isComplete: true)
        XCTAssertTrue(NotificationReplyReach.reaches(share: share, isOwnPhoto: true, chapterID: "trip"))
        XCTAssertFalse(NotificationReplyReach.reaches(share: share, isOwnPhoto: true, chapterID: "private"))
        XCTAssertFalse(NotificationReplyReach.reaches(share: share, isOwnPhoto: true, chapterID: nil))
        XCTAssertTrue(NotificationReplyReach.reaches(share: share, isOwnPhoto: false, chapterID: nil))
    }

    func testWhatCannotBeCheckedIsNotCalledGone() {
        XCTAssertTrue(NotificationReplyReach.reaches(share: .unknown, isOwnPhoto: true, chapterID: "private"))
        XCTAssertTrue(NotificationReplyReach.reaches(share: .chapters([], isComplete: false), isOwnPhoto: true, chapterID: "trip"))
        XCTAssertTrue(NotificationReplyReach.reaches(share: .unknown, isCouple: true, knowsCircle: false))
    }

    func testTheLastChapterTakenOutReachesNobody() {
        let share = NotificationReplyReach.Share.chapters([], isComplete: true)
        XCTAssertFalse(NotificationReplyReach.reaches(share: share, isOwnPhoto: true, chapterID: "trip"))
        XCTAssertTrue(NotificationReplyReach.reaches(share: share, isOwnPhoto: false, chapterID: nil))
    }

    func testMissingBeforeTheZoneWasReadIsNotGone() {
        let share = NotificationReplyReach.Share.chapters([], isComplete: false)
        XCTAssertFalse(NotificationReplyReach.missingIsGone(share: share, target: .memory(id: "m"), hasReadZone: false))
        XCTAssertTrue(NotificationReplyReach.missingIsGone(share: share, target: .memory(id: "m"), hasReadZone: true))
        XCTAssertFalse(NotificationReplyReach.missingIsGone(share: .unknown, target: .memory(id: "m"), hasReadZone: true))
        XCTAssertTrue(NotificationReplyReach.missingIsGone(share: .ended, target: .memory(id: "m"), hasReadZone: false))
        XCTAssertFalse(NotificationReplyReach.missingIsGone(share: .ended, target: .dailyMoment(id: "d"), hasReadZone: false), "a circle goes on")
        XCTAssertTrue(NotificationReplyReach.missingIsGone(share: .ended, target: .dailyMoment(id: "d"), hasReadZone: true))
    }

    func testAnEndedShareReachesNobodyButTheCircles() {
        XCTAssertFalse(NotificationReplyReach.reaches(share: .ended, isOwnPhoto: false, chapterID: "trip"))
        XCTAssertFalse(NotificationReplyReach.reaches(share: .ended, isCouple: true, knowsCircle: true))
        XCTAssertTrue(NotificationReplyReach.reaches(share: .ended, isCouple: false, knowsCircle: true))
        XCTAssertFalse(NotificationReplyReach.reaches(share: .chapters(["trip"], isComplete: true), isCouple: false, knowsCircle: false))
    }
}
