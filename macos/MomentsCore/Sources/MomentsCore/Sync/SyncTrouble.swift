// high-risk: sharing: which sync problem the person is told about, and when it goes away
import Foundation

/// A sync problem as the person is told it: in plain words of the app's
/// own, never CloudKit's. An error's domain and code go into diagnostics,
/// never its message, which can hold record or account identifiers and
/// file paths.
///
/// Ordered by what the person most needs to know, least first: a problem
/// that passes by itself, then one the app has no words for, one with this
/// device's own files, and being signed out, which stops all syncing until
/// they sign in. Of several at once, the last in that order is told.
public enum SyncTrouble: String, Equatable, Comparable, Sendable, CaseIterable {
    /// No connection. Changes wait on this device and go out once it is
    /// online; CloudKit and the app try again by themselves.
    case offline
    /// iCloud is busy or asked to wait a moment. CloudKit and the app try
    /// again by themselves.
    case busy
    /// Anything else, such as a change iCloud refused.
    case other
    /// Something could not be saved on this device: what came in from the
    /// other person, or the library and the sync files after a pass.
    case notSavedHere
    /// This device is signed out of iCloud, or its account needs the person
    /// in System Settings for now (`accountTemporarilyUnavailable`, as after
    /// a password change elsewhere). Syncing goes on once it is signed in.
    case signedOut

    /// Nothing to do but wait: nothing is wrong on this device or with
    /// what was written, and the app tries again by itself. The page shows
    /// these with a clock and no "Send Diagnostics…".
    public var clearsItself: Bool {
        switch self {
        case .offline, .busy: true
        case .other, .notSavedHere, .signedOut: false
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
    /// share or makes the zone again, a record changed or gone on the
    /// server, an item that failed only with the rest of its batch).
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
        case 15:
            // serverResponseLost: the request went out and its answer did
            // not come back; asking again is all there is to do.
            return .busy
        case 11, 14, 20, 21, 22, 25, 26, 28:
            // unknownItem and serverRecordChanged (the sync layer takes the
            // record's absence or the server's copy), operationCancelled,
            // changeTokenExpired, batchRequestFailed (the item that failed
            // the batch says what), quotaExceeded, zoneNotFound,
            // userDeletedZone
            return nil
        default:
            return .other
        }
    }

    /// No connection, as URL loading says it: not connected, the connection
    /// lost or timed out, no host or name lookup, roaming or data off.
    private static let offlineURLCodes: Set<Int> = [-1009, -1005, -1001, -1003, -1004, -1006, -1018, -1020]
}

/// Which ``SyncTrouble`` one database's sync shows, from what its fetches,
/// sends and saves report.
///
/// What a pass reported shows from the failure until iCloud answers a later
/// pass with nothing failing in it. No connection, and being signed out,
/// end with any such fetch or send, whether it ran by itself or the person
/// asked; signing in again ends being signed out at once. A busy iCloud,
/// and anything else, end with such a pass of the kind that failed (a
/// fetch, or a send): a fetch iCloud answers says nothing about the sends
/// it still holds back. A pass counts only when iCloud answered in it: the
/// zone fetched, or a change saved or deleted, since a fetch can end
/// without asking the server anything.
///
/// What could not be saved on this device is kept apart, so that a problem
/// that passes never hides it: a save that failed, until a save here goes
/// through; something that came in and could not be put into the library,
/// until a later batch that came in is put in and saved.
///
/// The most serious shows (``SyncTrouble``'s order); of two alike that
/// passes reported, the newer.
public struct SyncTroubleState: Equatable, Sendable {
    public enum Pass: Equatable, Hashable, Sendable {
        case fetch
        case send
    }

    /// How long the app waits before each pass it tries by itself while a
    /// problem a pass can end shows (``nextRetry()``): the last one again
    /// for as long as the problem lasts.
    public static let retryWaits: [TimeInterval] = [30, 60, 120, 300]

