import XCTest
@testable import MomentsCore

/// What the iPhone opens on, what the Chapters page holds and which notices
/// show, from how iCloud and sharing stand.
final class PhoneStatusRuleTests: XCTestCase {
    func testSignedOutOpensOnTheWelcomeAndShowsNoNotice() {
        let facts = SyncStatusFacts(account: .signedOut, isOnline: false, unsent: 2, needsUpdate: true)
        XCTAssertEqual(PhoneStatusRule.entry(facts), .signInToICloud)
        XCTAssertEqual(PhoneStatusRule.notices(facts), [])
    }

    func testCheckingShowsNothingYet() {
        XCTAssertEqual(PhoneStatusRule.entry(SyncStatusFacts(account: .checking)), .checking)
    }

    func testABuildWithoutICloudOpensOnTheLibraryItHas() {
        let facts = SyncStatusFacts(account: .unavailableInThisBuild)
        XCTAssertEqual(PhoneStatusRule.entry(facts), .app)
        XCTAssertEqual(PhoneStatusRule.shelf(facts, hasChapters: false), .chapters)
        XCTAssertEqual(PhoneStatusRule.notices(facts), [])
    }

    func testNothingSharedShowsTheWayToJoinUntilChaptersArrive() {
        let facts = SyncStatusFacts(account: .signedIn, sharing: .none)
        XCTAssertEqual(PhoneStatusRule.entry(facts), .app)
        XCTAssertEqual(PhoneStatusRule.shelf(facts, hasChapters: false), .noSharedChapters)
        XCTAssertEqual(PhoneStatusRule.shelf(facts, hasChapters: true), .chapters)
        let invited = SyncStatusFacts(account: .signedIn, sharing: .invited)
        XCTAssertEqual(PhoneStatusRule.shelf(invited, hasChapters: false), .noSharedChapters)
    }

    func testJoiningShowsWhileChaptersArrive() {
        let facts = SyncStatusFacts(account: .signedIn, sharing: .joining, incoming: 24)
        XCTAssertEqual(PhoneStatusRule.shelf(facts, hasChapters: true), .joining)
        XCTAssertEqual(PhoneStatusRule.shelf(facts, hasChapters: false), .joining)
    }

    func testInStepIsQuiet() {
        let facts = SyncStatusFacts(account: .signedIn, sharing: .joined, incoming: 0)
        XCTAssertEqual(PhoneStatusRule.shelf(facts, hasChapters: true), .chapters)
        XCTAssertEqual(PhoneStatusRule.notices(facts), [])
        XCTAssertEqual(PhoneStatusRule.notices(SyncStatusFacts(account: .signedIn, sharing: .joined)), [])
    }

    func testOfflineTellsHowManyWaitAndHidesSyncing() {
        let facts = SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: 3, incoming: 12)
        XCTAssertEqual(PhoneStatusRule.notices(facts), [.offline(unsent: 3)])
        let negative = SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: -1)
        XCTAssertEqual(PhoneStatusRule.notices(negative), [.offline(unsent: 0)])
    }

    func testSyncingShowsOnlyWithSomethingToCome() {
        let facts = SyncStatusFacts(account: .signedIn, sharing: .joined, incoming: 24)
        XCTAssertEqual(PhoneStatusRule.notices(facts), [.syncing(remaining: 24)])
    }

    func testUpdateNeededComesFirstAndStopsSyncingNotice() {
        let facts = SyncStatusFacts(account: .signedIn, sharing: .joined, incoming: 24, needsUpdate: true)
        XCTAssertEqual(PhoneStatusRule.notices(facts), [.updateNeeded])
        let offline = SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: 1, needsUpdate: true)
        XCTAssertEqual(PhoneStatusRule.notices(offline), [.updateNeeded, .offline(unsent: 1)])
    }

    func testNotificationsAreAskedForOnlyOnceASharedChapterIsHere() {
        let shared = SyncStatusFacts(account: .signedIn, sharing: .joined)
        XCTAssertTrue(PhoneStatusRule.asksForNotifications(shared, hasChapters: true))
        XCTAssertFalse(PhoneStatusRule.asksForNotifications(shared, hasChapters: false), "not before the first chapter is here")
        XCTAssertTrue(PhoneStatusRule.asksForNotifications(SyncStatusFacts(account: .signedIn, sharing: .joining), hasChapters: true))
        XCTAssertTrue(PhoneStatusRule.asksForNotifications(SyncStatusFacts(account: .signedIn, sharing: .invited), hasChapters: true))
        XCTAssertFalse(PhoneStatusRule.asksForNotifications(SyncStatusFacts(account: .signedIn, sharing: .none), hasChapters: true), "nothing shared")
        XCTAssertFalse(PhoneStatusRule.asksForNotifications(SyncStatusFacts(account: .signedOut, sharing: .joined), hasChapters: true))
        XCTAssertFalse(PhoneStatusRule.asksForNotifications(SyncStatusFacts(account: .unavailableInThisBuild, sharing: .joined), hasChapters: true))
        XCTAssertFalse(PhoneStatusRule.asksForNotifications(SyncStatusFacts(account: .checking, sharing: .joined), hasChapters: true))
    }
}
