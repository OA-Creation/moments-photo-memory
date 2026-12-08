// high-risk: sharing: which sync problem the person is told about, and when it goes away
import Foundation

/// A sync problem as the person is told it: in plain words of the app's
/// own, never CloudKit's (an error's domain and code go into diagnostics,
/// never its message, which can hold text from the library).
public enum SyncTrouble: String, Equatable, Sendable, CaseIterable {
    /// No connection. Changes wait on this device and go out once it is
    /// online; CloudKit tries again by itself.
    case offline
    /// iCloud is busy or asked to wait a moment. CloudKit tries again by
    /// itself.
    case busy
    /// This device is signed out of iCloud, or its account is not available
    /// for now. Syncing goes on once it is signed in again.
    case signedOut
    /// What came in from the other person could not be saved on this
    /// device. The next fetch brings it again.
    case notSavedHere
    /// Anything else, such as a change iCloud refused.
    case other

    /// Goes away without anything to do but wait: nothing is wrong on
    /// this device or with what was written.
    public var clearsItself: Bool {
        switch self {
        case .offline, .busy: true
        case .signedOut, .notSavedHere, .other: false
        }
    }
}

/// Which ``SyncTrouble`` one database's sync shows, from what its fetches
/// and sends report.
///
/// A trouble shows from the failure that brought it until a later pass
/// says it is over. One that only says iCloud could not be reached, was
/// busy or did not know the account is over once any fetch or send goes
/// through with nothing failing, whether it ran by itself or the person
/// asked: iCloud answered for this account. Anything else iCloud refused
/// is over once a pass of the same kind (a fetch, or a send) goes through.
/// What could not be saved on this device is over once a save here goes
/// through. A newer trouble takes the place of an older one.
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

    public init() {}

    /// A fetch or a send begins.
    public mutating func began(_ pass: Pass) {
        failing.remove(pass)
    }

    /// Something failed during a fetch or a send.
    public mutating func failed(_ trouble: SyncTrouble, during pass: Pass) {
        failing.insert(pass)
        shown = trouble
        shownFrom = pass
    }

    /// A fetch or a send ended. With nothing failing since it began, it
    /// may say that the trouble shown is over.
    public mutating func ended(_ pass: Pass) {
        guard let shown, !failing.contains(pass) else { return }
        switch shown {
        case .offline, .busy, .signedOut:
            clear()
        case .other:
            if shownFrom == pass { clear() }
        case .notSavedHere:
            break
        }
    }

    /// What came in could not be saved on this device.
    public mutating func notSavedHere() {
        shown = .notSavedHere
        shownFrom = nil
    }

    /// What came in was saved on this device.
    public mutating func savedHere() {
        if shown == .notSavedHere { clear() }
    }

    /// Syncing stopped or started over (the share ended, the account
    /// changed): what an earlier pass said no longer holds.
    public mutating func reset() {
        self = SyncTroubleState()
    }

    private mutating func clear() {
        shown = nil
        shownFrom = nil
    }
}
