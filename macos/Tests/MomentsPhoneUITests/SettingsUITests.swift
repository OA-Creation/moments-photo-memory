import XCTest

/// Settings (mock-up A7, packages U7 and S5): partner and sync rows, AI toggle
/// and model row, version, and the Send Diagnostics preview and failure handling.
final class SettingsUITests: PhoneUITestCase {
    func testSettingsShowsPartnerSyncAndAbout() {
        launch()
        expect("settings.open", "the settings button is missing").tap()

        let settings: XCUIElement = expect("settings", "settings did not open")
        let partner: XCUIElement = expect("settings.partner", "the partner row is missing")
        let partnerReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS '3' AND label CONTAINS 'Joined'"),
            object: partner
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [partnerReady], timeout: timeout),
            .completed,
            "expected 3 shared chapters and Joined badge in partner row, got: \(partner.label)"
        )

        let sync: XCUIElement = expect("settings.sync", "the sync row is missing")
        let syncReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS 'Up to date'"),
            object: sync
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [syncReady], timeout: timeout),
            .completed,
            "expected up-to-date status in sync row, got: \(sync.label)"
        )

        _ = expect("settings.ai-enabled", "the AI organize toggle is missing")
        _ = expect("settings.ai-model", "the AI model row is missing")
        _ = expect("settings.version", "the version row is missing")
        _ = expect("settings.sendDiagnostics", "the Send Diagnostics row is missing")

        expect("settings.close", "the close button is missing").tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: timeout), "close did not dismiss settings")
    }

    func testSendDiagnosticsShowsPreviewAndSurvivesFailedSend() {
        launch(scenario: "offline", more: ["-MomentsFeedbackHostForTesting", "diagnostics.invalid"])
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        let sync: XCUIElement = expect("settings.sync", "the sync row is missing")
        let offlineReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS 'No connection'"),
            object: sync
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [offlineReady], timeout: timeout),
            .completed,
            "expected offline status in sync row, got: \(sync.label)"
        )

        let openDiagnostics: XCUIElement = expect("settings.sendDiagnostics", "the Send Diagnostics row is missing")
        if !openDiagnostics.isHittable { app.swipeUp() }
        openDiagnostics.tap()

        let sheet: XCUIElement = expect("diagnostics.send-sheet", "Send Diagnostics sheet did not open")
        let preview: XCUIElement = expect("diagnostics.preview", "no diagnostics preview")
        let text: String = (preview.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? preview.label
        XCTAssertTrue(text.contains("Moments diagnostics"), "unexpected diagnostics preview: \(text)")
        XCTAssertTrue(text.contains("iOS:"), "diagnostics preview missing iOS platform line: \(text)")
        XCTAssertTrue(text.contains("sync:"), "diagnostics preview missing sync section: \(text)")
        _ = expect("diagnostics.save-file", "Save as File button is missing")

        let sendButton: XCUIElement = expect("diagnostics.send", "Send button is missing")
        if !sendButton.isHittable { app.swipeUp() }
        sendButton.tap()

        _ = expect("diagnostics.send-failed", "sending to an unreachable host did not show failure", timeout: 40)
        XCTAssertTrue(preview.exists, "diagnostics preview disappeared after a failed send")
        XCTAssertTrue(sendButton.exists, "retry button missing after a failed send")

        expect("diagnostics.close", "close button missing on diagnostics sheet").tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: timeout), "close did not dismiss Send Diagnostics sheet")
    }
}
