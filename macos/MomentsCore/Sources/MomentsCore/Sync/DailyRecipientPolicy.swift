// high-risk: sharing: default recipient 30-minute fallback policy and 5-second undo-send state machine
import Foundation

/// A selectable send target for a daily photo share.
public enum DailyRecipient: Hashable, Codable, Sendable {
    /// The two-person couple stream (`moments-shared`).
    case couple
    /// A friend or small-group circle (`moments-circle-<id>`).
    case circle(id: String)
    /// Save locally to this person's own library without sending to anyone.
    case onlyMe
}

/// Pure policy governing the default recipient for daily photo shares
/// (2026-12-15 owner decision):
/// - First send defaults to `.couple` ("我们俩").
/// - Remembers the previous recipient(s) for 30 minutes (`rememberWindowSeconds`)
///   so consecutive sends during a hangout stay one tap.
/// - After 30 minutes or on cold launch, falls back safely to `.couple` so a
///   private photo taken later is never accidentally sent to a friend group.
/// - When `.onlyMe` is selected, the send button morphs from paper plane to `✓`.
public enum DailyRecipientPolicy {
    /// 30-minute memory window (1,800 seconds).
    public static let rememberWindowSeconds: TimeInterval = 30 * 60

    /// The last completed send remembered in memory/storage.
    public struct Memory: Equatable, Codable, Sendable {
        public var recipients: [DailyRecipient]
        public var sentAt: Date

        public init(recipients: [DailyRecipient], sentAt: Date) {
            self.recipients = recipients
            self.sentAt = sentAt
        }
    }

    /// Inputs needed to resolve the default recipient(s) when opening the
    /// quick-send composer.
    public struct Context: Equatable, Sendable {
        public var hasPartnerShare: Bool
        public var availableCircleIDs: Set<String>
        public var isColdLaunch: Bool
        public var lastSend: Memory?
        public var now: Date

        public init(
            hasPartnerShare: Bool,
            availableCircleIDs: Set<String> = [],
            isColdLaunch: Bool = false,
            lastSend: Memory? = nil,
            now: Date
        ) {
            self.hasPartnerShare = hasPartnerShare
            self.availableCircleIDs = availableCircleIDs
            self.isColdLaunch = isColdLaunch
            self.lastSend = lastSend
            self.now = now
        }
    }

    public enum FallbackReason: Equatable, Sendable {
        case firstSend
        case expired
        case coldLaunch
        case previousUnavailable
    }

    public enum Resolution: Equatable, Sendable {
        /// Within the 30-minute window on a warm session with valid targets.
        case remembered([DailyRecipient])
        /// Safely fell back to the couple stream ("我们俩").
        case fallbackToCouple(reason: FallbackReason)
        /// No couple share exists yet and no valid remembered circle applies:
        /// tapping Send opens the recipient picker (invite / system share card).
        case needsRecipientSelection

        public var recipients: [DailyRecipient] {
            switch self {
            case .remembered(let list): return list
            case .fallbackToCouple: return [.couple]
            case .needsRecipientSelection: return []
            }
        }
    }

    /// Resolves the default recipient selection for a new quick-send session.
    public static func resolveDefault(context: Context) -> Resolution {
        func fallback(_ reason: FallbackReason) -> Resolution {
            context.hasPartnerShare ? .fallbackToCouple(reason: reason) : .needsRecipientSelection
        }

        if context.isColdLaunch {
            return fallback(.coldLaunch)
        }
        guard let last = context.lastSend else {
            return fallback(.firstSend)
        }
        let elapsed = context.now.timeIntervalSince(last.sentAt)
        // Guard against clock skew (negative elapsed) and >= 30 minutes.
        if elapsed < 0 || !(elapsed < rememberWindowSeconds) {
            return fallback(.expired)
        }
        let valid = validSharedTargets(
            in: last.recipients,
            hasPartnerShare: context.hasPartnerShare,
            availableCircleIDs: context.availableCircleIDs
        )
        guard !valid.isEmpty else {
            return fallback(.previousUnavailable)
        }
        return .remembered(valid)
    }

    /// Filters and deduplicates recipients while preserving order for fan-out.
    /// If any valid shared target is present, `.onlyMe` is stripped; if only
    /// `.onlyMe` was selected, returns `[.onlyMe]`.
    public static func fanOutTargets(
        for recipients: [DailyRecipient],
        hasPartnerShare: Bool,
        availableCircleIDs: Set<String>
    ) -> [DailyRecipient] {
        let shared = validSharedTargets(
            in: recipients,
            hasPartnerShare: hasPartnerShare,
            availableCircleIDs: availableCircleIDs
        )
        if !shared.isEmpty { return shared }
        return recipients.contains(.onlyMe) ? [.onlyMe] : []
    }

    /// True when the top-right action button should morph from terracotta paper
    /// plane to a checkmark (`✓`) because the photo is saved privately only.
    public static func showsCheckmarkInsteadOfPaperPlane(for recipients: [DailyRecipient]) -> Bool {
        !recipients.isEmpty && recipients.allSatisfy { $0 == .onlyMe }
    }

