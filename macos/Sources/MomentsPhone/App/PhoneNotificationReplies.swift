import Foundation
import MomentsCore
import SwiftData
import UIKit

/// Lines written on a notification: first into a small file, then into the
/// library as an ordinary comment or daily reply, then out with the
/// ordinary sync. Every launch and every coming to the front goes through
/// what is still waiting.

extension NotificationReplyInbox {
    /// Beside the store. It does not move aside with it: each reply carries
    /// whose library it was written for.
    @MainActor
    init(library: PhoneLibrary) {
        self.init(folder: library.folder.appending(path: Self.folderName, directoryHint: .isDirectory))
    }
}

extension PhoneApp {
    /// How long one answer may wait for a sync pass before the system's
    /// time runs out; what is not sent by then goes with the next pass.
    static let answerSyncBudget: Duration = .seconds(15)

    /// Answers with time asked of the system, as a launch for a push does.
    func holdingOnToAnswer(_ answer: PhoneNotificationDelegate.Answer) async {
        let work: Task<Void, Never> = Task { @MainActor in await self.answer(answer) }
        let hold = BackgroundHold()
        hold.begin(named: "Moments answering") { work.cancel() }
        await work.value
        hold.end()
    }

    /// Keeps the words before anything can wait or fail, then opens the
    /// library (this launch may have been made for the answer alone).
    func answer(_ answer: PhoneNotificationDelegate.Answer) async {
        guard let replyLibrary else { return }
        let inbox = NotificationReplyInbox(library: replyLibrary)
        var inHand: NotificationReply?
        do {
            let kept: NotificationReply? = try inbox.keep(
                answer.text, for: answer.target, notification: answer.notification, library: replyLibrary.owner
            )
            guard kept != nil else { return }
        } catch {
            MomentsLog.error(.sharing, "notification-reply-not-kept", error: error)
            inHand = NotificationReplyInbox.reply(
                answer.text, for: answer.target, notification: answer.notification, library: replyLibrary.owner
            )
            guard inHand != nil else { return }
        }
        await reopenIfFailed()
        await start()
        await session?.fileNotificationReplies()
        if let inHand, await session?.fileInHand(inHand) != true {
            // The disk took neither: the words travel in the notice.
            let given = inbox.giveUp(inHand, .notSaved)
            tellUnsent(given.isOnDisk ? nil : given.reply)
        }
        guard !Task.isCancelled else { return }
        await session?.syncOnce(within: Self.answerSyncBudget)
        // What the pass brought may be what an answer was waiting for.
        guard !Task.isCancelled else { return }
        await session?.fileNotificationReplies()
    }
}

extension PhoneApp {
    /// The notice about words that were not sent was tapped.
    func openUnsentReply(carried: NotificationReply?) async {
        await reopenIfFailed()
        await start()
        session?.showUnsentReply(carried: carried)
    }
}

/// Time asked of the system for one piece of work, given back once.
@MainActor
private final class BackgroundHold {
    private var id: UIBackgroundTaskIdentifier = .invalid

    func begin(named name: String, onExpire: @escaping @MainActor () -> Void) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated {
                onExpire()
                self.end()
            }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

extension PhoneSession {
    /// Writes every waiting line into the library.
    func fileNotificationReplies() async {
        guard let inbox = notificationReplies else { return }
        let kept: [NotificationReply] = inbox.all()
        guard !kept.isEmpty else { return }
        if kept.contains(where: { $0.state == .waiting }) { await waitForSharingAnswer(within: .seconds(5)) }
        // Another account signed in: the words wait for their own library.
        guard allowsWidgetSnapshots else { return }
        let changed: [NotificationReply] = inbox.replay(library: libraryOwner) { file($0) }
        var given: [NotificationReply] = []
        for reply in changed {
            guard case .undeliverable(let reason) = reply.state else { continue }
            switch reason {
            case .targetGone: MomentsLog.notice(.sharing, "notification-reply-target-gone")
            case .notSaved: MomentsLog.notice(.sharing, "notification-reply-not-saved")
            }
            given.append(reply)
        }
        if !given.isEmpty { tellUnsent(nil) }
        // `given` too: a full disk may not have taken the new state.
        let unsent: [NotificationReply] = inbox.unsent(library: libraryOwner)
        unsentReplies.offer(unsent + given.filter { reply in !unsent.contains { $0.id == reply.id } })
    }

    /// Words the disk would not keep, straight into the library.
    func fileInHand(_ reply: NotificationReply) async -> Bool {
        await waitForSharingAnswer(within: .seconds(5))
        guard allowsWidgetSnapshots, reply.library == nil || reply.library == libraryOwner else { return false }
        return file(reply) == .filed
    }

