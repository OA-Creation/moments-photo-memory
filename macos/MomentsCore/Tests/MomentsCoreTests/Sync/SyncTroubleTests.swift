import XCTest
@testable import MomentsCore

/// Which sync problem the person is told about, and when it goes away
/// (review item 11): a problem that only says iCloud could not be reached
/// goes away with the next pass that goes through, by itself or asked for.
final class SyncTroubleTests: XCTestCase {
    func testOnlyWaitingProblemsClearThemselves() {
        let clearing: [SyncTrouble] = SyncTrouble.allCases.filter { (trouble: SyncTrouble) -> Bool in trouble.clearsItself }
        XCTAssertEqual(clearing, [.offline, .busy])
    }

    func testNothingShowsWhileSyncingWorks() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.ended(.fetch)
        state.began(.send)
        state.ended(.send)
        XCTAssertNil(state.shown)
    }

    func testBeingOfflineShowsUntilAPassGoesThrough() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.offline, during: .send)
        state.ended(.send)
        XCTAssertEqual(state.shown, .offline, "a pass that failed does not clear what it brought")

        // Still offline at the next try.
        state.began(.fetch)
        state.failed(.offline, during: .fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .offline)

        // Online again: the next fetch, which nobody asked for, goes through.
        state.began(.fetch)
        state.ended(.fetch)
        XCTAssertNil(state.shown, "iCloud answered, so the problem is over")
    }

    func testABusyICloudOrASignedOutMacClearsWithAnyPassThatGoesThrough() {
        for trouble in [SyncTrouble.busy, .signedOut] {
            var state = SyncTroubleState()
            state.began(.fetch)
            state.failed(trouble, during: .fetch)
            state.ended(.fetch)
            XCTAssertEqual(state.shown, trouble)
            state.began(.send)
            state.ended(.send)
            XCTAssertNil(state.shown, "\(trouble): a send that went through says iCloud knows this account again")
        }
    }

    func testARefusedChangeClearsOnlyWithASendThatGoesThrough() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.other, during: .send)
        state.ended(.send)
        state.began(.fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .other, "a fetch says nothing about what iCloud takes")
        state.began(.send)
        state.ended(.send)
        XCTAssertNil(state.shown)
    }

    func testAFailureDuringTheOtherKindOfPassDoesNotStopAClear() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.failed(.offline, during: .fetch)
        state.ended(.fetch)
        // Back online: a send goes through while a fetch began earlier
        // still fails.
        state.began(.fetch)
        state.began(.send)
        state.ended(.send)
        XCTAssertNil(state.shown)
        state.failed(.offline, during: .fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .offline, "the newest failure shows")
    }

    func testANewerProblemTakesThePlaceOfAnOlderOne() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.other, during: .send)
        state.failed(.offline, during: .send)
        state.ended(.send)
        XCTAssertEqual(state.shown, .offline)
        state.began(.fetch)
        state.ended(.fetch)
        XCTAssertNil(state.shown, "the refused change was replaced by being offline, which a fetch clears")
    }

    func testWhatCouldNotBeSavedHereStaysUntilASaveHereGoesThrough() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.notSavedHere()
        state.ended(.fetch)
        state.began(.send)
        state.ended(.send)
        XCTAssertEqual(state.shown, .notSavedHere, "passes that go through say nothing about this Mac's library")
        state.savedHere()
        XCTAssertNil(state.shown)
    }

    func testASaveHereClearsNothingElse() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.signedOut, during: .send)
        state.savedHere()
        XCTAssertEqual(state.shown, .signedOut)
    }

    func testResetForgetsEverything() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.failed(.other, during: .fetch)
        state.reset()
        XCTAssertNil(state.shown)
        state.ended(.fetch)
        XCTAssertNil(state.shown)
    }
}
