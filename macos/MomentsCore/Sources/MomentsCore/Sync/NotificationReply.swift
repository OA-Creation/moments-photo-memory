// high-risk: sharing: which notifications can be answered in place, and where the words go
import Foundation

/// Answering from the notification itself ("Write a Line"). Off until both
/// the button and what happens without a network are in.
/// `-MomentsNotificationReply YES` at launch turns it on.
public enum NotificationReplyFlag {
    public static let defaultsKey = "MomentsNotificationReply"
    public static let defaultEnabled = false

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return defaultEnabled }
        return defaults.bool(forKey: defaultsKey)
    }

    /// Keeps the launch argument as a setting, for a test build on a phone:
    /// a launch the system makes for an answer has no arguments, and would
    /// take the button away.
    public static func rememberLaunchArgument(
        _ arguments: [String: Any] = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain),
        in defaults: UserDefaults = .standard
    ) {
        guard let value = arguments[defaultsKey] as? String else { return }
        defaults.set((value as NSString).boolValue, forKey: defaultsKey)
    }
}

/// What a line written on a notification is written under.
public enum NotificationReplyTarget: Codable, Hashable, Sendable {
    /// A comment under the memory the other person wrote.
    case memory(id: String)
    /// An answer to one comment, under the memory it belongs to.
    case comment(id: String, memoryID: String)
    /// A reply under a daily photo, for the people it was shared with.
    case dailyMoment(id: String)

    /// Where an answer to this notice goes; nil when it cannot be answered
    /// in place. Summaries are about several things at once, a sealed text
    /// opens only once both have written, and voice memories have no comments.
    public init?(notice: SyncArrivalNotices.Notice) {
        guard case .single(let arrival) = notice, !arrival.isSealed else { return nil }
        switch arrival.kind {
        case .memory:
            guard let id = Self.usable(arrival.memoryID) else { return nil }
            self = .memory(id: id)
        case .comment, .reply:
            guard let memoryID = Self.usable(arrival.memoryID),
                  let id = Self.usable(arrival.recordID) else { return nil }
            self = .comment(id: id, memoryID: memoryID)
        case .dailyMoment, .dailyReply:
            guard let id = arrival.dailyMomentID.flatMap(PageLink.validatedDailyMomentID) else { return nil }
            self = .dailyMoment(id: id)
        case .voiceMemory:
            return nil
        }
    }

    // MARK: In the notification

    /// Keys of their own, beside the ones `PageLink` reads: a notification
    /// can be opened without being one that can be answered.
    static let memoryKey = "replyMemoryID"
    static let commentKey = "replyCommentID"
    static let dailyMomentKey = "replyDailyMomentID"

    /// What the notification carries, so that a launch the system makes for
    /// the answer alone knows where it goes.
    public var userInfo: [String: String] {
        switch self {
        case .memory(let id): [Self.memoryKey: id]
        case .comment(let id, let memoryID): [Self.memoryKey: memoryID, Self.commentKey: id]
        case .dailyMoment(let id): [Self.dailyMomentKey: id]
        }
    }

    public init?(notification userInfo: [AnyHashable: Any]) {
        if let daily = userInfo[Self.dailyMomentKey] {
            guard let id = (daily as? String).flatMap(PageLink.validatedDailyMomentID) else { return nil }
            self = .dailyMoment(id: id)
            return
        }
        guard let memoryID = Self.usable(userInfo[Self.memoryKey] as? String) else { return nil }
        if let comment = userInfo[Self.commentKey] {
            guard let id = Self.usable(comment as? String) else { return nil }
            self = .comment(id: id, memoryID: memoryID)
        } else {
            self = .memory(id: memoryID)
        }
    }

    private static func usable(_ id: String?) -> String? {
        guard let id, !id.isEmpty else { return nil }
        return id
    }
}

/// One line written on a notification, from the moment the system hands it
/// over until it is in the library.
public struct NotificationReply: Codable, Equatable, Identifiable, Sendable {
    public enum State: Codable, Equatable, Sendable {
        /// Not in the library yet.
        case waiting
        /// In the library since then; the words are no longer kept here.
        case filed(at: Date)
        /// Will not be written anywhere by itself. The words stay until the
        /// person copies them or lets them go.
        case undeliverable(Reason)
    }

    public enum Reason: String, Codable, Sendable {
        /// What it answered is gone, or no longer shared.
        case targetGone
        /// The library refused it again and again.
        case notSaved
    }

    /// Also the id of the comment or daily reply it becomes, decided before
    /// anything is written: doing it again after a crash finds the first one.
    public let id: String
    public let target: NotificationReplyTarget
    public internal(set) var text: String
    public let writtenAt: Date
    /// The mark of whose library was on the device. Words written while it
    /// had none take the mark of the first library with one they are handed
    /// to, and never go into another person's library after that.
    public internal(set) var library: String?
    public internal(set) var state: State
    /// Which delivered notification it answered, and a digest of the words:
    /// the same words for the same notification are one answer.
    let notification: String
    let digest: String
    var failedSaves: Int
    /// When the library last refused it.
    var refusedAt: Date?

    public var isUndeliverable: Bool {
        if case .undeliverable = state { true } else { false }
    }

    /// Written on this delivered notification.
    public func answers(_ notification: String) -> Bool { self.notification == notification }

    /// The record it becomes.
    public var recordKey: SyncRecordKey {
        switch target {
        case .memory, .comment: SyncRecordKey(.comment, id)
        case .dailyMoment: SyncRecordKey(.dailyReply, id)
        }
    }
}
