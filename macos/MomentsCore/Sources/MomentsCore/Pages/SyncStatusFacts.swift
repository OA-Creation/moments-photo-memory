import Foundation

/// How iCloud and sharing stand on this device, as plain facts: what the
/// first screen, the Chapters page and the status notices are worked out
/// from (`PhoneStatusRule`). The app fills them from its sharing controller
/// and the network; a demo state fills them with fixed values
/// (`DemoScenario`).
public struct SyncStatusFacts: Equatable, Sendable {
    public enum Account: Equatable, Sendable {
        /// Not known yet: the app has just started and asked iCloud.
        case checking
        /// This build cannot use iCloud at all (unsigned test builds, CI).
        case unavailableInThisBuild
        case signedOut
        case signedIn
    }

    public enum Sharing: Equatable, Sendable {
        /// Nothing is shared with this account yet.
        case none
        /// This account shared chapters and the other person has not
        /// accepted yet.
        case invited
        /// An invitation was accepted and the shared chapters are coming in
        /// for the first time.
        case joining
        /// Both people are on the share.
        case joined
    }

    public var account: Account
    public var sharing: Sharing
    public var isOnline: Bool
    /// Changes written here that iCloud has not taken yet.
    public var unsent: Int
    /// What is still to come down, told only for the first download or a
    /// large batch; nil when there is nothing worth showing.
    public var incoming: Int?
    /// iCloud holds data in a newer format than this version reads: syncing
    /// stopped until the app is updated (reading and writing go on here).
    public var needsUpdate: Bool

    public init(
        account: Account,
        sharing: Sharing = .none,
        isOnline: Bool = true,
        unsent: Int = 0,
        incoming: Int? = nil,
        needsUpdate: Bool = false
    ) {
        self.account = account
        self.sharing = sharing
        self.isOnline = isOnline
        self.unsent = unsent
        self.incoming = incoming
        self.needsUpdate = needsUpdate
    }
}

/// What the iPhone opens on.
public enum PhoneEntry: Equatable, Sendable {
    /// iCloud has not answered yet: nothing to show for a moment.
    case checking
    /// Signed out of iCloud: the welcome that asks to sign in (mock-up C1).
    case signInToICloud
    /// The tabs.
    case app
}

/// What the Chapters page holds besides the chapters themselves.
public enum ChaptersShelfState: Equatable, Sendable {
    /// Signed in with nothing shared and no chapter here (mock-up C2).
    case noSharedChapters
    /// The shared chapters are arriving for the first time (mock-up C3).
    case joining
    /// The chapters, or an empty list.
    case chapters
}

/// A notice laid over the pages, most important first.
public enum StatusNotice: Equatable, Sendable {
    /// Syncing stopped until the app is updated (mock-up C11).
    case updateNeeded
    /// No network; `unsent` changes wait on this device (mock-up C6).
    case offline(unsent: Int)
    /// A first download or a large batch is coming down (mock-up C7).
    case syncing(remaining: Int)
}

/// One reading of the facts for every page: the iPhone's pages show what
/// these say and never work it out themselves.
public enum PhoneStatusRule {
    public static func entry(_ facts: SyncStatusFacts) -> PhoneEntry {
        switch facts.account {
        case .checking: .checking
        case .signedOut: .signInToICloud
        case .signedIn, .unavailableInThisBuild: .app
        }
    }

    /// `hasChapters`: the library here already holds chapters, which stay
    /// on show whatever the share says.
    public static func shelf(_ facts: SyncStatusFacts, hasChapters: Bool) -> ChaptersShelfState {
        guard facts.account == .signedIn else { return .chapters }
        switch facts.sharing {
        case .joining: return .joining
        case .none, .invited: return hasChapters ? .chapters : .noSharedChapters
        case .joined: return .chapters
        }
    }

    /// Whether the system may ask now to let Moments send notifications:
    /// only once a shared chapter is on this device, never at first
    /// launch, since until then there is nothing the other person could
    /// write about (iPhone plan, section 9). The system asks once; after
    /// that the answer lives in Settings.
    public static func asksForNotifications(_ facts: SyncStatusFacts, hasChapters: Bool) -> Bool {
        facts.account == .signedIn && facts.sharing != .none && hasChapters
    }

    /// Quiet while everything is in step: syncing shows only for a first
    /// download or a large batch, and not while offline.
    public static func notices(_ facts: SyncStatusFacts) -> [StatusNotice] {
        guard facts.account == .signedIn else { return [] }
        var notices: [StatusNotice] = []
        if facts.needsUpdate { notices.append(.updateNeeded) }
        if !facts.isOnline {
            notices.append(.offline(unsent: max(0, facts.unsent)))
        } else if let incoming = facts.incoming, incoming > 0, !facts.needsUpdate {
            notices.append(.syncing(remaining: incoming))
        }
        return notices
    }
}
