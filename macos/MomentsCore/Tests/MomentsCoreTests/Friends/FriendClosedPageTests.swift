import XCTest
@testable import MomentsCore

/// The page leaves from the middle of the screen, then its reader is told.
final class FriendClosedPageTests: XCTestCase {
    /// The read may fail before the page has even appeared.
    func testClosedWhileThePageStillComesWaitsUntilItIsThere() {
        var page = FriendClosedPage()
        XCTAssertEqual(page.closed(), .nothing, "It has not arrived yet: that is not gone")
        XCTAssertEqual(page.isNow(.moving), .nothing)
        XCTAssertFalse(page.isLeaving)
        XCTAssertEqual(page.isNow(.open), .leave)
        XCTAssertTrue(page.isLeaving)
        XCTAssertEqual(page.isNow(.moving), .nothing, "It still moves")
        XCTAssertEqual(page.isNow(.gone), .tell)
    }

    func testClosedOnTheScreenLeavesAtOnceAndSaysSoOnce() {
        var page = FriendClosedPage()
        XCTAssertEqual(page.isNow(.open), .nothing)
        XCTAssertEqual(page.closed(), .leave)
        XCTAssertEqual(page.closed(), .nothing)
        XCTAssertEqual(page.isNow(.open), .nothing)
        XCTAssertEqual(page.isNow(.gone), .tell)
        XCTAssertEqual(page.isNow(.gone), .nothing)
    }

    /// Under a large photo, half swiped back, or behind another tab.
    func testClosedOutOfSightWaitsUntilThePageIsBack() {
        for away: FriendClosedPage.Place in [.moving, .gone] {
            var page = FriendClosedPage()
            XCTAssertEqual(page.isNow(.open), .nothing)
            XCTAssertEqual(page.isNow(away), .nothing)
            XCTAssertEqual(page.closed(), .nothing, "\(away)")
            XCTAssertEqual(page.isNow(.open), .leave, "\(away)")
            XCTAssertEqual(page.isNow(.gone), .tell, "\(away)")
        }
    }

    func testGoingBackIsNotClosing() {
        var page = FriendClosedPage()
        for place: FriendClosedPage.Place in [.moving, .open, .moving, .gone] { XCTAssertEqual(page.isNow(place), .nothing) }
    }
}
