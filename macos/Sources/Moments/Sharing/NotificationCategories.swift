// high-risk: sharing: the kinds of notifications the system knows, and the button that answers one
import Foundation
import MomentsCore
import UserNotifications

/// The one place that tells the system about notification categories.
/// `setNotificationCategories` replaces the whole set, so two callers would
/// undo each other: each adds its own here, in any order.
@MainActor
enum NotificationCategories {
    /// What the other person wrote, with "Write a Line".
    static let reply = "moments.reply"
    /// What the other person wrote, when it cannot be answered in place.
    static let words = "moments.words"
    static let replyAction = "moments.reply.write"

    private static var known: [String: UNNotificationCategory] = [:]

    static func add(
        _ categories: [UNNotificationCategory],
        register: (Set<UNNotificationCategory>) -> Void = { UNUserNotificationCenter.current().setNotificationCategories($0) }
    ) {
        for category in categories { known[category.identifier] = category }
        register(Set(known.values))
    }

    /// The categories of what the other person wrote.
    static func partnerCategories() -> [UNNotificationCategory] {
        let write = UNTextInputNotificationAction(
            identifier: replyAction,
            title: String(localized: "Write a Line", table: "Recent"),
            // Whoever picks up a locked phone cannot answer for its person,
            // and the library can be read by then.
            options: [.authenticationRequired],
            icon: UNNotificationActionIcon(systemImageName: "arrowshape.turn.up.left"),
            textInputButtonTitle: String(localized: "Send"),
            textInputPlaceholder: String(localized: "Write back…")
        )
        return [category(reply, actions: [write]), category(words, actions: [])]
    }

    private static func category(_ identifier: String, actions: [UNNotificationAction]) -> UNNotificationCategory {
        #if os(iOS)
        // Shown instead of the words while the system hides previews. The
        // title has a name in it, so it stays hidden (no `hiddenPreviewsShowTitle`).
        return UNNotificationCategory(
            identifier: identifier, actions: actions, intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: String(localized: "There’s something new", table: "Recent"), options: []
        )
        #else
        return UNNotificationCategory(identifier: identifier, actions: actions, intentIdentifiers: [])
        #endif
    }

    /// Puts a notice into its category, with where an answer goes. Nothing
    /// changes while answering in place is off.
    static func apply(
        to note: UNMutableNotificationContent,
        for notice: SyncArrivalNotices.Notice,
        repliesEnabled: Bool = NotificationReplyFlag.isEnabled()
    ) {
        guard repliesEnabled else { return }
        guard let target = NotificationReplyTarget(notice: notice) else {
            note.categoryIdentifier = words
            return
        }
        note.categoryIdentifier = reply
        for (key, value) in target.userInfo { note.userInfo[key] = value }
    }
}
