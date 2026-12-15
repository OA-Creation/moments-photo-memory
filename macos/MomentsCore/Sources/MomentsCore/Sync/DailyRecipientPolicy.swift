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
/// While in `.countdown`, zero network bytes are sent and zero pushes fire.
/// Pressing Undo before `deadline` cancels cleanly and restores the original
/// draft verbatim. Once `deadline` passes (or `commitImmediately` fires when a
/// background task must flush before suspension), the state transitions to
/// `.committing` and emits `.dispatchUpload`; undo is refused from that point
/// onward.
public struct DailyUndoSendStateMachine: Equatable, Sendable {
    public static let undoWindowSeconds: TimeInterval = 5.0

    public struct PendingDraft: Equatable, Codable, Sendable {
        public let id: String
        public let recipients: [DailyRecipient]
        public let remarkText: String
        public let placeName: String?
        public let queuedAt: Date
        public let deadline: Date

        public init(
            id: String,
            recipients: [DailyRecipient],
            remarkText: String,
            placeName: String? = nil,
            queuedAt: Date,
            windowSeconds: TimeInterval = DailyUndoSendStateMachine.undoWindowSeconds
        ) {
            self.id = id
            self.recipients = recipients
            self.remarkText = remarkText
            self.placeName = placeName
            self.queuedAt = queuedAt
            self.deadline = queuedAt.addingTimeInterval(max(0, windowSeconds))
        }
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
        case enqueue(id: String, recipients: [DailyRecipient], remarkText: String, placeName: String?, at: Date)
        case tick(now: Date)
        case undo(at: Date)
        case commitImmediately(at: Date)
        case markCommitted
        case markFailed(reason: String)
        case reset
    }

    public enum SideEffect: Equatable, Sendable {
        case none
        case startCountdown(draft: PendingDraft, duration: TimeInterval)
        case restoreDraft(PendingDraft)
        case dispatchUpload(PendingDraft)
        case alreadyCommittingCannotUndo
    }

    public let windowSeconds: TimeInterval
    public private(set) var phase: Phase = .idle

    public init(windowSeconds: TimeInterval = DailyUndoSendStateMachine.undoWindowSeconds) {
        self.windowSeconds = max(0, windowSeconds)
    }

    /// Remaining undo time in seconds, clamped to `[0, windowSeconds]`.
    public func remainingSeconds(at now: Date) -> TimeInterval {
        guard case .countdown(let draft) = phase else { return 0 }
        let remaining = draft.deadline.timeIntervalSince(now)
        return min(windowSeconds, max(0, remaining))
    }

    /// Normalized countdown progress from `1.0` (just queued) down to `0.0`.
    public func remainingProgress(at now: Date) -> Double {
        guard windowSeconds > 0 else { return 0 }
        return remainingSeconds(at: now) / windowSeconds
    }

    @discardableResult
    public mutating func handle(_ event: Event) -> SideEffect {
        switch event {
        case .enqueue(let id, let recipients, let remarkText, let placeName, let at):
            let draft = PendingDraft(
                id: id,
                recipients: recipients,
                remarkText: remarkText,
                placeName: placeName,
                queuedAt: at,
                windowSeconds: windowSeconds
            )
            if windowSeconds == 0 {
                phase = .committing(draft)
                return .dispatchUpload(draft)
            }
            phase = .countdown(draft)
            return .startCountdown(draft: draft, duration: windowSeconds)

        case .tick(let now):
            guard case .countdown(let draft) = phase else { return .none }
            // Deadline reached when `now` is not strictly before `draft.deadline`.
            if !(now < draft.deadline) {
                phase = .committing(draft)
                return .dispatchUpload(draft)
            }
            return .none

        case .undo(let at):
            switch phase {
            case .countdown(let draft):
                if at < draft.deadline {
                    phase = .cancelled(draft)
                    return .restoreDraft(draft)
                }
                phase = .committing(draft)
                return .dispatchUpload(draft)
            case .committing, .committed:
                return .alreadyCommittingCannotUndo
            case .idle, .cancelled, .failed:
                return .none
            }

        case .commitImmediately:
            guard case .countdown(let draft) = phase else { return .none }
            phase = .committing(draft)
            return .dispatchUpload(draft)

        case .markCommitted:
            guard case .committing(let draft) = phase else { return .none }
            phase = .committed(draft)
            return .none

        case .markFailed(let reason):
            guard case .committing(let draft) = phase else { return .none }
            phase = .failed(draft, reason: reason)
            return .none

        case .reset:
            phase = .idle
            return .none
        }
    }
}
