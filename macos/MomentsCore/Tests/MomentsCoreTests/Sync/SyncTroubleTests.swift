import Foundation
import XCTest
@testable import MomentsCore

/// Which sync problem the person is told about, and when it goes away
/// (review item 11): CloudKit's errors in the app's own words, and a
/// problem that only says iCloud could not be reached goes away with the
/// next pass iCloud answers, by itself or asked for.
final class SyncTroubleTests: XCTestCase {
    // MARK: What an error means

    /// CloudKit's errors by their code (`CKError.Code`; the package does
    /// not link CloudKit, and its codes are stable numbers).
    private func cloudKit(_ code: Int, items: [Int] = []) -> NSError {
        var info: [String: Any] = [:]
        if !items.isEmpty {
            var partial: [AnyHashable: Any] = [:]
            for (index, item) in items.enumerated() {
                partial["record-\(index)"] = NSError(domain: SyncTrouble.cloudKitDomain, code: item)
            }
            info["CKPartialErrors"] = partial
        }
        return NSError(domain: SyncTrouble.cloudKitDomain, code: code, userInfo: info)
    }

    func testNoConnectionIsOffline() {
        XCTAssertEqual(SyncTrouble.of(cloudKit(3)), .offline, "networkUnavailable")
        XCTAssertEqual(SyncTrouble.of(cloudKit(4)), .offline, "networkFailure")
        for code in [-1009, -1005, -1001, -1003, -1004, -1006, -1018, -1020] {
            XCTAssertEqual(SyncTrouble.of(NSError(domain: "NSURLErrorDomain", code: code)), .offline, "URL error \(code)")
        }
        XCTAssertEqual(SyncTrouble.of(NSError(domain: "NSURLErrorDomain", code: -1100)), .other, "a file URL not found is no connection problem")
    }

    func testABusyICloudIsBusy() {
        XCTAssertEqual(SyncTrouble.of(cloudKit(6)), .busy, "serviceUnavailable")
        XCTAssertEqual(SyncTrouble.of(cloudKit(7)), .busy, "requestRateLimited")
        XCTAssertEqual(SyncTrouble.of(cloudKit(23)), .busy, "zoneBusy")
    }

    func testAnAccountProblemIsSignedOut() {
        XCTAssertEqual(SyncTrouble.of(cloudKit(9)), .signedOut, "notAuthenticated")
        XCTAssertEqual(SyncTrouble.of(cloudKit(36)), .signedOut, "accountTemporarilyUnavailable")
    }

    func testWhatTheAppHandlesByItselfIsNoTrouble() {
        XCTAssertNil(SyncTrouble.of(cloudKit(20)), "operationCancelled")
        XCTAssertNil(SyncTrouble.of(cloudKit(21)), "changeTokenExpired: the engine fetches again")
        XCTAssertNil(SyncTrouble.of(cloudKit(25)), "quotaExceeded: the page says iCloud is full on its own")
        XCTAssertNil(SyncTrouble.of(cloudKit(26)), "zoneNotFound: the share ends, or the owner makes the zone again")
        XCTAssertNil(SyncTrouble.of(cloudKit(28)), "userDeletedZone")
        XCTAssertNil(SyncTrouble.of(CancellationError()))
    }

    func testAnythingElseIsOther() {
        for code in [1, 5, 8, 10, 12, 14, 15, 22, 27, 31, 34] {
            XCTAssertEqual(SyncTrouble.of(cloudKit(code)), .other, "CKError \(code)")
        }
        XCTAssertEqual(SyncTrouble.of(NSError(domain: "NSCocoaErrorDomain", code: 134030)), .other)
    }

    func testAPartialFailureSaysWhatItsItemsSay() {
        XCTAssertEqual(SyncTrouble.of(cloudKit(2, items: [4, 4])), .offline)
        XCTAssertEqual(SyncTrouble.of(cloudKit(2, items: [4, 7])), .busy, "the most serious of its items")
        XCTAssertEqual(SyncTrouble.of(cloudKit(2, items: [3, 12])), .other)
        XCTAssertNil(SyncTrouble.of(cloudKit(2, items: [20])), "items only cancelled")
        XCTAssertNil(SyncTrouble.of(cloudKit(2)), "no items")
    }

    func testOnlyWaitingProblemsClearThemselves() {
        let clearing: [SyncTrouble] = SyncTrouble.allCases.filter { (trouble: SyncTrouble) -> Bool in trouble.clearsItself }
        XCTAssertEqual(clearing, [.offline, .busy])
        XCTAssertEqual(SyncTrouble.allCases.sorted(), [.offline, .busy, .signedOut, .notSavedHere, .other])
    }

    // MARK: When it goes away

    /// A pass in which iCloud answered (the zone fetched, a change saved).
    private func answeredPass(_ pass: SyncTroubleState.Pass, _ state: inout SyncTroubleState) {
        state.began(pass)
        state.iCloudAnswered(pass)
        state.ended(pass)
    }

    func testNothingShowsWhileSyncingWorks() {
        var state = SyncTroubleState()
        answeredPass(.fetch, &state)
        answeredPass(.send, &state)
        state.savedHere(applied: true)
        XCTAssertNil(state.shown)
    }

