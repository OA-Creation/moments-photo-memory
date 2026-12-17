import Network
import UIKit
import XCTest

/// Settings › Organize with AI (mock-up A7, package S5): toggle, Model row,
/// manual AI setup sheet, provider presets, shared-prefix paste confirmation,
/// model list Picker / manual fallback, and item 25 host-binding UI behavior on iPhone.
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

        // Open the pushed AI Model subpage and enter a synthetic custom setup.
        if !modelRow.isHittable { app.swipeUp() }
        modelRow.tap()

        let sheet: XCUIElement = expect("settings.ai-model-sheet", "AI Model page did not push")
        XCTAssertTrue(
            app.navigationBars["Model"].waitForExistence(timeout: timeout),
            "AI Model should push as a second-level page with a system navigation bar"
        )
        let addressField: XCUIElement = expect("settings.ai-address", "address field is missing")
        let modelField: XCUIElement = expect("settings.ai-model-name", "model name field is missing")
        let keyField: XCUIElement = expect("settings.ai-key", "API key field is missing")

        addressField.tap()
        addressField.typeText("https://api.deepseek.com/v1")

        modelField.tap()
        modelField.typeText("deepseek-chat")

        keyField.tap()
        keyField.typeText("fake-ui-key-1111")

        app.navigationBars["Model"].buttons.firstMatch.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: timeout), "Back button did not pop AI Model page")

        // Reopen: the saved setup is restored and changing to another host empties the key (item 25).
        modelRow.tap()
        let reopenedSheet: XCUIElement = expect("settings.ai-model-sheet", "AI Model page did not push again")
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

        app.navigationBars["Model"].buttons.firstMatch.tap()
        XCTAssertTrue(reopenedSheet.waitForNonExistence(timeout: timeout), "Back button did not pop AI Model page")

        // Turning AI off hides the Model row; turning it back on restores it.
        let toggleSwitch: XCUIElement = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        toggleSwitch.tap()
        XCTAssertTrue(modelRow.waitForNonExistence(timeout: 5), "Model row should hide when AI is turned off")
        toggleSwitch.tap()
        _ = expect("settings.ai-model", "Model row did not reappear when AI was turned back on")

        expect("settings.close", "Close button is missing on Settings").tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: timeout), "Close did not dismiss Settings")
    }

    func testProviderSwitchBackToCustomSharedPrefixConfirmAndModelPicker() throws {
        let stub = try PhoneModelListStubServer()
        try stub.start()
        addTeardownBlock { stub.stop() }

        launch()
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        let modelRow: XCUIElement = expect("settings.ai-model", "the AI model row is missing")
        if !modelRow.isHittable { app.swipeUp() }
        modelRow.tap()
        let sheet: XCUIElement = expect("settings.ai-model-sheet", "AI Model sheet did not open")

        // 1. Pick a built-in preset, then switch back to Custom -> must stay on Custom (not snap back).
        let providerPicker: XCUIElement = expect("settings.ai-provider", "provider picker is missing")
        let addressField: XCUIElement = expect("settings.ai-address", "address field is missing")
        providerPicker.tap()
        let presetOption = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Alibaba Bailian")).firstMatch
        XCTAssertTrue(presetOption.waitForExistence(timeout: 5), "Alibaba Bailian preset option missing")
        presetOption.tap()
        XCTAssertEqual(addressField.value as? String, "https://dashscope.aliyuncs.com/compatible-mode/v1")

        providerPicker.tap()
        let menuCustom = app.collectionViews.buttons["Custom"].firstMatch
        if menuCustom.waitForExistence(timeout: 5) {
            menuCustom.tap()
        } else {
            let fallbackCustom = app.buttons["Custom"].firstMatch
            XCTAssertTrue(fallbackCustom.waitForExistence(timeout: 5), "Custom preset option missing")
            fallbackCustom.tap()
        }
        let clearedAddress = addressField.value as? String ?? ""
        XCTAssertTrue(
            clearedAddress.isEmpty || clearedAddress == "https://example.com/v1",
            "Switching back to Custom must clear preset address instead of snapping back, got: \(clearedAddress)"
        )

        // 2. Pasting `sk-sp-` via PasteButton shows confirmation, keeps address empty, and sends nothing.
        UIPasteboard.general.string = "sk-sp-test123"
        let pasteButton: XCUIElement = expect("settings.ai-paste-key", "PasteButton is missing")
        pasteButton.tap()
        _ = expect("settings.ai-shared-prefix-confirm", "Shared-prefix confirmation did not appear after pasting sk-sp-")
        _ = expect("settings.ai-confirm-preset.tencent-coding", "Candidate confirmation button missing")
        let addressWhilePending = addressField.value as? String ?? ""
        XCTAssertTrue(
            addressWhilePending.isEmpty || addressWhilePending == "https://example.com/v1",
            "Unconfirmed sk-sp- paste must not fill a default third-party URL, got: \(addressWhilePending)"
        )
        XCTAssertEqual(stub.requestCount(), 0, "Unconfirmed shared-prefix paste must send nothing")

        // 3. Fetching /v1/models from loopback stub switches to Model Picker, and Enter manually restores TextField.
        addressField.tap()
        addressField.typeText("http://127.0.0.1:\(stub.port)/v1")

        let keyField: XCUIElement = expect("settings.ai-key", "API key field is missing")
        replaceText(in: keyField, with: "fake-ui-key-2222")

        let fetchButton: XCUIElement = expect("settings.ai-fetch-models", "Fetch models button is missing")
        scrollToReveal(fetchButton)
        fetchButton.tap()

        _ = expect("settings.ai-model-picker", "Model Picker did not appear after fetching /v1/models")
        XCTAssertGreaterThanOrEqual(stub.requestCount(), 1)

        let manualButton: XCUIElement = expect("settings.ai-manual-model", "Enter manually button is missing")
        scrollToReveal(manualButton)
        manualButton.tap()

        let manualField: XCUIElement = expect("settings.ai-model-name", "Manual model TextField did not reappear")
        scrollToReveal(manualField)
        replaceText(in: manualField, with: "my-custom-model")
        XCTAssertEqual(manualField.value as? String, "my-custom-model")

        app.navigationBars["Model"].buttons.firstMatch.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: timeout), "Back button did not pop AI Model page")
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

    /// Gently scrolls the sheet within the upper-middle viewport (above the iOS keyboard
    /// and below the navigation bar) so `app.swipeUp()` never swipes on the keyboard or overshoots.
    private func scrollToReveal(_ element: XCUIElement) {
        let navFloor = app.frame.height * 0.18
        for _ in 0..<5 where !element.isHittable {
            if element.frame.minY < navFloor {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
                start.press(forDuration: 0.05, thenDragTo: end)
            } else {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
        }
    }
}

/// Minimal loopback HTTP server on `127.0.0.1` answering `GET /v1/models` with
/// synthetic model IDs for iPhone UI tests.
private final class PhoneModelListStubServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "moments.phone-model-stub")
    private var requests = 0
    private(set) var port: UInt16 = 0

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
    }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 10)
        guard let boundPort = listener.port?.rawValue, boundPort != 0 else {
            throw NSError(domain: "PhoneModelListStubServer", code: 1)
        }
        port = boundPort
    }

    func stop() {
        listener.cancel()
    }

    func requestCount() -> Int {
        queue.sync { requests }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] _, _, _, _ in
            guard let self else {
                connection.cancel()
                return
            }
            self.requests += 1
            let body = Data(#"{"object":"list","data":[{"id":"demo-model-a"},{"id":"demo-model-b"}]}"#.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
