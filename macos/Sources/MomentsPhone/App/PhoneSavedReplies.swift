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
        await savedReplies.tell { $0.answers(answer.notification) }
        await followUpReplies()
    }

    /// Looks after every line that is not out: what waits is tried again, and
    /// the notices about those that are over go. At every launch, return and
    /// refresh, and after each sync step. `syncingFirst`: gives what is in
    /// the library one pass to go out.
    func followUpReplies(syncingFirst: Bool = false) async {
        guard let session, session.allowsWidgetSnapshots, savedReplies.hasWork else { return }
        if syncingFirst { await session.syncOnce(within: Self.answerSyncBudget) }
        if savedReplies.hasWaiting { await session.fileNotificationReplies() }
        // Followed before looking: a step in between would be missed.
        followReplies()
        await savedReplies.look()
    }

    /// While something is on its way, looks again after each step of the
    /// sync: it may go out with the app open, when the network is back.
    private func followReplies() {
        guard !isFollowingReplies, savedReplies.hasWork, let sharing = session?.sharing else { return }
        isFollowingReplies = true
        withObservationTracking {
            _ = sharing.sync
            _ = sharing.ownSync
            _ = sharing.phase
            _ = sharing.knowsSharedChapters
            _ = sharing.hasReadSharedZones(since: .distantPast)
        } onChange: { [weak self] in
            Task { @MainActor in
                // The step is still being written down when this is called.
                try? await Task.sleep(for: .seconds(1))
                self?.isFollowingReplies = false
                await self?.followUpReplies()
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
                // The comment stays when the other person takes the memory away.
                guard let memory = try SyncModelCoding.find(Memory.self, #Predicate { $0.id == memoryID }, in: context) else { return false }
                guard let photo = memory.mediaItem else { return true }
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