    func testBeingOfflineShowsUntilICloudAnswersAPass() {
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

        // A fetch that asked the server nothing (no push came) ends with
        // nothing failing, and says nothing about the connection.
        state.began(.fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .offline, "a pass iCloud did not answer clears nothing")

        // Online again: the next fetch, which nobody asked for, brings the zone.
        answeredPass(.fetch, &state)
        XCTAssertNil(state.shown, "iCloud answered, so the problem is over")
    }

    func testABusyICloudOrASignedOutMacClearsWithAnyPassICloudAnswers() {
        for trouble in [SyncTrouble.busy, .signedOut] {
            var state = SyncTroubleState()
            state.began(.fetch)
            state.failed(trouble, during: .fetch)
            state.ended(.fetch)
            XCTAssertEqual(state.shown, trouble)
            answeredPass(.send, &state)
            XCTAssertNil(state.shown, "\(trouble): a send iCloud took says it knows this account again")
        }
    }

    func testSigningInEndsSignedOutAtOnce() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.signedOut, during: .send)
        state.signedIn()
        XCTAssertNil(state.shown)

        state.failed(.other, during: .send)
        state.signedIn()
        XCTAssertEqual(state.shown, .other, "signing in says nothing about a refused change")
    }

    func testARefusedChangeClearsOnlyWithASendICloudTakes() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.other, during: .send)
        state.ended(.send)
        answeredPass(.fetch, &state)
        XCTAssertEqual(state.shown, .other, "a fetch says nothing about what iCloud takes")
        state.began(.send)
        state.ended(.send)
        XCTAssertEqual(state.shown, .other, "a send with nothing taken says nothing either")
        answeredPass(.send, &state)
        XCTAssertNil(state.shown)
    }

    func testAFailureInTheSamePassStopsTheClear() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.offline, during: .send)
        state.ended(.send)
        // Some changes saved, others still could not go.
        state.began(.send)
        state.iCloudAnswered(.send)
        state.failed(.busy, during: .send)
        state.ended(.send)
        XCTAssertEqual(state.shown, .busy)
    }

    func testAFailureDuringTheOtherKindOfPassDoesNotStopAClear() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.failed(.offline, during: .fetch)
        state.ended(.fetch)
        // Back online: a send goes through while a fetch began earlier
        // still fails.
        state.began(.fetch)
        answeredPass(.send, &state)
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
        answeredPass(.fetch, &state)
        XCTAssertNil(state.shown, "the refused change was replaced by being offline, which a fetch clears")
    }

    func testAnAnswerIsNotCarriedIntoTheNextPass() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.iCloudAnswered(.fetch)
        state.failed(.offline, during: .fetch)
        state.ended(.fetch)
        // The next fetch asks the server nothing.
        state.began(.fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .offline, "the earlier pass's answer does not count for this one")
    }

    func testWhatCouldNotBeSavedHereStaysUntilASaveHereGoesThrough() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.iCloudAnswered(.fetch)
        state.notSavedHere(applying: false)
        state.ended(.fetch)
        answeredPass(.send, &state)
        XCTAssertEqual(state.shown, .notSavedHere, "passes iCloud answers say nothing about this Mac's library")
        state.savedHere(applied: false)
        XCTAssertNil(state.shown)
    }

    func testWhatCameInAndWasNotPutInStaysUntilALaterBatchIsPutIn() {
        var state = SyncTroubleState()
        // The batch's save went through, but one of its records could not
        // be put into the library.
        state.savedHere(applied: false)
        state.notSavedHere(applying: true)
        XCTAssertEqual(state.shown, .notSavedHere)
        state.savedHere(applied: false)
        XCTAssertEqual(state.shown, .notSavedHere, "a save after a send says nothing about what came in")
        state.notSavedHere(applying: false)
        state.savedHere(applied: false)
        XCTAssertEqual(state.shown, .notSavedHere, "a failed save on top keeps what came in")
        state.savedHere(applied: true)
        XCTAssertNil(state.shown, "a later batch that came in was put in and saved")
    }

    func testASaveHereClearsNothingElse() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.signedOut, during: .send)
        state.savedHere(applied: true)
        XCTAssertEqual(state.shown, .signedOut)
    }

    func testANewerProblemEndsWaitingForABatchToBePutIn() {
        var state = SyncTroubleState()
        state.notSavedHere(applying: true)
        state.began(.send)
        state.failed(.offline, during: .send)
        state.ended(.send)
        answeredPass(.send, &state)
        XCTAssertNil(state.shown)
        state.notSavedHere(applying: false)
        state.savedHere(applied: false)
        XCTAssertNil(state.shown, "the earlier batch no longer holds this one up")
    }

    func testResetForgetsEverything() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.iCloudAnswered(.fetch)
        state.failed(.other, during: .fetch)
        state.notSavedHere(applying: true)
        state.reset()
        XCTAssertNil(state.shown)
        state.ended(.fetch)
        XCTAssertNil(state.shown)
        XCTAssertEqual(state, SyncTroubleState())
    }
}
