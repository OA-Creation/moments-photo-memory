import XCTest
@testable import MomentsCore

/// Links from a notification or a launch argument into the pages.
final class PageLinkTests: XCTestCase {
    func testANotificationAboutAMemoryOpensTheMemory() {
        XCTAssertEqual(PageLink(notification: ["memoryID": "memory-1"]), .memory("memory-1"))
        XCTAssertEqual(PageLink(notification: ["memoryID": "memory-1", "photoID": "photo-1"]), .memory("memory-1"))
        XCTAssertEqual(PageLink(notification: ["photoID": "photo-1"]), .photo("photo-1"))
        XCTAssertEqual(PageLink(notification: ["chapterID": "chapter-1"]), .chapter("chapter-1"))
        XCTAssertNil(PageLink(notification: ["chapterID": ""]))
        XCTAssertEqual(PageLink(notification: [PageLink.notificationDailyMomentKey: "dm-1"]), .daily("dm-1"))
    }

    func testANotificationWithoutALinkOpensNothing() {
        XCTAssertNil(PageLink(notification: [:]))
        XCTAssertNil(PageLink(notification: ["memoryID": ""]))
        XCTAssertNil(PageLink(notification: ["memoryID": 7]))
    }

    func testPathsGoBothWays() {
        for link in [PageLink.chapter("trip-1"), .photo("photo/with/slash"), .memory("m"), .daily(nil), .daily("dm-1")] {
            XCTAssertEqual(PageLink(path: link.path), link)
        }
        XCTAssertNil(PageLink(path: "photo/"))
        XCTAssertNil(PageLink(path: "photo"))
        XCTAssertNil(PageLink(path: "daily/"))
        XCTAssertNil(PageLink(path: "album/1"))
    }

    func testALaunchCanAskToOpenALink() {
        XCTAssertEqual(PageLink.requested(in: ["app", "-MomentsPhoneOpen", "photo/D0003"]), .photo("D0003"))
        XCTAssertNil(PageLink.requested(in: ["app", "-MomentsPhoneOpen"]))
        XCTAssertNil(PageLink.requested(in: ["app"]))
    }

    func testDailyLinkValidatesIDsAndFallsThroughInvalidNotifications() {
        for bad in ["", "   ", " dm-1", "dm-1 ", "dm\n1", "dm\01", "dm/1", "dm\\1", "../secret", String(repeating: "a", count: 129)] {
            XCTAssertNil(PageLink.validatedDailyMomentID(bad), "must reject invalid daily ID: \(bad.debugDescription)")
            XCTAssertNil(PageLink(path: "daily/\(bad)"), "path must reject invalid daily ID: \(bad.debugDescription)")
        }
        XCTAssertEqual(PageLink.daily("").path, "daily")
        XCTAssertEqual(PageLink(path: PageLink.daily("").path), .daily(nil))
        XCTAssertEqual(PageLink(notification: [PageLink.notificationDailyFeedKey: true]), .daily(nil))
        XCTAssertEqual(
            PageLink(notification: [PageLink.notificationDailyMomentKey: "   ", PageLink.notificationMemoryKey: "mem-1"]),
            .memory("mem-1"),
            "invalid dailyMomentID must fall through to valid memoryID"
        )
    }
}
