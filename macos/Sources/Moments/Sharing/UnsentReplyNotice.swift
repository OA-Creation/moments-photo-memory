// high-risk: sharing: the notice that may be the only place holding words that were not sent
import Foundation
import MomentsCore
import UserNotifications

/// The notice that a line written on a notification was not sent. It never
/// shows the words, which may be read on a locked phone.
enum UnsentReplyNotice {
    static let identifier = "moments.reply.unsent"
    private static let key = "unsentReply"

    /// Says when a notice is cleared away, so that the words it carries are not.
    static var category: UNNotificationCategory {
        UNNotificationCategory(identifier: identifier, actions: [], intentIdentifiers: [], options: [.customDismissAction])
    }

    static func request(carrying reply: NotificationReply?) -> UNNotificationRequest {
        let note = UNMutableNotificationContent()
        note.title = String(localized: "This didn’t send, but your words are safe", table: "Recent")
        note.categoryIdentifier = identifier
        note.userInfo = [key: reply.flatMap { try? JSONEncoder().encode($0) } ?? Data()]
        // Only in case the app is stopped: it usually goes again in a moment.
        if reply?.state == .waiting { note.interruptionLevel = .passive }
        return UNNotificationRequest(identifier: reply.map { identifier(of: $0.id) } ?? identifier, content: note, trigger: nil)
    }

    /// Why it was not sent, for the sheet that shows the words.
    static func reason(for reply: NotificationReply) -> String {
        guard reply.state != .undeliverable(.notSaved) else {
            return String(localized: "Moments couldn’t save this, so it wasn’t sent.", table: "Recent")
        }
        return String(localized: "What you were answering is no longer there, so this wasn’t sent.", table: "Recent")
    }

    static func isOne(_ userInfo: [AnyHashable: Any]) -> Bool { userInfo[key] is Data }

    static func carried(in userInfo: [AnyHashable: Any]) -> NotificationReply? {
        (userInfo[key] as? Data).flatMap { try? JSONDecoder().decode(NotificationReply.self, from: $0) }
    }

    /// Words travelling in a notice are never replaced by another reply's.
    static func identifier(of id: String) -> String { "\(identifier).\(id)" }
}

/// The system's notification center.
struct UnsentReplyCenter: UnsentReplyNotices {
    func post(_ carrying: NotificationReply?) async {
        let request = UnsentReplyNotice.request(carrying: carrying)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            UNUserNotificationCenter.current().add(request) { @Sendable (error: Error?) in
                if let error { MomentsLog.error(.sharing, "notification-reply-notice", error: error) }
                done.resume()
            }
        }
    }

    func withdraw(carrying id: String) { remove(UnsentReplyNotice.identifier(of: id)) }

    func withdrawPlain() { remove(UnsentReplyNotice.identifier) }

    func carried() async -> [NotificationReply] {
        await withCheckedContinuation { (done: CheckedContinuation<[NotificationReply], Never>) in
            UNUserNotificationCenter.current().getDeliveredNotifications { @Sendable (notices: [UNNotification]) in
                done.resume(returning: notices.compactMap { UnsentReplyNotice.carried(in: $0.request.content.userInfo) })
            }
        }
    }

    private func remove(_ identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}
