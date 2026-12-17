import Foundation
import MomentsCore
import SwiftUI

/// Quiet inline weather summary (for example `"小雨 · 16°C"`), shared across Mac and iPhone.
struct WeatherBadge: View {
    @Environment(\.locale) private var locale
    let snapshot: DayWeatherSnapshot
    var font: Font = .callout
    var accessibilityID: String = "viewer.weather"

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: snapshot.symbolName)
                .inlineIcon()
                .accessibilityHidden(true)
            Text(Self.displayText(for: snapshot, locale: locale))
                .monospacedDigit()
        }
        .font(font)
        .foregroundStyle(Paper.muted)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(accessibilityID)
    }

    static func displayText(
        for snapshot: DayWeatherSnapshot,
        locale: Locale = .autoupdatingCurrent,
        bundle: Bundle = .main
    ) -> String {
        let condition = localizedCondition(snapshot.conditionKind, bundle: bundle)
        let temperature = formattedTemperature(celsius: snapshot.representativeCelsius, locale: locale)
        return "\(condition) · \(temperature)"
    }

    static func formattedTemperature(
        celsius: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let measurement = Measurement(value: Double(celsius), unit: UnitTemperature.celsius)
        let formatter = MeasurementFormatter()
        formatter.locale = locale
        formatter.unitOptions = .naturalScale
        formatter.unitStyle = .short
        formatter.numberFormatter.maximumFractionDigits = 0
        formatter.numberFormatter.minimumFractionDigits = 0
        return formatter.string(from: measurement)
    }

    static func localizedCondition(_ kind: WeatherConditionKind, bundle: Bundle = .main) -> String {
        switch kind {
        case .clear: return String(localized: "Clear Sky", table: "MainWindow", bundle: bundle)
        case .mostlyClear: return String(localized: "Mostly Clear", table: "MainWindow", bundle: bundle)
        case .partlyCloudy: return String(localized: "Partly Cloudy", table: "MainWindow", bundle: bundle)
        case .cloudy: return String(localized: "Cloudy", table: "MainWindow", bundle: bundle)
        case .foggy: return String(localized: "Foggy", table: "MainWindow", bundle: bundle)
        case .hazy: return String(localized: "Hazy", table: "MainWindow", bundle: bundle)
        case .windy: return String(localized: "Windy", table: "MainWindow", bundle: bundle)
        case .lightRain: return String(localized: "Light Rain", table: "MainWindow", bundle: bundle)
        case .rain: return String(localized: "Rain", table: "MainWindow", bundle: bundle)
        case .heavyRain: return String(localized: "Heavy Rain", table: "MainWindow", bundle: bundle)
        case .freezingRain: return String(localized: "Freezing Rain", table: "MainWindow", bundle: bundle)
        case .thunderstorms: return String(localized: "Thunderstorms", table: "MainWindow", bundle: bundle)
        case .lightSnow: return String(localized: "Light Snow", table: "MainWindow", bundle: bundle)
        case .snow: return String(localized: "Snow", table: "MainWindow", bundle: bundle)
        case .heavySnow: return String(localized: "Heavy Snow", table: "MainWindow", bundle: bundle)
        case .sleet: return String(localized: "Sleet", table: "MainWindow", bundle: bundle)
        case .hail: return String(localized: "Hail", table: "MainWindow", bundle: bundle)
        case .hot: return String(localized: "Hot", table: "MainWindow", bundle: bundle)
        case .frigid: return String(localized: "Freezing", table: "MainWindow", bundle: bundle)
        }
    }
}
