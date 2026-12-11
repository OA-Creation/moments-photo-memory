import Foundation

/// Pure deterministic model and pill builder for the Mac long-chapter
/// quick-jump anchor strip (`A-05` Option 1).
///
/// The strip appears **only** on long chapters:
/// - at least `minimumDayCount` (10) days, OR
/// - at least `minimumDistinctCityCount` (3) distinct non-empty cities/places.
///
/// On short weekend or daily chapters (`< 10` days AND `< 3` distinct cities),
/// `build(days:)` returns `nil` so zero extra chrome is shown.
public struct ChapterJumpStrip: Equatable, Sendable {
    /// Minimum number of days that triggers the jump strip on its own.
    public static let minimumDayCount = 10
    /// Minimum number of distinct non-empty cities/places that triggers the jump strip.
    public static let minimumDistinctCityCount = 3
    /// Accessibility identifier for the horizontal anchor strip container.
    public static let stripAccessibilityIdentifier = "trips.detail.jumpStrip"

    /// One day's inputs for building jump-strip anchors.
    public struct DayInput: Equatable, Sendable {
        /// Stable identifier of the day section (`TimelineDay.id`) used as the
        /// `ScrollViewReader` scroll target.
        public let dayID: String
        /// Localized display label for the day (e.g. `"Day 1"`, or a short date
        /// when the chapter has no day numbers).
        public let dayLabel: String
        /// Optional 1-based day number when the chapter counts days.
        public let dayNumber: Int?
        /// City or place labels visited on this day in chronological order.
        /// Callers prefer `place.cityName` and fall back to `place.name`.
        public let placeLabels: [String]

        public init(
            dayID: String,
            dayLabel: String,
            dayNumber: Int? = nil,
            placeLabels: [String] = []
        ) {
            self.dayID = dayID
            self.dayLabel = dayLabel
            self.dayNumber = dayNumber
            self.placeLabels = placeLabels
        }
    }

    public enum Mode: String, Equatable, Sendable {
        /// Chronologically deduplicated city/place pills (`>= 3` distinct places).
        case cities
        /// Day milestone pills (`< 3` distinct places, `>= 10` days).
        case days
    }

    public enum PillKind: String, Equatable, Sendable {
        case city
        case day
    }

    public struct Pill: Identifiable, Equatable, Sendable {
        /// Deterministic unique identifier used for SwiftUI identity and
        /// accessibility (`"trips.detail.jumpChip.<id>"`).
        public let id: String
        public let kind: PillKind
        /// Primary label on the pill (city/place name for `.city`, day label
        /// for `.day`).
        public let title: String
        /// Optional secondary compact hint for `.city` pills (first day label,
        /// e.g. `"Day 1"`), or `nil` for `.day` pills.
        public let subtitle: String?
        /// Target day section ID passed to `ScrollViewProxy.scrollTo(_:anchor:)`.
        public let targetDayID: String
        /// Zero-based index of the target day in the input array.
        public let dayIndex: Int
        /// Optional 1-based day number of the target day.
        public let dayNumber: Int?

        public init(
            id: String,
            kind: PillKind,
            title: String,
            subtitle: String? = nil,
            targetDayID: String,
            dayIndex: Int,
            dayNumber: Int? = nil
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.subtitle = subtitle
            self.targetDayID = targetDayID
            self.dayIndex = dayIndex
            self.dayNumber = dayNumber
        }

        /// Compact combined text (e.g. `"Lisbon · Day 1"` or `"Day 4"`).
        public var displayLabel: String {
            guard let subtitle, !subtitle.isEmpty else { return title }
            return "\(title) · \(subtitle)"
        }

        /// Accessibility identifier for the pill button.
        public var accessibilityIdentifier: String {
            "trips.detail.jumpChip.\(id)"
        }
    }

    public let mode: Mode
    public let pills: [Pill]
    public let dayCount: Int
    public let distinctCityCount: Int

    public init(mode: Mode, pills: [Pill], dayCount: Int, distinctCityCount: Int) {
        self.mode = mode
        self.pills = pills
        self.dayCount = dayCount
        self.distinctCityCount = distinctCityCount
    }

    /// Returns `true` only when a chapter meets the long-chapter threshold
    /// (`>= 10` days OR `>= 3` distinct non-empty cities/places).
    public static func shouldShow(dayCount: Int, distinctCityCount: Int) -> Bool {
        dayCount >= minimumDayCount || distinctCityCount >= minimumDistinctCityCount
    }

    /// Resolves the canonical place label for a stop, preferring the city name
    /// so multiple landmarks in one city collapse to a single city anchor, and
    /// falling back to the place name when no city is recorded.
    public static func resolvePlaceLabel(cityName: String?, placeName: String?) -> String? {
        if let city = cityName?.trimmingCharacters(in: .whitespacesAndNewlines), !city.isEmpty {
            return city
        }
        if let place = placeName?.trimmingCharacters(in: .whitespacesAndNewlines), !place.isEmpty {
            return place
        }
        return nil
    }

    /// Builds a jump strip for `days`, or `nil` when the chapter does not meet
    /// the long-chapter threshold (`< 10` days AND `< 3` distinct cities).
    public static func build(days: [DayInput]) -> ChapterJumpStrip? {
        guard !days.isEmpty else { return nil }

        struct CityOccurrence {
            let name: String
            let dayIndex: Int
            let day: DayInput
        }

        var seenCityKeys: Set<String> = []
        var chronologicalCities: [CityOccurrence] = []

        for (dayIndex, day) in days.enumerated() {
            for rawPlace in day.placeLabels {
                let trimmed = rawPlace.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let normalizedKey = trimmed.lowercased()
                guard seenCityKeys.insert(normalizedKey).inserted else { continue }
                chronologicalCities.append(CityOccurrence(name: trimmed, dayIndex: dayIndex, day: day))
            }
        }

        let dayCount = days.count
        let distinctCityCount = chronologicalCities.count
        guard shouldShow(dayCount: dayCount, distinctCityCount: distinctCityCount) else {
            return nil
        }

        if distinctCityCount >= minimumDistinctCityCount {
            let pills: [Pill] = chronologicalCities.enumerated().map { ordinal, occurrence in
                let trimmedDayLabel = occurrence.day.dayLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                return Pill(
                    id: "city.\(ordinal).\(occurrence.day.dayID)",
                    kind: .city,
                    title: occurrence.name,
                    subtitle: trimmedDayLabel.isEmpty ? nil : trimmedDayLabel,
                    targetDayID: occurrence.day.dayID,
                    dayIndex: occurrence.dayIndex,
                    dayNumber: occurrence.day.dayNumber
                )
            }
            return ChapterJumpStrip(
                mode: .cities,
                pills: pills,
                dayCount: dayCount,
                distinctCityCount: distinctCityCount
            )
        }

        let pills: [Pill] = days.enumerated().map { index, day in
            let trimmedDayLabel = day.dayLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = trimmedDayLabel.isEmpty ? day.dayID : trimmedDayLabel
            return Pill(
                id: "day.\(day.dayID)",
                kind: .day,
                title: title,
                subtitle: nil,
                targetDayID: day.dayID,
                dayIndex: index,
                dayNumber: day.dayNumber
            )
        }
        return ChapterJumpStrip(
            mode: .days,
            pills: pills,
            dayCount: dayCount,
            distinctCityCount: distinctCityCount
        )
    }
}
