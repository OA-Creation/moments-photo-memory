import Foundation

/// The minimum information needed to build places and routes from a photo.
public struct PhotoStop: Equatable, Hashable, Sendable {
    public let id: String
    public let date: Date
    public let coordinate: GeoPoint?
    /// Days since 1970-01-01 in the photo's own local calendar (parsed from
    /// `localDayKey`, `yyyy-MM-dd`). When nil, falls back to `date` shifted by
    /// `timeZoneOffsetMinutes` (or UTC when nil).
    public let localDayOrdinal: Int?
    /// Capture time zone offset from UTC in minutes, when known.
    public let timeZoneOffsetMinutes: Int?

    public init(
        id: String,
        date: Date,
        coordinate: GeoPoint? = nil,
        localDayOrdinal: Int? = nil,
        timeZoneOffsetMinutes: Int? = nil
    ) {
        self.id = id
        self.date = date
        self.coordinate = coordinate
        self.localDayOrdinal = localDayOrdinal
        self.timeZoneOffsetMinutes = timeZoneOffsetMinutes
    }

    /// Parses a `yyyy-MM-dd` day key into days since 1970-01-01.
    public static func dayOrdinal(from dayKey: String?) -> Int? {
        guard let dayKey else { return nil }
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        return Int((date.timeIntervalSince1970 / 86_400).rounded(.down))
    }

    /// The photo's own local day ordinal: `localDayOrdinal` if provided,
    /// otherwise `date` shifted by `timeZoneOffsetMinutes` (UTC when nil).
    public var effectiveDayOrdinal: Int {
        if let localDayOrdinal { return localDayOrdinal }
        let shifted = date.timeIntervalSince1970 + Double((timeZoneOffsetMinutes ?? 0) * 60)
        return Int((shifted / 86_400).rounded(.down))
    }
}
