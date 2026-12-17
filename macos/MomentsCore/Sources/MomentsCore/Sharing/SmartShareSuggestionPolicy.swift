import Foundation

// Product #22 (Phase 1): quiet on-device share suggestion for an unshared trip
// containing the sweetheart / both people (>= 2 matched photos OR >= 15%).
// Proposes only — never syncs silently; "No Thanks" remembers the chapter permanently.

public struct ShareSuggestionPhotoInput: Hashable, Sendable {
    public var id: String
    public var isScreenshot, isDeleted: Bool
    public var personIDs: Set<String>

    public init(id: String, isScreenshot: Bool = false, isDeleted: Bool = false, personIDs: Set<String> = []) {
        self.id = id
        self.isScreenshot = isScreenshot
        self.isDeleted = isDeleted
        self.personIDs = personIDs
    }

    public var isEligible: Bool { !isDeleted && !isScreenshot }
}

public struct ShareSuggestionChapterInput: Hashable, Sendable {
    public var id, title: String
    public var kind: ChapterKind
    public var isShared, isDeleted: Bool
    public var startDate, endDate: Date?
    public var photos: [ShareSuggestionPhotoInput]

    public init(
        id: String, title: String, kind: ChapterKind = .trip,
        isShared: Bool = false, isDeleted: Bool = false,
        startDate: Date? = nil, endDate: Date? = nil, photos: [ShareSuggestionPhotoInput]
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.isShared = isShared
        self.isDeleted = isDeleted
        self.startDate = startDate
        self.endDate = endDate
        self.photos = photos
    }
}

/// Single policy & warm-copy type for #22 Phase 1 trip share suggestions.
public struct SmartShareSuggestionPolicy: Hashable, Sendable {
    public static let dismissalDecisionKey = "moments.sharing.dismissedTripSuggestions"
    public static let `default` = SmartShareSuggestionPolicy()

    public var minimumMatchedPhotoCount = 2
    public var minimumMatchedRatio = 0.15
    public var minimumChapterPhotoCount = 1
    public var requireBothInFrame = false
    public var eligibleKinds: Set<ChapterKind> = [.trip]
    public var stringTable = "Review"
    public var bothInFramePromptKey = "You’re both in “%@”. Share this chapter?"
    public var partnerPromptKey = "Your sweetheart is in “%@”. Share this chapter?"
    public var privacyNoteKey = "Matched by on-device face recognition only. Nothing syncs with your partner until you confirm."
    public var confirmActionKey = "Share Chapter"
    public var dismissActionKey = "No Thanks"

    public init() {}

    public func promptKey(bothInFrameCount: Int) -> String {
        bothInFrameCount > 0 ? bothInFramePromptKey : partnerPromptKey
    }
}

public enum SmartShareSuggestionTrigger: Hashable, Sendable {
    case countThreshold, ratioThreshold, countAndRatioThreshold
}

public struct SmartShareSuggestion: Hashable, Sendable, Identifiable {
    public var id: String { chapterID }
    public let chapterID, chapterTitle: String
    public let matchedPhotoCount, bothInFrameCount, eligiblePhotoCount: Int
    public let matchedRatio: Double
    public let trigger: SmartShareSuggestionTrigger
    public let policy: SmartShareSuggestionPolicy

    /// Always true: #22 Phase 1 never syncs without explicit confirmation.
    public var requiresUserConfirmation: Bool { true }
    public var promptKey: String { policy.promptKey(bothInFrameCount: bothInFrameCount) }
}

/// Pure evaluator for #22 trip share suggestions.
public enum SmartShareSuggestionEvaluator {
    public static func evaluate(
        _ chapter: ShareSuggestionChapterInput, couple: RecapCouplePeople,
        dismissedChapterIDs: Set<String> = [], isSharingAvailable: Bool = true,
        policy: SmartShareSuggestionPolicy = .default
    ) -> SmartShareSuggestion? {
        guard isSharingAvailable, !chapter.isDeleted, !chapter.isShared,
              policy.eligibleKinds.contains(chapter.kind), !dismissedChapterIDs.contains(chapter.id),
              policy.requireBothInFrame ? couple.hasDistinctCouple : couple.hasValidPartner else { return nil }

        let eligible = chapter.photos.filter(\.isEligible)
        guard eligible.count >= max(1, policy.minimumChapterPhotoCount) else { return nil }

        var matchedCount = 0
        var bothCount = 0
        for photo in eligible {
            let hasBoth = couple.containsBoth(photo.personIDs)
            if hasBoth { bothCount += 1 }
            if policy.requireBothInFrame ? hasBoth : couple.containsPartner(photo.personIDs) { matchedCount += 1 }
        }
        guard matchedCount > 0 else { return nil }

        let ratio = Double(matchedCount) / Double(eligible.count)
        let minRatio = min(max(0, policy.minimumMatchedRatio), 1)
        let meetsCount = matchedCount >= max(1, policy.minimumMatchedPhotoCount)
        let meetsRatio = Double(matchedCount) + 1e-9 >= Double(eligible.count) * minRatio
        guard meetsCount || meetsRatio else { return nil }

        let trigger: SmartShareSuggestionTrigger = (meetsCount && meetsRatio)
            ? .countAndRatioThreshold : (meetsCount ? .countThreshold : .ratioThreshold)
        return SmartShareSuggestion(
            chapterID: chapter.id, chapterTitle: chapter.title,
            matchedPhotoCount: matchedCount, bothInFrameCount: bothCount,
            eligiblePhotoCount: eligible.count, matchedRatio: ratio,
            trigger: trigger, policy: policy
        )
    }

    /// Selects at most one suggestion for the Chapters > Shelf single-slot banner.
    public static func selectSuggestion(
        from chapters: [ShareSuggestionChapterInput], couple: RecapCouplePeople,
        dismissedChapterIDs: Set<String> = [], isSharingAvailable: Bool = true,
        policy: SmartShareSuggestionPolicy = .default
    ) -> SmartShareSuggestion? {
        let candidates = chapters.compactMap { ch -> (ShareSuggestionChapterInput, SmartShareSuggestion)? in
            evaluate(
                ch, couple: couple, dismissedChapterIDs: dismissedChapterIDs,
                isSharingAvailable: isSharingAvailable, policy: policy
            ).map { (ch, $0) }
        }
        return candidates.max { lhs, rhs in
            let lDate = lhs.0.endDate ?? lhs.0.startDate
            let rDate = rhs.0.endDate ?? rhs.0.startDate
            switch (lDate, rDate) {
            case let (l?, r?) where l != r: return l < r
            case (.none, .some): return true
            case (.some, .none): return false
            default: break
            }
            if lhs.1.bothInFrameCount != rhs.1.bothInFrameCount { return lhs.1.bothInFrameCount < rhs.1.bothInFrameCount }
            if lhs.1.matchedPhotoCount != rhs.1.matchedPhotoCount { return lhs.1.matchedPhotoCount < rhs.1.matchedPhotoCount }
            return lhs.0.id > rhs.0.id
        }?.1
    }

    public static func recordDismissal(chapterID: String, into dismissedChapterIDs: Set<String>) -> Set<String> {
        dismissedChapterIDs.union([chapterID])
    }
}
