// high-risk: sharing: decides who may write in a chapter shared with friends
import Foundation

/// What the chapter's record about one writer says. Every publication changes
/// it in the same request, so that two devices, or a late request and a
/// departure, can't both win. Only the starter creates the first one.
public struct FriendWriting: Equatable, Sendable {
    public enum Reason: String, Sendable { case left, removed }

    public enum State: Equatable, Sendable {
        case open
        /// No more posts; the photos of this stay are being taken out.
        case closing(Reason)
        case closed(Reason)
    }

    public enum Step: Equatable, Sendable {
        /// Adds or changes something of one's own.
        case post
        /// Makes sure that an unanswered request can't land any more.
        case settle
        /// The person leaves, or the starter tidies up after they left.
        case leave
        /// The starter's decision, also about somebody who left before.
        case remove
        /// The photos of the stay are gone.
        case finish
        /// Begins a new stay. After `removed` the starter does it, together
        /// with an approval.
        case reopen
    }

    public let state: State
    /// The random name of this stay in the chapter.
    public let period: String
    /// Something was posted in this stay; set with the first post and kept.
    public let isUsed: Bool
    /// Differs in every version, so each change is a real one.
    public let mark: String

    init(state: State, period: String, isUsed: Bool) {
        self.state = state
        self.period = period
        self.isUsed = isUsed
        mark = FriendRecordName.newRandom()
    }

    /// The first record, for somebody the starter lets in.
    public static func admitted() -> FriendWriting {
        FriendWriting(state: .open, period: FriendRecordName.newRandom(), isUsed: false)
    }

    /// The first record, for somebody who is put out before they had one.
    static func removed() -> FriendWriting {
        FriendWriting(state: .closed(.removed), period: FriendRecordName.newRandom(), isUsed: false)
    }

    /// iCloud calls the account that is signed in by this name.
    static let currentUser = "__defaultOwner__"

    /// The record after `step`, or nil if `actor` may not do that now. All
    /// three are verified accounts; with iCloud's placeholder, nobody may.
    public func after(_ step: Step, by actor: String, writer: String, starter: String) -> FriendWriting? {
        let isStarter = actor == starter
        guard isStarter || actor == writer, ![actor, writer, starter].contains(Self.currentUser) else { return nil }
        func with(_ state: State, used: Bool? = nil) -> FriendWriting {
            FriendWriting(state: state, period: period, isUsed: used ?? isUsed)
        }
        switch (step, state) {
        case (.post, .open) where actor == writer:
            return with(.open, used: true)
        case (.settle, .open) where actor == writer:
            return with(.open)
        case (.leave, .open) where writer != starter:
            return with(.closing(.left))
        case (.remove, .open) where isStarter && writer != starter,
             (.remove, .closing(.left)) where isStarter:
            return with(.closing(.removed))
        case (.remove, .closed(.left)) where isStarter:
            return with(.closed(.removed))
        case (.finish, .closing(let reason)) where isStarter || reason == .left:
            return with(.closed(reason))
        case (.reopen, .closed(let reason)) where isStarter || reason == .left:
            return .admitted()
        default:
            return nil
        }
    }

    // MARK: Stored form

    public enum Reading: Equatable, Sendable {
        case known(FriendWriting)
        case newerVersion
        case damaged
    }

    /// `1 open <period> new <mark>`, `1 closing-left <period> used <mark>`.
    public var stored: String {
        let word = switch state {
        case .open: "open"
        case .closing(let reason): "closing-\(reason.rawValue)"
        case .closed(let reason): "closed-\(reason.rawValue)"
        }
        return "1 \(word) \(period) \(isUsed ? "used" : "new") \(mark)"
    }

    public static func read(_ text: String) -> Reading {
        let parts = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard let version = FriendRecordName.plainNumber(parts[0]) else { return .damaged }
        guard version == 1 else { return .newerVersion }
        let states: [String: State] = [
            "open": .open, "closing-left": .closing(.left), "closing-removed": .closing(.removed),
            "closed-left": .closed(.left), "closed-removed": .closed(.removed)
        ]
        guard parts.count == 5, let state = states[parts[1]], FriendRecordName.isRandom(parts[2]),
              ["used", "new"].contains(parts[3]), FriendRecordName.isRandom(parts[4]) else { return .damaged }
        return .known(FriendWriting(state: state, period: parts[2], isUsed: parts[3] == "used", mark: parts[4]))
    }

    private init(state: State, period: String, isUsed: Bool, mark: String) {
        self.state = state
        self.period = period
        self.isUsed = isUsed
        self.mark = mark
    }
}
