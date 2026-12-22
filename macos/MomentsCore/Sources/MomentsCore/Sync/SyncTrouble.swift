// high-risk: sharing: which sync problem the person is told about, and when it goes away
import Foundation

/// A sync problem as the person is told it: in plain words of the app's
/// own, never CloudKit's. Diagnostics get the error's domain and code, and
/// CloudKit's own words with paths, addresses and identifiers taken out
/// (`DiagnosticSanitizer.errorMessages(of:)`).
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
    /// the sync layer tells those apart (``SyncTroubleState/notSavedHere(applying:code:)``).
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
        case 34:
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
/// sends and saves report, and the codes and CloudKit's words of the error
/// behind it, for diagnostics.
///
/// What fetches reported and what sends reported are kept apart, the
/// newest of each kind of problem, each until iCloud answers a later pass
/// with nothing failing in it. No
/// connection, and being signed out, end with any such fetch or send,
/// whether it ran by itself or the person asked; signing in again ends
/// being signed out at once. A busy iCloud, and anything else, end only
/// with such a pass of their own kind: a fetch iCloud answers says nothing
/// about the sends it still holds back or refused, nor a send about a
/// fetch. A pass counts only when iCloud answered in it: the zone fetched,
/// or a change saved or deleted, since a fetch can end without asking the
/// server anything.
///
/// What could not be saved on this device is kept apart too, so that a
/// problem that passes never hides it: a save that failed, until a save
/// here goes through; the note of what is about to be sent, without which
/// nothing new goes out, until that note is written; something that came in and could not be put into the
/// library, until a later batch that came in is put in and saved.
///
/// The most serious of all these shows (``SyncTrouble``'s order); of two
/// alike, the newer.
public struct SyncTroubleState: Equatable, Sendable {
    public enum Pass: Equatable, Hashable, Sendable {
        case fetch
        case send
    }

    /// How long the app waits before each pass it tries by itself while a
    /// problem such a pass can end shows (``nextRetry()``): the last one
    /// again for as long as the problem lasts.
    public static let retryWaits: [TimeInterval] = [30, 60, 120, 300]

    /// A problem as it was reported: the codes of the error behind it and
    /// what CloudKit said of it, and when (``reports``), so that of two
    /// alike the newer shows.
    private struct Report: Equatable, Sendable {
        let trouble: SyncTrouble
        let code: String?
        let message: String?
        let order: Int

        /// Less serious than `other`, or as serious and older.
        func isBelow(_ other: Report) -> Bool {
            trouble == other.trouble ? order < other.order : trouble < other.trouble
        }
    }

    /// What fetches reported, and what sends reported: the newest of each
    /// kind of problem.
    private var reported: [Pass: [SyncTrouble: Report]] = [:]
    /// This device signed out of iCloud, or changed accounts.
    private var signedOutOfAccount: Report?
    /// A save here failed, and none went through since.
    private var saveFailure: Report?
    /// Something that came in could not be put into the library, and no
    /// batch that came in since was put in and saved.
    private var applyFailure: Report?
    /// What must be on disk before changes go out could not be written.
    private var sendRecordFailure: Report?
    /// The passes under way whose latest outcome was a failure (cleared if a
    /// later batch in the same pass answers cleanly).
    private var failing: Set<Pass> = []
    /// The passes under way that hit a non-transient refusal (`.other` or
    /// `.notSavedHere`) so a later batch answering in the same pass still
    /// clears transient troubles without hiding that refusal.
    private var nonTransientFailing: Set<Pass> = []
    /// The passes under way in which iCloud answered.
    private var answered: Set<Pass> = []
    /// How many problems were reported so far.
    private var reports = 0
    /// The passes the app tried by itself since it began to.
    private var retries = 0

    public init() {}

    /// What the page says; nil while syncing works.
    public var shown: SyncTrouble? {
        showing?.trouble
    }

    /// The codes of the error behind what the page says, for diagnostics
    /// (`DiagnosticSanitizer`): nil while nothing shows, and for being
    /// signed out, which no error told.
    public var shownCode: String? {
        showing?.code
    }

    /// What CloudKit said of the error behind what the page says, for
    /// diagnostics (`DiagnosticSanitizer.errorMessages(of:)`): nil while
    /// nothing shows, for what could not be saved here, and for being
    /// signed out.
    public var shownMessage: String? {
        showing?.message
    }

    private var showing: Report? {
        let local: [Report?] = [signedOutOfAccount, saveFailure, applyFailure, sendRecordFailure]
        var candidates: [Report] = local.compactMap { (report: Report?) -> Report? in report }
        for byTrouble in reported.values {
            candidates.append(contentsOf: byTrouble.values)
        }
        var top: Report?
        for candidate in candidates {
            if let current = top, !current.isBelow(candidate) { continue }
            top = candidate
        }
        return top
    }

