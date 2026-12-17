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

        // Product #33 iOS: manual media cache picker moved off the main screen into automatic management.
        XCTAssertNil(
            find("sharing.cache-budget-picker", timeout: 0.5),
            "media cache limit picker should no longer appear on the main Settings screen"
        )

        // Product #38: calm iCloud backup note and one-tap Save Memories as Text action.
        let exportRow: XCUIElement = scrollToElement("settings.export-memories", message: "Save Memories as Text row is missing")
        XCTAssertTrue(exportRow.exists, "Save Memories as Text row should exist")
        _ = scrollToElement("settings.icloud-backup-note", message: "calm iCloud automatic backup note is missing")

        _ = scrollToElement("settings.version", message: "the version row is missing")
        _ = scrollToElement("settings.sendDiagnostics", message: "the Send Diagnostics row is missing")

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

        let openDiagnostics: XCUIElement = scrollToElement("settings.sendDiagnostics", message: "the Send Diagnostics row is missing")
        openDiagnostics.tap()

        let sheet: XCUIElement = expect("diagnostics.send-sheet", "Send Diagnostics page did not push")
        XCTAssertTrue(
            app.navigationBars["Send Diagnostics"].waitForExistence(timeout: timeout),
            "Send Diagnostics should push as a second-level page with a system navigation bar"
        )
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

        app.navigationBars["Send Diagnostics"].buttons.firstMatch.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: timeout), "back button did not pop Send Diagnostics page")
        XCTAssertTrue(
            app.navigationBars["Settings"].waitForExistence(timeout: timeout),
            "popping Send Diagnostics did not return to Settings"
        )
    }

    func testSettingsKeepsLanguageTranslationControlsAndFaultAccessibility() {
        launch(scenario: "updateNeeded")
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        // Tech #39: problem/fault sync row stays accessible as a container.
        let syncFault: XCUIElement = expect("settings.sync", "the sync problem row is missing")
        XCTAssertTrue(syncFault.exists)

        // Language section shipped in #658 stays intact (auto-translate toggle + engine picker).
        _ = scrollToElement("settings.language", message: "Language row is missing")
        _ = scrollToElement("settings.language.autoTranslate", message: "Auto-translate toggle is missing")
        _ = scrollToElement("settings.language.engine.apple", message: "Apple offline translation option is missing")
        _ = scrollToElement("settings.language.engine.cloudAI", message: "My AI translation option is missing")
    }

    /// Native `List(.insetGrouped)` lazily materializes off-screen cells, so
    /// scroll the list down until `identifier` appears and is hittable.
    private func scrollToElement(
        _ identifier: String,
        message: String,
        maxSwipes: Int = 5
    ) -> XCUIElement {
        if let found = find(identifier, timeout: 1.5), found.isHittable {
            return found
        }
        let list: XCUIElement = app.collectionViews["settings"].firstMatch
        let scrollTarget: XCUIElement = list.exists ? list : app
        for _ in 0..<maxSwipes {
            scrollTarget.swipeUp()
            if let found = find(identifier, timeout: 1.0), found.isHittable {
                return found
            }
        }
        return expect(identifier, message)
    }
}
