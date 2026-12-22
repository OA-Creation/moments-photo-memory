import Foundation
import MomentsCore
import Observation
import UserNotifications

/// Lines written on a notification that will not be sent, shown one at a
/// time. Copying one or letting it go is the only way it disappears; closed,
/// it comes back the next time the app is opened.
@MainActor
@Observable
final class PhoneUnsentReplies {
    private(set) var shown: NotificationReply?
    @ObservationIgnored private var isClosed = false
    #if DEBUG
    @ObservationIgnored private var offeredSample = false
    #endif

    /// Shows the oldest unless one is open or was closed on this visit.
    func offer(_ unsent: [NotificationReply]) {
        guard !isClosed, shown == nil else { return }
        shown = unsent.first
    }

    func show(_ reply: NotificationReply?) {
        isClosed = false
        shown = reply ?? shown
    }

    func close() {
        isClosed = true
        shown = nil
    }

    func letGo() {
        shown = nil
    }

    /// The app left the screen: the next visit shows again what was closed.
    func cameBackLater() {
        isClosed = false
    }

    #if DEBUG
    /// `-MomentsPhoneDebugUnsentReply targetGone` (or `notSaved`), for the
    /// tour and UI tests; once per launch.
    func offerDebugSample() {
        guard !offeredSample, let reason = UserDefaults.standard.string(forKey: "MomentsPhoneDebugUnsentReply").flatMap(NotificationReply.Reason.init),
              let reply = NotificationReplyInbox.reply("下次一定带", for: .memory(id: "gone"), notification: "sample", library: nil) else { return }
        offeredSample = true
        offer([NotificationReplyInbox(folder: .temporaryDirectory.appending(path: "UnsentSample")).giveUp(reply, reason).reply])
    }
    #endif
}

extension PhoneSession {
    /// The notice was tapped. Words it carried go to disk now, if there is
    /// room again: the system lets go of a tapped notice.
    func showUnsentReply(carried: NotificationReply?) {
        guard allowsWidgetSnapshots else { return }
        if let carried {
            guard carried.library == nil || carried.library == libraryOwner else { return tellUnsent(carried) }
            unsentReplies.show(notificationReplies?.giveUp(carried, .notSaved).reply ?? carried)
        } else {
            unsentReplies.show(notificationReplies?.unsent(library: libraryOwner).first)
        }
    }

    func closeUnsentReply() {
        guard let shown = unsentReplies.shown else { return }
        // Still nowhere but in the open sheet: back into a notice.
        if let inbox = notificationReplies, !inbox.all().contains(where: { $0.id == shown.id }) {
            tellUnsent(shown)
        }
        unsentReplies.close()
    }

    /// Copied, or not wanted any more.
    func letGoOfUnsentReply(_ reply: NotificationReply) {
        notificationReplies?.discard(id: reply.id)
        unsentReplies.letGo()
        if notificationReplies?.unsent(library: libraryOwner).isEmpty == true { UnsentReplyNotice.withdraw() }
    }

    /// Once the sheet is gone: the next one, unless this one was only closed.
    func offerNextUnsentReply() {
        unsentReplies.offer(notificationReplies?.unsent(library: libraryOwner) ?? [])
    }
}

/// The notice that a line was not sent. It never shows the words, which may
/// be read on a locked phone.
enum UnsentReplyNotice {
    static let identifier = "moments.reply.unsent"
    private static let key = "unsentReply"

    static func request(carrying reply: NotificationReply?) -> UNNotificationRequest {
        let note = UNMutableNotificationContent()
        note.title = String(localized: "This didn’t send, but your words are safe", table: "Recent")
        note.userInfo = [key: reply.flatMap { try? JSONEncoder().encode($0) } ?? Data()]
        // Words travelling in a notice are never replaced by the next one.
        let id: String = reply.map { "\(identifier).\($0.id)" } ?? identifier
        return UNNotificationRequest(identifier: id, content: note, trigger: nil)
    }

    @MainActor
    static func post(carrying reply: NotificationReply?) {
        UNUserNotificationCenter.current().add(request(carrying: reply)) { @Sendable (error: Error?) in
            if let error { MomentsLog.error(.sharing, "notification-reply-notice", error: error) }
        }
    }

    @MainActor
    static func withdraw() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    static func isOne(_ userInfo: [AnyHashable: Any]) -> Bool { userInfo[key] is Data }

    static func carried(in userInfo: [AnyHashable: Any]) -> NotificationReply? {
        (userInfo[key] as? Data).flatMap { try? JSONDecoder().decode(NotificationReply.self, from: $0) }
    }
}
