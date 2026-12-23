// high-risk: sharing: when a line written on a notification is said to be safe, and until when
import Foundation
import Observation

/// The quiet notice for a line written on a notification that could not go
/// out yet. It never has the words, and leaves by itself.
public struct SavedReplyNotice: Equatable, Sendable {
    /// The comment or daily reply the line becomes.
    public let key: SyncRecordKey
    /// Who gets it: the other person, or a small group by its name. Nil when
    /// nobody can be named; the notice then says only that it is saved.
    public let recipient: String?

    public init(key: SyncRecordKey, recipient: String?) {
        self.key = key
        self.recipient = recipient
    }
}

/// Where the notices are posted and taken away; replaced in tests.
@MainActor
public struct SavedReplyNotices {
    public var post: @MainActor (SavedReplyNotice) async -> Void
    public var withdraw: @MainActor ([SyncRecordKey]) -> Void

    public init(post: @escaping @MainActor (SavedReplyNotice) async -> Void, withdraw: @escaping @MainActor ([SyncRecordKey]) -> Void) {
        self.post = post
        self.withdraw = withdraw
    }
}

/// Which lines written on a notification are not out yet, by id and never by
/// their words. On disk, because the app is often stopped right after an
/// answer, and without a network the next launch has no sync to ask.
@MainActor
@Observable
public final class RepliesOnTheWay {
    public static let shared = RepliesOnTheWay()
    static let defaultsKey = "MomentsRepliesOnTheWay"

    public private(set) var keys: Set<SyncRecordKey>
    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let kept: [String: String] = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
        keys = Set(kept.compactMap { id, type in SyncRecordType(rawValue: type).map { SyncRecordKey($0, id) } })
    }

    public var commentIDs: Set<String> { Set(keys.filter { $0.type == .comment }.map(\.id)) }

    public func add(_ key: SyncRecordKey) { set(keys.union([key])) }

    public func remove(_ gone: [SyncRecordKey]) { set(keys.subtracting(gone)) }

    private func set(_ updated: Set<SyncRecordKey>) {
        guard updated != keys else { return }
        keys = updated
        defaults.set(Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0.type.rawValue) }), forKey: Self.defaultsKey)
    }
}

/// What the person hears of a line between writing it and its reaching the
/// other person. A line is in one stage at a time, worked out afresh from
/// the small file, the library and the sync:
///
/// - waits: in the small file, not in the library yet;
/// - goes out: in the library, not confirmed by iCloud;
/// - over: delivered, deleted, no longer shared, or given up
///   (`UnsentReplies` tells about that one).
///
/// Only the first two have a notice. Its key is in `onTheWay` before it is
/// posted and until it is withdrawn, so whoever goes through the keys at
/// every launch, return and sync step (while `hasWork`) misses none.
@MainActor
public final class SavedReplies {
    private enum Stage { case waits, goesOut, over }

    public var notices: SavedReplyNotices
    public var onTheWay: RepliesOnTheWay
    private let inbox: @MainActor () -> NotificationReplyInbox?
    private let library: @MainActor () -> String?
    private let hasDelivered: @MainActor (SyncRecordKey) async -> Bool
    private let stillGoesOut: @MainActor (SyncRecordKey) -> Bool
    private let recipient: @MainActor (NotificationReplyTarget) -> String?

    /// `stillGoesOut`: whether the comment or daily reply is in the library
    /// and what it answers is there and shared; true while that is unknown.
    public init(
        notices: SavedReplyNotices,
        onTheWay: RepliesOnTheWay,
        inbox: @escaping @MainActor () -> NotificationReplyInbox?,
        library: @escaping @MainActor () -> String?,
        hasDelivered: @escaping @MainActor (SyncRecordKey) async -> Bool,
        stillGoesOut: @escaping @MainActor (SyncRecordKey) -> Bool,
        recipient: @escaping @MainActor (NotificationReplyTarget) -> String?
    ) {
        self.notices = notices
        self.onTheWay = onTheWay
        self.inbox = inbox
        self.library = library
        self.hasDelivered = hasDelivered
        self.stillGoesOut = stillGoesOut
        self.recipient = recipient
    }

    /// Whether a line still has to go into this library.
    public var hasWaiting: Bool { (inbox()?.all() ?? []).contains(where: waitsHere) }

    /// Whether anything is left to look after. While it is, the app needs its
    /// sync running and calls `look` after each step.
    public var hasWork: Bool { !onTheWay.keys.isEmpty || hasWaiting }

    /// Says that these lines are safe, unless they are over by now.
    public func tell(about isMeant: (NotificationReply) -> Bool) async {
        for reply in (inbox()?.all() ?? []).filter(isMeant) {
            let key: SyncRecordKey = reply.recordKey
            let stage: Stage = await stage(of: key)
            guard stage != .over else {
                settle([key])
                continue
            }
            onTheWay.add(key)
            // A network alone may not send one that waits, so none is promised.
            await notices.post(SavedReplyNotice(key: key, recipient: stage == .goesOut ? recipient(reply.target) : nil))
            // Over while the notice was on its way to the system.
            if !onTheWay.keys.contains(key) { notices.withdraw([key]) }
        }
    }

    /// Takes away the notices about lines that are over.
    public func look() async {
        for key in onTheWay.keys where await stage(of: key) == .over { settle([key]) }
    }

    private func settle(_ keys: [SyncRecordKey]) {
        notices.withdraw(keys)
        onTheWay.remove(keys)
    }

    private func stage(of key: SyncRecordKey) async -> Stage {
        if let reply = inbox()?.all().first(where: { $0.id == key.id }) {
            if reply.isUndeliverable { return .over }
            // Another account's: its words stay, its notice is not for this person.
            if reply.state == .waiting { return waitsHere(reply) ? .waits : .over }
        }
        if await hasDelivered(key) { return .over }
        return stillGoesOut(key) ? .goesOut : .over
    }

    private func waitsHere(_ reply: NotificationReply) -> Bool {
        reply.state == .waiting && (reply.library == nil || reply.library == library())
    }
}
