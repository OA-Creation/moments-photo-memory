import Foundation

// MARK: - Calendar Day (Time-Zone-Independent Gregorian Date)

/// A time-zone-independent Gregorian calendar date (`year`, `month`, `day`) for
/// date-only couple rituals synced between two people (couple start date,
/// important milestone dates, and time-capsule unlock day).
///
/// Storage contract for `V13-Schema`: persist date-only values as UTC midnight
/// (`utcMidnight`) or ISO `YYYY-MM-DD` strings so both partners decode the exact
/// same calendar date regardless of time zone, while resolving `now` in each
/// viewer's local `Calendar.timeZone`.
public struct CalendarDay: Codable, Comparable, Equatable, Hashable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// Extracts the Gregorian `(year, month, day)` of `date` in `calendar.timeZone`,
    /// normalizing non-Gregorian calendars (such as `.japanese`) to Gregorian years.
    public init(date: Date, in calendar: Calendar) {
        let gregorian = Self.gregorianCalendar(timeZone: calendar.timeZone)
        let components = gregorian.dateComponents([.year, .month, .day], from: date)
        self.year = components.year ?? 1970
        self.month = components.month ?? 1
        self.day = components.day ?? 1
    }

    /// Decodes a UTC-midnight storage timestamp (the `V13-Schema` date-only wire format).
    public init(utcDate: Date) {
        self.init(date: utcDate, in: Self.utcGregorianCalendar)
    }

    /// Strictly parses an ASCII Gregorian ISO-8601 date-only string (`YYYY-MM-DD`).
    /// Rejects timestamps, whitespace, non-padded components, non-ASCII digits,
    /// and impossible calendar dates (such as `2025-02-29` or `2026-04-31`).
    public init?(isoString: String) {
        let bytes = Array(isoString.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return nil }
        func digit(_ index: Int) -> Int? {
            let b = bytes[index]
            guard b >= 48 && b <= 57 else { return nil }
            return Int(b - 48)
        }
        guard let y0 = digit(0), let y1 = digit(1), let y2 = digit(2), let y3 = digit(3),
              let m0 = digit(5), let m1 = digit(6),
              let d0 = digit(8), let d1 = digit(9) else { return nil }
        let y = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        let m = m0 * 10 + m1
        let d = d0 * 10 + d1
        guard (1...9999).contains(y), (1...12).contains(m), (1...31).contains(d) else { return nil }
        let validated = CalendarDay.clamped(year: y, month: m, day: d)
        guard validated.year == y, validated.month == m, validated.day == d else { return nil }
        self.year = y
        self.month = m
        self.day = d
    }

    /// Canonical Gregorian ISO-8601 date-only string (`YYYY-MM-DD`) for `V13-Schema` storage.
    public var isoString: String {
        let yRaw = String(year)
        let paddedYear = (year >= 0 && yRaw.count < 4) ? String(repeating: "0", count: 4 - yRaw.count) + yRaw : yRaw
        let mStr = month < 10 ? "0\(month)" : "\(month)"
        let dStr = day < 10 ? "0\(day)" : "\(day)"
        return "\(paddedYear)-\(mStr)-\(dStr)"
    }

    /// Clamps `month` to `1...12` and `day` to the valid day range of `(year, month)`
    /// (for example, clamping Feb 29 to Feb 28 in non-leap Gregorian years).
    public static func clamped(year: Int, month: Int, day: Int) -> CalendarDay {
        let safeMonth = min(max(1, month), 12)
        let monthStart = utcGregorianCalendar.date(from: DateComponents(year: year, month: safeMonth, day: 1))
            ?? Date(timeIntervalSince1970: 0)
        let maxDay = utcGregorianCalendar.range(of: .day, in: .month, for: monthStart)?.count ?? 28
        return CalendarDay(year: year, month: safeMonth, day: min(max(1, day), maxDay))
    }

    public static func gregorianCalendar(timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    public static let utcGregorianCalendar: Calendar = gregorianCalendar(timeZone: TimeZone(secondsFromGMT: 0)!)

    /// Midnight (`00:00`) at the start of this Gregorian calendar day in `calendar.timeZone`.
    public func startOfDay(in calendar: Calendar) -> Date {
        let gregorian = Self.gregorianCalendar(timeZone: calendar.timeZone)
        let date = gregorian.date(from: DateComponents(year: year, month: month, day: day))
            ?? Date(timeIntervalSince1970: 0)
        return gregorian.startOfDay(for: date)
    }

    /// UTC midnight timestamp representing this date-only value for `V13-Schema` persistence.
    public var utcMidnight: Date {
        startOfDay(in: Self.utcGregorianCalendar)
    }

    /// Signed whole calendar days from `self` to `other` (immune to 23 h / 25 h DST days).
    public func days(to other: CalendarDay) -> Int {
        Self.utcGregorianCalendar.dateComponents([.day], from: utcMidnight, to: other.utcMidnight).day ?? 0
    }

    /// Returns the Gregorian calendar day `delta` days after `self`.
    public func addingDays(_ delta: Int) -> CalendarDay {
        guard let date = Self.utcGregorianCalendar.date(byAdding: .day, value: delta, to: utcMidnight) else {
            return self
        }
        return CalendarDay(utcDate: date)
    }

    public static func < (lhs: CalendarDay, rhs: CalendarDay) -> Bool {
        if lhs.year != rhs.year { return lhs.year < rhs.year }
        if lhs.month != rhs.month { return lhs.month < rhs.month }
        return lhs.day < rhs.day
    }
}

