import Foundation

/// A coarse geographic grid point rounded to 0.1 degrees (~11 km at the equator).
///
/// Only this truncated coordinate ever leaves the device for historical weather
/// lookups; exact GPS coordinates are discarded before constructing a request.
public struct CoarseGeoCoordinate: Equatable, Hashable, Codable, Sendable {
    /// Latitude in tenths of a degree (`-900...900`, i.e. `-90.0...90.0`).
    public let latitudeTenths: Int
    /// Longitude in tenths of a degree (`-1799...1800`, with `-180.0` normalized to `180.0`).
    public let longitudeTenths: Int

    public var latitude: Double { Double(latitudeTenths) / 10.0 }
    public var longitude: Double { Double(longitudeTenths) / 10.0 }

    /// Locale-independent ASCII representation (e.g. `"35.7_139.7"`).
    public var gridKey: String {
        "\(Self.formatTenths(latitudeTenths))_\(Self.formatTenths(longitudeTenths))"
    }

    public init?(latitude: Double, longitude: Double) {
        guard latitude.isFinite, longitude.isFinite,
              latitude >= -90.0, latitude <= 90.0,
              longitude >= -180.0, longitude <= 180.0 else {
            return nil
        }
        let latTenths = min(900, max(-900, Int((latitude * 10.0).rounded())))
        var lonTenths = min(1800, max(-1800, Int((longitude * 10.0).rounded())))
        if lonTenths == -1800 {
            lonTenths = 1800
        }
        self.latitudeTenths = latTenths
        self.longitudeTenths = lonTenths
    }

    private static func formatTenths(_ tenths: Int) -> String {
        let sign = tenths < 0 ? "-" : ""
        let magnitude = abs(tenths)
        return "\(sign)\(magnitude / 10).\(magnitude % 10)"
    }
}

/// Stable cache key combining a ~10 km coarse coordinate with a local calendar day (`YYYY-MM-DD`).
public struct WeatherQueryKey: Equatable, Hashable, Codable, Sendable {
    public let coordinate: CoarseGeoCoordinate
    /// Local calendar day in ISO-8601 `YYYY-MM-DD` form.
    public let dayKey: String

    /// Deterministic ASCII key for permanent local cache storage.
    public var storageKey: String {
        "\(dayKey)_\(coordinate.gridKey)"
    }

    public init?(coordinate: CoarseGeoCoordinate, dayKey: String) {
        guard Self.parseDayComponents(dayKey) != nil else { return nil }
        self.coordinate = coordinate
        self.dayKey = dayKey
    }

    public init?(latitude: Double, longitude: Double, captureDate: Date, timeZone: TimeZone) {
        guard let coordinate = CoarseGeoCoordinate(latitude: latitude, longitude: longitude) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: captureDate)
        guard let year = components.year, let month = components.month, let day = components.day,
              year >= 1, year <= 9999 else {
            return nil
        }
        self.coordinate = coordinate
        self.dayKey = Self.formatDayKey(year: year, month: month, day: day)
    }

    /// UTC midnight bounds `[start, end)` for this calendar day, ensuring sub-day
    /// capture timestamps never leave the device.
    public var utcDayWindow: (start: Date, end: Date)? {
        guard let parts = Self.parseDayComponents(dayKey) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let dateComponents = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: parts.year,
            month: parts.month,
            day: parts.day,
            hour: 0,
            minute: 0,
            second: 0
        )
        guard let start = calendar.date(from: dateComponents),
              let end = calendar.date(byAdding: .day, value: 1, to: start) else {
            return nil
        }
        return (start, end)
    }

    public static func utcDayKey(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return formatDayKey(year: c.year ?? 0, month: c.month ?? 0, day: c.day ?? 0)
    }

    private static func formatDayKey(year: Int, month: Int, day: Int) -> String {
        let y = pad(year, width: 4)
        let m = pad(month, width: 2)
        let d = pad(day, width: 2)
        return "\(y)-\(m)-\(d)"
    }

    private static func pad(_ value: Int, width: Int) -> String {
        let raw = String(value)
        if raw.count >= width { return raw }
        return String(repeating: "0", count: width - raw.count) + raw
    }

    private static func parseDayComponents(_ dayKey: String) -> (year: Int, month: Int, day: Int)? {
        let parts = dayKey.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              year >= 1, year <= 9999,
              month >= 1, month <= 12,
              day >= 1, day <= 31 else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else {
            return nil
        }
        let roundTrip = calendar.dateComponents([.year, .month, .day], from: date)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else {
            return nil
        }
        return (year, month, day)
    }
}

/// The complete outbound payload sent to Apple WeatherKit.
///
/// Structurally carries ONLY the 0.1-degree (~10 km) coarse coordinate and the
/// calendar day's UTC date bounds: never exact GPS, sub-day capture time, EXIF,
/// file names, place names, people names, or photo content.
public struct WeatherRequest: Equatable, Hashable, Codable, Sendable {
    public let key: WeatherQueryKey
    public let startDate: Date
    public let endDate: Date

    public init?(key: WeatherQueryKey) {
        guard let window = key.utcDayWindow else { return nil }
        self.key = key
        self.startDate = window.start
        self.endDate = window.end
    }

    public static func make(
        latitude: Double?,
        longitude: Double?,
        captureDate: Date?,
        timeZone: TimeZone
    ) -> WeatherRequest? {
        guard let latitude, let longitude, let captureDate,
              let key = WeatherQueryKey(
                latitude: latitude,
                longitude: longitude,
                captureDate: captureDate,
                timeZone: timeZone
              ) else {
            return nil
        }
        return WeatherRequest(key: key)
    }
}
