import Foundation
import MomentsCore
import UserNotifications

/// Opens the page a notification is about when it is tapped: a memory the
/// other person wrote (`PartnerNotifier` puts its id in the notification)
/// opens its photo inside its chapter.
final class PhoneNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    private let open: @MainActor (PageLink) -> Void

    init(open: @escaping @MainActor (PageLink) -> Void) {
        self.open = open
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let link = PageLink(notification: response.notification.request.content.userInfo) else { return }
        await open(link)
    }
}