// MARK: - Participant, Surface & Text Visibility

/// Which person in the two-person Moments share owns or views a couple ritual.
public enum CoupleRitualParticipant: String, Codable, Equatable, Hashable, Sendable {
    case me
    case partner
}

/// Every surface where a memory snippet or full memory can appear on Mac or iPhone.
public enum MemoryDisplaySurface: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case detail
    case gridPreview
    case recentFeed
    case chapterRead
}

/// Typed reason explaining why a memory's text is currently masked.
/// UI views can switch exhaustively on this enum to emit static `String(localized:table:)`
/// literals while keeping the approved English copy keys centralized in `CoupleRitualPolicy`.
public enum RitualMaskReason: String, Codable, Equatable, Hashable, Sendable {
    case blindBoxWaitingForViewer
    case timeCapsuleSealed
    case timeCapsuleReadyToOpen
}

/// Resolved text visibility for a memory after applying time-capsule and blind-box rules.
public enum RitualMemoryTextDisplay: Equatable, Hashable, Sendable {
    case empty
    case visible(String)
    case masked(reason: RitualMaskReason, copyKey: String)
}

// MARK: - Centralized Policy & Copy Keys

/// Single source of truth for couple ritual defaults, display conditions, and copy keys
/// (P-Couple-A: #20 stamps & blind-box, #21 days-together milestones, #42 time capsule).
/// Keeping all tunable rules and approved English copy keys (`P-Couple-A` trilingual table,
/// `docs/design/copy.md`) in one place makes any post-review adjustment a one-file change.
public struct CoupleRitualPolicy: Equatable, Hashable, Sendable {
    /// Approved English copy keys actively emitted by `MomentsCore` rules.
    public struct CopyKeys: Equatable, Hashable, Sendable {
        /// Gentle blind-box placeholder (`P-Couple-A` approved table, Batch 5 Section 5 item 3).
        public var sealedPartnerPreview = "Already written — yours and theirs open together"
        /// Warm status line while a time capsule is sealed before its unlock day.
        public var timeCapsuleSealedPreview = "Sealed in a time capsule until it’s ready"
        /// Warm status line once a time capsule's unlock day arrives (`P-Couple-A` approved table).
        public var timeCapsuleReadyToOpenPreview = "Ready to open today"
        /// Approved English labels for the 5 warm-paper heart stamps (`P-Couple-A` table).
        public var stampLove = "Loved"
        public var stampLaughed = "Made me smile"
        public var stampHug = "Warm hug"
        public var stampIRememberToo = "I remember too"
        public var stampWantToGoAgain = "Let’s go back"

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

