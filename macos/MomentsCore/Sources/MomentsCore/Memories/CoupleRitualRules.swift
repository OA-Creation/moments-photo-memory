import Foundation

// MARK: - Participant, Surface & Text Visibility

/// Which person in the two-person Moments share owns or views a couple ritual.
public enum CoupleRitualParticipant: String, Codable, Equatable, Hashable, Sendable {
    case me, partner
}

/// Every surface where a memory snippet or full memory can appear on Mac or iPhone.
public enum MemoryDisplaySurface: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case detail, gridPreview, recentFeed, chapterRead
}

/// Resolved text visibility for a memory after applying time-capsule and blind-box rules.
public enum RitualMemoryTextDisplay: Equatable, Hashable, Sendable {
    case empty
    case visible(String)
    case masked(copyKey: String)
}

// MARK: - Centralized Policy & Copy Keys

/// Single source of truth for couple ritual defaults, display conditions, and copy keys
/// (P-Couple-A: #20 stamps & blind-box, #21 days-together milestones, #42 time capsule).
/// Keeping all tunable rules and English localization keys (`docs/design/copy.md`) in one
/// place ensures any post-review adjustment is a small, localized change across Mac and iPhone.
public struct CoupleRitualPolicy: Equatable, Hashable, Sendable {
    public struct CopyKeys: Equatable, Hashable, Sendable {
        /// Gentle replacement line when blind-box hides the partner's memory
        /// (Batch 5 Section 5 item 3: 「对方已写，写完你的回忆即可一起拆开」).
        public var sealedPartnerPreview = "Your partner wrote a memory. Write yours to open together."
        public var sealedPartnerDetailHint = "Write your memory to open both together."
        public var blindBoxToggle = "Open together"
        public var blindBoxRevealedBadge = "Opened together"
        public var timeCapsuleSealedHint = "Sealed in a time capsule until the unlock date."
        public var timeCapsuleUndoAction = "Unseal and edit"
        public var timeCapsuleOpenAction = "Open capsule"
        public var milestoneReminderDefaultOffHint = "Off by default · Local reminder on this device only"
        public var stampLove = "Love", stampLaughed = "Laughed", stampHug = "Hug"
        public var stampIRememberToo = "I remember too", stampWantToGoAgain = "Want to go again"

        public init() {}

        public func labelKey(for stamp: MemoryStampKind) -> String {
            switch stamp {
            case .love: stampLove
            case .laughed: stampLaughed
            case .hug: stampHug
            case .iRememberToo: stampIRememberToo
            case .wantToGoAgain: stampWantToGoAgain
            }
        }
    }

    public var enabledStamps: [MemoryStampKind], maxStampsPerAuthorPerMemory: Int
    public var stampsSendPushNotification: Bool, blindBoxEnabledByDefault: Bool
    /// Section 5 item 3: hide sealed partner text across secondary previews
    /// (`gridPreview`, `recentFeed`, `chapterRead`) whenever the viewer has not written yet.
    public var hideSealedPartnerTextInPreviews: Bool, blindBoxMaskedPreviewSurfaces: Set<MemoryDisplaySurface>
    /// Start day counts as Day 1 ("在一起第 1 天", matching `ChapterDays`).
    public var daysTogetherStartsAtOne: Bool, anniversaryApproachingDays: Int
    /// Local milestone reminders default to off per device (Q4).
    public var milestoneRemindersEnabledByDefault: Bool, roundDayMilestoneStep: Int
    /// Author retract-and-edit window after sealing a time capsule (Q5: 24 hours).
    public var timeCapsuleUndoWindow: TimeInterval
    public var timeCapsuleAuthorCanPeekWhileSealed: Bool, timeCapsulePartnerCanPeekWhileSealed: Bool
    public var copyKeys: CopyKeys

