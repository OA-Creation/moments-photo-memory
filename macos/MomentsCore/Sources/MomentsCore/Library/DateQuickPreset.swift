import Foundation

extension Calendar {
    /// Returns a Gregorian calendar preserving this calendar's time zone and week layout,
    /// keeping Gregorian `YYYY-MM-DD` keys and year presets consistent when `Calendar.current`
    /// is non-Gregorian (e.g. `.buddhist` or `.japanese`).
    func momentsGregorian() -> Calendar {
        if identifier == .gregorian {
            return self
        }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        gregorian.firstWeekday = firstWeekday
        gregorian.minimumDaysInFirstWeek = minimumDaysInFirstWeek
        return gregorian
    }
}

/// Centralized policy for one-tap date filter presets (P-FilterCal Q2).
public struct DateQuickPresetPolicy: Equatable, Hashable, Sendable {
    public let orderedPresets: [DateQuickPreset]
    /// Inclusive calendar day count for `.last30Days`.
    public let rollingWindowDays: Int
    /// Whether quick-presets sit inline in the primary filter bar (Q2 A, recommended).
    public let showsInlinePresets: Bool

    public init(
        orderedPresets: [DateQuickPreset] = [.last30Days, .thisYear, .lastYear],
        rollingWindowDays: Int = 30,
        showsInlinePresets: Bool = true
    ) {
        self.orderedPresets = orderedPresets
        self.rollingWindowDays = max(1, rollingWindowDays)
        self.showsInlinePresets = showsInlinePresets
    }

    public static let recommended = DateQuickPresetPolicy()
}

/// Inclusive calendar-day range `[from, to]`, normalized to `startOfDay` to match
/// `DateFilterPicker` and `LibraryFilterCriteria`.
public struct DateQuickRange: Equatable, Hashable, Sendable {
    public let from: Date
    public let to: Date

    public init(from: Date, to: Date) {
        if to < from {
            self.from = to
            self.to = from
        } else {
            self.from = from
            self.to = to
        }
    }

    /// Inclusive calendar day count computed from Gregorian YMD components in UTC,
    /// avoiding 23-hour/25-hour DST step distortions (e.g. midnight spring-forward).
    public func dayCount(in calendar: Calendar = .current) -> Int {
        let gregorian = calendar.momentsGregorian()
        let fromParts = gregorian.dateComponents([.year, .month, .day], from: from)
        let toParts = gregorian.dateComponents([.year, .month, .day], from: to)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let utcFrom = utc.date(from: DateComponents(year: fromParts.year, month: fromParts.month, day: fromParts.day)),
              let utcTo = utc.date(from: DateComponents(year: toParts.year, month: toParts.month, day: toParts.day)) else {
            return 1
        }
        let delta = utc.dateComponents([.day], from: utcFrom, to: utcTo).day ?? 0
        return max(1, delta + 1)
    }

    /// Matches `LibraryModel` date-filtering semantics using `<` only (no `Date.>=` / `Date.<=`).
    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let gregorian = calendar.momentsGregorian()
        let start = gregorian.startOfDay(for: from)
        guard !(date < start) else { return false }
        let endStart = gregorian.startOfDay(for: to)
        if let nextDay = gregorian.date(byAdding: .day, value: 1, to: endStart) {
            let endExclusive = gregorian.startOfDay(for: nextDay)
            return date < endExclusive
        }
        return !(endStart < gregorian.startOfDay(for: date))
    }
}

/// Which date pill is currently active in the filter bar.
public enum DateQuickSelection: Equatable, Hashable, Sendable {
    case none
    case preset(DateQuickPreset)
    case custom
}

/// One-tap date filter presets shown beside the 5-mode custom date picker.
public enum DateQuickPreset: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case last30Days
    case thisYear
    case lastYear

    public var id: String { rawValue }

    /// Resolves the inclusive start-of-day range relative to `referenceDate`.
    public func dateRange(
        relativeTo referenceDate: Date,
        calendar: Calendar = .current,
        policy: DateQuickPresetPolicy = .recommended
    ) -> DateQuickRange {
        let gregorian = calendar.momentsGregorian()
        let todayStart = gregorian.startOfDay(for: referenceDate)
        switch self {
        case .last30Days:
            let lookback = -(max(1, policy.rollingWindowDays) - 1)
            let start = gregorian.date(byAdding: .day, value: lookback, to: todayStart) ?? todayStart
            return DateQuickRange(from: gregorian.startOfDay(for: start), to: todayStart)
        case .thisYear:
            let year = gregorian.component(.year, from: todayStart)
            return Self.wholeYearRange(year: year, calendar: gregorian, fallback: todayStart)
        case .lastYear:
            let year = gregorian.component(.year, from: todayStart) - 1
            return Self.wholeYearRange(year: year, calendar: gregorian, fallback: todayStart)
        }
    }

    /// Returns the matching preset when `(from, to)` is non-inverted and equals a configured preset.
    public static func match(
        from: Date?,
        to: Date?,
        relativeTo referenceDate: Date,
        calendar: Calendar = .current,
        policy: DateQuickPresetPolicy = .recommended
    ) -> DateQuickPreset? {
        guard let from, let to else { return nil }
        let gregorian = calendar.momentsGregorian()
        let fromStart = gregorian.startOfDay(for: from)
        let toStart = gregorian.startOfDay(for: to)
        guard !(toStart < fromStart) else { return nil }
        let normalized = DateQuickRange(from: fromStart, to: toStart)
        return policy.orderedPresets.first {
            $0.dateRange(relativeTo: referenceDate, calendar: gregorian, policy: policy) == normalized
        }
    }

    /// Classifies the current filter state into `.none`, `.preset`, or `.custom`.
    public static func selection(
        from: Date?,
        to: Date?,
        relativeTo referenceDate: Date,
        calendar: Calendar = .current,
        policy: DateQuickPresetPolicy = .recommended
    ) -> DateQuickSelection {
        guard from != nil || to != nil else { return .none }
        return match(from: from, to: to, relativeTo: referenceDate, calendar: calendar, policy: policy)
            .map(DateQuickSelection.preset) ?? .custom
    }

    /// Tapping an active preset clears the date filter; tapping another selects its range.
    public static func toggledRange(
        for preset: DateQuickPreset,
        currentFrom: Date?,
        currentTo: Date?,
        relativeTo referenceDate: Date,
        calendar: Calendar = .current,
        policy: DateQuickPresetPolicy = .recommended
    ) -> DateQuickRange? {
        guard match(from: currentFrom, to: currentTo, relativeTo: referenceDate, calendar: calendar, policy: policy) != preset else {
            return nil
        }
        return preset.dateRange(relativeTo: referenceDate, calendar: calendar, policy: policy)
    }

    private static func wholeYearRange(year: Int, calendar: Calendar, fallback: Date) -> DateQuickRange {
        let clamped = max(1, year)
        let start = calendar.date(from: DateComponents(year: clamped, month: 1, day: 1)) ?? fallback
        let end = calendar.date(from: DateComponents(year: clamped, month: 12, day: 31)) ?? start
        return DateQuickRange(from: calendar.startOfDay(for: start), to: calendar.startOfDay(for: end))
    }
}