        public func previewKey(for reason: RitualMaskReason) -> String {
            switch reason {
            case .blindBoxWaitingForViewer: sealedPartnerPreview
            case .timeCapsuleSealed: timeCapsuleSealedPreview
            case .timeCapsuleReadyToOpen: timeCapsuleReadyToOpenPreview
            }
        }
    }

    public var enabledStamps: [MemoryStampKind]
    public var maxStampsPerAuthorPerMemory: Int
    public var stampsSendPushNotification: Bool
    public var blindBoxEnabledByDefault: Bool
    /// Secondary surfaces where a blind-box partner memory is hidden until the viewer writes
    /// (`.detail` always masks; Batch 5 Section 5 item 3 masks all three secondary surfaces).
    /// Set to `[]` to show unmasked previews outside `.detail`.
    public var blindBoxMaskedPreviewSurfaces: Set<MemoryDisplaySurface>
    /// Start day counts as Day 1 ("在一起第 1 天", matching `ChapterDays`).
    public var daysTogetherStartsAtOne: Bool
    /// Days before an anniversary or milestone that receive a quiet terracotta highlight (Q4: 7).
    public var anniversaryApproachingDays: Int
    /// Local milestone reminders default to off per device (Q4).
    public var milestoneRemindersEnabledByDefault: Bool
    public var roundDayMilestoneStep: Int
    /// Author retract-and-edit window after sealing a time capsule (Q5: 24 hours).
    public var timeCapsuleUndoWindow: TimeInterval
    public var timeCapsuleAuthorCanPeekWhileSealed: Bool
    public var timeCapsulePartnerCanPeekWhileSealed: Bool
    public var copyKeys: CopyKeys

    public static let defaultBlindBoxMaskedPreviewSurfaces: Set<MemoryDisplaySurface> = [
        .gridPreview,
        .recentFeed,
        .chapterRead,
    ]

    public init(
        enabledStamps: [MemoryStampKind] = MemoryStampKind.allCases,
        maxStampsPerAuthorPerMemory: Int = 1,
        stampsSendPushNotification: Bool = false,
        blindBoxEnabledByDefault: Bool = false,
        blindBoxMaskedPreviewSurfaces: Set<MemoryDisplaySurface> = Self.defaultBlindBoxMaskedPreviewSurfaces,
        daysTogetherStartsAtOne: Bool = true,
        anniversaryApproachingDays: Int = 7,
        milestoneRemindersEnabledByDefault: Bool = false,
        roundDayMilestoneStep: Int = 100,
        timeCapsuleUndoWindow: TimeInterval = 24 * 60 * 60,
        timeCapsuleAuthorCanPeekWhileSealed: Bool = false,
        timeCapsulePartnerCanPeekWhileSealed: Bool = false,
        copyKeys: CopyKeys = CopyKeys()
    ) {
        self.enabledStamps = enabledStamps
        self.maxStampsPerAuthorPerMemory = maxStampsPerAuthorPerMemory
        self.stampsSendPushNotification = stampsSendPushNotification
        self.blindBoxEnabledByDefault = blindBoxEnabledByDefault
        self.blindBoxMaskedPreviewSurfaces = blindBoxMaskedPreviewSurfaces
        self.daysTogetherStartsAtOne = daysTogetherStartsAtOne
        self.anniversaryApproachingDays = anniversaryApproachingDays
        self.milestoneRemindersEnabledByDefault = milestoneRemindersEnabledByDefault
        self.roundDayMilestoneStep = roundDayMilestoneStep
        self.timeCapsuleUndoWindow = timeCapsuleUndoWindow
        self.timeCapsuleAuthorCanPeekWhileSealed = timeCapsuleAuthorCanPeekWhileSealed
        self.timeCapsulePartnerCanPeekWhileSealed = timeCapsulePartnerCanPeekWhileSealed
        self.copyKeys = copyKeys
    }

