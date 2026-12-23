// high-risk: sharing: says that words from a notification are safe, and when they are out
import Foundation
import MomentsCore
import SwiftData

/// Lines written on a notification that wait for a network: the quiet
/// notice that they are saved, and taking it away once they are out.
extension PhoneApp {
    /// How long an answer may take before the notice comes anyway: the
    /// system gives a launch for an answer about 30 seconds.
    static let savedNoticeDelay: Duration = .seconds(20)

    /// The notice for what was written on this notification, unless it is
    /// out by now or will never go.
    func tellSaved(_ answer: PhoneNotificationDelegate.Answer) async {
        guard let replyLibrary else { return }
        let kept: [NotificationReply] = NotificationReplyInbox(library: replyLibrary).all().filter { $0.answers(answer.notification) }
        for reply in kept {
            if case .undeliverable = reply.state { continue }
            if reply.state != .waiting, await session?.hasDelivered(reply.recordKey) == true {
                savedReplyNotices.withdraw([reply.recordKey])
            } else {
                await savedReplyNotices.post(SavedReplyNotice(key: reply.recordKey, recipient: recipient(of: reply.target)))
            }
        }
    }

    private func recipient(of target: NotificationReplyTarget) -> String? {
        guard case .dailyMoment(let id) = target else { return AuthorNames.label(isOwn: false) }
        return session?.recipientOfDailyMoment(id)
    }

    /// Takes away the notices about lines iCloud has now, and about lines
    /// that will not go out: deleted here, or shown as not sent.
    /// `syncingFirst`: gives what they are about one pass to go out.
    func withdrawSentReplyNotices(syncingFirst: Bool = false) async {
        guard let session, session.allowsWidgetSnapshots else { return }
        let shown: [SyncRecordKey] = await savedReplyNotices.shown()
        guard !shown.isEmpty else { return }
        if syncingFirst { await session.syncOnce(within: Self.answerSyncBudget) }
        let waiting: Set<String> = Set((session.notificationReplies?.all() ?? []).filter { $0.state == .waiting }.map(\.id))
        var done: [SyncRecordKey] = []
        for key in shown where !waiting.contains(key.id) {
            let isOut: Bool = await session.hasDelivered(key)
            if isOut || !session.holdsReply(key) { done.append(key) }
        }
        savedReplyNotices.withdraw(done)
    }
}

extension PhoneSession {
    func hasDelivered(_ key: SyncRecordKey) async -> Bool {
        await sharing?.hasDelivered(key) ?? false
    }

    /// Whether the library has this comment or daily reply. A library that
    /// cannot be read is not one without it.
    func holdsReply(_ key: SyncRecordKey) -> Bool {
        let context = ModelContext(container)
        let id: String = key.id
        do {
            switch key.type {
            case .comment: return try SyncModelCoding.find(Comment.self, #Predicate { $0.id == id }, in: context) != nil
            case .dailyReply: return try SyncModelCoding.find(DailyReply.self, #Predicate { $0.id == id }, in: context) != nil
            default: return false
            }
        } catch {
            return true
        }
    }

    /// The other person, or the small group by its name; nil when unknown.
    func recipientOfDailyMoment(_ id: String) -> String? {
        let context = ModelContext(container)
        guard let moment = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == id }, in: context) else { return nil }
        let circleID: String = moment.circleID
        guard !circleID.isEmpty, circleID != SyncModelCoding.coupleCircleID else { return AuthorNames.label(isOwn: false) }
        let circle = try? SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == circleID }, in: context)
        guard let name = circle?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }
}
