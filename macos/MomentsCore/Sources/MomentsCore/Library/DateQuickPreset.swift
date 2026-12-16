import Foundation

/// Centralized policy for one-tap date filter presets (P-FilterCal Q2).
public struct DateQuickPresetPolicy: Equatable, Hashable, Sendable {
    public let orderedPresets: [DateQuickPreset]
    public let rollingWindowDays: Int
    /// Whether quick-presets sit inline in the primary filter bar (Q2 A, recommended).
    public let showsInlinePresets: Bool

    public init(
        orderedPresets: [DateQuickPreset] = [.last30Days, .thisYear, .lastYear],
        rollingWindowDays: Int = 30, showsInlinePresets: Bool = true
    ) {
        self.orderedPresets = orderedPresets; self.rollingWindowDays = max(1, rollingWindowDays)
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
        self.from = to < from ? to : from; self.to = to < from ? from : to
    }

    public func dayCount(in calendar: Calendar = .current) -> Int {
        let start = calendar.startOfDay(for: from), end = calendar.startOfDay(for: to)
        return max(1, (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1)
    }

    /// Matches `LibraryModel` date-filtering semantics using `<` only (no `Date.>=` / `Date.<=`).
    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let start = calendar.startOfDay(for: from)
        guard !(date < start) else { return false }
        let endStart = calendar.startOfDay(for: to)
        if let endExclusive = calendar.date(byAdding: .day, value: 1, to: endStart) { return date < endExclusive }
        return !(endStart < calendar.startOfDay(for: date))
    }
}

/// Which date pill is currently active in the filter bar.
public enum DateQuickSelection: Equatable, Hashable, Sendable {
    case none, preset(DateQuickPreset), custom
}

/// One-tap date filter presets shown beside the 5-mode custom date picker.
public enum DateQuickPreset: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case last30Days, thisYear, lastYear

    public var id: String { rawValue }

    /// Resolves the inclusive start-of-day range relative to `referenceDate`.
    public func dateRange(
        relativeTo referenceDate: Date, calendar: Calendar = .current, policy: DateQuickPresetPolicy = .recommended
    ) -> DateQuickRange {
        let todayStart = calendar.startOfDay(for: referenceDate)
        switch self {
        case .last30Days:
            let start = calendar.date(byAdding: .day, value: -(max(1, policy.rollingWindowDays) - 1), to: todayStart) ?? todayStart
            return DateQuickRange(from: calendar.startOfDay(for: start), to: todayStart)
        case .thisYear:
            return Self.wholeYearRange(year: calendar.component(.year, from: todayStart), calendar: calendar, fallback: todayStart)
        case .lastYear:
            return Self.wholeYearRange(year: calendar.component(.year, from: todayStart) - 1, calendar: calendar, fallback: todayStart)
        }
    }

    /// Returns the matching preset when `(from, to)` equals a configured preset for `referenceDate`.
    public static func match(
        from: Date?, to: Date?, relativeTo referenceDate: Date,
        calendar: Calendar = .current, policy: DateQuickPresetPolicy = .recommended
    ) -> DateQuickPreset? {
        guard let from, let to else { return nil }
        let normalized = DateQuickRange(from: calendar.startOfDay(for: from), to: calendar.startOfDay(for: to))
        return policy.orderedPresets.first { $0.dateRange(relativeTo: referenceDate, calendar: calendar, policy: policy) == normalized }
    }

    /// Classifies the current filter state into `.none`, `.preset`, or `.custom`.
    public static func selection(
        from: Date?, to: Date?, relativeTo referenceDate: Date,
        calendar: Calendar = .current, policy: DateQuickPresetPolicy = .recommended
    ) -> DateQuickSelection {
        guard from != nil || to != nil else { return .none }
        return match(from: from, to: to, relativeTo: referenceDate, calendar: calendar, policy: policy).map(DateQuickSelection.preset) ?? .custom
    }

    /// Tapping an active preset clears the date filter; tapping another selects its range.
    public static func toggledRange(
        for preset: DateQuickPreset, currentFrom: Date?, currentTo: Date?,
        relativeTo referenceDate: Date, calendar: Calendar = .current, policy: DateQuickPresetPolicy = .recommended
    ) -> DateQuickRange? {
        match(from: currentFrom, to: currentTo, relativeTo: referenceDate, calendar: calendar, policy: policy) == preset
            ? nil
            : preset.dateRange(relativeTo: referenceDate, calendar: calendar, policy: policy)
    }

    private static func wholeYearRange(year: Int, calendar: Calendar, fallback: Date) -> DateQuickRange {
        let clamped = max(1, year)
        let start = calendar.date(from: DateComponents(year: clamped, month: 1, day: 1)) ?? fallback
        let end = calendar.date(from: DateComponents(year: clamped, month: 12, day: 31)) ?? start
        return DateQuickRange(from: calendar.startOfDay(for: start), to: calendar.startOfDay(for: end))
    }
}