    public static let `default` = CoupleRitualPolicy()
}

// MARK: - 5 Small Heart Stamps (#20)

/// The 5 warm-paper line stamps for quietly responding to a memory (Q1 Option A).
public enum MemoryStampKind: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case love = "love"
    case laughed = "laughed"
    case hug = "hug"
    case iRememberToo = "i_remember_too"
    case wantToGoAgain = "want_to_go_again"

    public var id: String { rawValue }

    public var defaultSymbolName: String {
        switch self {
        case .love: "heart"
        case .laughed: "face.smiling"
        case .hug: "heart.circle"
        case .iRememberToo: "sparkles"
        case .wantToGoAgain: "airplane"
        }
    }

    /// Returns this stamp's English localization key from `policy` (defaults to `.default`).
    public func labelKey(in policy: CoupleRitualPolicy = .default) -> String {
        policy.copyKeys.labelKey(for: self)
    }
}

public struct MemoryStampEntry: Codable, Equatable, Hashable, Sendable {
    public let author: CoupleRitualParticipant
    public let kind: MemoryStampKind
    public let stampedAt: Date

    public init(author: CoupleRitualParticipant, kind: MemoryStampKind, stampedAt: Date) {
        self.author = author
        self.kind = kind
        self.stampedAt = stampedAt
    }
}

public enum MemoryStampRules {
    public static func availableKinds(policy: CoupleRitualPolicy = .default) -> [MemoryStampKind] {
        policy.enabledStamps
    }

    public static func shouldSendPushNotification(policy: CoupleRitualPolicy = .default) -> Bool {
        policy.stampsSendPushNotification
    }

    /// Tapping an existing stamp removes it. Tapping another replaces the author's oldest
    /// stamp once `maxStampsPerAuthorPerMemory` is reached, leaving the partner's stamps intact.
    public static func toggle(
        _ kind: MemoryStampKind,
        by author: CoupleRitualParticipant,
        in entries: [MemoryStampEntry],
        at now: Date,
        policy: CoupleRitualPolicy = .default
    ) -> [MemoryStampEntry] {
        var normalized = normalize(entries, policy: policy)
        if let index = normalized.firstIndex(where: { $0.author == author && $0.kind == kind }) {
            normalized.remove(at: index)
            return normalized
        }

        let limit = policy.maxStampsPerAuthorPerMemory
        guard limit > 0, policy.enabledStamps.contains(kind) else { return normalized }

        var mine = normalized.filter { $0.author == author }
        let others = normalized.filter { $0.author != author }
        if mine.count >= limit {
            mine.sort { lhs, rhs in
                if lhs.stampedAt != rhs.stampedAt { return lhs.stampedAt < rhs.stampedAt }
                return displayRank(lhs.kind, policy: policy) > displayRank(rhs.kind, policy: policy)
            }
            mine.removeFirst(mine.count - limit + 1)
        }
        mine.append(MemoryStampEntry(author: author, kind: kind, stampedAt: now))
        return normalize(others + mine, policy: policy)
    }

    /// Deduplicates by `(author, kind)` keeping the latest timestamp, caps per author, and sorts.
    public static func normalize(
        _ entries: [MemoryStampEntry],
        policy: CoupleRitualPolicy = .default
    ) -> [MemoryStampEntry] {
        struct Key: Hashable {
            let author: CoupleRitualParticipant
            let kind: MemoryStampKind
        }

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
            let leftRank = displayRank(lhs.kind, policy: policy)
            let rightRank = displayRank(rhs.kind, policy: policy)
            if leftRank != rightRank { return leftRank < rightRank }
            if lhs.author != rhs.author { return lhs.author == .me }
            return lhs.stampedAt < rhs.stampedAt
        }
    }

    private static func displayRank(_ kind: MemoryStampKind, policy: CoupleRitualPolicy) -> Int {
        if let enabledIndex = policy.enabledStamps.firstIndex(of: kind) { return enabledIndex }
        return policy.enabledStamps.count + (MemoryStampKind.allCases.firstIndex(of: kind) ?? 0)
    }
}

