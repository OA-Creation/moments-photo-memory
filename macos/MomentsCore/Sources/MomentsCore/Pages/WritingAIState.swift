import Foundation

/// A place description written for a photo's place (from `PlaceNote`), as
/// plain values for the iPhone writing page (mock-up B3, "About this place").
public struct WritingPlaceDescription: Equatable, Sendable {
    public let text: String
    /// The local `PhotoNote.id` that added this description, when Undo can
    /// take it back.
    public let undoNoteID: String?

    public init?(text: String, undoNoteID: String? = nil) {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.text = trimmed
        self.undoNoteID = undoNoteID
    }
}

/// The top place row of the iPhone writing panel: what place name shows,
/// whether AI corrected it (for the "AI · was …" badge and Undo), the
/// one-shot ink-reveal key, and any collapsible "About this place" text.
public struct WritingPlaceBannerState: Equatable, Sendable {
    public let displayedPlace: String?
    /// Original place name before AI overrode it; nil when unchanged or absent.
    public let correctedFrom: String?
    /// The `PhotoNote.id` whose AI pass wrote `displayedPlace`, for Undo.
    public let fixNoteID: String?
    /// One-shot reveal key (`place.<noteID>.<photoID>`) matching
    /// `PhotoNoteService.PlaceFix.revealKey(noteID:mediaID:)`.
    public let revealKey: String?
    public let description: WritingPlaceDescription?

    public var isAICorrected: Bool { fixNoteID != nil }

    public init(
        displayedPlace: String?,
        correctedFrom: String?,
        fixNoteID: String?,
        revealKey: String?,
        description: WritingPlaceDescription?
    ) {
        self.displayedPlace = displayedPlace
        self.correctedFrom = correctedFrom
        self.fixNoteID = fixNoteID
        self.revealKey = revealKey
        self.description = description
    }
}

/// Which AI status badge sits on the writing panel as organizing runs and
/// settles (mock-ups B2, B3 and motion E4).
public enum WritingAIStatusBadge: Equatable, Sendable {
    case hidden
    case organizing
    case settled(noteID: String, correctedFrom: String?)
}

/// Concise iPhone failure reason for the unobtrusive AI status mark beside the
/// memory area (never mentions Mac, highlights offline auto-retry, quota, and
/// invalid key clearly).
public struct WritingAIFailureReason: Equatable, Sendable {
    public let kind: AIFailure.Kind
    /// True when the request is queued offline and retries automatically when
    /// connectivity returns.
    public let waitsForNetwork: Bool
    /// True when the failure resolves on its own without changing Settings.
    public let fixesItself: Bool
    /// Exact English localization key in `Localizable.xcstrings`.
    public let reasonKey: String

    public init(
        kind: AIFailure.Kind,
        waitsForNetwork: Bool,
        fixesItself: Bool,
        reasonKey: String
    ) {
        self.kind = kind
        self.waitsForNetwork = waitsForNetwork
        self.fixesItself = fixesItself
        self.reasonKey = reasonKey
    }
}

/// Compact, unobtrusive status mark placed beside the iPhone photo memory area:
/// sending spinner, fading organized checkmark, or exclamation mark + clear
/// failure reason + "Retry".
public enum WritingAIStatusMarkState: Equatable, Sendable {
    case hidden
    case sending
    case organized(count: Int)
    case failed(WritingAIFailureReason)
}

/// How an unorganized-memory failure renders under a photo on iPhone, using
/// the same wording and waiting-vs-problem split as the Mac (`AINotOrganizedLine`).
public struct WritingAIReminderPresentation: Equatable, Sendable {
    public let kind: AIFailure.Kind
    /// True when Moments retries on its own (clock icon); false when the
    /// person needs to change something in Settings (warning triangle).
    public let fixesItself: Bool
    /// Exact English localization key in `Localizable.xcstrings`, matching the
    /// Mac's `AIFailure.shortReason`.
    public let shortReasonKey: String

    public init(kind: AIFailure.Kind, fixesItself: Bool, shortReasonKey: String) {
        self.kind = kind
        self.fixesItself = fixesItself
        self.shortReasonKey = shortReasonKey
    }
}

/// One earlier version of a memory (`MemoryRevision`), as plain values for
/// mock-up C10 ("Earlier versions"). Read-only.
public struct WritingEarlierVersion: Identifiable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let editedAt: Date
    public let reason: String

    /// True when the version came from simultaneous edits on two devices
    /// (shown as "%@ · Version from another device").
    public var isConflict: Bool { reason == "conflict" }

    public init(id: String, text: String, editedAt: Date, reason: String) {
        self.id = id
        self.text = text
        self.editedAt = editedAt
        self.reason = reason
    }
}

