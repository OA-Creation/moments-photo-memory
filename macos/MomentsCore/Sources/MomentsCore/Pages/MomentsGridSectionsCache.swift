import Foundation

/// Value-type identity for the `Calendar` properties that influence date-based
/// filtering, year search matching, and day grouping.
public struct MomentsGridCalendarKey: Equatable, Hashable, Sendable {
    public let identifier: Calendar.Identifier
    public let timeZoneIdentifier: String
    public let timeZoneSecondsFromGMT: Int
    public let firstWeekday: Int
    public let minimumDaysInFirstWeek: Int
    public let localeIdentifier: String?

    public init(_ calendar: Calendar) {
        self.identifier = calendar.identifier
        self.timeZoneIdentifier = calendar.timeZone.identifier
        self.timeZoneSecondsFromGMT = calendar.timeZone.secondsFromGMT()
        self.firstWeekday = calendar.firstWeekday
        self.minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
        self.localeIdentifier = calendar.locale?.identifier
    }
}

/// Pure search-query tokenization and normalization shared between the Moments
/// grid projection and its section cache key so whitespace/case/diacritic
/// equivalents reuse cached results.
public enum MomentsGridSearchQuery {
    /// Splits a raw search string into non-empty whitespace-delimited tokens.
    public static func tokens(from query: String) -> [String] {
        query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    /// Normalizes text for diacritic- and case-insensitive matching so
    /// `"betonnage"` matches `"Bétonnage"` and `"cafe"` matches `"Café"`.
    public static func fold(_ text: String, locale: Locale? = .current) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: locale)
    }

    /// Canonical normalized representation of `query` for cache keys.
    /// Equivalent queries (`"  Café   2024 "` vs `"cafe 2024"`) produce the
    /// exact same key.
    public static func normalized(from query: String, locale: Locale? = .current) -> String {
        tokens(from: query)
            .map { fold($0, locale: locale) }
            .joined(separator: " ")
    }
}

/// Exact invalidation key for cached `MomentsGridProjection.sections(...)`
/// results: input version, active `ChapterFilter`, normalized search query,
/// and calendar/time-zone identity.
public struct MomentsGridSectionsCacheKey: Equatable, Hashable, Sendable {
    public let inputVersion: Int
    public let filter: ChapterFilter
    public let normalizedSearchQuery: String
    public let calendarKey: MomentsGridCalendarKey

    public init(
        inputVersion: Int,
        filter: ChapterFilter,
        normalizedSearchQuery: String,
        calendarKey: MomentsGridCalendarKey
    ) {
        self.inputVersion = inputVersion
        self.filter = filter
        self.normalizedSearchQuery = normalizedSearchQuery
        self.calendarKey = calendarKey
    }

    public init(
        inputVersion: Int,
        filter: ChapterFilter,
        searchQuery: String,
        calendar: Calendar,
        searchLocale: Locale? = .current
    ) {
        self.inputVersion = inputVersion
        self.filter = filter
        self.normalizedSearchQuery = MomentsGridSearchQuery.normalized(
            from: searchQuery,
            locale: searchLocale
        )
        self.calendarKey = MomentsGridCalendarKey(calendar)
    }
}

/// Single-entry cache keyed by `MomentsGridSectionsCacheKey` so repeated
/// SwiftUI body evaluations (pinch frames, sheet toggles, zoom tier changes)
/// reuse projected Moments sections in O(1) without re-filtering or re-sorting.
public final class MomentsGridSectionsCache<Value> {
    private var lastKey: MomentsGridSectionsCacheKey?
    private var cachedValue: Value?
    public private(set) var computeCount = 0
    public private(set) var hitCount = 0

    public init() {}

    public func value(
        for key: MomentsGridSectionsCacheKey,
        compute: () -> Value
    ) -> Value {
        if lastKey == key, let cachedValue {
            hitCount += 1
            return cachedValue
        }
        let built: Value = compute()
        lastKey = key
        cachedValue = built
        computeCount += 1
        return built
    }

    public func invalidate() {
        lastKey = nil
        cachedValue = nil
    }
}