// MARK: - Blind-Box Mask State Machine ("Reveal together", #20)

/// Saved memory inputs for evaluating the blind-box state on one photo.
///
/// Important caller contract (`CA1a`, `CA3`): pass the viewer's *saved* memory text for
/// `ownText` — never a live unsaved text-editor binding — so typing the first character
/// of a draft does not prematurely unseal the partner's blind-box memory.
public struct BlindBoxInput: Equatable, Hashable, Sendable {
    public let ownText: String?
    public let partnerText: String?
    public let ownSealed: Bool
    public let partnerSealed: Bool

    public init(ownText: String?, partnerText: String?, ownSealed: Bool, partnerSealed: Bool) {
        self.ownText = ownText
        self.partnerText = partnerText
        self.ownSealed = ownSealed
        self.partnerSealed = partnerSealed
    }

    public var trimmedOwnText: String? { Self.normalizedText(ownText) }
    public var trimmedPartnerText: String? { Self.normalizedText(partnerText) }
    public var hasOwnMemory: Bool { trimmedOwnText != nil }
    public var hasPartnerMemory: Bool { trimmedPartnerText != nil }

    static func normalizedText(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

public enum BlindBoxState: Equatable, Hashable, Sendable {
    case empty
    case unsealed
    case waitingForPartner
    case maskedWaitingForMe
    case openedTogether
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

    /// `.detail` always masks when `.maskedWaitingForMe`. Secondary surfaces follow
    /// `policy.blindBoxMaskedPreviewSurfaces` (Batch 5 Section 5 item 3).
    public static func shouldMaskPartnerText(
        state: BlindBoxState,
        surface: MemoryDisplaySurface,
        policy: CoupleRitualPolicy = .default
    ) -> Bool {
        guard state == .maskedWaitingForMe else { return false }
        if surface == .detail { return true }
        return policy.blindBoxMaskedPreviewSurfaces.contains(surface)
    }

    public static func partnerDisplayText(
        for input: BlindBoxInput,
        surface: MemoryDisplaySurface,
        policy: CoupleRitualPolicy = .default
    ) -> RitualMemoryTextDisplay {
        guard let partnerText = input.trimmedPartnerText else { return .empty }
        if shouldMaskPartnerText(state: evaluate(input), surface: surface, policy: policy) {
            return .masked(
                reason: .blindBoxWaitingForViewer,
                copyKey: policy.copyKeys.previewKey(for: .blindBoxWaitingForViewer)
            )
        }
        return .visible(partnerText)
    }

    public static func showsOpenedTogetherBadge(for state: BlindBoxState) -> Bool {
        state == .openedTogether
    }
}

// MARK: - Days-Together Counter & Milestones (#21)

public struct RoundDayMilestone: Equatable, Hashable, Sendable {
    public let targetDay: Int
    public let day: CalendarDay
    public let daysRemaining: Int

    public init(targetDay: Int, day: CalendarDay, daysRemaining: Int) {
        self.targetDay = targetDay
        self.day = day
        self.daysRemaining = daysRemaining
    }
}

public struct DaysTogetherSnapshot: Equatable, Hashable, Sendable {
    public let startDay: CalendarDay
    public let referenceDay: CalendarDay
    public let daysTogether: Int
    public let nextAnniversaryNumber: Int
    public let nextAnniversaryDay: CalendarDay
    public let daysUntilNextAnniversary: Int
    public let isAnniversaryToday: Bool
    public let isAnniversaryApproaching: Bool
    public let nextRoundDayMilestone: RoundDayMilestone?

    public init(
        startDay: CalendarDay,
        referenceDay: CalendarDay,
        daysTogether: Int,
        nextAnniversaryNumber: Int,
        nextAnniversaryDay: CalendarDay,
        daysUntilNextAnniversary: Int,
        isAnniversaryToday: Bool,
        isAnniversaryApproaching: Bool,
        nextRoundDayMilestone: RoundDayMilestone?
    ) {
        self.startDay = startDay
        self.referenceDay = referenceDay
        self.daysTogether = daysTogether
        self.nextAnniversaryNumber = nextAnniversaryNumber
        self.nextAnniversaryDay = nextAnniversaryDay
        self.daysUntilNextAnniversary = daysUntilNextAnniversary
        self.isAnniversaryToday = isAnniversaryToday
        self.isAnniversaryApproaching = isAnniversaryApproaching
        self.nextRoundDayMilestone = nextRoundDayMilestone
    }
}

public struct MilestoneItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let day: CalendarDay
    public let repeatsYearly: Bool

    public init(id: String, day: CalendarDay, repeatsYearly: Bool = true) {
        self.id = id
        self.day = day
        self.repeatsYearly = repeatsYearly
    }
}

public struct MilestoneCountdown: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let nextOccurrence: CalendarDay?
    public let daysUntil: Int?
    public let isToday: Bool
    public let isApproaching: Bool
    public let upcomingYearCount: Int?

