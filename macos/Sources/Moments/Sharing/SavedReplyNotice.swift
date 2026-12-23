// high-risk: sharing: the notice that a line written on a notification is safe and goes out later
import Foundation
import MomentsCore
import Observation
import UserNotifications

/// The quiet notice for a line written on a notification that could not go
/// out yet (approved mock-up A5): no sound, no lit screen, and never the
/// words. It leaves by itself once iCloud has them.
struct SavedReplyNotice: Equatable, Sendable {
    /// The comment or daily reply the line becomes.
    let key: SyncRecordKey
    /// Who gets it: the other person, or a small group by its name. Nil when
    /// nobody can be named; the notice then says only that it is saved.
    let recipient: String?

    private static let prefix = "moments.reply.saved."

    static func identifier(for key: SyncRecordKey) -> String { prefix + key.id }

    var request: UNNotificationRequest {
        let note = UNMutableNotificationContent()
        note.title = String(localized: "Your words are saved", table: "Recent")
        if let recipient {
            note.body = String(localized: "They’ll go to \(recipient) once you’re online.", table: "Recent")
        }
        note.interruptionLevel = .passive
        note.threadIdentifier = "moments.reply.saved"
        return UNNotificationRequest(identifier: Self.identifier(for: key), content: note, trigger: nil)
    }
}

/// Where the notices are posted and taken away; replaced in tests.
@MainActor
struct SavedReplyNotices {
    var post: @MainActor (SavedReplyNotice) async -> Void
    var withdraw: @MainActor ([SyncRecordKey]) -> Void

    static let system = SavedReplyNotices(
        post: { (notice: SavedReplyNotice) in
            do {
                try await UNUserNotificationCenter.current().add(notice.request)
            } catch {
                MomentsLog.error(.sharing, "notification-reply-saved-notice", error: error)
            }
        },
        withdraw: { (keys: [SyncRecordKey]) in
            guard !keys.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: keys.map(SavedReplyNotice.identifier))
        }
    )
}

/// Which lines written on a notification are not out yet, by id and never by
/// their words. On disk, because the app is often stopped right after an
/// answer, and without a network the next launch has no sync to ask.
@MainActor
@Observable
final class RepliesOnTheWay {
    static let shared = RepliesOnTheWay()
    static let defaultsKey = "MomentsRepliesOnTheWay"

    private(set) var keys: Set<SyncRecordKey>
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let kept: [String: String] = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
        keys = Set(kept.compactMap { id, type in SyncRecordType(rawValue: type).map { SyncRecordKey($0, id) } })
    }

    var commentIDs: Set<String> { Set(keys.filter { $0.type == .comment }.map(\.id)) }

    func add(_ key: SyncRecordKey) { set(keys.union([key])) }

    func remove(_ gone: [SyncRecordKey]) { set(keys.subtracting(gone)) }

    private func set(_ updated: Set<SyncRecordKey>) {
        guard updated != keys else { return }
        keys = updated
        defaults.set(Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0.type.rawValue) }), forKey: Self.defaultsKey)
    }
}