    private static func validSharedTargets(
        in recipients: [DailyRecipient],
        hasPartnerShare: Bool,
        availableCircleIDs: Set<String>
    ) -> [DailyRecipient] {
        var seen = Set<DailyRecipient>()
        var result: [DailyRecipient] = []
        for recipient in recipients {
            switch recipient {
            case .couple:
                guard hasPartnerShare else { continue }
            case .circle(let id):
                guard availableCircleIDs.contains(id) else { continue }
            case .onlyMe:
                continue
            }
            if seen.insert(recipient).inserted {
                result.append(recipient)
            }
        }
        return result
    }
}

/// Pure client-side 5-second true-undo state machine for daily photo sends
/// (2026-12-15 owner decision).
///
/// Key invariants:
/// - While in `.countdown`, zero network bytes are sent and zero pushes fire.
/// - Countdown timing uses monotonic seconds (`monotonicNow`), making the
///   5-second window immune to NTP or manual wall-clock changes; if a caller
///   ever passes a rolled-back monotonic timestamp (`monotonicNow < enqueuedMonotonic`),
///   the countdown closes safely by committing rather than stalling forever.
/// - Enqueuing a second draft while a previous draft is still in countdown
///   immediately flushes the previous draft (`.dispatchUpload(prev)`) and
///   starts the countdown for the new draft, so rapid consecutive sends never
///   silently drop a photo.
/// - Every post-enqueue action carries `draftID` and multiple in-flight
///   committing drafts are tracked independently, so an async callback for an
///   earlier draft can never corrupt a newer draft's state.
/// - Pressing Undo at or after the deadline returns both
///   `.dispatchUpload(draft)` and `.alreadyCommittingCannotUndo(draftID:)` so
///   the upload always starts and the UI always gets explicit feedback.
public struct DailyUndoSendStateMachine: Equatable, Sendable {
    public static let undoWindowSeconds: TimeInterval = 5.0

    public struct PendingDraft: Equatable, Codable, Sendable {
        public let id: String
        public let recipients: [DailyRecipient]
        public let remarkText: String
        public let placeName: String?
        public let queuedAt: Date
        public let enqueuedMonotonic: TimeInterval
        public let deadlineMonotonic: TimeInterval

        public init(
            id: String,
            recipients: [DailyRecipient],
            remarkText: String,
            placeName: String? = nil,
            queuedAt: Date,
            enqueuedMonotonic: TimeInterval,
            windowSeconds: TimeInterval = DailyUndoSendStateMachine.undoWindowSeconds
        ) {
            self.id = id
            self.recipients = recipients
            self.remarkText = remarkText
            self.placeName = placeName
            self.queuedAt = queuedAt
            self.enqueuedMonotonic = enqueuedMonotonic
            self.deadlineMonotonic = enqueuedMonotonic + max(0, windowSeconds)
        }
    }

    public enum Outcome: Equatable, Sendable {
        case cancelled(PendingDraft)
        case committed(PendingDraft)
        case failed(PendingDraft, reason: String)
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case countdown(PendingDraft)
        case cancelled(PendingDraft)
        case committing(PendingDraft)
        case committed(PendingDraft)
        case failed(PendingDraft, reason: String)
    }

    public enum Event: Equatable, Sendable {
        case enqueue(
            id: String,
            recipients: [DailyRecipient],
            remarkText: String,
            placeName: String?,
            at: Date,
            monotonicNow: TimeInterval
        )
        case tick(monotonicNow: TimeInterval)
        case undo(draftID: String, monotonicNow: TimeInterval)
        case commitImmediately(draftID: String)
        case markCommitted(draftID: String)
        case markFailed(draftID: String, reason: String)
        case reset
    }

    public enum SideEffect: Equatable, Sendable {
        case startCountdown(draft: PendingDraft, duration: TimeInterval)
        case restoreDraft(PendingDraft)
        case dispatchUpload(PendingDraft)
        case alreadyCommittingCannotUndo(draftID: String)
        case rejectedInvalidRecipients(draftID: String)
    }

    public let windowSeconds: TimeInterval
    /// The single draft currently in its 5-second local undo window, if any.
    public private(set) var activeCountdown: PendingDraft?
    /// Drafts that have passed the undo gate and are uploading asynchronously,
    /// keyed by `draft.id`.
    public private(set) var committingDrafts: [String: PendingDraft] = [:]
    /// Draft IDs that already completed committing in this session so late
    /// `.undo(draftID:)` taps still receive `.alreadyCommittingCannotUndo`.
    public private(set) var committedDraftIDs: Set<String> = []
    /// Most recent terminal outcome (`cancelled`, `committed`, or `failed`).
    public private(set) var lastOutcome: Outcome?

    /// Summary phase prioritizing the active countdown, then the earliest
    /// committing draft, then the last terminal outcome.
    public var phase: Phase {
        if let activeCountdown {
            return .countdown(activeCountdown)
        }
        if let earliestCommitting = committingDrafts.values.min(by: { lhs, rhs in
            if lhs.enqueuedMonotonic != rhs.enqueuedMonotonic {
                return lhs.enqueuedMonotonic < rhs.enqueuedMonotonic
            }
            return lhs.id < rhs.id
        }) {
            return .committing(earliestCommitting)
        }
        switch lastOutcome {
        case .cancelled(let draft): return .cancelled(draft)
        case .committed(let draft): return .committed(draft)
        case .failed(let draft, let reason): return .failed(draft, reason: reason)
        case nil: return .idle
        }
    }