    private struct Reported: Equatable, Sendable {
        let trouble: SyncTrouble
        /// The kind of pass it came from; nil when this device signed out.
        let pass: Pass?
    }

    /// What passes reported.
    private var reported: Reported?
    /// The passes under way in which something failed.
    private var failing: Set<Pass> = []
    /// The passes under way in which iCloud answered.
    private var answered: Set<Pass> = []
    /// The library or the sync files could not be saved, and no save here
    /// went through since.
    private var saveFailed = false
    /// Something that came in could not be put into the library, and no
    /// batch that came in since was put in and saved.
    private var applyFailed = false
    /// The passes the app tried by itself since what passes reported showed.
    private var retries = 0

    public init() {}

    /// What the page says; nil while syncing works.
    public var shown: SyncTrouble? {
        let local: SyncTrouble? = saveFailed || applyFailed ? .notSavedHere : nil
        guard let reported else { return local }
        guard let local else { return reported.trouble }
        return max(reported.trouble, local)
    }

    /// Whether the app should try a pass by itself now and then: a pass
    /// reported a problem that a later pass can end. Not while this device
    /// is signed out, which waits for the person.
    public var wantsRetry: Bool {
        guard let reported else { return false }
        return reported.trouble != .signedOut
    }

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

    /// Something failed during a fetch or a send, as ``SyncTrouble/of(_:)``
    /// tells it. True when it is now what passes reported: nothing more
    /// serious was.
    @discardableResult
    public mutating func failed(_ trouble: SyncTrouble, during pass: Pass) -> Bool {
        failing.insert(pass)
        if let reported, reported.trouble > trouble { return false }
        report(Reported(trouble: trouble, pass: pass))
        return true
    }

    /// A fetch or a send ended. When iCloud answered in it and nothing
    /// failed since it began, it may say that what passes reported is over.
    public mutating func ended(_ pass: Pass) {
        let wasAnswered = answered.remove(pass) != nil
        guard let reported, wasAnswered, !failing.contains(pass) else { return }
        switch reported.trouble {
        case .offline, .signedOut:
            clearReported()
        case .busy, .other, .notSavedHere:
            if reported.pass == pass { clearReported() }
        }
    }

    /// This device signed in to iCloud again.
    public mutating func signedIn() {
        if reported?.trouble == .signedOut { clearReported() }
    }

    /// This device signed out of iCloud, or changed accounts, and syncing
    /// stopped: shown until it signs in again or syncing starts over.
    public mutating func signedOut() {
        report(Reported(trouble: .signedOut, pass: nil))
    }

    /// Something could not be saved on this device. `applying`: something
    /// that came in could not be put into the library.
    public mutating func notSavedHere(applying: Bool) {
        if applying {
            applyFailed = true
        } else {
            saveFailed = true
        }
    }

    /// A save on this device went through. `applied`: with it, a batch that
    /// came in was put into the library with nothing failing.
    public mutating func savedHere(applied: Bool) {
        saveFailed = false
        if applied { applyFailed = false }
    }

    /// How long to wait before the next pass the app tries by itself, while
    /// ``wantsRetry``: 30 seconds, then 1, 2 and 5 minutes, then every 5
    /// minutes while the problem lasts (``retryWaits``). Counts that try.
    public mutating func nextRetry() -> TimeInterval? {
        guard wantsRetry else { return nil }
        let waits = Self.retryWaits
        let wait = waits[min(retries, waits.count - 1)]
        retries += 1
        return wait
    }

    /// Syncing stopped or started over (the share ended, the account
    /// changed): what an earlier pass said no longer holds.
    public mutating func reset() {
        self = SyncTroubleState()
    }

    private mutating func report(_ new: Reported) {
        if reported == nil { retries = 0 }
        reported = new
    }

    private mutating func clearReported() {
        reported = nil
        retries = 0
    }
}
