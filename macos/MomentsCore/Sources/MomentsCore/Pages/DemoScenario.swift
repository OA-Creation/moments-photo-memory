import Foundation

/// The synthetic states the iPhone app's test builds can start in, so every
/// page can be built, tested and photographed without iCloud or a real
/// library: `-MomentsPhoneScenario <name>` at launch (Debug builds only).
/// Each one says what the library holds and fixes how iCloud stands
/// (`facts`); the photos are the synthetic demo seed, drawn at run time.
public enum DemoScenario: String, CaseIterable, Sendable {
    /// Signed in and on a share, with no chapter yet.
    case empty
    /// Signed in and on a share, with three chapters written in by both.
    case threeChapters
    /// Signed out of iCloud (mock-up C1).
    case signedOut
    /// Signed in, nothing shared yet (mock-up C2).
    case notShared
    /// An invitation was accepted and the chapters are arriving (mock-up C3).
    case joining
    /// Three chapters, no network, and three memories not sent yet (C6).
    case offline
    /// Three chapters and a large batch coming down (C7).
    case syncing
    /// Three chapters, and iCloud holds a format this version cannot read (C11).
    case updateNeeded

    public static let launchArgument = "-MomentsPhoneScenario"

    /// The scenario a launch asks for, if any: the value after
    /// `launchArgument`. An unknown name asks for none.
    public static func requested(in arguments: [String]) -> DemoScenario? {
        guard let index = arguments.firstIndex(of: launchArgument), index + 1 < arguments.count else { return nil }
        return DemoScenario(rawValue: arguments[index + 1])
    }

    /// Whether the library holds the three synthetic chapters.
    public var hasChapters: Bool {
        switch self {
        case .empty, .signedOut, .notShared: false
        case .threeChapters, .joining, .offline, .syncing, .updateNeeded: true
        }
    }

    /// How many of this person's memories wait to be sent.
    public var unsentMemories: Int { self == .offline ? 3 : 0 }

    /// How iCloud stands in this scenario.
    public var facts: SyncStatusFacts {
        switch self {
        case .empty, .threeChapters:
            SyncStatusFacts(account: .signedIn, sharing: .joined)
        case .signedOut:
            SyncStatusFacts(account: .signedOut)
        case .notShared:
            SyncStatusFacts(account: .signedIn, sharing: .none)
        case .joining:
            SyncStatusFacts(account: .signedIn, sharing: .joining, incoming: Self.syncingRemaining)
        case .offline:
            SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: unsentMemories)
        case .syncing:
            SyncStatusFacts(account: .signedIn, sharing: .joined, incoming: Self.syncingRemaining)
        case .updateNeeded:
            SyncStatusFacts(account: .signedIn, sharing: .joined, needsUpdate: true)
        }
    }

    /// What is still to come down in `joining` and `syncing`.
    public static let syncingRemaining = 24
}