    public init(
        enabledStamps: [MemoryStampKind] = MemoryStampKind.allCases, maxStampsPerAuthorPerMemory: Int = 1,
        stampsSendPushNotification: Bool = false, blindBoxEnabledByDefault: Bool = false,
        hideSealedPartnerTextInPreviews: Bool = true,
        blindBoxMaskedPreviewSurfaces: Set<MemoryDisplaySurface> = Set(MemoryDisplaySurface.allCases),
        daysTogetherStartsAtOne: Bool = true, anniversaryApproachingDays: Int = 7,
        milestoneRemindersEnabledByDefault: Bool = false, roundDayMilestoneStep: Int = 100,
        timeCapsuleUndoWindow: TimeInterval = 24 * 60 * 60,
        timeCapsuleAuthorCanPeekWhileSealed: Bool = false, timeCapsulePartnerCanPeekWhileSealed: Bool = false,
        copyKeys: CopyKeys = CopyKeys()
    ) {
        self.enabledStamps = enabledStamps; self.maxStampsPerAuthorPerMemory = maxStampsPerAuthorPerMemory
        self.stampsSendPushNotification = stampsSendPushNotification; self.blindBoxEnabledByDefault = blindBoxEnabledByDefault
        self.hideSealedPartnerTextInPreviews = hideSealedPartnerTextInPreviews
        self.blindBoxMaskedPreviewSurfaces = blindBoxMaskedPreviewSurfaces
        self.daysTogetherStartsAtOne = daysTogetherStartsAtOne; self.anniversaryApproachingDays = anniversaryApproachingDays
        self.milestoneRemindersEnabledByDefault = milestoneRemindersEnabledByDefault
        self.roundDayMilestoneStep = roundDayMilestoneStep; self.timeCapsuleUndoWindow = timeCapsuleUndoWindow
        self.timeCapsuleAuthorCanPeekWhileSealed = timeCapsuleAuthorCanPeekWhileSealed
        self.timeCapsulePartnerCanPeekWhileSealed = timeCapsulePartnerCanPeekWhileSealed; self.copyKeys = copyKeys
    }

    public static let `default` = CoupleRitualPolicy()
}

// MARK: - 5 Small Heart Stamps (#20)

/// The 5 warm-paper line stamps for quietly responding to a memory (Q1 Option A).
public enum MemoryStampKind: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case love = "love", laughed = "laughed", hug = "hug"
    case iRememberToo = "i_remember_too", wantToGoAgain = "want_to_go_again"

    public var id: String { rawValue }
    public var copyKey: String { CoupleRitualPolicy.default.copyKeys.labelKey(for: self) }
    public var defaultSymbolName: String {
        switch self {
        case .love: "heart"
        case .laughed: "face.smiling"
        case .hug: "heart.circle"
        case .iRememberToo: "sparkles"
        case .wantToGoAgain: "airplane"
        }
    }
}

public struct MemoryStampEntry: Codable, Equatable, Hashable, Sendable {
    public let author: CoupleRitualParticipant, kind: MemoryStampKind, stampedAt: Date
    public init(author: CoupleRitualParticipant, kind: MemoryStampKind, stampedAt: Date) {
        self.author = author; self.kind = kind; self.stampedAt = stampedAt
    }
}

public enum MemoryStampRules {
    public static func availableKinds(policy: CoupleRitualPolicy = .default) -> [MemoryStampKind] { policy.enabledStamps }
    public static func shouldSendPushNotification(policy: CoupleRitualPolicy = .default) -> Bool { policy.stampsSendPushNotification }

    /// Tapping an existing stamp removes it; tapping another replaces the author's oldest
    /// stamp once `maxStampsPerAuthorPerMemory` is reached. Never alters the other person's stamps.
    public static func toggle(
        _ kind: MemoryStampKind, by author: CoupleRitualParticipant,
        in entries: [MemoryStampEntry], at now: Date, policy: CoupleRitualPolicy = .default
    ) -> [MemoryStampEntry] {
        var normalized = normalize(entries, policy: policy)
        if let index = normalized.firstIndex(where: { $0.author == author && $0.kind == kind }) {
            normalized.remove(at: index); return normalized
        }
        let limit = policy.maxStampsPerAuthorPerMemory
        guard limit > 0, policy.enabledStamps.contains(kind) else { return normalized }
        var mine = normalized.filter { $0.author == author }, others = normalized.filter { $0.author != author }
        if mine.count >= limit {
            mine.sort { $0.stampedAt < $1.stampedAt }
            mine.removeFirst(mine.count - limit + 1)
        }
        mine.append(MemoryStampEntry(author: author, kind: kind, stampedAt: now))
        return normalize(others + mine, policy: policy)
    }

