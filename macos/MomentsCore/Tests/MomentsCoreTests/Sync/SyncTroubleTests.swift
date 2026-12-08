import Foundation
import XCTest
@testable import MomentsCore

/// Which sync problem the person is told about, and when it goes away
/// (review item 11): CloudKit's errors in the app's own words; a problem
/// that only says iCloud could not be reached goes away with the next pass
/// iCloud answers, by itself or asked for; the most serious one shows; and
/// the app tries a pass by itself while one a pass can end shows.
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
        XCTAssertEqual(SyncTrouble.of(cloudKit(15)), .busy, "serverResponseLost: ask again")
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
        XCTAssertNil(SyncTrouble.of(cloudKit(11)), "unknownItem: the record is gone, which the sync layer takes")
        XCTAssertNil(SyncTrouble.of(cloudKit(14)), "serverRecordChanged: the sync layer takes the server's copy")
        XCTAssertNil(SyncTrouble.of(cloudKit(22)), "batchRequestFailed: the item that failed the batch says what")
        XCTAssertNil(SyncTrouble.of(CancellationError()))
    }

    func testAnythingElseIsOther() {
        for code in [1, 5, 8, 10, 12, 27, 31, 34] {
            XCTAssertEqual(SyncTrouble.of(cloudKit(code)), .other, "CKError \(code)")
        }
        XCTAssertEqual(SyncTrouble.of(NSError(domain: "NSCocoaErrorDomain", code: 134030)), .other)
    }

    func testAPartialFailureSaysWhatItsItemsSay() {
        XCTAssertEqual(SyncTrouble.of(cloudKit(2, items: [4, 4])), .offline)
        XCTAssertEqual(SyncTrouble.of(cloudKit(2, items: [4, 7])), .busy, "the most serious of its items")
        XCTAssertEqual(SyncTrouble.of(cloudKit(2, items: [3, 12])), .other)
        XCTAssertEqual(SyncTrouble.of(cloudKit(2, items: [12, 9])), .signedOut, "signed out stops everything")
        XCTAssertEqual(SyncTrouble.of(cloudKit(2, items: [23, 22, 22])), .busy, "items that failed only with their batch say nothing")
        XCTAssertNil(SyncTrouble.of(cloudKit(2, items: [14, 11])), "what the sync layer takes by itself")
        XCTAssertNil(SyncTrouble.of(cloudKit(2, items: [20])), "items only cancelled")
        XCTAssertNil(SyncTrouble.of(cloudKit(2)), "no items")
    }

    func testOnlyWaitingProblemsClearThemselves() {
        let clearing: [SyncTrouble] = SyncTrouble.allCases.filter { (trouble: SyncTrouble) -> Bool in trouble.clearsItself }
        XCTAssertEqual(clearing, [.offline, .busy])
        XCTAssertEqual(SyncTrouble.allCases.sorted(), [.offline, .busy, .other, .notSavedHere, .signedOut])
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

    func testASignedOutMacClearsWithAnyPassICloudAnswers() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.failed(.signedOut, during: .fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .signedOut)
        answeredPass(.send, &state)
        XCTAssertNil(state.shown, "a send iCloud took says it knows this account again")
    }

    func testABusyICloudEndsOnlyWithAPassOfTheKindItHeldBack() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.busy, during: .send)
        state.ended(.send)
        answeredPass(.fetch, &state)
        XCTAssertEqual(state.shown, .busy, "a fetch iCloud answers says nothing about the sends it holds back")
        answeredPass(.send, &state)
        XCTAssertNil(state.shown)

        state.began(.fetch)
        state.failed(.busy, during: .fetch)
        state.ended(.fetch)
        answeredPass(.send, &state)
        XCTAssertEqual(state.shown, .busy, "nor a send about a fetch it held back")
        answeredPass(.fetch, &state)
        XCTAssertNil(state.shown)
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

    func testTheMostSeriousProblemShows() {
        var state = SyncTroubleState()
        state.began(.send)
        XCTAssertTrue(state.failed(.other, during: .send))
        XCTAssertFalse(state.failed(.offline, during: .send), "being offline is less than a change iCloud refused")
        state.ended(.send)
        XCTAssertEqual(state.shown, .other)
        answeredPass(.fetch, &state)
        XCTAssertEqual(state.shown, .other, "the refused change still waits for a send iCloud takes")
        state.began(.fetch)
        XCTAssertTrue(state.failed(.signedOut, during: .fetch), "signed out stops everything")
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .signedOut)
    }

    func testOfTwoAlikeTheNewerShows() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.busy, during: .send)
        state.ended(.send)
        state.began(.fetch)
        XCTAssertTrue(state.failed(.busy, during: .fetch))
        state.ended(.fetch)
        answeredPass(.fetch, &state)
        XCTAssertNil(state.shown, "the fetch iCloud held back went through; the next send says again if it is still busy")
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

    func testAProblemThatPassesNeverHidesWhatCouldNotBeSavedHere() {
        var state = SyncTroubleState()
        state.notSavedHere(applying: true)
        state.began(.send)
        state.failed(.offline, during: .send)
        state.ended(.send)
        XCTAssertEqual(state.shown, .notSavedHere, "what came in and was not put in is more than being offline")
        state.began(.fetch)
        state.failed(.signedOut, during: .fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .signedOut, "being signed out stops everything")
        answeredPass(.fetch, &state)
        XCTAssertEqual(state.shown, .notSavedHere, "once iCloud answers again, what was not put in shows again")
        state.savedHere(applied: true)
        XCTAssertNil(state.shown)
    }

    func testSigningOutShowsUntilSigningInAndWaitsForThePerson() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.other, during: .send)
        state.ended(.send)
        // The account changed: syncing stops and forgets, then says why.
        state.reset()
        state.signedOut()
        XCTAssertEqual(state.shown, .signedOut)
        XCTAssertFalse(state.wantsRetry, "no pass can end it")
        XCTAssertNil(state.nextRetry())
        state.began(.fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .signedOut)
        state.signedIn()
        XCTAssertNil(state.shown)
    }

    func testTheAppTriesAPassByItselfWhileAProblemAPassCanEndShows() {
        var state = SyncTroubleState()
        XCTAssertNil(state.nextRetry(), "nothing to try while syncing works")
        state.began(.fetch)
        state.failed(.busy, during: .fetch)
        state.ended(.fetch)
        XCTAssertTrue(state.wantsRetry)
        var waits: [TimeInterval] = []
        for _ in 0..<6 {
            if let wait = state.nextRetry() { waits.append(wait) }
        }
        XCTAssertEqual(waits, [30, 60, 120, 300, 300, 300], "longer each time, then every 5 minutes")
        answeredPass(.fetch, &state)
        XCTAssertNil(state.nextRetry(), "over")

        state.began(.send)
        state.failed(.offline, during: .send)
        state.ended(.send)
        XCTAssertEqual(state.nextRetry(), 30, "a new problem starts from the shortest wait")
        state.failed(.other, during: .send)
        XCTAssertEqual(state.nextRetry(), 60, "one that took another's place keeps counting")

        var local = SyncTroubleState()
        local.notSavedHere(applying: true)
        XCTAssertEqual(local.shown, .notSavedHere)
        XCTAssertNil(local.nextRetry(), "a save here is tried again with the next change, not by a pass")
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
