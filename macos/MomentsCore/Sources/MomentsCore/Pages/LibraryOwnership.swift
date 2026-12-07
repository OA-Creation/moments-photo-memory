import Foundation

/// Whose library this is. The iPhone's library is a copy that iCloud can
/// always fill again, so when someone else signs in to iCloud on the phone,
/// the last account's library is moved aside (never deleted) and a new one
/// starts for the account now signed in. Accounts are opaque marks (a hash
/// of the iCloud user), never names or addresses.
public enum LibraryOwnership {
    public enum Decision: Equatable, Sendable {
        /// Open the library as it is.
        case keep
        /// Open it and mark it as this account's: a new library, or one
        /// from before libraries were marked.
        case adopt(String)
        /// Another account's library: move it aside, then start a new one
        /// marked as this account's.
        case moveAside(newOwner: String)
    }

    /// `owner`: the mark the library carries, if any. `account`: the
    /// account iCloud says is signed in now; nil when it has not answered
    /// or nobody is signed in. Never a guess: a library moved aside on a
    /// guess could be its own account's, and nothing shows or syncs a
    /// library once it is aside.
    public static func decide(owner: String?, account: String?) -> Decision {
        guard let account, !account.isEmpty else { return .keep }
        guard let owner, !owner.isEmpty else { return .adopt(account) }
        return owner == account ? .keep : .moveAside(newOwner: account)
    }

    /// Whether the first screen waits longer for iCloud's answer: when the
    /// last account seen is not the library's, the answer decides whether
    /// the library moves aside, which a launch without it never does.
    public static func waitsLonger(owner: String?, lastSeen: String?) -> Bool {
        guard let owner, !owner.isEmpty, let lastSeen, !lastSeen.isEmpty else { return false }
        return owner != lastSeen
    }

    /// Whether the library may sync with the account iCloud says is signed
    /// in: only when it is that account's library. The library opens
    /// before iCloud may have answered, so a late answer naming someone
    /// else keeps syncing off until a launch that hears it in time moves
    /// the library aside; one account's changes never land in another's
    /// library or iCloud.
    public static func maySync(owner: String?, account: String) -> Bool {
        !account.isEmpty && owner == account
    }
}
