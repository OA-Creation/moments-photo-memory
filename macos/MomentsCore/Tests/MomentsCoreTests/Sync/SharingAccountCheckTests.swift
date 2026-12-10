// high-risk: sharing: tests for iCloud account check decisions, error mapping, and queueing
import Foundation
import Testing
@testable import MomentsCore

struct SharingAccountCheckTests {

    // MARK: Decision table

    @Test func signedInSameAccountWithRoleAndRunningEngineKeepsRunning() {
        let decision = SharingAccountCheck.decide(
            answer: .signedIn("acct-1"),
            accountInUse: "acct-1",
            hasRole: true,
            engineRunning: true
        )
        #expect(decision == .keepRunning)
    }

    @Test func signedInSameAccountWithRoleAndNoEngineReconnects() {
        let decision = SharingAccountCheck.decide(
            answer: .signedIn("acct-1"),
            accountInUse: "acct-1",
            hasRole: true,
            engineRunning: false
        )
        #expect(decision == .reconnect(accountID: "acct-1"))
    }

    @Test func signedInSameAccountWithoutRoleStaysNotShared() {
        let decision = SharingAccountCheck.decide(
            answer: .signedIn("acct-1"),
            accountInUse: "acct-1",
            hasRole: false,
            engineRunning: false
        )
        #expect(decision == .keepNotShared)
    }

    @Test func signedInWithNoAccountInUseLoadsAccount() {
        let decision = SharingAccountCheck.decide(
            answer: .signedIn("acct-1"),
            accountInUse: nil,
            hasRole: false,
            engineRunning: false
        )
        #expect(decision == .switchAccount(accountID: "acct-1"))
    }

    @Test func signedInWithDifferentAccountSwitchesAccount() {
        let decision = SharingAccountCheck.decide(
            answer: .signedIn("acct-2"),
            accountInUse: "acct-1",
            hasRole: true,
            engineRunning: true
        )
        #expect(decision == .switchAccount(accountID: "acct-2"))
    }

    @Test func signedOutDropsAccountAndSignsOutWithoutProblem() {
        for account in [nil, "acct-1"] {
            let decision = SharingAccountCheck.decide(
                answer: .signedOut,
                accountInUse: account,
                hasRole: account != nil,
                engineRunning: account != nil
            )
            #expect(decision == .signOut(problem: nil))
        }
    }

    @Test func needsSignInAgainMatchesSignedOut() {
        let decision = SharingAccountCheck.decide(
            answer: .needsSignInAgain,
            accountInUse: "acct-1",
            hasRole: true,
            engineRunning: true
        )
        #expect(decision == .signOut(problem: nil))
    }

    @Test func restrictedSignsOutWithRestrictedProblem() {
        let decision = SharingAccountCheck.decide(
            answer: .restricted,
            accountInUse: "acct-1",
            hasRole: true,
            engineRunning: false
        )
        #expect(decision == .signOut(problem: .restricted))
    }

    @Test func couldNotTellWithAccountInUseKeepsCurrentAndNotesError() {
        for problem in [SharingAccountProblem.offline, .busy, .other] {
            let decision = SharingAccountCheck.decide(
                answer: .couldNotTell(problem),
                accountInUse: "acct-1",
                hasRole: true,
                engineRunning: true
            )
            #expect(decision == .keepCurrentAndNoteError)
        }
    }

    @Test func couldNotTellWithoutAccountInUseShowsProblem() {
        for problem in [SharingAccountProblem.offline, .busy, .other] {
            let decision = SharingAccountCheck.decide(
                answer: .couldNotTell(problem),
                accountInUse: nil,
                hasRole: false,
                engineRunning: false
            )
            #expect(decision == .showProblem(problem))
        }
    }

    // MARK: shouldFetchUserRecordID

