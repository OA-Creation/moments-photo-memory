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
    /// out by now, was deleted since, or will never go.
    func tellSaved(_ answer: PhoneNotificationDelegate.Answer) async {
        guard let replyLibrary else { return }
        let kept: [NotificationReply] = NotificationReplyInbox(library: replyLibrary).all().filter { $0.answers(answer.notification) }
        for reply in kept {
            let key: SyncRecordKey = reply.recordKey
            switch reply.state {
            case .undeliverable:
                continue
            case .waiting:
                // A network alone may not send these: another account is
                // signed in, the library is closed, or the memory is sealed.
                repliesOnTheWay.add(key)
                await savedReplyNotices.post(SavedReplyNotice(key: key, recipient: nil))
            case .filed:
                guard let session, session.stillGoesOut(key) else { continue }
                if await session.hasDelivered(key) {
                    savedReplyNotices.withdraw([key])
                    repliesOnTheWay.remove([key])
                } else {
                    repliesOnTheWay.add(key)
                    await savedReplyNotices.post(SavedReplyNotice(key: key, recipient: session.recipient(of: reply.target)))
                }
            }
        }
        followReplies()
    }

    /// Takes away the notices about lines iCloud has now, and about lines
    /// that will not go out: deleted here, no longer shared, or shown as not
    /// sent. `syncingFirst`: gives them one pass to go out.
    func withdrawSentReplyNotices(syncingFirst: Bool = false) async {
        guard let session, session.allowsWidgetSnapshots, !repliesOnTheWay.keys.isEmpty else { return }
        if syncingFirst { await session.syncOnce(within: Self.answerSyncBudget) }
        let waiting: Set<String> = Set((session.notificationReplies?.all() ?? []).filter { $0.state == .waiting }.map(\.id))
        var done: [SyncRecordKey] = []
        for key in repliesOnTheWay.keys where !waiting.contains(key.id) {
            let isOut: Bool = await session.hasDelivered(key)
            if isOut || !session.stillGoesOut(key) { done.append(key) }
        }
        savedReplyNotices.withdraw(done)
        repliesOnTheWay.remove(done)
        followReplies()
    }

    /// While something is on its way, looks again after each step of the
    /// sync: it may go out with the app open, when the network is back.
    func followReplies() {
        guard !isFollowingReplies, !repliesOnTheWay.keys.isEmpty, let sharing = session?.sharing else { return }
        isFollowingReplies = true
        withObservationTracking {
            _ = sharing.sync
            _ = sharing.ownSync
            _ = sharing.phase
        } onChange: { [weak self] in
            Task { @MainActor in
                // The step is still being written down when this is called.
                try? await Task.sleep(for: .seconds(1))
                self?.isFollowingReplies = false
                await self?.withdrawSentReplyNotices()
            }
        }
    }
}

extension PhoneSession {
    func hasDelivered(_ key: SyncRecordKey) async -> Bool {
        await sharing?.hasDelivered(key) ?? false
    }

    /// Whether this comment or daily reply is in the library and what it
    /// answers is still shared. While that is not known, it is taken to be.
    func stillGoesOut(_ key: SyncRecordKey) -> Bool {
        let context = ModelContext(container)
        let id: String = key.id
        do {
            switch key.type {
            case .comment:
                guard let comment = try SyncModelCoding.find(Comment.self, #Predicate { $0.id == id }, in: context) else { return false }
                let memoryID: String = comment.memoryID
                guard let photo = try SyncModelCoding.find(Memory.self, #Predicate { $0.id == memoryID }, in: context)?.mediaItem else { return true }
                return photo.deletedAt == nil && NotificationReplyReach.reaches(
                    share: replyShare, isOwnPhoto: AuthorNames.isLocal(photo.ownerAccountID), chapterID: photo.trip?.id ?? photo.tripID
                )
            case .dailyReply:
                guard let reply = try SyncModelCoding.find(DailyReply.self, #Predicate { $0.id == id }, in: context) else { return false }
                let momentID: String = reply.dailyMomentID
                guard let moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context) else { return false }
                let circle: DailyCircle? = try smallGroup(of: moment, in: context)
                return moment.deletedAt == nil && NotificationReplyReach.reaches(
                    share: replyShare, isCouple: isForCouple(moment), knowsCircle: circle != nil
                )
            default:
                return false
            }
        } catch {
            // Not read is not the same as not there.
            return true
        }
    }

    /// The other person, or the small group by its name; nil when unknown.
    func recipient(of target: NotificationReplyTarget) -> String? {
        guard case .dailyMoment(let id) = target else { return AuthorNames.label(isOwn: false) }
        let context = ModelContext(container)
        guard let moment = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == id }, in: context) else { return nil }
        guard !isForCouple(moment) else { return AuthorNames.label(isOwn: false) }
        let name: String? = (try? smallGroup(of: moment, in: context))?.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    private func isForCouple(_ moment: DailyMoment) -> Bool {
        moment.circleID.isEmpty || moment.circleID == SyncModelCoding.coupleCircleID
    }

    private func smallGroup(of moment: DailyMoment, in context: ModelContext) throws -> DailyCircle? {
        guard !isForCouple(moment) else { return nil }
        let circleID: String = moment.circleID
        return try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == circleID }, in: context)
    }
}
