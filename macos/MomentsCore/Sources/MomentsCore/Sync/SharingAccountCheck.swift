// high-risk: sharing: decides how the app responds to an iCloud account check and queues checks one at a time
import Foundation

/// Why an iCloud account check could not confirm an account, or why iCloud
/// cannot be used on this Mac. Kept separate from `SharingController.Phase`
/// so iPhone switches over `Phase` do not change.
public enum SharingAccountProblem: String, Equatable, Sendable, CaseIterable {
    case offline
    case busy
    case other
    case restricted
}

/// What asking iCloud about the signed-in account answered.
public enum SharingAccountAnswer: Equatable, Sendable {
    /// CloudKit's user record name.
    case signedIn(String)
    /// `CKAccountStatus.noAccount`.
    case signedOut
    /// `CKAccountStatus.restricted`.
    case restricted
    /// `CKAccountStatus.temporarilyUnavailable`, or an error telling the
    /// person to sign in again (`CKError` 9 `notAuthenticated` or 36
    /// `accountTemporarilyUnavailable`).
    case needsSignInAgain
    /// `CKAccountStatus.couldNotDetermine` (`other`) or a failed lookup.
    case couldNotTell(SharingAccountProblem)

    /// Maps an error thrown while checking the iCloud account, using the same
    /// classification `SyncTrouble.of(_:)` uses for sync errors.
    public static func from(error: any Error) -> SharingAccountAnswer {
        switch SyncTrouble.of(error) {
        case .offline: .couldNotTell(.offline)
        case .busy: .couldNotTell(.busy)
        case .signedOut: .needsSignInAgain
        case .other, .notSavedHere, nil: .couldNotTell(.other)
        }
    }
}

/// Pure decision rules for checking the iCloud account in `SharingController`.
public enum SharingAccountCheck {
    public enum Decision: Equatable, Sendable {
        /// Same signed-in account, sharing with a live engine: change nothing
        /// (no restart, no second engine) and clear any earlier check problem.
        case keepRunning
        /// Same signed-in account with a sharing role, but no live engine
        /// (forgotten or stopped): re-read settings and build a new engine.
        case reconnect(accountID: String)
        /// Same signed-in account with no sharing role: stay not shared and
        /// clear any earlier check problem.
        case keepNotShared
        /// No account in use yet, or a different account signed in: drop the
        /// previous in-memory account state (without forgetting files on disk)
        /// and load this account from its folder.
        case switchAccount(accountID: String)
        /// Signed out, needs sign-in again, or restricted: drop the engine and
        /// in-memory account state (without forgetting files on disk), move to
        /// `.signedOut`, and set `accountProblem` (`.restricted` or `nil`).
        case signOut(problem: SharingAccountProblem?)
        /// Could not tell while an account is already in use: keep running as
        /// is (sync's own line reports sync trouble) and only keep the
        /// diagnostic error code.
        case keepCurrentAndNoteError
        /// Could not tell with no account in use (first check failed, or just
        /// signed out): stay in `.checking` without spinning and show why with
        /// "Check Again".
        case showProblem(SharingAccountProblem)
    }

    public static func decide(
        answer: SharingAccountAnswer,
        accountInUse: String?,
        hasRole: Bool,
        engineRunning: Bool
    ) -> Decision {
        switch answer {
        case .signedIn(let accountID):
            guard accountInUse == accountID else {
                return .switchAccount(accountID: accountID)
            }
            guard hasRole else {
                return .keepNotShared
            }
            return engineRunning ? .keepRunning : .reconnect(accountID: accountID)

        case .signedOut, .needsSignInAgain:
            return .signOut(problem: nil)

        case .restricted:
            return .signOut(problem: .restricted)

        case .couldNotTell(let problem):
            if accountInUse != nil {
                return .keepCurrentAndNoteError
            }
            return .showProblem(problem)
        }
    }

    /// Whether an `.available` status should go on to fetch `userRecordID()`.
    /// Opening Settings and coming back to the front ask `accountStatus()`
    /// first and skip `userRecordID()` when an account is already settled
    /// (not sharing, or sharing with a running engine); an account switch
    /// arrives through `CKAccountChanged` or the engine's account event.
    public static func shouldFetchUserRecordID(
        depth: SharingAccountCheckQueue.Depth,
        accountInUse: String?,
        hasRole: Bool,
        engineRunning: Bool
    ) -> Bool {
        switch depth {
        case .fetchUserID:
            return true
        case .statusFirst:
            guard accountInUse != nil else { return true }
            return hasRole && !engineRunning
        }
    }
}

/// Serializes account checks so at most one runs at a time, coalesces
/// repeated requests into one follow-up check (upgrading to `.fetchUserID` if
/// any caller needed it), and defers starting new checks while leaving,
/// stopping, cleaning up a ended share, or accepting an invitation.
public struct SharingAccountCheckQueue: Equatable, Sendable {
    public enum Depth: Equatable, Sendable {
        /// Ask `accountStatus()` first when an account is already in use.
        case statusFirst
        /// Always fetch `userRecordID()` when iCloud reports `.available`.
        case fetchUserID
    }

    public private(set) var isRunning = false
    public private(set) var pauseCount = 0
    public private(set) var pending: Depth?

    public init() {}

    public var isPaused: Bool { pauseCount > 0 }

    /// Ask for an account check. Returns the depth to start right away, or
    /// `nil` if a check is already running or checks are paused (remembering
    /// one follow-up check).
    public mutating func request(_ depth: Depth) -> Depth? {
        if isRunning || pauseCount > 0 {
            remember(depth)
            return nil
        }
        isRunning = true
        return depth
    }

    /// Marks the running check finished. When `deferredBecausePaused` is
    /// passed (the running check paused mid-flight and stopped before mutating
    /// state), that depth is kept as pending until all pauses end. Returns the
    /// next check to run immediately, if ready.
    public mutating func finish(deferredBecausePaused: Depth? = nil) -> Depth? {
        if let deferred = deferredBecausePaused {
            remember(deferred)
        }
        guard isRunning else { return nil }
        isRunning = false
        return nextIfReady()
    }

    /// Suspends starting new checks (nested calls are counted).
    public mutating func pause() {
        pauseCount += 1
    }

    /// Ends one suspension. When the last suspension ends and no check is in
    /// flight, returns any queued check to start now.
    public mutating func resume() -> Depth? {
        guard pauseCount > 0 else { return nil }
        pauseCount -= 1
        return nextIfReady()
    }

    private mutating func remember(_ depth: Depth) {
        switch (pending, depth) {
        case (.fetchUserID, _), (_, .fetchUserID):
            pending = .fetchUserID
        case (_, .statusFirst):
            pending = .statusFirst
        }
    }

    private mutating func nextIfReady() -> Depth? {
        guard !isRunning, pauseCount == 0, let next = pending else { return nil }
        pending = nil
        isRunning = true
        return next
    }
}
