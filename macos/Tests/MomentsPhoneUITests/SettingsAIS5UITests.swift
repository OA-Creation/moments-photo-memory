import XCTest

/// Settings › Organize with AI (mock-up A7, package S5): toggle, Model row,
/// manual AI setup sheet, and item 25 host-binding UI behavior on iPhone.
/// Uses synthetic fake values only; under `-MomentsUITesting` keys stay in memory.
final class SettingsAIS5UITests: PhoneUITestCase {
    func testSettingsShowsAISectionAndModelSheetRespectsItem25() {
        launch()
        expect("settings.open", "the settings button is missing").tap()

        let settings: XCUIElement = expect("settings", "settings did not open")
        let toggle: XCUIElement = expect("settings.ai-enabled", "the AI organize toggle is missing")
        let modelRow: XCUIElement = expect("settings.ai-model", "the AI model row is missing")
        XCTAssertTrue(
            modelRow.label.contains("Model") && modelRow.label.contains("Custom"),
            "expected Model / Custom row matching A7, got: \(modelRow.label)"
        )

        // Open the AI Model configuration sheet and enter a synthetic custom setup.
        if !modelRow.isHittable { app.swipeUp() }
        modelRow.tap()

        let sheet: XCUIElement = expect("settings.ai-model-sheet", "AI Model sheet did not open")
        let addressField: XCUIElement = expect("settings.ai-address", "address field is missing")
        let modelField: XCUIElement = expect("settings.ai-model-name", "model name field is missing")
        let keyField: XCUIElement = expect("settings.ai-key", "API key field is missing")

        addressField.tap()
        addressField.typeText("https://api.deepseek.com/v1")

        modelField.tap()
        modelField.typeText("deepseek-chat")

        keyField.tap()
        keyField.typeText("fake-ui-key-1111")

        expect("settings.ai-model.done", "Done button is missing").tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: timeout), "Done did not dismiss AI Model sheet")

        // Reopen: the saved setup is restored and changing to another host empties the key (item 25).
        modelRow.tap()
        let reopenedSheet: XCUIElement = expect("settings.ai-model-sheet", "AI Model sheet did not reopen")
        let reopenedAddress: XCUIElement = expect("settings.ai-address", "address field missing on reopen")
        let reopenedKey: XCUIElement = expect("settings.ai-key", "key field missing on reopen")

        XCTAssertEqual(reopenedAddress.value as? String, "https://api.deepseek.com/v1")
        let restoredKey: String = reopenedKey.value as? String ?? ""
        XCTAssertFalse(restoredKey.isEmpty, "expected saved key to be restored for its own host")

        // Replace address with a different host -> key box empties and Test connection refuses to send.
        replaceText(in: reopenedAddress, with: "https://other.example.com/v1")

        let testButton: XCUIElement = expect("settings.ai-test", "Test connection button is missing")
        if !testButton.isHittable { app.swipeUp() }
        testButton.tap()

        let statusLine: XCUIElement = expect("settings.ai-status", "status line did not appear after Test connection")
        XCTAssertTrue(
            statusLine.label.contains("Fill in the address, model name and API key."),
            "expected incomplete status after host change cleared key box, got: \(statusLine.label)"
        )

        expect("settings.ai-model.close", "Close button is missing").tap()
        XCTAssertTrue(reopenedSheet.waitForNonExistence(timeout: timeout), "Close did not dismiss AI Model sheet")

        // Turning AI off hides the Model row; turning it back on restores it.
        let toggleSwitch: XCUIElement = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        toggleSwitch.tap()
        XCTAssertTrue(modelRow.waitForNonExistence(timeout: 5), "Model row should hide when AI is turned off")
        toggleSwitch.tap()
        _ = expect("settings.ai-model", "Model row did not reappear when AI was turned back on")

        expect("settings.close", "Close button is missing on Settings").tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: timeout), "Close did not dismiss Settings")
    }

    private func replaceText(in field: XCUIElement, with text: String) {
        field.tap()
        if let current = field.value as? String, !current.isEmpty {
            // Tap near the trailing edge so the cursor sits at the end before backspacing.
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 4))
        }
        field.typeText(text)
    }
}
