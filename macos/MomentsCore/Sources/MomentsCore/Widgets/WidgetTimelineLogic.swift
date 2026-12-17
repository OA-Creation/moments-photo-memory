import Foundation

/// Pure-Foundation timeline loading, midnight freshness, and redaction decisions shared by
/// WidgetKit extensions and cross-platform tests.
public enum WidgetTimelineLogic {
    /// Low-cost fallback refresh interval for `PartnerLatestTimelineProvider` (4/day max;
    /// live updates arrive via `WidgetCenter.shared.reloadTimelines(ofKind:)`).
    public static let partnerFallbackRefreshInterval: TimeInterval = 6 * 3600

    public static func localCalendarDayKey(for date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = c.year, let m = c.month, let d = c.day else { return "" }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    public static func resolveWidgetAppGroupID(
        infoPlistValue: String?,
        bundleIdentifier: String?,
        isMacOS: Bool,
        entitlementCheck: (String) -> Bool
    ) -> String? {
        guard isMacOS else {
            return WidgetAppGroupChannel.configuredIdentifier(fromInfoPlist: infoPlistValue)
        }
        guard let id = WidgetAppGroupChannel.identifier(forBundleIdentifier: bundleIdentifier, infoPlistOverride: infoPlistValue),
              entitlementCheck(id) else { return nil }
        return id
    }

    public static func shouldLoadFullSnapshot(
        isCircularAccessory: Bool,
        isRectangularAccessory: Bool,
        alwaysHideLockScreen: Bool
    ) -> Bool {
        if isCircularAccessory { return false }
        if isRectangularAccessory && alwaysHideLockScreen { return false }
        return true
    }

    public static func shouldRedactSmallWidget(
        isSystemRedacted: Bool,
        showsContainerBackground: Bool,
        alwaysHideLockScreen: Bool
    ) -> Bool {
        isSystemRedacted || (!showsContainerBackground && alwaysHideLockScreen)
    }

    /// Drops stale "On This Day" entries once local midnight passes while preserving `latestFromPartner`.
    public static func projectForDay(
        snapshot: WidgetSnapshot?,
        redacted: LockScreenRedactedWidgetSnapshot?,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> (snapshot: WidgetSnapshot?, redacted: LockScreenRedactedWidgetSnapshot?) {
        let today = localCalendarDayKey(for: now, calendar: calendar)
        let projectedSnapshot = snapshot.map { s -> WidgetSnapshot in
            guard s.calendarDayKey != today else { return s }
            return WidgetSnapshot(
                schemaVersion: s.schemaVersion, generatedAt: s.generatedAt, calendarDayKey: s.calendarDayKey,
                privacyPolicy: s.privacyPolicy, onThisDay: [], latestFromPartner: s.latestFromPartner
            )
        }
        let projectedRedacted = redacted.map { r -> LockScreenRedactedWidgetSnapshot in
            guard r.calendarDayKey != today else { return r }
            return LockScreenRedactedWidgetSnapshot(
                schemaVersion: r.schemaVersion, generatedAt: r.generatedAt, calendarDayKey: r.calendarDayKey,
                onThisDay: nil, latestFromPartner: r.latestFromPartner
            )
        }
        return (projectedSnapshot, projectedRedacted)
    }

    public static func partnerRefreshDate(after date: Date) -> Date {
        date.addingTimeInterval(partnerFallbackRefreshInterval)
    }

    public static func resolvedPartnerDisplayName(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static func lockScreenOnThisDaySubtitle(agoLabel: String, coarseCity: String?) -> String {
        let city = coarseCity?.trimmingCharacters(in: .whitespacesAndNewlines)
        return [agoLabel, (city?.isEmpty == false ? city : nil)].compactMap { $0 }.joined(separator: " · ")
    }
}