    public init(windowSeconds: TimeInterval = DailyUndoSendStateMachine.undoWindowSeconds) {
        self.windowSeconds = max(0, windowSeconds)
    }

    /// Remaining undo time in seconds for `activeCountdown`, clamped to
    /// `[0, windowSeconds]`. Returns `0` if `monotonicNow` jumps backward
    /// before `enqueuedMonotonic`.
    public func remainingSeconds(monotonicNow: TimeInterval) -> TimeInterval {
        guard let draft = activeCountdown else { return 0 }
        if monotonicNow < draft.enqueuedMonotonic { return 0 }
        let remaining = draft.deadlineMonotonic - monotonicNow
        return min(windowSeconds, max(0, remaining))
    }

    /// Normalized countdown progress from `1.0` (just queued) down to `0.0`.
    public func remainingProgress(monotonicNow: TimeInterval) -> Double {
        guard windowSeconds > 0 else { return 0 }
        return remainingSeconds(monotonicNow: monotonicNow) / windowSeconds
    }

    @discardableResult
    public mutating func handle(_ event: Event) -> [SideEffect] {
        switch event {
        case .enqueue(let id, let recipients, let remarkText, let placeName, let at, let monotonicNow):
            let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            let sharedRecipients = Self.sharedUploadRecipients(from: recipients)
            guard !trimmedID.isEmpty, !sharedRecipients.isEmpty else {
                return [.rejectedInvalidRecipients(draftID: id)]
            }

            var effects: [SideEffect] = []
            // Rapid consecutive send: flush the previous countdown draft
            // immediately instead of dropping it.
            if let previous = activeCountdown {
                activeCountdown = nil
                committingDrafts[previous.id] = previous
                effects.append(.dispatchUpload(previous))
            }

            let draft = PendingDraft(
                id: trimmedID,
                recipients: sharedRecipients,
                remarkText: remarkText,
                placeName: placeName,
                queuedAt: at,
                enqueuedMonotonic: monotonicNow,
                windowSeconds: windowSeconds
            )
            if windowSeconds == 0 {
                committingDrafts[draft.id] = draft
                effects.append(.dispatchUpload(draft))
            } else {
                activeCountdown = draft
                effects.append(.startCountdown(draft: draft, duration: windowSeconds))
            }
            return effects

        case .tick(let monotonicNow):
            guard let draft = activeCountdown else { return [] }
            // Commit when deadline is reached OR if monotonic time unexpectedly
            // jumped backward before `enqueuedMonotonic` (never stall forever).
            if monotonicNow < draft.enqueuedMonotonic || !(monotonicNow < draft.deadlineMonotonic) {
                activeCountdown = nil
                committingDrafts[draft.id] = draft
                return [.dispatchUpload(draft)]
            }
            return []

        case .undo(let draftID, let monotonicNow):
            if let draft = activeCountdown, draft.id == draftID {
                if !(monotonicNow < draft.enqueuedMonotonic) && monotonicNow < draft.deadlineMonotonic {
                    activeCountdown = nil
                    lastOutcome = .cancelled(draft)
                    return [.restoreDraft(draft)]
                }
                // At or past deadline (or backward clock jump): commit and
                // explicitly inform the UI that undo can no longer succeed.
                activeCountdown = nil
                committingDrafts[draft.id] = draft
                return [.dispatchUpload(draft), .alreadyCommittingCannotUndo(draftID: draft.id)]
            }
            if committingDrafts[draftID] != nil || committedDraftIDs.contains(draftID) {
                return [.alreadyCommittingCannotUndo(draftID: draftID)]
            }
            return []

        case .commitImmediately(let draftID):
            guard let draft = activeCountdown, draft.id == draftID else { return [] }
            activeCountdown = nil
            committingDrafts[draft.id] = draft
            return [.dispatchUpload(draft)]

        case .markCommitted(let draftID):
            guard let draft = committingDrafts.removeValue(forKey: draftID) else { return [] }
            committedDraftIDs.insert(draft.id)
            lastOutcome = .committed(draft)
            return []

        case .markFailed(let draftID, let reason):
            guard let draft = committingDrafts.removeValue(forKey: draftID) else { return [] }
            lastOutcome = .failed(draft, reason: reason)
            return []

        case .reset:
            activeCountdown = nil
            committingDrafts.removeAll()
            committedDraftIDs.removeAll()
            lastOutcome = nil
            return []
        }
    }

    private static func sharedUploadRecipients(from recipients: [DailyRecipient]) -> [DailyRecipient] {
        var seen = Set<DailyRecipient>()
        var result: [DailyRecipient] = []
        for recipient in recipients where recipient != .onlyMe {
            if seen.insert(recipient).inserted {
                result.append(recipient)
            }
        }
        return result
    }
}
