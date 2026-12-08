// high-risk: sharing: which sync problem the person is told about, and when it goes away
import Foundation

/// A sync problem as the person is told it: in plain words of the app's
/// own, never CloudKit's. An error's domain and code go into diagnostics,
/// never its message, which can hold record or account identifiers.
///
/// Ordered from the least to the most serious: of several at once (the
/// items of one partial failure), the most serious is told.
public enum SyncTrouble: String, Equatable, Comparable, Sendable, CaseIterable {
    /// No connection. Changes wait on this device and go out once it is
    /// online; CloudKit tries again by itself.
    case offline
    /// iCloud is busy or asked to wait a moment. CloudKit tries again by
    /// itself.
    case busy
    /// This device is signed out of iCloud, or its account is not available
    /// for now. Syncing goes on once it is signed in again.
    case signedOut
    /// Something could not be saved on this device: what came in from the
    /// other person, or the library and the sync files after a pass.
    case notSavedHere
    /// Anything else, such as a change iCloud refused.
    case other

    /// Nothing to do but wait: nothing is wrong on this device or with
    /// what was written, and CloudKit tries again by itself. The page shows
    /// these with a clock and no "Send Diagnostics…".
    public var clearsItself: Bool {
        switch self {
        case .offline, .busy: true
        case .signedOut, .notSavedHere, .other: false
        }
    }

    public static func < (lhs: SyncTrouble, rhs: SyncTrouble) -> Bool {
        lhs.rank < rhs.rank
    }

    private var rank: Int {
        Self.allCases.firstIndex(of: self) ?? 0
    }
}

extension SyncTrouble {
    /// CloudKit's error domain. Its codes are stable numbers
    /// (`CKError.Code`), named beside each below: this package does not
    /// link CloudKit.
    public static let cloudKitDomain = "CKErrorDomain"

    /// What an error from a fetch or a send means to the person, or nil when
    /// it means nothing to them: a request cancelled, an iCloud full of data
    /// (the page says that on its own), or what the sync layer takes care of
    /// by itself (an expired change token, a zone deleted, which ends the
    /// share or makes the zone again).
    ///
    /// The codes CloudKit tries again by itself are the ones the app leaves
    /// to it (`CloudSyncEngine.handleFailure`): offline, busy, signed out.
    /// A partial failure says what its items say, the most serious of them.
    /// Errors from this device's own files and library are not for this:
    /// the sync layer tells those apart (``SyncTroubleState/notSavedHere(applying:)``).
    public static func of(_ error: any Error) -> SyncTrouble? {
        if error is CancellationError { return nil }
        let nsError = error as NSError
        switch nsError.domain {
        case cloudKitDomain:
            if nsError.code == 2 {
                // partialFailure
                let items = (nsError.userInfo["CKPartialErrors"] as? [AnyHashable: Any])?.values.compactMap { (item: Any) -> (any Error)? in item as? any Error } ?? []
                return items.compactMap { (item: any Error) -> SyncTrouble? in of(item) }.max()
            }
            return ofCloudKit(code: nsError.code)
        case "NSURLErrorDomain":
            return offlineURLCodes.contains(nsError.code) ? .offline : .other
        default:
            return .other
        }
    }

    private static func ofCloudKit(code: Int) -> SyncTrouble? {
        switch code {
        case 3, 4:
            // networkUnavailable, networkFailure
            return .offline
        case 6, 7, 23:
            // serviceUnavailable, requestRateLimited, zoneBusy
            return .busy
        case 9, 36:
            // notAuthenticated, accountTemporarilyUnavailable
            return .signedOut
        case 20, 21, 25, 26, 28:
            // operationCancelled, changeTokenExpired, quotaExceeded,
            // zoneNotFound, userDeletedZone
            return nil
        default:
            return .other
        }
    }

    /// No connection, as URL loading says it: not connected, the connection
    /// lost or timed out, no host or name lookup, roaming or data off.
    private static let offlineURLCodes: Set<Int> = [-1009, -1005, -1001, -1003, -1004, -1006, -1018, -1020]
}

/// Which ``SyncTrouble`` one database's sync shows, from what its fetches
/// and sends report.
///
/// A trouble shows from the failure that brought it until iCloud has
/// answered a later pass with nothing failing in it. One that only says
/// iCloud could not be reached, was busy or did not know the account is
/// over after any such fetch or send, whether it ran by itself or the
/// person asked; signing in again ends the last at once. Anything else
/// iCloud refused is over after such a pass of the same kind (a fetch, or a
/// send). A pass counts only when iCloud answered in it: the zone fetched,
/// or a change saved or deleted, since a fetch can end without asking the
/// server anything.
///
/// What could not be saved on this device is over once a save here goes
/// through; when something that came in could not be put into the library,
/// once a later batch that came in was put in and saved.
///
/// A newer trouble takes the place of an older one.
public struct SyncTroubleState: Equatable, Sendable {
    public enum Pass: Equatable, Hashable, Sendable {
        case fetch
        case send
    }

    /// What the page says; nil while syncing works.
    public private(set) var shown: SyncTrouble?
    /// The kind of pass ``shown`` came from; nil for what could not be
    /// saved here.
    private var shownFrom: Pass?
    /// The passes under way in which something failed.
    private var failing: Set<Pass> = []
    /// The passes under way in which iCloud answered.
    private var answered: Set<Pass> = []
    /// Something that came in could not be put into the library, and no
    /// batch that came in since was put in and saved.
    private var applyFailed = false

    public init() {}

    /// A fetch or a send begins.
    public mutating func began(_ pass: Pass) {
        failing.remove(pass)
        answered.remove(pass)
    }

    /// iCloud answered during a fetch or a send: the zone was fetched, or a
    /// change saved or deleted.
    public mutating func iCloudAnswered(_ pass: Pass) {
        answered.insert(pass)
    }

    /// Something failed during a fetch or a send.
    public mutating func failed(_ trouble: SyncTrouble, during pass: Pass) {
        failing.insert(pass)
        show(trouble, from: pass)
    }

    /// A fetch or a send ended. When iCloud answered in it and nothing
    /// failed since it began, it may say that the trouble shown is over.
    public mutating func ended(_ pass: Pass) {
        let wasAnswered = answered.remove(pass) != nil
        guard let shown, wasAnswered, !failing.contains(pass) else { return }
        switch shown {
        case .offline, .busy, .signedOut:
            clear()
        case .other:
            if shownFrom == pass { clear() }
        case .notSavedHere:
            break
        }
    }

    /// This device signed in to iCloud again.
    public mutating func signedIn() {
        if shown == .signedOut { clear() }
    }

    /// Something could not be saved on this device. `applying`: something
    /// that came in could not be put into the library.
    public mutating func notSavedHere(applying: Bool) {
        let kept = shown == .notSavedHere && applyFailed
        show(.notSavedHere, from: nil)
        applyFailed = kept || applying
    }

    /// A save on this device went through. `applied`: with it, a batch that
    /// came in was put into the library with nothing failing.
    public mutating func savedHere(applied: Bool) {
        if applied { applyFailed = false }
        if shown == .notSavedHere, !applyFailed { clear() }
    }

    /// Syncing stopped or started over (the share ended, the account
    /// changed): what an earlier pass said no longer holds.
    public mutating func reset() {
        self = SyncTroubleState()
    }

    private mutating func show(_ trouble: SyncTrouble, from pass: Pass?) {
        shown = trouble
        shownFrom = pass
        applyFailed = false
    }

    private mutating func clear() {
        shown = nil
        shownFrom = nil
        applyFailed = false
    }
}