    /// Whether the app should try a pass by itself now and then: something
    /// a fetch reported, no connection or a busy iCloud while sending, or
    /// changes held back because this device could not note them down, which such a pass can end, also under a more serious problem that
    /// shows. Not while this device is signed out, which waits for the
    /// person, nor for a change iCloud refused alone: only a later send
    /// ends that, and CloudKit sends what is left by itself.
    public var wantsRetry: Bool {
        if signedOutOfAccount != nil { return false }
        let fetches: [SyncTrouble: Report] = reported[.fetch] ?? [:]
        let sends: [SyncTrouble: Report] = reported[.send] ?? [:]
        if fetches[.signedOut] != nil || sends[.signedOut] != nil { return false }
        if !fetches.isEmpty || sendRecordFailure != nil { return true }
        return sends[.offline] != nil || sends[.busy] != nil
    }

    /// A fetch or a send begins.
    public mutating func began(_ pass: Pass) {
        failing.remove(pass)
        nonTransientFailing.remove(pass)
        answered.remove(pass)
    }

    /// iCloud answered during a fetch or a send: the zone was fetched, or a
    /// change saved or deleted. When a later batch in the same pass answers
    /// cleanly after an earlier failure (for example an automatic send that
    /// timed out followed by a coalesced manual send that succeeded), the
    /// pass is no longer failing.
    public mutating func iCloudAnswered(_ pass: Pass) {
        answered.insert(pass)
        failing.remove(pass)
    }

    /// Something failed during a fetch or a send, as ``SyncTrouble/of(_:)``
    /// tells it; `code` and `message` are the error's, for diagnostics. It
    /// is kept with what that kind of pass reported before, in place of an
    /// older one of its kind.
    public mutating func failed(_ trouble: SyncTrouble, during pass: Pass, code: String? = nil, message: String? = nil) {
        failing.insert(pass)
        if !trouble.clearsItself, trouble != .signedOut {
            nonTransientFailing.insert(pass)
        }
        reported[pass, default: [:]][trouble] = newReport(trouble, code: code, message: message)
        settle()
    }

    /// A fetch or a send ended. When iCloud answered in it and nothing failed
    /// after that answer, it ends what passes reported that it can end.
    public mutating func ended(_ pass: Pass) {
        let wasAnswered = answered.remove(pass) != nil
        let stillFailing = failing.remove(pass) != nil
        let hadPermanentFailure = nonTransientFailing.remove(pass) != nil
        guard wasAnswered, !stillFailing else { return }
        // iCloud answered: this device is online and signed in.
        signedOutOfAccount = nil
        for kind in [Pass.fetch, Pass.send] {
            forget(.offline, reportedBy: kind)
            forget(.signedOut, reportedBy: kind)
        }
        // And it took this kind of pass: busy clears, while a non-transient
        // refusal reported earlier in this very pass stays until a later clean
        // pass succeeds.
        forget(.busy, reportedBy: pass)
        if !hadPermanentFailure {
            forget(.other, reportedBy: pass)
            forget(.notSavedHere, reportedBy: pass)
        }
        settle()
    }

    /// This device signed in to iCloud again.
    public mutating func signedIn() {
        signedOutOfAccount = nil
        for kind in [Pass.fetch, Pass.send] {
            forget(.signedOut, reportedBy: kind)
        }
        settle()
    }

    /// This device signed out of iCloud, or changed accounts (which on a Mac
    /// means signing out first), and syncing stopped: shown until it signs
    /// in again or syncing starts over.
    public mutating func signedOut() {
        signedOutOfAccount = newReport(.signedOut, code: nil, message: nil)
        settle()
    }

    /// Something could not be saved on this device; `code` is the error's,
    /// for diagnostics (never its message, which can quote the library).
    /// `applying`: something that came in could not be put into the
    /// library.
    public mutating func notSavedHere(applying: Bool, code: String? = nil) {
        let failure = newReport(.notSavedHere, code: code, message: nil)
        if applying {
            applyFailure = failure
        } else {
            saveFailure = failure
        }
        settle()
    }

    /// A save on this device went through. `applied`: with it, a batch that
    /// came in was put into the library with nothing failing.
    public mutating func savedHere(applied: Bool) {
        saveFailure = nil
        if applied { applyFailure = nil }
        settle()
    }

    /// Whether changes wait because what must be on disk before they go out
    /// could not be written (``SyncCoordinator/sendBlockedByDisk``). Other
    /// saves here that go through say nothing about it. True when it changed.
    public mutating func sendRecord(blocked: Bool, code: String? = nil) -> Bool {
        guard blocked != (sendRecordFailure != nil) || sendRecordFailure?.code != code else { return false }
        sendRecordFailure = blocked ? newReport(.notSavedHere, code: code, message: nil) : nil
        settle()
        return true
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

    private mutating func forget(_ trouble: SyncTrouble, reportedBy pass: Pass) {
        reported[pass]?[trouble] = nil
        if reported[pass]?.isEmpty == true { reported[pass] = nil }
    }

    private mutating func newReport(_ trouble: SyncTrouble, code: String?, message: String?) -> Report {
        reports += 1
        return Report(trouble: trouble, code: code, message: message, order: reports)
    }

    /// Once nothing asks the app to try passes by itself, its next tries
    /// start again from the shortest wait.
    private mutating func settle() {
        if !wantsRetry { retries = 0 }
    }
}