/// Complete read-only version history for one memory (mock-up C10): the
/// current version first ("Now · %@"), followed by every non-empty earlier
/// version newest first.
public struct WritingMemoryVersionHistory: Identifiable, Equatable, Sendable {
    public var id: String { memoryID }
    public let memoryID: String
    public let isOwn: Bool
    public let authorName: String
    public let currentText: String
    public let currentUpdatedAt: Date
    public let earlier: [WritingEarlierVersion]

    public var hasEarlierVersions: Bool { !earlier.isEmpty }

    public init(
        memoryID: String,
        isOwn: Bool,
        authorName: String,
        currentText: String,
        currentUpdatedAt: Date,
        earlier: [WritingEarlierVersion]
    ) {
        self.memoryID = memoryID
        self.isOwn = isOwn
        self.authorName = authorName
        self.currentText = currentText
        self.currentUpdatedAt = currentUpdatedAt
        self.earlier = earlier
    }
}

/// Pure presentation rules for AI organizing (B2/B3), E4 settling motion,
/// AI failure notices, and earlier versions (C10) on the iPhone writing page.
public enum WritingAIStateLayout {
    /// Resolves the photo's place header state from its base place name, any
    /// active AI place fix, an optional exact pre-override origin, and any
    /// place description.
    public static func placeState(
        photoID: String,
        basePlace: String?,
        placeFixNoteID: String?,
        placeFixWrittenName: String?,
        correctedFromOverride: String? = nil,
        description: WritingPlaceDescription? = nil
    ) -> WritingPlaceBannerState {
        let base: String? = trimmedNonEmpty(basePlace)
        if let noteID = trimmedNonEmpty(placeFixNoteID),
           let written = trimmedNonEmpty(placeFixWrittenName) {
            let origin: String? = trimmedNonEmpty(correctedFromOverride) ?? base
            let correctedFrom: String?
            if let origin, normalizedPlaceKey(origin) != normalizedPlaceKey(written) {
                correctedFrom = origin
            } else {
                correctedFrom = nil
            }
            return WritingPlaceBannerState(
                displayedPlace: written,
                correctedFrom: correctedFrom,
                fixNoteID: noteID,
                revealKey: "place.\(noteID).\(photoID)",
                description: description
            )
        }
        return WritingPlaceBannerState(
            displayedPlace: base,
            correctedFrom: nil,
            fixNoteID: nil,
            revealKey: nil,
            description: description
        )
    }

    /// Chooses whether to show "AI is organizing…", the settled "AI · was …"
    /// + "Undo" pill, or nothing. An existing AI place fix stays marked and
    /// undoable even if AI is later turned off in Settings.
    public static func statusBadge(
        aiEnabled: Bool,
        isOrganizing: Bool,
        placeState: WritingPlaceBannerState
    ) -> WritingAIStatusBadge {
        if let noteID = placeState.fixNoteID {
            return .settled(noteID: noteID, correctedFrom: placeState.correctedFrom)
        }
        if aiEnabled && isOrganizing {
            return .organizing
        }
        return .hidden
    }

    /// Maps an `AIFailure` to the same short-reason key and icon tone the Mac
    /// uses under a memory (`AINotOrganizedLine`). Nothing shows when AI is off.
    public static func reminder(aiEnabled: Bool, failure: AIFailure?) -> WritingAIReminderPresentation? {
        guard aiEnabled, let failure else { return nil }
        return WritingAIReminderPresentation(
            kind: failure.kind,
            fixesItself: failure.fixesItself,
            shortReasonKey: shortReasonKey(for: failure.kind)
        )
    }

    /// Maps an `AIFailure` to the concise iPhone failure reason shown beside
    /// the photo memory area (with explicit offline auto-retry, quota, and bad
    /// key phrasing, never mentioning Mac).
    public static func failureReason(for failure: AIFailure) -> WritingAIFailureReason {
        WritingAIFailureReason(
            kind: failure.kind,
            waitsForNetwork: failure.kind == .offline,
            fixesItself: failure.fixesItself,
            reasonKey: phoneFailureReasonKey(for: failure.kind)
        )
    }

    /// Resolves the compact AI status mark beside the iPhone memory area:
    /// - Hidden whenever AI is turned off in Settings.
    /// - `.sending` while an AI pass is in flight (overrides prior failure or checkmark).
    /// - `.failed` when the most recent pass failed or queued offline.
    /// - `.organized(count:)` when a new pass completed beyond `acknowledgedOrganizedCount`
    ///   (leaving the editor without changing text advances `acknowledgedOrganizedCount`
    ///   so no stale status icon re-appears on a quiet close).
    public static func statusMark(
        aiEnabled: Bool,
        isOrganizing: Bool,
        organizedCount: Int,
        acknowledgedOrganizedCount: Int = 0,
        failure: AIFailure?
    ) -> WritingAIStatusMarkState {
        guard aiEnabled else { return .hidden }
        if isOrganizing { return .sending }
        if let failure { return .failed(failureReason(for: failure)) }
        if organizedCount > acknowledgedOrganizedCount {
            return .organized(count: organizedCount)
        }
        return .hidden
    }

