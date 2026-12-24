// high-risk: sharing: the notice that a line written on a notification is safe and goes out later
import Foundation
import MomentsCore
import UserNotifications

/// The quiet notice (approved mock-up A5) as the system shows it: no sound,
/// no lit screen, and never the words.
extension SavedReplyNotice {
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

extension SavedReplyNotices {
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
            let ids: [String] = keys.map(SavedReplyNotice.identifier)
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    )
}
