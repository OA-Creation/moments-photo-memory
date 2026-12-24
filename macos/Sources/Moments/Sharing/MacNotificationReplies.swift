// high-risk: sharing: a line written on a Mac notification: kept, put into the library once, and told about until it is out
import AppKit
import Foundation
import MomentsCore
import Observation
import SwiftData

/// Lines written on a Mac notification: first into a small file beside the
/// library, then into it as an ordinary comment or daily reply, then out
/// with the ordinary sync, which notices the save. The Mac's library belongs
/// to the Mac, not to an iCloud account, so the replies carry no mark.
@MainActor
final class MacNotificationReplies {
    static let shared = MacNotificationReplies()
    /// How long an answer may take to go out before the person is told that
    /// it is saved.
    static let savedNoticeDelay: Duration = .seconds(20)

    var inbox: NotificationReplyInbox?
    private var container: ModelContainer?
    var sharing: @MainActor () -> SharingController? = { SharingController.current }
    var isOnline: @MainActor () -> Bool = { NetworkStatus.shared.isOnline }
    var hasDelivered: @MainActor (SyncRecordKey) async -> Bool = { await SharingController.current?.hasDelivered($0) ?? false }
    /// Says that words are saved while they are not out.
    private(set) lazy var saved = SavedReplies(
        notices: .system,
        onTheWay: .shared,
        inbox: { [weak self] in self?.inbox },
        library: { nil },
        hasDelivered: { [weak self] in await self?.hasDelivered($0) ?? false },
        stillGoesOut: { [weak self] in self?.stillGoesOut($0) ?? true },
        recipient: { [weak self] in self?.recipient(of: $0) }
    )
    /// Takes the words to the library, and shows those that were not sent.
    private(set) lazy var unsent = UnsentReplies(
        notices: UnsentReplyCenter(),
        inbox: { [weak self] in self?.inbox },
        library: { nil },
        mayShow: { true }
    )
    /// What this Mac knows about sharing; nil while iCloud is still asked.
    var share: @MainActor () -> NotificationReplyReach.Share? = { MacNotificationReplies.readShare(SharingController.current) }
    var sharingLimit: Duration = .seconds(6)
    private var startSharing: (@MainActor () -> Void)?
    private var isFollowing = false
    private var isWatchingReturns = false

    /// At launch, before the library opens. Makes no folder: a disk that
    /// refuses one must not leave an answer without a place.
    func prepare() {
        guard inbox == nil else { return }
        let folder: URL = MomentsPersistence.defaultStoreFolder()
        inbox = NotificationReplyInbox(folder: folder.appending(path: NotificationReplyInbox.folderName, directoryHint: .isDirectory))
    }