    /// Deduplicates by `(author, kind)` keeping the latest timestamp, caps per author, and sorts.
    public static func normalize(
        _ entries: [MemoryStampEntry], policy: CoupleRitualPolicy = .default
    ) -> [MemoryStampEntry] {
        struct Key: Hashable { let author: CoupleRitualParticipant; let kind: MemoryStampKind }
        var latestByKey: [Key: MemoryStampEntry] = [:]
        for entry in entries {
            let key = Key(author: entry.author, kind: entry.kind)
            if let existing = latestByKey[key], !(existing.stampedAt < entry.stampedAt) { continue }
            latestByKey[key] = entry
        }

        let limit = max(0, policy.maxStampsPerAuthorPerMemory)
        let kept = [CoupleRitualParticipant.me, .partner].flatMap { participant -> [MemoryStampEntry] in
            let mine = latestByKey.values.filter { $0.author == participant }.sorted { lhs, rhs in
                if lhs.stampedAt != rhs.stampedAt { return rhs.stampedAt < lhs.stampedAt }
                return displayRank(lhs.kind, policy: policy) < displayRank(rhs.kind, policy: policy)
            }
            return Array(mine.prefix(limit))
        }
        return kept.sorted { lhs, rhs in
            let lRank = displayRank(lhs.kind, policy: policy), rRank = displayRank(rhs.kind, policy: policy)
            if lRank != rRank { return lRank < rRank }
            if lhs.author != rhs.author { return lhs.author == .me }
            return lhs.stampedAt < rhs.stampedAt
        }
    }

    private static func displayRank(_ kind: MemoryStampKind, policy: CoupleRitualPolicy) -> Int {
        policy.enabledStamps.firstIndex(of: kind)
            ?? (policy.enabledStamps.count + (MemoryStampKind.allCases.firstIndex(of: kind) ?? 0))
    }
}

// MARK: - Blind-Box Mask State Machine ("Open together once both have written", #20)

