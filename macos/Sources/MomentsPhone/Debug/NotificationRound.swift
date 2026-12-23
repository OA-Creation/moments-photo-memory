#if DEBUG
import Foundation
import MomentsCore
import SwiftData
import UserNotifications

/// The round on a real phone for answering from a notification
/// (the Mac starts the app with the argument). There is nobody to write to a
/// test app without iCloud, so it puts one synthetic chapter into its own
/// library and has the system deliver two notifications about it a little
/// later, by when the app is swiped away and the phone locked.
///
/// `-MomentsPhoneNotificationRound <seconds> -MomentsNotificationReply YES`,
/// only in the test app without iCloud: the real app's library and
/// notifications are never touched. The second argument is remembered, as
/// the launch the system makes for the answer has none.
enum NotificationRound {
    static let argument = "MomentsPhoneNotificationRound"
    static let texts = ["那天的海风还记得", "下次还想一起去"]

    static func memoryID(_ index: Int) -> String { "notification-round-memory-\(index)" }

    /// Nil unless this is the test app, on its own library, without iCloud
    /// (the synthetic chapter is in no share), and was asked.
    @MainActor
    static func delay(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        defaults: UserDefaults = .standard,
        launch: PhoneLaunch = .current,
        container: String? = SharingController.configuredContainerIdentifier
    ) -> TimeInterval? {
        guard bundleIdentifier?.hasSuffix(".dev") == true, launch.library == .own, container == nil else { return nil }
        let seconds: Double = defaults.double(forKey: argument)
        return seconds >= 1 ? seconds : nil
    }

    @MainActor
    static func seed(_ container: ModelContainer) throws {
        let context = ModelContext(container)
        let first: String = memoryID(0)
        guard try SyncModelCoding.find(Memory.self, #Predicate { $0.id == first }, in: context) == nil else { return }
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        let photo = MediaItem(id: "notification-round-photo", captureDate: day, width: 1200, height: 900)
        photo.tripID = "notification-round-trip"
        let trip = Trip(id: "notification-round-trip", name: "测试篇章", startDate: day, endDate: day, items: [photo])
        context.insert(trip)
        for (index, text) in texts.enumerated() {
            context.insert(Memory(id: memoryID(index), text: text, author: .partner, authorAccountID: "partner-synthetic", mediaItem: photo))
        }
        try context.save()
    }

    /// The same notifications the partner's words bring, but later.
    @MainActor
    static func requests(after delay: TimeInterval, repliesEnabled: Bool = NotificationReplyFlag.isEnabled()) -> [UNNotificationRequest] {
        texts.enumerated().map { index, text in
            let arrival = SyncArrival(kind: .memory, recordID: memoryID(index), memoryID: memoryID(index), text: text)
            let notice: SyncArrivalNotices.Notice = .single(arrival)
            let content: PartnerNotifier.Content = PartnerNotifier.content(for: notice, partner: AuthorNames.label(isOwn: false))
            let note = UNMutableNotificationContent()
            note.title = content.title
            note.body = content.body
            note.sound = .default
            let payload = PartnerNotifier.notificationPayload(for: content)
            note.userInfo = payload.userInfo
            note.threadIdentifier = payload.threadIdentifier
            NotificationCategories.apply(to: note, for: notice, repliesEnabled: repliesEnabled)
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay + Double(index) * 3, repeats: false)
            return UNNotificationRequest(identifier: PartnerNotifier.requestIdentifier(for: notice), content: note, trigger: trigger)
        }
    }

    private static let started = OneTime()

    /// Once per launch, when the pages are up.
    @MainActor
    static func startIfAsked(_ container: ModelContainer) {
        guard let seconds: TimeInterval = delay(), started.isFirst() else { return }
        guard NotificationReplyFlag.isEnabled() else {
            MomentsLog.notice(.sharing, "notification-round-needs-the-reply-button")
            return
        }
        Task { @MainActor in
            do {
                try seed(container)
                let center = UNUserNotificationCenter.current()
                guard try await center.requestAuthorization(options: [.alert, .sound]) else { return }
                for request in requests(after: seconds) { try await center.add(request) }
            } catch {
                MomentsLog.error(.sharing, "notification-round", error: error)
            }
        }
    }

    @MainActor
    private final class OneTime {
        private var isDone = false
        nonisolated init() {}
        func isFirst() -> Bool {
            defer { isDone = true }
            return !isDone
        }
    }
}
#endif
