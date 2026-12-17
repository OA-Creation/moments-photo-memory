import Foundation

/// Which card occupies the single "Today" slot at the top of Recent on both
/// Mac and iPhone.
///
/// Only one Today card is shown at a time so the top of Recent never stacks
/// multiple banners or hides the daily feed below.
public enum TodayCardKind: String, CaseIterable, Hashable, Sendable {
    /// A sealed time capsule whose unlock date has arrived today.
    case dueCapsule
    /// An important couple milestone or anniversary occurring today.
    case anniversaryToday
    /// Quiet "On This Day" highlights from past years (zero push notifications).
    case onThisDay
    /// Seasonal Dec–Jan Year Recap prompt (disabled in Recent's Today slot by
    /// default so it is not duplicated beside the Chapters › Shelf banner).
    case yearRecap
}

/// Availability facts for the single-slot Today card on Recent.
///
/// Plain values so both Mac and iPhone pages evaluate the same rule without
/// touching SwiftData, CloudKit or UI frameworks.
public struct TodayCardInputs: Equatable, Hashable, Sendable {
    public let hasDueCapsule: Bool
    public let hasAnniversaryToday: Bool
    public let hasOnThisDay: Bool
    public let hasYearRecap: Bool
    public let isFiltered: Bool

    public init(
        hasDueCapsule: Bool = false,
        hasAnniversaryToday: Bool = false,
        hasOnThisDay: Bool = false,
        hasYearRecap: Bool = false,
        isFiltered: Bool = false
    ) {
        self.hasDueCapsule = hasDueCapsule
        self.hasAnniversaryToday = hasAnniversaryToday
        self.hasOnThisDay = hasOnThisDay
        self.hasYearRecap = hasYearRecap
        self.isFiltered = isFiltered
    }
}

/// Pure single-slot selection and calendar-day dismissal policy for the Recent
/// "Today" card on both Mac and iPhone.
///
/// All display conditions and priority ordering live in `TodayCardPolicy.Rules`
/// (`Rules.current`) so product tweaks stay a small, single-spot change.
public enum TodayCardPolicy {
    /// Centralised display conditions and priority ordering for the Today slot.
    public struct Rules: Equatable, Hashable, Sendable {
        /// Strict priority order when more than one Today card is available.
        public let priorityOrder: [TodayCardKind]

        /// Whether the seasonal Dec–Jan Year Recap prompt may appear in
        /// Recent's Today slot.
        ///
        /// Default `false` (2026-12-16 product decision): the Dec–Jan Year
        /// Recap light banner lives at the top of Chapters › Shelf so people
        /// never have to dismiss it in two places. Flipping this to `true`
        /// re-enables `.yearRecap` as the lowest-priority Today card in
        /// `yearRecapMonths`.
        public let includesYearRecapInTodaySlot: Bool

        /// Calendar months (1…12) during which the Year Recap seasonal prompt
        /// is active. Default: December and January.
        public let yearRecapMonths: Set<Int>

        /// Whether dismissing the highest-priority available card rotates the
        /// slot to the next lower-priority eligible card for the same day
        /// (`true`) or leaves the Today slot empty for the rest of the day
        /// (`false`).
        public let advancesToLowerPriorityWhenDismissed: Bool

        /// Whether an active search or filter hides the Today card slot.
        public let suppressesWhenFiltered: Bool

        public init(
            priorityOrder: [TodayCardKind] = [
                .dueCapsule,
                .anniversaryToday,
                .onThisDay,
                .yearRecap
            ],
            includesYearRecapInTodaySlot: Bool = false,
            yearRecapMonths: Set<Int> = [12, 1],
            advancesToLowerPriorityWhenDismissed: Bool = true,
            suppressesWhenFiltered: Bool = true
        ) {
            self.priorityOrder = priorityOrder
            self.includesYearRecapInTodaySlot = includesYearRecapInTodaySlot
            self.yearRecapMonths = yearRecapMonths
            self.advancesToLowerPriorityWhenDismissed = advancesToLowerPriorityWhenDismissed
            self.suppressesWhenFiltered = suppressesWhenFiltered
        }

        /// Active app-wide rules.
        public static let current = Rules()
    }