    public init(
        id: String,
        nextOccurrence: CalendarDay?,
        daysUntil: Int?,
        isToday: Bool,
        isApproaching: Bool,
        upcomingYearCount: Int?
    ) {
        self.id = id
        self.nextOccurrence = nextOccurrence
        self.daysUntil = daysUntil
        self.isToday = isToday
        self.isApproaching = isApproaching
        self.upcomingYearCount = upcomingYearCount
    }
}

public enum DaysTogetherCounter {
    /// Returns the couple's days-together snapshot on `now` (resolved in `calendar.timeZone`
    /// on the Gregorian calendar), or `nil` when `startDay` is in the future.
    public static func snapshot(
        startDay: CalendarDay, now: Date, calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> DaysTogetherSnapshot? {
        let today = CalendarDay(date: now, in: calendar)
        if today < startDay { return nil }

        let elapsed = max(0, startDay.days(to: today))
        let daysTogether = elapsed + (policy.daysTogetherStartsAtOne ? 1 : 0)
        let (annivYear, annivDay) = nextAnnualOccurrence(
            matching: startDay, from: today, minYear: startDay.year + 1, strictlyAfter: false
        )
        let daysUntil = max(0, today.days(to: annivDay))
        let window = max(0, policy.anniversaryApproachingDays)

        return DaysTogetherSnapshot(
            startDay: startDay,
            referenceDay: today,
            daysTogether: daysTogether,
            nextAnniversaryNumber: max(1, annivYear - startDay.year),
            nextAnniversaryDay: annivDay,
            daysUntilNextAnniversary: daysUntil,
            isAnniversaryToday: daysUntil == 0,
            isAnniversaryApproaching: daysUntil <= window,
            nextRoundDayMilestone: roundDayMilestone(
                daysTogether: daysTogether, today: today, step: policy.roundDayMilestoneStep
            )
        )
    }

    public static func countdown(
        for item: MilestoneItem, now: Date, calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> MilestoneCountdown {
        let today = CalendarDay(date: now, in: calendar)
        let window = max(0, policy.anniversaryApproachingDays)

        let target: (day: CalendarDay, yearCount: Int?)?
        if item.repeatsYearly {
            let (year, occurrence) = nextAnnualOccurrence(
                matching: item.day, from: today, minYear: item.day.year, strictlyAfter: false
            )
            target = (occurrence, year > item.day.year ? (year - item.day.year) : nil)
        } else {
            target = (item.day < today) ? nil : (item.day, nil)
        }

        guard let target else {
            return MilestoneCountdown(
                id: item.id, nextOccurrence: nil, daysUntil: nil,
                isToday: false, isApproaching: false, upcomingYearCount: nil
            )
        }

        let days = max(0, today.days(to: target.day))
        return MilestoneCountdown(
            id: item.id, nextOccurrence: target.day, daysUntil: days,
            isToday: days == 0, isApproaching: days <= window, upcomingYearCount: target.yearCount
        )
    }

    public static func sortedCountdowns(
        _ items: [MilestoneItem], now: Date, calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> [MilestoneCountdown] {
        items.map { countdown(for: $0, now: now, calendar: calendar, policy: policy) }.sorted { lhs, rhs in
            switch (lhs.daysUntil, rhs.daysUntil) {
            case let (left?, right?): left != right ? (left < right) : (lhs.id < rhs.id)
            case (.some, .none): true
            case (.none, .some): false
            case (.none, .none): lhs.id < rhs.id
            }
        }
    }

    /// Resolves the next annual Gregorian occurrence (clamping Feb 29 to Feb 28 in non-leap years).
    static func nextAnnualOccurrence(
        matching origin: CalendarDay, from today: CalendarDay, minYear: Int, strictlyAfter: Bool
    ) -> (year: Int, day: CalendarDay) {
        var year = max(today.year, minYear)
        var day = CalendarDay.clamped(year: year, month: origin.month, day: origin.day)
        if strictlyAfter ? !(today < day) : (day < today) {
            year += 1
            day = CalendarDay.clamped(year: year, month: origin.month, day: origin.day)
        }
        return (year, day)
    }

    private static func roundDayMilestone(
        daysTogether: Int, today: CalendarDay, step: Int
    ) -> RoundDayMilestone? {
        guard step > 0 else { return nil }
        let targetDay = (daysTogether > 0 && daysTogether % step == 0)
            ? daysTogether
            : ((max(0, daysTogether) / step) + 1) * step
        let remaining = max(0, targetDay - daysTogether)
        return RoundDayMilestone(targetDay: targetDay, day: today.addingDays(remaining), daysRemaining: remaining)
    }
}

// MARK: - Time Capsule & 24-Hour Undo Rule (#42)

public enum TimeCapsuleDateValidation: Equatable, Hashable, Sendable {
    case valid(unlockDay: CalendarDay)
    case mustBeInFuture
}

public struct TimeCapsulePresets: Equatable, Hashable, Sendable {
    public let oneYearFromToday: CalendarDay
    public let nextAnniversary: CalendarDay?

    public init(oneYearFromToday: CalendarDay, nextAnniversary: CalendarDay?) {
        self.oneYearFromToday = oneYearFromToday
        self.nextAnniversary = nextAnniversary
    }
}

public enum TimeCapsuleState: Equatable, Hashable, Sendable {
    case notSealed
    case sealed(daysUntilUnlock: Int, canUndo: Bool, undoDeadline: Date?, canPeekBody: Bool)
    case readyToOpen(unlockDay: CalendarDay)
    case opened(unlockDay: CalendarDay)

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
    /// Ensures `unlockDay` falls strictly after the viewer's current calendar day at `sealedAt`.
    public static func validateUnlockDay(
        _ unlockDay: CalendarDay, sealedAt: Date, calendar: Calendar
    ) -> TimeCapsuleDateValidation {
        let sealDay = CalendarDay(date: sealedAt, in: calendar)
        return sealDay < unlockDay ? .valid(unlockDay: unlockDay) : .mustBeInFuture
    }

    /// Computes quick unlock presets ("Next year today" and optional next anniversary).
    /// Returns `nextAnniversary: nil` when `coupleStartDay` is in the future.
    public static func presets(
        from now: Date, coupleStartDay: CalendarDay?, calendar: Calendar
    ) -> TimeCapsulePresets {
        let today = CalendarDay(date: now, in: calendar)
        let oneYear = CalendarDay.clamped(year: today.year + 1, month: today.month, day: today.day)
        let nextAnniversary: CalendarDay?
        if let startDay = coupleStartDay, !(today < startDay) {
            nextAnniversary = DaysTogetherCounter.nextAnnualOccurrence(
                matching: startDay, from: today, minYear: startDay.year + 1, strictlyAfter: true
            ).day
        } else {
            nextAnniversary = nil
        }
        return TimeCapsulePresets(oneYearFromToday: oneYear, nextAnniversary: nextAnniversary)
    }

    public static func evaluate(
        unlockDay: CalendarDay?, sealedAt: Date?, isOpened: Bool,
        author: CoupleRitualParticipant, viewer: CoupleRitualParticipant,
        now: Date, calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> TimeCapsuleState {
        guard let unlockDay else { return .notSealed }
        if isOpened { return .opened(unlockDay: unlockDay) }

        let today = CalendarDay(date: now, in: calendar)
        if !(today < unlockDay) { return .readyToOpen(unlockDay: unlockDay) }

        let daysUntil = max(1, today.days(to: unlockDay))
        let deadline = sealedAt.flatMap {
            effectiveUndoDeadline(
                sealedAt: $0, unlockDay: unlockDay, now: now,
                author: author, viewer: viewer, calendar: calendar, policy: policy
            )
        }
        let canPeek = (viewer == author)
            ? policy.timeCapsuleAuthorCanPeekWhileSealed
            : policy.timeCapsulePartnerCanPeekWhileSealed
        return .sealed(
            daysUntilUnlock: daysUntil, canUndo: deadline != nil,
            undoDeadline: deadline, canPeekBody: canPeek
        )
    }

    /// Remaining seconds inside the author's 24-hour retract window (clamped to `unlockDay`
    /// start-of-day in `calendar.timeZone`), or `nil` when undo is unavailable or unlock day arrived.
    public static func undoRemainingSeconds(
        sealedAt: Date, unlockDay: CalendarDay, now: Date,
        author: CoupleRitualParticipant, viewer: CoupleRitualParticipant,
        calendar: Calendar, policy: CoupleRitualPolicy = .default
    ) -> TimeInterval? {
        guard let deadline = effectiveUndoDeadline(
            sealedAt: sealedAt, unlockDay: unlockDay, now: now,
            author: author, viewer: viewer, calendar: calendar, policy: policy
        ) else { return nil }
        return max(0, deadline.timeIntervalSince(now))
    }

    private static func effectiveUndoDeadline(
        sealedAt: Date, unlockDay: CalendarDay, now: Date,
        author: CoupleRitualParticipant, viewer: CoupleRitualParticipant,
        calendar: Calendar, policy: CoupleRitualPolicy
    ) -> Date? {
        guard viewer == author, policy.timeCapsuleUndoWindow > 0, !(now < sealedAt) else { return nil }
        let today = CalendarDay(date: now, in: calendar)
        guard today < unlockDay else { return nil }

        let unlockMoment = unlockDay.startOfDay(in: calendar)
        guard now < unlockMoment else { return nil }

        let rawDeadline = sealedAt.addingTimeInterval(policy.timeCapsuleUndoWindow)
        let deadline = rawDeadline < unlockMoment ? rawDeadline : unlockMoment
        return deadline < now ? nil : deadline
    }

    public static func displayText(
        _ rawText: String?, state: TimeCapsuleState, policy: CoupleRitualPolicy = .default
    ) -> RitualMemoryTextDisplay {
        guard let trimmed = BlindBoxInput.normalizedText(rawText) else { return .empty }
        switch state {
        case .notSealed, .opened:
            return .visible(trimmed)
        case let .sealed(_, _, _, canPeek):
            if canPeek { return .visible(trimmed) }
            return .masked(
                reason: .timeCapsuleSealed,
                copyKey: policy.copyKeys.previewKey(for: .timeCapsuleSealed)
            )
        case .readyToOpen:
            return .masked(
                reason: .timeCapsuleReadyToOpen,
                copyKey: policy.copyKeys.previewKey(for: .timeCapsuleReadyToOpen)
            )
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
