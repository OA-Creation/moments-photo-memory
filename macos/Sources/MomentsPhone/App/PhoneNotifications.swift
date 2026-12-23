import Foundation
import MomentsCore
import UserNotifications

/// Opens the page a notification is about when it is tapped: a memory the
/// other person wrote (`PartnerNotifier` puts its id in the notification)
/// opens its photo inside its chapter. A line written on the notification
/// goes to `PhoneApp.answer`, and no page opens.
final class PhoneNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    /// What was written on a notification, and on which one.
    struct Answer: Equatable, Sendable {
        let text: String
        let target: NotificationReplyTarget
        /// One delivered notification: its request and when it came.
        let notification: String
    }

    enum Response: Equatable, Sendable {
        case open(PageLink)
        case answer(Answer)
        /// The notice about words that were not sent, which it may carry.
        case unsent(NotificationReply?)
        /// That notice was cleared away unopened, with the words it carried.
        case cleared(NotificationReply)
    }

    private let open: @MainActor (PageLink) -> Void
    private let answer: @MainActor (Answer) async -> Void
    private let unsent: @MainActor (NotificationReply?, _ opens: Bool) async -> Void

    init(
        open: @escaping @MainActor (PageLink) -> Void,
        answer: @escaping @MainActor (Answer) async -> Void,
        unsent: @escaping @MainActor (NotificationReply?, _ opens: Bool) async -> Void
    ) {
        self.open = open
        self.answer = answer
        self.unsent = unsent
    }

    /// While the app is on screen nothing is shown over it. A notice that
    /// carries words still goes to the list: the system drops one that is
    /// neither shown nor listed, and the words with it.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        Self.presentation(of: notification.request.content.userInfo)
    }

    static func presentation(of userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        UnsentReplyNotice.carried(in: userInfo) == nil ? [] : .list
    }

    /// The system may stop the app once this returns, so an answer is waited for.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let notification: UNNotification = response.notification
        switch Self.reading(
            action: response.actionIdentifier,
            text: (response as? UNTextInputNotificationResponse)?.userText,
            userInfo: notification.request.content.userInfo,
            notification: "\(notification.request.identifier)|\(notification.date.timeIntervalSince1970)"
        ) {
        case .open(let link): await open(link)
        case .answer(let words): await answer(words)
        case .unsent(let carried): await unsent(carried, true)
        case .cleared(let carried): await unsent(carried, false)
        case nil: break
        }
    }

    static func reading(action: String, text: String?, userInfo: [AnyHashable: Any], notification: String) -> Response? {
        guard action != UNNotificationDismissActionIdentifier else {
            return UnsentReplyNotice.carried(in: userInfo).map(Response.cleared)
        }
        guard action == NotificationCategories.replyAction else {
            if UnsentReplyNotice.isOne(userInfo) { return .unsent(UnsentReplyNotice.carried(in: userInfo)) }
            return PageLink(notification: userInfo).map(Response.open)
        }
        guard let text, let target = NotificationReplyTarget(notification: userInfo) else { return nil }
        return .answer(Answer(text: text, target: target, notification: notification))
    }
}
