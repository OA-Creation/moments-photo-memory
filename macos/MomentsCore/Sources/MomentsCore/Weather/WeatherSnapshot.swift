import Foundation

/// Normalized weather condition mapped from Apple WeatherKit's `WeatherCondition` raw values.
public enum WeatherConditionKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case clear
    case mostlyClear
    case partlyCloudy
    case cloudy
    case foggy
    case hazy
    case windy
    case lightRain
    case rain
    case heavyRain
    case freezingRain
    case thunderstorms
    case lightSnow
    case snow
    case heavySnow
    case sleet
    case hail
    case hot
    case frigid

    /// Maps an Apple `WeatherKit.WeatherCondition.rawValue` string into a normalized kind.
    public init(appleConditionRawValue: String) {
        switch appleConditionRawValue {
        case "clear": self = .clear
        case "mostlyClear": self = .mostlyClear
        case "partlyCloudy": self = .partlyCloudy
        case "cloudy", "mostlyCloudy": self = .cloudy
        case "foggy": self = .foggy
        case "haze", "smoky", "blowingDust": self = .hazy
        case "breezy", "windy": self = .windy
        case "drizzle", "sunShowers": self = .lightRain
        case "rain": self = .rain
        case "heavyRain": self = .heavyRain
        case "freezingDrizzle", "freezingRain": self = .freezingRain
        case "isolatedThunderstorms", "scatteredThunderstorms", "thunderstorms",
             "strongStorms", "tropicalStorm", "hurricane":
            self = .thunderstorms
        case "flurries", "sunFlurries": self = .lightSnow
        case "snow", "blowingSnow": self = .snow
        case "heavySnow", "blizzard": self = .heavySnow
        case "sleet", "wintryMix": self = .sleet
        case "hail": self = .hail
        case "hot": self = .hot
        case "frigid": self = .frigid
        default: self = .cloudy
        }
    }

    public var defaultSymbolName: String {
        switch self {
        case .clear, .mostlyClear: return "sun.max"
        case .partlyCloudy: return "cloud.sun"
        case .cloudy: return "cloud"
        case .foggy: return "cloud.fog"
        case .hazy: return "sun.haze"
        case .windy: return "wind"
        case .lightRain: return "cloud.drizzle"
        case .rain: return "cloud.rain"
        case .heavyRain: return "cloud.heavyrain"
        case .freezingRain, .sleet: return "cloud.sleet"
        case .thunderstorms: return "cloud.bolt.rain"
        case .lightSnow, .snow, .heavySnow: return "cloud.snow"
        case .hail: return "cloud.hail"
        case .hot: return "thermometer.sun"
        case .frigid: return "thermometer.snowflake"
        }
    }
}

/// Cached historical daily weather summary for a single `(dayKey, ~10 km coordinate)` cell.
public struct DayWeatherSnapshot: Equatable, Hashable, Codable, Sendable {
    public let key: WeatherQueryKey
    public let conditionKind: WeatherConditionKind
    public let symbolName: String
    public let highCelsius: Double
    public let lowCelsius: Double
    public let fetchedAt: Date

    public init(
        key: WeatherQueryKey,
        conditionKind: WeatherConditionKind,
        symbolName: String? = nil,
        highCelsius: Double,
        lowCelsius: Double,
        fetchedAt: Date = Date()
    ) {
        self.key = key
        self.conditionKind = conditionKind
        let trimmedSymbol = symbolName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.symbolName = trimmedSymbol.isEmpty ? conditionKind.defaultSymbolName : trimmedSymbol
        self.highCelsius = highCelsius
        self.lowCelsius = lowCelsius
        self.fetchedAt = Date(timeIntervalSince1970: fetchedAt.timeIntervalSince1970.rounded(.towardZero))
    }

    /// Rounded daytime representative temperature in Celsius (midpoint of daily high and low).
    public var representativeCelsius: Int {
        Int(((highCelsius + lowCelsius) / 2.0).rounded())
    }
}