    /// Whether something is still shared is known only once iCloud has
    /// answered; offline there is nothing to wait for.
    private func waitForSharingAnswer(within limit: Duration) async {
        guard let sharing else { return }
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now + limit
        while !isOffline, clock.now < deadline,
              isAsking || (status.connection == .connected && sharing.phase == .checking && sharing.lastErrorCode == nil) {
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
        }
    }

    private var replyShare: NotificationReplyReach.Share {
        guard let sharing, status.connection == .connected else { return .unknown }
        switch sharing.phase {
        case .unavailable, .checking, .signedOut: return .unknown
        case .notShared: return .ended
        case .invited, .shared:
            return .chapters(status.sharedTripIDs, isComplete: sharing.ownerSharesChosenChapters)
        }
    }

    /// The shared zone was read to its end since this launch.
    private var hasReadZone: Bool {
        guard let sync = sharing?.sync else { return false }
        return sync.lastSync != nil && !sync.isInitialFetch && !sync.catchingUp
    }

    /// What is missing may still be on its way into a library that fills.
    private var missing: NotificationReplyInbox.Outcome {
        guard sharing != nil else { return .targetGone }
        return NotificationReplyReach.missingIsGone(share: replyShare, hasReadZone: hasReadZone) ? .targetGone : .notYet
    }

    func file(_ reply: NotificationReply) -> NotificationReplyInbox.Outcome {
        do {
            switch reply.target {
            case .memory(let id): return try fileComment(reply, memoryID: id, parentID: nil)
            case .comment(let id, let memoryID): return try fileComment(reply, memoryID: memoryID, parentID: id)
            case .dailyMoment(let id): return try fileDailyReply(reply, momentID: id)
            }
        } catch {
            // Not read is not the same as not there.
            MomentsLog.error(.sharing, "notification-reply-not-read", error: error)
            return .notYet
        }
    }

    private func fileComment(
        _ reply: NotificationReply, memoryID: String, parentID: String?
    ) throws -> NotificationReplyInbox.Outcome {
        let context: ModelContext = container.mainContext
        let id: String = reply.id
        if try SyncModelCoding.find(Comment.self, #Predicate { $0.id == id }, in: context) != nil {
            // Written before the app was stopped, perhaps not yet handed to sync.
            sharing?.notePhoneSave(saved: [SyncRecordKey(.comment, id)], deleted: [])
            return .filed
        }
        guard let memory = try SyncModelCoding.find(Memory.self, #Predicate { $0.id == memoryID }, in: context) else { return missing }
        if let parentID, try SyncModelCoding.find(Comment.self, #Predicate { $0.id == parentID }, in: context) == nil { return missing }
        // The photo says whether the memory is still shared, and may come later.
        guard let photo = memory.mediaItem else { return missing }
        guard photo.deletedAt == nil, NotificationReplyReach.reaches(
            share: replyShare, isOwnPhoto: AuthorNames.isLocal(photo.ownerAccountID), chapterID: photo.trip?.id ?? photo.tripID
        ) else { return .targetGone }
        // Sealed since the notification came: nothing is written under words
        // this person cannot read yet. It goes in once both have written.
        guard !BlindBoxVisibility.shouldMask(memory, among: photo.writtenMemories, surface: .detail) else {
            return .notYet
        }
        let saved: PhoneComment? = actions.addComment(
            reply.text, to: memoryID, replyingTo: parentID, id: id, clearsDraft: false, now: reply.writtenAt
        )
        return saved == nil ? .notSaved : .filed
    }

    private func fileDailyReply(_ reply: NotificationReply, momentID: String) throws -> NotificationReplyInbox.Outcome {
        guard daily.isDailyCirclesEnabled else { return .notYet }
        // The daily store writes in contexts of its own.
        let context = ModelContext(container)
        let id: String = reply.id
        if try SyncModelCoding.find(DailyReply.self, #Predicate { $0.id == id }, in: context) != nil {
            sharing?.notePhoneSave(saved: [SyncRecordKey(.dailyReply, id)], deleted: [])
            return .filed
        }
        guard let moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context) else { return missing }
        let circleID: String = moment.circleID
        let isCouple: Bool = circleID.isEmpty || circleID == SyncModelCoding.coupleCircleID
        let circle: DailyCircle? = isCouple ? nil : try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == circleID }, in: context)
        guard moment.deletedAt == nil, NotificationReplyReach.reaches(
            share: replyShare, isCouple: isCouple, knowsCircle: circle != nil
        ) else { return .targetGone }
        return daily.addReply(momentID: momentID, text: reply.text, id: id, now: reply.writtenAt) == nil ? .notSaved : .filed
    }
}
