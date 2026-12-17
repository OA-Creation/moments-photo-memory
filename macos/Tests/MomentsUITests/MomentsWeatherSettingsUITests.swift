import XCTest

/// Focused Mac UI tests for P-Weather W2 Settings:
/// - Settings › General shows the Weather section with switch ON by default and
///   the one-line rough-location privacy note.
/// - Turning the switch OFF persists across closing and reopening Settings.
/// - Launching with the `-MomentsWeather NO` kill switch forces the switch OFF.
final class MomentsWeatherSettingsUITests: XCTestCase {
    private let timeout: TimeInterval = 10

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp(extraArguments: [String] = [], language: String = "en") -> XCUIApplication {
        let locale = language == "zh-Hans" ? "zh_CN" : "en_US"
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ] + extraArguments
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments window did not open")
        return app
    }

    private func find(_ app: XCUIApplication, _ id: String, timeout: TimeInterval? = nil) -> XCUIElement {
        let element = app.descendants(matching: .any).matching(identifier: id).firstMatch
        _ = element.waitForExistence(timeout: timeout ?? self.timeout)
        return element
    }

    func testSettingsGeneralShowsWeatherSwitchOnByDefaultWithPrivacyNoteAndKillSwitch() {
        let app = launchApp()
        defer { app.terminate() }

        app.openSettings()
        app.showSettingsTab(.general)

        let toggle = find(app, "settings.weather.enabled")
        XCTAssertTrue(toggle.exists, "Settings › General should show the Weather toggle")
        XCTAssertEqual(toggle.value as? Int, 1, "Weather toggle must default to ON")

        let note = find(app, "settings.weather.note")
        XCTAssertTrue(note.exists, "Settings › General should show the Weather privacy note")
        let noteText = (note.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? note.label
        XCTAssertTrue(
            noteText.contains("rough location (about 10 km)") && noteText.contains("Apple"),
            "Unexpected Mac Weather privacy note: \(noteText)"
        )

        // Toggle OFF, close Settings, reopen -> stays OFF on this Mac.
        toggle.click()
        let offExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == 0"),
            object: toggle
        )
        XCTAssertEqual(XCTWaiter.wait(for: [offExpectation], timeout: 5), .completed, "Weather toggle did not turn OFF")

        app.typeKey("w", modifierFlags: .command)
        app.openSettings()
        app.showSettingsTab(.general)

        let reopenedToggle = find(app, "settings.weather.enabled")
        XCTAssertTrue(reopenedToggle.exists, "Weather toggle should exist after reopening Settings")
        XCTAssertEqual(reopenedToggle.value as? Int, 0, "Weather OFF state must persist across reopening Settings")

        app.terminate()

        // Kill switch (-MomentsWeather NO) forces OFF on a fresh launch.
        let killedApp = launchApp(extraArguments: ["-MomentsWeather", "NO"])
        defer { killedApp.terminate() }

        killedApp.openSettings()
        killedApp.showSettingsTab(.general)

        let killedToggle = find(killedApp, "settings.weather.enabled")
        XCTAssertTrue(killedToggle.exists, "Weather toggle should exist under kill switch")
        XCTAssertEqual(killedToggle.value as? Int, 0, "Kill switch -MomentsWeather NO must force Weather OFF")
    }
}
