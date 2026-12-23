// high-risk: sharing: the notice that a line written on a notification is safe and goes out later
import Foundation
import MomentsCore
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
    private static let typeKey = "savedReplyType"
    private static let idKey = "savedReplyID"

    static func identifier(for key: SyncRecordKey) -> String { prefix + key.id }

    var request: UNNotificationRequest {
        let note = UNMutableNotificationContent()
        note.title = String(localized: "Your words are saved", table: "Recent")
        if let recipient {
            note.body = String(localized: "They’ll go to \(recipient) once you’re online.", table: "Recent")
        }
        note.interruptionLevel = .passive
        note.threadIdentifier = "moments.reply.saved"
        note.userInfo = [Self.typeKey: key.type.rawValue, Self.idKey: key.id]
        return UNNotificationRequest(identifier: Self.identifier(for: key), content: note, trigger: nil)
    }

    /// The record a delivered notice is about; nil for every other notice.
    static func key(in userInfo: [AnyHashable: Any]) -> SyncRecordKey? {
        guard let type = (userInfo[typeKey] as? String).flatMap(SyncRecordType.init(rawValue:)),
              let id = userInfo[idKey] as? String else { return nil }
        return SyncRecordKey(type, id)
    }
}

/// Where the notices are posted and taken away; replaced in tests.
@MainActor
struct SavedReplyNotices {
    var post: @MainActor (SavedReplyNotice) async -> Void
    /// The records of the notices still on show.
    var shown: @MainActor () async -> [SyncRecordKey]
    var withdraw: @MainActor ([SyncRecordKey]) -> Void

    static let system = SavedReplyNotices(
        post: { (notice: SavedReplyNotice) in
            do {
                try await UNUserNotificationCenter.current().add(notice.request)
            } catch {
                MomentsLog.error(.sharing, "notification-reply-saved-notice", error: error)
            }
        },
        shown: {
            await withCheckedContinuation { (found: CheckedContinuation<[SyncRecordKey], Never>) in
                // Read in place: a delivered notification cannot leave the callback.
                UNUserNotificationCenter.current().getDeliveredNotifications { @Sendable (notifications: [UNNotification]) in
                    found.resume(returning: notifications.compactMap { SavedReplyNotice.key(in: $0.request.content.userInfo) })
                }
            }
        },
        withdraw: { (keys: [SyncRecordKey]) in
            guard !keys.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: keys.map(SavedReplyNotice.identifier))
        }
    )
}