    /// Whether the typing capsule should display a prior AI failure row below
    /// the input field. Hidden as soon as the person has uncommitted edits so
    /// tapping "Retry" can never resend stale pre-edit text before leaving.
    public static func showsFailureRowInTyping(hasUncommittedEdits: Bool) -> Bool {
        !hasUncommittedEdits
    }

    /// Exact English catalog key for iPhone's concise failure reason per
    /// `AIFailure.Kind` (never references Mac).
    public static func phoneFailureReasonKey(for kind: AIFailure.Kind) -> String {
        switch kind {
        case .offline: return "No connection · will retry"
        case .unavailable: return "the model couldn't answer"
        case .notSetUp, .badKey, .noBalance, .quotaUsedUp, .periodQuotaExhausted, .regionNotServed, .forbidden,
             .modelNotFound, .addressNotFound, .badRequest, .badAnswer, .refused,
             .insecureAddress, .cannotConnect, .timedOut, .rateLimited, .serverError,
             .overloaded, .other:
            return shortReasonKey(for: kind)
        }
    }

    /// Exact English catalog key for each `AIFailure.Kind`, matching the Mac's
    /// `AIFailure.shortReason` in `AINotOrganizedLine.swift`.
    public static func shortReasonKey(for kind: AIFailure.Kind) -> String {
        switch kind {
        case .notSetUp: return "not set up yet"
        case .unavailable: return "not available on this Mac"
        case .badKey: return "wrong API key"
        case .noBalance: return "out of credit"
        case .quotaUsedUp: return "quota used up"
        case .periodQuotaExhausted: return "plan quota cooling down"
        case .regionNotServed: return "regional limit"
        case .forbidden: return "key not allowed to use this model"
        case .modelNotFound: return "no such model"
        case .addressNotFound: return "no AI service at this address"
        case .badRequest: return "request not accepted"
        case .badAnswer: return "answer not in the form needed"
        case .refused: return "the model declined"
        case .insecureAddress: return "needs an https:// address"
        case .cannotConnect: return "can't reach the address"
        case .offline: return "this Mac is offline"
        case .timedOut: return "no answer in time"
        case .rateLimited: return "too many requests"
        case .serverError: return "trouble at the service's end"
        case .overloaded: return "the service is too busy"
        case .other: return "the model couldn't answer"
        }
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func normalizedPlaceKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Pure ordering and filtering rules for C10 ("Earlier versions").
public enum WritingEarlierVersionLayout {
    /// Builds a read-only history sorted newest-first (tie-breaking by id),
    /// dropping blank revisions. Returns `nil` when there are no earlier
    /// versions to display.
    public static func history(
        memoryID: String,
        isOwn: Bool,
        authorName: String,
        currentText: String,
        currentUpdatedAt: Date,
        revisions: [WritingEarlierVersion]
    ) -> WritingMemoryVersionHistory? {
        let nonEmpty: [WritingEarlierVersion] = revisions
            .filter { (version: WritingEarlierVersion) -> Bool in
                !version.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .sorted { (lhs: WritingEarlierVersion, rhs: WritingEarlierVersion) -> Bool in
                if lhs.editedAt != rhs.editedAt { return lhs.editedAt > rhs.editedAt }
                return lhs.id > rhs.id
            }
        guard !nonEmpty.isEmpty else { return nil }
        return WritingMemoryVersionHistory(
            memoryID: memoryID,
            isOwn: isOwn,
            authorName: authorName,
            currentText: currentText,
            currentUpdatedAt: currentUpdatedAt,
            earlier: nonEmpty
        )
    }
}

/// Pure motion policy for E4 ("AI result settles") and Reduce Motion
/// (`docs/design/motion.md` sections 6.5 and 9).
public enum WritingAIMotion {
    public enum BadgeTransition: Equatable, Sendable {
        /// "AI is organizing…" pill widens/morphs into the settled result.
        case morphAndFade
        /// Reduce Motion: pure opacity crossfade without geometry displacement.
        case crossfadeOnly
    }

    public enum PlaceNameTransition: Equatable, Sendable {
        /// New place name fades/inks in while the old one fades out.
        case inkReveal
        /// Reduce Motion: simple opacity fade, no blur wave or movement.
        case crossfadeOnly
        /// Undo swaps back directly without animation (motion.md 6.5).
        case immediate
    }

    public static func badgeTransition(reduceMotion: Bool) -> BadgeTransition {
        reduceMotion ? .crossfadeOnly : .morphAndFade
    }

    public static func placeNameTransition(isUndo: Bool, reduceMotion: Bool) -> PlaceNameTransition {
        if isUndo { return .immediate }
        return reduceMotion ? .crossfadeOnly : .inkReveal
    }
}