    @Test func statusFirstSkipsUserRecordIDWhenAccountSettledAndEngineRunning() {
        #expect(!SharingAccountCheck.shouldFetchUserRecordID(
            depth: .statusFirst, accountInUse: "acct-1", hasRole: true, engineRunning: true
        ))
        #expect(!SharingAccountCheck.shouldFetchUserRecordID(
            depth: .statusFirst, accountInUse: "acct-1", hasRole: false, engineRunning: false
        ))
    }

    @Test func statusFirstFetchesUserRecordIDWhenNoAccountOrEngineStopped() {
        #expect(SharingAccountCheck.shouldFetchUserRecordID(
            depth: .statusFirst, accountInUse: nil, hasRole: false, engineRunning: false
        ))
        #expect(SharingAccountCheck.shouldFetchUserRecordID(
            depth: .statusFirst, accountInUse: "acct-1", hasRole: true, engineRunning: false
        ))
    }

    @Test func fetchUserIDAlwaysFetchesUserRecordID() {
        #expect(SharingAccountCheck.shouldFetchUserRecordID(
            depth: .fetchUserID, accountInUse: "acct-1", hasRole: true, engineRunning: true
        ))
    }

    // MARK: Error mapping via SyncTrouble.of

    @Test func errorMappingClassifiesOfflineBusySignedOutAndOther() {
        let offlineCK = NSError(domain: SyncTrouble.cloudKitDomain, code: 3)
        let networkFailureCK = NSError(domain: SyncTrouble.cloudKitDomain, code: 4)
        let offlineURL = NSError(domain: "NSURLErrorDomain", code: -1009)
        #expect(SharingAccountAnswer.from(error: offlineCK) == .couldNotTell(.offline))
        #expect(SharingAccountAnswer.from(error: networkFailureCK) == .couldNotTell(.offline))
        #expect(SharingAccountAnswer.from(error: offlineURL) == .couldNotTell(.offline))

        for code in [6, 7, 23, 34] {
            let busy = NSError(domain: SyncTrouble.cloudKitDomain, code: code)
            #expect(SharingAccountAnswer.from(error: busy) == .couldNotTell(.busy))
        }

        for code in [9, 36] {
            let auth = NSError(domain: SyncTrouble.cloudKitDomain, code: code)
            #expect(SharingAccountAnswer.from(error: auth) == .needsSignInAgain)
        }

        // Other CloudKit error, nil-mapped error (unknownItem = 11), and CancellationError -> .other.
        #expect(SharingAccountAnswer.from(error: NSError(domain: SyncTrouble.cloudKitDomain, code: 1)) == .couldNotTell(.other))
        #expect(SharingAccountAnswer.from(error: NSError(domain: SyncTrouble.cloudKitDomain, code: 11)) == .couldNotTell(.other))
        #expect(SharingAccountAnswer.from(error: CancellationError()) == .couldNotTell(.other))
        #expect(SharingAccountAnswer.from(error: NSError(domain: "OtherDomain", code: 42)) == .couldNotTell(.other))
    }

    // MARK: Queue rules

    @Test func queueRunsOneAtATimeAndCoalescesMultipleRequestsIntoOneFollowUp() {
        var queue = SharingAccountCheckQueue()
        #expect(queue.request(.statusFirst) == .statusFirst)
        #expect(queue.isRunning)

        // Repeated calls while running do not start a second check and coalesce into one follow-up.
        #expect(queue.request(.statusFirst) == nil)
        #expect(queue.request(.statusFirst) == nil)
        #expect(queue.pending == .statusFirst)

        // Finishing starts exactly one follow-up.
        #expect(queue.finish() == .statusFirst)
        #expect(queue.isRunning)
        #expect(queue.pending == nil)

        // Finishing the follow-up leaves the queue idle.
        #expect(queue.finish() == nil)
        #expect(!queue.isRunning)
    }

    @Test func queueUpgradesPendingStatusFirstToFetchUserID() {
        var queue = SharingAccountCheckQueue()
        #expect(queue.request(.statusFirst) == .statusFirst)
        #expect(queue.request(.statusFirst) == nil)
        #expect(queue.request(.fetchUserID) == nil)
        #expect(queue.request(.statusFirst) == nil)
        #expect(queue.pending == .fetchUserID)
        #expect(queue.finish() == .fetchUserID)
        #expect(queue.finish() == nil)
    }

    @Test func queueHoldsRequestsWhilePausedAndRunsOnceWhenResumed() {
        var queue = SharingAccountCheckQueue()
        queue.pause()
        #expect(queue.isPaused)
        #expect(queue.request(.statusFirst) == nil)
        #expect(queue.request(.fetchUserID) == nil)
        #expect(!queue.isRunning)

        // Nested pause stays paused until every pause ends.
        queue.pause()
        #expect(queue.resume() == nil)
        #expect(queue.isPaused)

        #expect(queue.resume() == .fetchUserID)
        #expect(!queue.isPaused)
        #expect(queue.isRunning)
        #expect(queue.finish() == nil)
    }

    @Test func queueDefersInFlightCheckThatNoticedAPause() {
        var queue = SharingAccountCheckQueue()
        #expect(queue.request(.statusFirst) == .statusFirst)
        queue.pause()
        // In-flight check sees the pause after an await and defers itself.
        #expect(queue.finish(deferredBecausePaused: .statusFirst) == nil)
        #expect(!queue.isRunning)
        #expect(queue.pending == .statusFirst)

        // When the pause ends, the deferred check starts.
        #expect(queue.resume() == .statusFirst)
        #expect(queue.finish() == nil)
    }
}