    /// Formats `now` as the local calendar day key (`yyyy-MM-dd`).
    ///
    /// Dismissing a Today card records this key so the card stays hidden for
    /// today and naturally reappears tomorrow when eligible.
    public static func dayKey(
        for now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Per-kind preference/decision key storing the last dismissed `dayKey`.
    ///
    /// `.onThisDay` keeps its existing key (`moments.onThisDay.dismissed`) so
    /// existing Mac dismissals remain honoured across upgrades.
    public static func storageKey(for kind: TodayCardKind) -> String {
        switch kind {
        case .onThisDay:
            return "moments.onThisDay.dismissed"
        case .dueCapsule:
            return "moments.todayCard.dueCapsule.dismissed"
        case .anniversaryToday:
            return "moments.todayCard.anniversaryToday.dismissed"
        case .yearRecap:
            return "moments.todayCard.yearRecap.dismissed"
        }
    }

    /// Scoped dismissal token combining `kind` and the local calendar day
    /// (`"<kind>:<yyyy-MM-dd>"`), for callers storing a flat set of keys.
    public static func dismissalKey(
        for kind: TodayCardKind,
        on now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        "\(kind.rawValue):\(dayKey(for: now, calendar: calendar))"
    }

    /// Whether `kind` was dismissed on `now`'s local calendar day.
    public static func isDismissed(
        _ kind: TodayCardKind,
        on now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        dismissedKeys: Set<String>
    ) -> Bool {
        dismissedKeys.contains(dismissalKey(for: kind, on: now, calendar: calendar))
    }

    /// Returns all `TodayCardKind` values dismissed on `now`'s local calendar
    /// day from a flat set of `dismissalKey` tokens.
    public static func dismissedKinds(
        on now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        from dismissedKeys: Set<String>
    ) -> Set<TodayCardKind> {
        guard !dismissedKeys.isEmpty else { return [] }
        let today = dayKey(for: now, calendar: calendar)
        var result: Set<TodayCardKind> = []
        for kind in TodayCardKind.allCases where dismissedKeys.contains("\(kind.rawValue):\(today)") {
            result.insert(kind)
        }
        return result
    }

    /// Whether `now` falls inside the seasonal Year Recap window (Dec–Jan by
    /// default). Shared by the Chapters › Shelf banner and the Today slot.
    public static func isYearRecapSeason(
        on now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        rules: Rules = .current
    ) -> Bool {
        guard let month = calendar.dateComponents([.month], from: now).month else {
            return false
        }
        return rules.yearRecapMonths.contains(month)
    }

    /// Whether `kind` has content ready to show on `now` under `rules`, before
    /// considering dismissals or higher-priority cards.
    public static func isAvailable(
        _ kind: TodayCardKind,
        inputs: TodayCardInputs,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        rules: Rules = .current
    ) -> Bool {
        switch kind {
        case .dueCapsule:
            return inputs.hasDueCapsule
        case .anniversaryToday:
            return inputs.hasAnniversaryToday
        case .onThisDay:
            return inputs.hasOnThisDay
        case .yearRecap:
            return rules.includesYearRecapInTodaySlot
                && inputs.hasYearRecap
                && isYearRecapSeason(on: now, calendar: calendar, rules: rules)
        }
    }

    /// Ordered eligible Today cards for `now`, honouring `rules` and today's
    /// dismissals. `select(...)` displays `eligibleKinds(...).first`.
    public static func eligibleKinds(
        inputs: TodayCardInputs,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        dismissedKinds: Set<TodayCardKind> = [],
        rules: Rules = .current
    ) -> [TodayCardKind] {
        if rules.suppressesWhenFiltered && inputs.isFiltered {
            return []
        }
        var seen: Set<TodayCardKind> = []
        var eligible: [TodayCardKind] = []
        for kind in rules.priorityOrder where seen.insert(kind).inserted {
            guard isAvailable(kind, inputs: inputs, now: now, calendar: calendar, rules: rules) else {
                continue
            }
            if dismissedKinds.contains(kind) {
                if !rules.advancesToLowerPriorityWhenDismissed {
                    return eligible
                }
                continue
            }
            eligible.append(kind)
        }
        return eligible
    }

    /// Picks the single Today card to display, or `nil` when nothing qualifies.
    public static func select(
        inputs: TodayCardInputs,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        dismissedKinds: Set<TodayCardKind> = [],
        rules: Rules = .current
    ) -> TodayCardKind? {
        eligibleKinds(
            inputs: inputs,
            now: now,
            calendar: calendar,
            dismissedKinds: dismissedKinds,
            rules: rules
        ).first
    }

    /// Convenience overload reading today's dismissals from a flat set of
    /// `TodayCardPolicy.dismissalKey(for:on:calendar:)` tokens.
    public static func select(
        inputs: TodayCardInputs,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        dismissedKeys: Set<String>,
        rules: Rules = .current
    ) -> TodayCardKind? {
        let dismissed = dismissedKinds(on: now, calendar: calendar, from: dismissedKeys)
        return select(
            inputs: inputs,
            now: now,
            calendar: calendar,
            dismissedKinds: dismissed,
            rules: rules
        )
    }
}
