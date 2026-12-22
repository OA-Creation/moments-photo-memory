import Foundation
import XCTest
@testable import MomentsCore

/// Which sync problem the person is told about, and when it goes away
/// (review item 11): CloudKit's errors in the app's own words; a problem
/// that only says iCloud could not be reached goes away with the next pass
/// iCloud answers, by itself or asked for; what fetches and what sends
/// reported each wait for a pass of their own kind; the most serious one
/// shows, with its error's codes for diagnostics; and the app tries a pass
/// by itself while one such a pass can end shows.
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
        XCTAssertEqual(SyncTrouble.of(cloudKit(34)), .busy, "serverResponseLost: ask again")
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
        for code in [1, 5, 8, 10, 12, 15, 27, 31] {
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

    func testALaterSuccessfulSendInTheSamePassClearsBusyAndOffline() {
        var state = SyncTroubleState()
        // Previous pass left iCloud busy (CKError 6).
        state.began(.send)
        state.failed(.busy, during: .send, code: "CKErrorDomain/6")
        state.ended(.send)
        XCTAssertEqual(state.shown, .busy)

        // Next pass: automatic send times out (CKError 4), then a coalesced
        // retry send in the same willSendChanges...didSendChanges cycle
        // succeeds and drains pending changes to 0.
        state.began(.send)
        state.failed(.offline, during: .send, code: "CKErrorDomain/4")
        state.iCloudAnswered(.send)
        state.ended(.send)
        XCTAssertNil(state.shown, "a later successful send in the same pass clears earlier busy/offline trouble")
        XCTAssertNil(state.shownCode)
        XCTAssertFalse(state.wantsRetry)

        // Same when the earlier failure in the pass was .busy itself.
        state.began(.send)
        state.failed(.busy, during: .send, code: "CKErrorDomain/6")
        state.iCloudAnswered(.send)
        state.ended(.send)
        XCTAssertNil(state.shown)
        XCTAssertFalse(state.wantsRetry)
    }

    func testOverlappingSendPassesWhereFirstFailsAndSecondSucceedsClearTrouble() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.busy, during: .send, code: "CKErrorDomain/6")
        state.ended(.send)

        // Two sends overlap: automatic starts, manual starts, automatic fails
        // and ends without an answer, then manual succeeds and ends.
        state.began(.send)
        state.began(.send)
        state.failed(.offline, during: .send, code: "CKErrorDomain/4")
        state.ended(.send)
        state.iCloudAnswered(.send)
        state.ended(.send)
        XCTAssertNil(state.shown, "the failing first pass must not block the succeeding second pass from clearing trouble")
        XCTAssertNil(state.shownCode)
        XCTAssertFalse(state.wantsRetry)
    }

    func testALaterSuccessfulFetchInTheSamePassClearsBusyAndOffline() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.failed(.busy, during: .fetch, code: "CKErrorDomain/6")
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .busy)

        state.began(.fetch)
        state.failed(.offline, during: .fetch, code: "CKErrorDomain/4")
        state.iCloudAnswered(.fetch)
        state.ended(.fetch)
        XCTAssertNil(state.shown, "a later successful fetch in the same pass clears earlier fetch busy/offline trouble")
        XCTAssertNil(state.shownCode)
        XCTAssertFalse(state.wantsRetry)
    }

    func testAPermanentRefusalInTheSamePassStaysEvenIfALaterBatchAnswers() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.busy, during: .send, code: "CKErrorDomain/6")
        state.ended(.send)

        // Batch 1 has a permanent refusal (.other, dropped from queue), then
        // batch 2 succeeds in the same pass: busy clears, but the refusal from
        // this very pass stays visible until a later clean send pass succeeds.
        state.began(.send)
        state.failed(.other, during: .send, code: "CKErrorDomain/12")
        state.iCloudAnswered(.send)
        state.ended(.send)
        XCTAssertEqual(state.shown, .other)
        XCTAssertEqual(state.shownCode, "CKErrorDomain/12")
        XCTAssertFalse(state.wantsRetry, "busy cleared, only the refused change remains")

        answeredPass(.send, &state)
        XCTAssertNil(state.shown, "a later clean send pass clears the earlier refusal")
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
        state.failed(.other, during: .send, code: "CKErrorDomain/12")
        state.failed(.offline, during: .send, code: "CKErrorDomain/4")
        state.ended(.send)
        XCTAssertEqual(state.shown, .other, "being offline is less than a change iCloud refused")
        XCTAssertEqual(state.shownCode, "CKErrorDomain/12")
        answeredPass(.fetch, &state)
        XCTAssertEqual(state.shown, .other, "the refused change still waits for a send iCloud takes")
        state.began(.fetch)
        state.failed(.signedOut, during: .fetch, code: "CKErrorDomain/9")
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .signedOut, "signed out stops everything")
        XCTAssertEqual(state.shownCode, "CKErrorDomain/9")
    }

    func testOfTwoAlikeTheNewerShows() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.busy, during: .send, code: "CKErrorDomain/7")
        state.ended(.send)
        state.began(.fetch)
        state.failed(.busy, during: .fetch, code: "CKErrorDomain/6")
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .busy)
        XCTAssertEqual(state.shownCode, "CKErrorDomain/6", "the newer")
        answeredPass(.fetch, &state)
        XCTAssertEqual(state.shown, .busy, "the fetch iCloud held back went through; the sends it holds back did not")
        XCTAssertEqual(state.shownCode, "CKErrorDomain/7")
        answeredPass(.send, &state)
        XCTAssertNil(state.shown)
        XCTAssertNil(state.shownCode)
    }

    func testWhatASendReportedIsNotLostToAFetch() {
        // A change iCloud refused is dropped from the queue: the line is
        // the only sign of it, and a fetch that failed after it must not
        // take it along when the fetch goes through.
        for fetchTrouble in [SyncTrouble.other, .signedOut, .busy] {
            var state = SyncTroubleState()
            state.began(.send)
            state.failed(.other, during: .send, code: "CKErrorDomain/10")
            state.ended(.send)
            state.began(.fetch)
            state.failed(fetchTrouble, during: .fetch, code: "fetch")
            state.ended(.fetch)
            answeredPass(.fetch, &state)
            XCTAssertEqual(state.shown, .other, "after a fetch that said \(fetchTrouble)")
            XCTAssertEqual(state.shownCode, "CKErrorDomain/10")
            answeredPass(.send, &state)
            XCTAssertNil(state.shown)
        }
    }

    func testTheCodesAreThoseOfWhatShows() {
        var state = SyncTroubleState()
        state.began(.fetch)
        state.failed(.busy, during: .fetch, code: "CKErrorDomain/6")
        state.ended(.fetch)
        state.notSavedHere(applying: false, code: "NSCocoaErrorDomain/640")
        XCTAssertEqual(state.shownCode, "NSCocoaErrorDomain/640")
        state.savedHere(applied: false)
        XCTAssertEqual(state.shownCode, "CKErrorDomain/6")
        // Signing out stops and forgets syncing, then says so: no error
        // told it, and no older code goes with it.
        state.reset()
        state.signedOut()
        XCTAssertEqual(state.shown, .signedOut)
        XCTAssertNil(state.shownCode)
        state.reset()
        XCTAssertNil(state.shownCode)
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

    func testChangesHeldBackByTheDiskShowAndAreTriedAgainUntilTheyCanGo() {
        var state = SyncTroubleState()
        XCTAssertFalse(state.sendRecord(blocked: false))
        XCTAssertTrue(state.sendRecord(blocked: true, code: "NSCocoaErrorDomain/640"))
        XCTAssertFalse(state.sendRecord(blocked: true, code: "NSCocoaErrorDomain/640"), "the same problem is news once")
        XCTAssertEqual(state.shown, .notSavedHere)
        XCTAssertEqual(state.shownCode, "NSCocoaErrorDomain/640")
        XCTAssertEqual(state.nextRetry(), 30)
        // Other files saved, and a pass with nothing sent, say nothing about it.
        state.savedHere(applied: true)
        answeredPass(.fetch, &state)
        answeredPass(.send, &state)
        XCTAssertEqual(state.shown, .notSavedHere)
        XCTAssertEqual(state.nextRetry(), 60, "tried less and less often")
        state.signedOut()
        XCTAssertFalse(state.wantsRetry)
        state.signedIn()
        XCTAssertTrue(state.sendRecord(blocked: false))
        XCTAssertNil(state.shown)
        XCTAssertFalse(state.wantsRetry)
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
        state.began(.fetch)
        state.failed(.busy, during: .fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.nextRetry(), 60, "one more on top keeps counting")

        var local = SyncTroubleState()
        local.notSavedHere(applying: true)
        XCTAssertEqual(local.shown, .notSavedHere)
        XCTAssertNil(local.nextRetry(), "a save here is tried again with the next change, not by a pass")
    }

    func testCloudKitsWordsGoWithWhatShows() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.other, during: .send, code: "CKErrorDomain/12", message: "Invalid arguments")
        state.ended(.send)
        state.began(.fetch)
        state.failed(.busy, during: .fetch, code: "CKErrorDomain/6", message: "Service unavailable")
        state.ended(.fetch)
        XCTAssertEqual(state.shownMessage, "Invalid arguments", "the words of what shows")
        answeredPass(.send, &state)
        XCTAssertEqual(state.shownMessage, "Service unavailable")
        state.notSavedHere(applying: true, code: "NSCocoaErrorDomain/1570")
        XCTAssertNil(state.shownMessage, "the library's own errors give their codes only")
        state.reset()
        state.signedOut()
        XCTAssertNil(state.shownMessage)
    }

    func testARefusedChangeAloneIsNotTriedAgain() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.other, during: .send)
        state.ended(.send)
        XCTAssertEqual(state.shown, .other)
        XCTAssertFalse(state.wantsRetry, "only a later send ends it, and a pass with nothing to send sends nothing")
        XCTAssertNil(state.nextRetry())
        state.began(.fetch)
        state.failed(.busy, during: .fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.nextRetry(), 30, "a fetch iCloud held back is tried again")
        answeredPass(.fetch, &state)
        XCTAssertEqual(state.shown, .other)
        XCTAssertFalse(state.wantsRetry)

        // A busy iCloud or no connection while sending is tried again: the
        // app hands back what was held and asks for a send. Also under a
        // refused change, which shows over it.
        var sending = SyncTroubleState()
        sending.began(.send)
        sending.failed(.other, during: .send)
        sending.ended(.send)
        sending.began(.send)
        sending.failed(.busy, during: .send)
        sending.ended(.send)
        XCTAssertEqual(sending.shown, .other)
        XCTAssertTrue(sending.wantsRetry, "the busy iCloud under it")
        answeredPass(.send, &sending)
        XCTAssertNil(sending.shown, "a send iCloud took ends both")
        XCTAssertFalse(sending.wantsRetry)
    }

    func testBeingSignedOutAnywhereWaitsForThePerson() {
        var state = SyncTroubleState()
        state.began(.send)
        state.failed(.busy, during: .send)
        state.ended(.send)
        state.began(.fetch)
        state.failed(.signedOut, during: .fetch)
        state.ended(.fetch)
        XCTAssertEqual(state.shown, .signedOut)
        XCTAssertFalse(state.wantsRetry, "no pass goes through until the person signs in")
        state.signedIn()
        XCTAssertEqual(state.shown, .busy, "what the sends said is still so")
        XCTAssertEqual(state.nextRetry(), 30)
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