    /// The library is open: what still waits goes in. `startSharing` is for
    /// a launch without a window, which nothing else starts it in. The task
    /// ends once that is done.
    @discardableResult
    func open(_ container: ModelContainer, startSharing: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        // Tests start this app with a library of their own; the real app's
        // notices and list are not theirs to clear.
        if self === Self.shared, TestDataIsolationGuard.isTestProcess { return nil }
        self.container = container
        self.startSharing = startSharing
        let first = Task { await lookAgain() }
        guard self === Self.shared, !isWatchingReturns else { return first }
        isWatchingReturns = true
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await MacNotificationReplies.shared.lookAgain() }
        }
        return first
    }

    /// Whether something is still shared is known only once iCloud has
    /// answered; offline there is nothing to wait for.
    private func waitForSharing() async {
        let clock = ContinuousClock()
        let start: ContinuousClock.Instant = clock.now
        while isOnline(), clock.now < start + sharingLimit, share() == nil {
            if clock.now > start + sharingLimit / 3 {
                startSharing?()
                startSharing = nil
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        // Offline too, so that the words go out when the network is back.
        if share() == nil { startSharing?() }
        startSharing = nil
    }

    // MARK: An answer

    /// The words are on disk when this returns, or in a notice if the disk
    /// refuses. The task takes them to the library, and ends when they are
    /// out or the notice came.
    @discardableResult
    func answer(_ text: String, to target: NotificationReplyTarget, notification: String) async -> Task<Void, Never>? {
        guard let inbox else {
            MomentsLog.notice(.sharing, "notification-reply-no-inbox")
            return nil
        }
        var kept: NotificationReply?
        var inHand: NotificationReply?
        do {
            kept = try inbox.keep(text, for: target, notification: notification, library: nil)
        } catch {
            MomentsLog.error(.sharing, "notification-reply-not-kept", error: error)
            inHand = NotificationReplyInbox.reply(text, for: target, notification: notification, library: nil)
            if let inHand {
                unsent.hold(inHand)
                await UnsentReplies.putAway(inHand, in: inbox, notices: unsent.notices)
                // Taken to the library while the notice was on its way.
                if unsent.isSettled(inHand.id) { unsent.notices.withdraw(carrying: inHand.id) }
            }
        }
        guard let id: String = (kept ?? inHand)?.id else { return nil }
        return Task {
            // No nap while the words go out.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Sending an answer")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            await fileWaiting()
            await tellSaved(id)
        }
    }

    /// The notice about words that were not sent was clicked (`opens`) or
    /// cleared, and is gone: what it carried is put away first.
    func unsentNotice(_ carried: NotificationReply?, opens: Bool) async {
        if let carried, let inbox, !unsent.isSettled(carried.id) {
            unsent.hold(carried)
            await UnsentReplies.putAway(carried, in: inbox, notices: unsent.notices)
        }
        guard opens else { return }
        unsent.show(carried?.id)
        await lookAgain()
    }

    /// The quiet notice, unless the words are out in time or will never go.
    private func tellSaved(_ id: String) async {
        guard let reply = inbox?.all().first(where: { $0.id == id }) else { return }
        if case .filed = reply.state, stillGoesOut(reply.recordKey) {
            // Noted first: the app may be quit while it goes out.
            saved.onTheWay.add(reply.recordKey)
            _ = await goesOut(reply.recordKey, within: Self.savedNoticeDelay)
        }
        await saved.tell { $0.id == id }
        follow()
        await saved.look()
    }

    private func goesOut(_ key: SyncRecordKey, within limit: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now + limit
        while true {
            if await hasDelivered(key) { return true }
            guard isOnline(), clock.now < deadline else { return false }
            do { try await Task.sleep(for: .seconds(1)) } catch { return false }
        }
    }

    // MARK: Later

    /// Puts in what waits and takes away the notices that are done: when the
    /// library opens and after each sync step.
    func lookAgain() async {
        guard container != nil else { return }
        // Also for a line already in the library: nothing else may start
        // sharing in a launch without a window, and it would never go out.
        if saved.hasWork { await waitForSharing() }
        await fileWaiting()
        // Followed before looking: a step in between would be missed.
        follow()
        await saved.look()
    }

    /// While something waits or is on its way, looks again after each step
    /// of the sync.
    private func follow() {
        guard !isFollowing, saved.hasWork, let sharing = sharing() else { return }
        isFollowing = true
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
                self?.isFollowing = false
                await self?.lookAgain()
            }
        }
    }

    // MARK: Into the library

    /// Takes every waiting line to the library, and shows what will not be sent.
    private func fileWaiting() async {
        guard container != nil else { return }
        await unsent.pass(waitUntilReady: { await waitForSharing() }, file: { (reply: NotificationReply) in
            let outcome: NotificationReplyInbox.Outcome = file(reply)
            switch outcome {
            case .targetGone: MomentsLog.notice(.sharing, "notification-reply-target-gone")
            case .notSaved: MomentsLog.notice(.sharing, "notification-reply-not-saved")
            case .filed, .notYet: break
            }
            return outcome
        })
    }

    static func readShare(_ sharing: SharingController?) -> NotificationReplyReach.Share? {
        guard let sharing else { return nil }
        guard sharing.accountProblem == nil else { return .unknown }
        switch sharing.phase {
        case .checking: return nil
        case .unavailable, .signedOut: return .unknown
        case .notShared: return .ended
        case .invited, .shared(isOwner: true):
            return .chapters(sharing.sharedTripIDs, isComplete: sharing.ownerSharesChosenChapters)
        case .shared(isOwner: false):
            return .chapters(sharing.effectiveSharedTripIDs, isComplete: sharing.knowsSharedChapters)
        }
    }

    /// What is missing may still be on its way here; then the words wait.
    private func missing(for reply: NotificationReply) -> NotificationReplyInbox.Outcome {
        let hasReadZone: Bool = sharing()?.hasReadSharedZones(since: reply.writtenAt) ?? false
        return NotificationReplyReach.missingIsGone(
            share: share() ?? .unknown, target: reply.target, hasReadZone: hasReadZone
        ) ? .targetGone : .notYet
    }

    /// Each try has a context of its own, so a save that fails leaves
    /// nothing behind for a later save to take along.
    func file(_ reply: NotificationReply) -> NotificationReplyInbox.Outcome {
        guard let container else { return .notYet }
        let context = ModelContext(container)
        do {
            switch reply.target {
            case .memory(let id): return try fileComment(reply, memoryID: id, parentID: nil, in: context)
            case .comment(let id, let memoryID): return try fileComment(reply, memoryID: memoryID, parentID: id, in: context)
            case .dailyMoment(let id): return try fileDailyReply(reply, momentID: id, in: context)
            }
        } catch {
            // Not read is not the same as not there.
            MomentsLog.error(.sharing, "notification-reply-not-read", error: error)
            return .notYet
        }
    }

    private func fileComment(
        _ reply: NotificationReply, memoryID: String, parentID: String?, in context: ModelContext
    ) throws -> NotificationReplyInbox.Outcome {
        let id: String = reply.id
        if try SyncModelCoding.find(Comment.self, #Predicate { $0.id == id }, in: context) != nil { return .filed }
        guard let memory = try SyncModelCoding.find(Memory.self, #Predicate { $0.id == memoryID }, in: context) else { return missing(for: reply) }
        if let parentID, try SyncModelCoding.find(Comment.self, #Predicate { $0.id == parentID }, in: context) == nil { return missing(for: reply) }
        guard let photo = memory.mediaItem else { return missing(for: reply) }
        guard isReached(photo) else { return .targetGone }
        // Sealed since the notification came: it goes in once both have written.
        guard !BlindBoxVisibility.shouldMask(memory, among: photo.writtenMemories, surface: .detail) else { return .notYet }
        context.insert(Comment(
            id: id, memoryID: memoryID, parentCommentID: parentID, text: reply.text,
            authorAccountID: MomentsAccount.localID, createdAt: reply.writtenAt, updatedAt: reply.writtenAt
        ))
        do {
            try context.save()
        } catch {
            MomentsLog.error(.sharing, "notification-reply-refused", error: error)
            return .notSaved
        }
        return .filed
    }

    private func fileDailyReply(
        _ reply: NotificationReply, momentID: String, in context: ModelContext
    ) throws -> NotificationReplyInbox.Outcome {
        guard DailyCirclesFlag.isEnabled else { return .notYet }
        let id: String = reply.id
        if try SyncModelCoding.find(DailyReply.self, #Predicate { $0.id == id }, in: context) != nil { return .filed }
        guard let moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context) else { return missing(for: reply) }
        guard try isReached(moment, in: context) else { return .targetGone }
        context.insert(DailyReply(
            id: id, dailyMomentID: momentID, authorAccountID: MomentsAccount.localID,
            authorDisplayName: AuthorNames.label(isOwn: true), text: reply.text,
            createdAt: reply.writtenAt, updatedAt: reply.writtenAt
        ))
        do {
            try context.save()
        } catch {
            MomentsLog.error(.sharing, "notification-reply-refused", error: error)
            return .notSaved
        }
        return .filed
    }

    private func isReached(_ photo: MediaItem) -> Bool {
        photo.deletedAt == nil && NotificationReplyReach.reaches(
            share: share() ?? .unknown, isOwnPhoto: AuthorNames.isLocal(photo.ownerAccountID), chapterID: photo.trip?.id ?? photo.tripID
        )
    }

    private func isReached(_ moment: DailyMoment, in context: ModelContext) throws -> Bool {
        let group: DailyCircle? = try smallGroup(of: moment, in: context)
        return moment.deletedAt == nil && NotificationReplyReach.reaches(
            share: share() ?? .unknown, isCouple: isForCouple(moment), knowsCircle: group != nil
        )
    }

    /// Whether this comment or daily reply is here and what it answers is
    /// still shared; what cannot be read is taken to be.
    func stillGoesOut(_ key: SyncRecordKey) -> Bool {
        guard let container else { return true }
        let context = ModelContext(container)
        let id: String = key.id
        do {
            switch key.type {
            case .comment:
                guard let comment = try SyncModelCoding.find(Comment.self, #Predicate { $0.id == id }, in: context) else { return false }
                let memoryID: String = comment.memoryID
                guard let memory = try SyncModelCoding.find(Memory.self, #Predicate { $0.id == memoryID }, in: context) else { return false }
                return memory.mediaItem.map(isReached) ?? true
            case .dailyReply:
                guard let reply = try SyncModelCoding.find(DailyReply.self, #Predicate { $0.id == id }, in: context) else { return false }
                let momentID: String = reply.dailyMomentID
                guard let moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context) else { return false }
                return try isReached(moment, in: context)
            default:
                return false
            }
        } catch {
            return true
        }
    }

    /// The other person, or the small group by its name; nil when unknown.
    func recipient(of target: NotificationReplyTarget) -> String? {
        guard case .dailyMoment(let id) = target else { return AuthorNames.label(isOwn: false) }
        guard let container else { return nil }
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