public struct BlindBoxInput: Equatable, Hashable, Sendable {
    public let ownText: String?, partnerText: String?
    public let ownSealed: Bool, partnerSealed: Bool
    public init(ownText: String?, partnerText: String?, ownSealed: Bool, partnerSealed: Bool) {
        self.ownText = ownText; self.partnerText = partnerText
        self.ownSealed = ownSealed; self.partnerSealed = partnerSealed
    }
    public var trimmedOwnText: String? { Self.normalizedText(ownText) }
    public var trimmedPartnerText: String? { Self.normalizedText(partnerText) }
    public var hasOwnMemory: Bool { trimmedOwnText != nil }
    public var hasPartnerMemory: Bool { trimmedPartnerText != nil }
    static func normalizedText(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

public enum BlindBoxState: Equatable, Hashable, Sendable {
    case empty, unsealed, waitingForPartner, maskedWaitingForMe, openedTogether
}

public enum BlindBoxRules {
    public static func evaluate(_ input: BlindBoxInput) -> BlindBoxState {
        switch (input.hasOwnMemory, input.hasPartnerMemory) {
        case (false, false): .empty
        case (true, false): input.ownSealed ? .waitingForPartner : .unsealed
        case (false, true): input.partnerSealed ? .maskedWaitingForMe : .unsealed
        case (true, true): (input.ownSealed || input.partnerSealed) ? .openedTogether : .unsealed
        }
    }

    public static func shouldMaskPartnerText(
        state: BlindBoxState, surface: MemoryDisplaySurface, policy: CoupleRitualPolicy = .default
    ) -> Bool {
        guard state == .maskedWaitingForMe else { return false }
        if surface == .detail { return true }
        return policy.hideSealedPartnerTextInPreviews && policy.blindBoxMaskedPreviewSurfaces.contains(surface)
    }

    public static func partnerDisplayText(
        for input: BlindBoxInput, surface: MemoryDisplaySurface, policy: CoupleRitualPolicy = .default
    ) -> RitualMemoryTextDisplay {
        guard let partnerText = input.trimmedPartnerText else { return .empty }
        return shouldMaskPartnerText(state: evaluate(input), surface: surface, policy: policy)
            ? .masked(copyKey: policy.copyKeys.sealedPartnerPreview)
            : .visible(partnerText)
    }

    public static func showsOpenedTogetherBadge(for state: BlindBoxState) -> Bool { state == .openedTogether }
}

// MARK: - Days-Together Counter & Milestones (#21)

public struct RoundDayMilestone: Equatable, Hashable, Sendable {
    public let targetDay: Int, date: Date, daysRemaining: Int
    public init(targetDay: Int, date: Date, daysRemaining: Int) {
        self.targetDay = targetDay; self.date = date; self.daysRemaining = daysRemaining
    }
}

public struct DaysTogetherSnapshot: Equatable, Hashable, Sendable {
    public let startDay: Date, referenceDay: Date, daysTogether: Int
    public let nextAnniversaryNumber: Int, nextAnniversaryDate: Date, daysUntilNextAnniversary: Int
    public let isAnniversaryToday: Bool, isAnniversaryApproaching: Bool
    public let nextRoundDayMilestone: RoundDayMilestone?

    public init(
        startDay: Date, referenceDay: Date, daysTogether: Int, nextAnniversaryNumber: Int,
        nextAnniversaryDate: Date, daysUntilNextAnniversary: Int, isAnniversaryToday: Bool,
        isAnniversaryApproaching: Bool, nextRoundDayMilestone: RoundDayMilestone?
    ) {
        self.startDay = startDay; self.referenceDay = referenceDay; self.daysTogether = daysTogether
        self.nextAnniversaryNumber = nextAnniversaryNumber; self.nextAnniversaryDate = nextAnniversaryDate
        self.daysUntilNextAnniversary = daysUntilNextAnniversary; self.isAnniversaryToday = isAnniversaryToday
        self.isAnniversaryApproaching = isAnniversaryApproaching; self.nextRoundDayMilestone = nextRoundDayMilestone
    }
}

public struct MilestoneItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: String, date: Date, repeatsYearly: Bool
    public init(id: String, date: Date, repeatsYearly: Bool = true) {
        self.id = id; self.date = date; self.repeatsYearly = repeatsYearly
    }
}

public struct MilestoneCountdown: Identifiable, Equatable, Hashable, Sendable {
    public let id: String, nextOccurrence: Date?, daysUntil: Int?
    public let isToday: Bool, isApproaching: Bool, upcomingYearCount: Int?
    public init(
        id: String, nextOccurrence: Date?, daysUntil: Int?,
        isToday: Bool, isApproaching: Bool, upcomingYearCount: Int?
    ) {
        self.id = id; self.nextOccurrence = nextOccurrence; self.daysUntil = daysUntil
        self.isToday = isToday; self.isApproaching = isApproaching; self.upcomingYearCount = upcomingYearCount
    }
}

public enum DaysTogetherCounter {
    /// Returns the couple's days-together snapshot on `now`, or `nil` when `startDate` is in the future.
    public static func snapshot(
        startDate: Date, now: Date, calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> DaysTogetherSnapshot? {
        let startDay = calendar.startOfDay(for: startDate), today = calendar.startOfDay(for: now)
        if today < startDay { return nil }

        let elapsed = max(0, calendar.dateComponents([.day], from: startDay, to: today).day ?? 0)
        let daysTogether = elapsed + (policy.daysTogetherStartsAtOne ? 1 : 0)
        let startYear = calendar.component(.year, from: startDay)
        let (annivYear, annivDate) = nextAnnualOccurrence(
            matching: startDay, from: today, minYear: startYear + 1, strictlyAfter: false, calendar: calendar
        )
        let daysUntil = max(0, calendar.dateComponents([.day], from: today, to: annivDate).day ?? 0)
        let window = max(0, policy.anniversaryApproachingDays)
        return DaysTogetherSnapshot(
            startDay: startDay, referenceDay: today, daysTogether: daysTogether,
            nextAnniversaryNumber: max(1, annivYear - startYear), nextAnniversaryDate: annivDate,
            daysUntilNextAnniversary: daysUntil, isAnniversaryToday: daysUntil == 0,
            isAnniversaryApproaching: daysUntil <= window,
            nextRoundDayMilestone: roundDayMilestone(
                daysTogether: daysTogether, today: today, step: policy.roundDayMilestoneStep, calendar: calendar
            )
        )
    }

    public static func countdown(
        for item: MilestoneItem, now: Date, calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> MilestoneCountdown {
        let originDay = calendar.startOfDay(for: item.date), today = calendar.startOfDay(for: now)
        let window = max(0, policy.anniversaryApproachingDays)

        let target: (date: Date, yearCount: Int?)?
        if item.repeatsYearly {
            let originYear = calendar.component(.year, from: originDay)
            let (year, occ) = nextAnnualOccurrence(
                matching: originDay, from: today, minYear: originYear, strictlyAfter: false, calendar: calendar
            )
            target = (occ, year > originYear ? (year - originYear) : nil)
        } else {
            target = (originDay < today) ? nil : (originDay, nil)
        }

        guard let target else {
            return MilestoneCountdown(
                id: item.id, nextOccurrence: nil, daysUntil: nil,
                isToday: false, isApproaching: false, upcomingYearCount: nil
            )
        }
        let days = max(0, calendar.dateComponents([.day], from: today, to: target.date).day ?? 0)
        return MilestoneCountdown(
            id: item.id, nextOccurrence: target.date, daysUntil: days,
            isToday: days == 0, isApproaching: days <= window, upcomingYearCount: target.yearCount
        )
    }

    public static func sortedCountdowns(
        _ items: [MilestoneItem], now: Date, calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> [MilestoneCountdown] {
        items.map { countdown(for: $0, now: now, calendar: calendar, policy: policy) }.sorted { lhs, rhs in
            switch (lhs.daysUntil, rhs.daysUntil) {
            case let (l?, r?): l != r ? (l < r) : (lhs.id < rhs.id)
            case (.some, .none): true
            case (.none, .some): false
            case (.none, .none): lhs.id < rhs.id
            }
        }
    }

    /// Resolves the next annual occurrence (clamping Feb 29 to Feb 28 in non-leap years).
    static func nextAnnualOccurrence(
        matching origin: Date, from today: Date, minYear: Int, strictlyAfter: Bool, calendar: Calendar
    ) -> (year: Int, date: Date) {
        let comps = calendar.dateComponents([.month, .day], from: origin)
        let month = comps.month ?? 1, day = comps.day ?? 1
        var year = max(calendar.component(.year, from: today), minYear)
        var date = annualOccurrence(month: month, day: day, inYear: year, calendar: calendar)
        if strictlyAfter ? !(today < date) : (date < today) {
            year += 1; date = annualOccurrence(month: month, day: day, inYear: year, calendar: calendar)
        }
        return (year, date)
    }

    private static func annualOccurrence(month: Int, day: Int, inYear year: Int, calendar: Calendar) -> Date {
        let monthStart = calendar.date(from: DateComponents(year: year, month: month, day: 1)) ?? Date(timeIntervalSince1970: 0)
        let maxDay = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 28
        let target = calendar.date(from: DateComponents(year: year, month: month, day: min(max(1, day), maxDay))) ?? monthStart
        return calendar.startOfDay(for: target)
    }

    private static func roundDayMilestone(
        daysTogether: Int, today: Date, step: Int, calendar: Calendar
    ) -> RoundDayMilestone? {
        guard step > 0 else { return nil }
        let targetDay = (daysTogether > 0 && daysTogether % step == 0)
            ? daysTogether : ((max(0, daysTogether) / step) + 1) * step
        let remaining = max(0, targetDay - daysTogether)
        guard let date = calendar.date(byAdding: .day, value: remaining, to: today) else { return nil }
        return RoundDayMilestone(targetDay: targetDay, date: calendar.startOfDay(for: date), daysRemaining: remaining)
    }
}

// MARK: - Time Capsule & 24-Hour Undo Rule (#42)

public enum TimeCapsuleDateValidation: Equatable, Hashable, Sendable {
    case valid(unlockDay: Date), mustBeInFuture
}

public struct TimeCapsulePresets: Equatable, Hashable, Sendable {
    public let oneYearFromToday: Date, nextAnniversary: Date?
    public init(oneYearFromToday: Date, nextAnniversary: Date?) {
        self.oneYearFromToday = oneYearFromToday; self.nextAnniversary = nextAnniversary
    }
}

public enum TimeCapsuleState: Equatable, Hashable, Sendable {
    case notSealed
    case sealed(daysUntilUnlock: Int, canUndo: Bool, undoDeadline: Date?, canPeekBody: Bool)
    case readyToOpen(unlockDay: Date)
    case opened(unlockDay: Date)

    public var isBodyVisible: Bool {
        switch self {
        case .notSealed, .opened: true
        case let .sealed(_, _, _, canPeekBody): canPeekBody
        case .readyToOpen: false
        }
    }
    public var canUndoSeal: Bool {
        if case let .sealed(_, canUndo, _, _) = self { return canUndo }
        return false
    }
}

public enum TimeCapsuleRules {
    public static func validateUnlockDate(
        _ unlockDate: Date, sealedAt: Date, calendar: Calendar
    ) -> TimeCapsuleDateValidation {
        let sealDay = calendar.startOfDay(for: sealedAt), unlockDay = calendar.startOfDay(for: unlockDate)
        return sealDay < unlockDay ? .valid(unlockDay: unlockDay) : .mustBeInFuture
    }

    public static func presets(from now: Date, coupleStartDate: Date?, calendar: Calendar) -> TimeCapsulePresets {
        let today = calendar.startOfDay(for: now)
        let oneYear = calendar.date(byAdding: .year, value: 1, to: today).map { calendar.startOfDay(for: $0) } ?? today
        let nextAnniv = coupleStartDate.map {
            DaysTogetherCounter.nextAnnualOccurrence(
                matching: $0, from: today, minYear: calendar.component(.year, from: today), strictlyAfter: true, calendar: calendar
            ).date
        }
        return TimeCapsulePresets(oneYearFromToday: oneYear, nextAnniversary: nextAnniv)
    }

    public static func evaluate(
        unlockDate: Date?, sealedAt: Date?, isOpened: Bool, author: CoupleRitualParticipant,
        viewer: CoupleRitualParticipant, now: Date, calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> TimeCapsuleState {
        guard let unlockDate else { return .notSealed }
        let unlockDay = calendar.startOfDay(for: unlockDate)
        if isOpened { return .opened(unlockDay: unlockDay) }
        let today = calendar.startOfDay(for: now)
        if !(today < unlockDay) { return .readyToOpen(unlockDay: unlockDay) }
        let daysUntil = max(1, calendar.dateComponents([.day], from: today, to: unlockDay).day ?? 1)
        let canUndo = sealedAt.flatMap {
            undoRemainingSeconds(sealedAt: $0, now: now, author: author, viewer: viewer, policy: policy)
        } != nil
        let deadline = canUndo ? sealedAt?.addingTimeInterval(policy.timeCapsuleUndoWindow) : nil
        let canPeek = (viewer == author) ? policy.timeCapsuleAuthorCanPeekWhileSealed : policy.timeCapsulePartnerCanPeekWhileSealed
        return .sealed(daysUntilUnlock: daysUntil, canUndo: canUndo, undoDeadline: deadline, canPeekBody: canPeek)
    }

    /// Remaining seconds inside the author's 24-hour retract window, or `nil` if unavailable.
    public static func undoRemainingSeconds(
        sealedAt: Date, now: Date, author: CoupleRitualParticipant, viewer: CoupleRitualParticipant,
        policy: CoupleRitualPolicy = .default
    ) -> TimeInterval? {
        guard viewer == author, policy.timeCapsuleUndoWindow > 0, !(now < sealedAt) else { return nil }
        let deadline = sealedAt.addingTimeInterval(policy.timeCapsuleUndoWindow)
        return deadline < now ? nil : max(0, deadline.timeIntervalSince(now))
    }

    public static func displayText(
        _ rawText: String?, state: TimeCapsuleState, policy: CoupleRitualPolicy = .default
    ) -> RitualMemoryTextDisplay {
        guard let trimmed = BlindBoxInput.normalizedText(rawText) else { return .empty }
        switch state {
        case .notSealed, .opened: return .visible(trimmed)
        case let .sealed(_, _, _, canPeek):
            return canPeek ? .visible(trimmed) : .masked(copyKey: policy.copyKeys.timeCapsuleSealedHint)
        case .readyToOpen: return .masked(copyKey: policy.copyKeys.timeCapsuleOpenAction)
        }
    }
}

// MARK: - Unified Partner Memory Visibility

/// Composes time-capsule and blind-box rules so no surface (detail, grid preview,
/// Recent feed, chapter read) can accidentally leak a sealed partner memory.
public enum CoupleRitualMemoryDisplay {
    public static func resolvePartnerText(
        blindBox: BlindBoxInput, capsuleState: TimeCapsuleState,
        surface: MemoryDisplaySurface, policy: CoupleRitualPolicy = .default
    ) -> RitualMemoryTextDisplay {
        guard blindBox.trimmedPartnerText != nil else { return .empty }
        if !capsuleState.isBodyVisible {
            return TimeCapsuleRules.displayText(blindBox.partnerText, state: capsuleState, policy: policy)
        }
        return BlindBoxRules.partnerDisplayText(for: blindBox, surface: surface, policy: policy)
    }
}
