import SwiftUI

/// Settings › General's Weather section: native on/off switch and calm one-line
/// privacy note explaining that a rough (~10 km) location is sent to Apple.
/// Stored per device in `WeatherSettings.store` and never synced.
struct WeatherSettingsSection: View {
    static let toggleAccessibilityIdentifier = "settings.weather.enabled"
    static let noteAccessibilityIdentifier = "settings.weather.note"

    private let defaults: UserDefaults
    private let arguments: [String]
    @State private var isEnabled: Bool

    init(
        defaults: UserDefaults = WeatherSettings.store,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        self.defaults = defaults
        self.arguments = arguments
        self._isEnabled = State(
            initialValue: WeatherSettings.isEnabled(in: defaults, arguments: arguments)
        )
    }

    var body: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { isEnabled },
                    set: { next in
                        WeatherSettings.setEnabled(next, in: defaults)
                        isEnabled = WeatherSettings.isEnabled(in: defaults, arguments: arguments)
                    }
                )
            ) {
                Text("Show weather for the day", tableName: "Settings")
                    .foregroundStyle(Paper.ink)
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier(Self.toggleAccessibilityIdentifier)
            .onAppear {
                isEnabled = WeatherSettings.isEnabled(in: defaults, arguments: arguments)
            }
            .onReceive(NotificationCenter.default.publisher(for: .weatherSettingsDidChange)) { _ in
                let current = WeatherSettings.isEnabled(in: defaults, arguments: arguments)
                if isEnabled != current {
                    isEnabled = current
                }
            }
        } header: {
            Text("Weather", tableName: "Settings")
        } footer: {
            Text(
                "To show the weather, Moments sends a rough location (about 10 km) to Apple.",
                tableName: "Settings"
            )
            .font(.caption)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(Self.noteAccessibilityIdentifier)
        }
    }
}
