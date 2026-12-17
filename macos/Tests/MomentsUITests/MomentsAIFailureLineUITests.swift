import XCTest

/// Words the AI couldn't organize are kept, and the memory says why
/// (12-05 review, item 5): with a key the test's own service on this Mac
/// turns down (`FakeAIService`, model "e401"), the line shows under the
/// memory just written, "Go to Settings" opens Settings at AI, which says
/// when it last happened, and still does after a relaunch. The key is made
/// up and stays in memory; nothing is sent anywhere else.
final class MomentsAIFailureLineUITests: XCTestCase {
    private let timeout: TimeInterval = 30
    private var app = XCUIApplication()
    private var service: FakeAIService?

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        let service = try FakeAIService()
        try service.start()
        self.service = service
    }

    override func tearDown() {
        service?.stop()
        app.terminate()
        super.tearDown()
    }

    func testAKeyTheServiceTurnsDownShowsUnderTheMemoryAndInSettingsAfterARelaunch() throws {
        let port = try XCTUnwrap(service?.port)
        launch(port: port, keepingSettings: false)

        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
            .firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: timeout), "The Library has no photo")
        let photoID = String(photo.identifier.dropFirst("library.photo.".count))
        let memory = element("library.memory.\(photoID)")
        XCTAssertTrue(memory.waitForExistence(timeout: timeout), "No memory line under the photo")
        app.assertForeground()
        memory.click()
        // Return ends typing; the new words go to the service, which turns
        // the key down.
        memory.typeText("Synthetic memory: the cafe by the river was quiet\r")

        XCTAssertTrue(waitForText("AI couldn't organize this: wrong API key", in: app.windows.firstMatch, timeout: 60),
                      "No line under the memory saying why, after the service turned the key down")
        XCTAssertTrue(element("library.ai-line.settings.\(photoID)").waitForExistence(timeout: 5), "The line is not under the memory just written")

        // A second memory meets the same key: it waits without a word.
        let photos = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo."))
        let other = photos.element(boundBy: 1)
        XCTAssertTrue(other.waitForExistence(timeout: timeout), "The Library has no second photo")
        let otherID = String(other.identifier.dropFirst("library.photo.".count))
        let otherMemory = element("library.memory.\(otherID)")
        XCTAssertTrue(otherMemory.waitForExistence(timeout: timeout))
        app.assertForeground()
        otherMemory.click()
        otherMemory.typeText("Synthetic memory: the bridge at dusk\r")
        // The service answers at once; then the organizing mark goes.
        settle(2)
        XCTAssertTrue(waitForTextToGo("AI is organizing", in: app.windows.firstMatch), "The second memory is still being organized")
        settle(1)
        XCTAssertFalse(element("library.ai-line.settings.\(otherID)").exists, "The same reason was said twice")
        XCTAssertTrue(element("library.ai-line.settings.\(photoID)").exists, "The first memory no longer says why")
        keepShot(app.windows.firstMatch, "memory")

        // The way to Settings opens it at AI, which says the same.
        let link = element("library.ai-line.settings.\(photoID)")
        XCTAssertTrue(link.waitForExistence(timeout: 5), "The line has no way to Settings")
        app.assertForeground()
        link.click()
        XCTAssertTrue(element("settings.page").waitForExistence(timeout: timeout), "Go to Settings did not open Settings")
        // Where Go to Settings put the AI section: measured now, checked at
        // the end, so the rest still runs.
        let aiOffset = offsetOfAISection()
        keepShot(settingsWindow, "settings-opened")
        // Rows below a GitHub Mac's short screen are not read: the section
        // is brought up here if Go to Settings did not.
        showAISection()
        expectSettings("Last time AI couldn't organize: wrong API key", "Settings doesn't say what happened")
        keepShot(settingsWindow, "settings")

        // After a relaunch, with the same settings and nothing written yet.
        app.terminate()
        launch(port: port, keepingSettings: true)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(element("settings.page").waitForExistence(timeout: timeout), "Settings did not open")
        // ⌘, opens Settings on General; the AI rows are on AI & Films.
        app.showSettingsTab(.aiFilms)
        showAISection()
        expectSettings("Last time AI couldn't organize: wrong API key", "After a relaunch Settings no longer says it")
        keepShot(settingsWindow, "relaunch")

        let offset = try XCTUnwrap(aiOffset, "Go to Settings did not bring the AI section up: its switch was not on the page")
        XCTAssertTrue(offset >= -4 && offset <= 160, "Go to Settings did not show the AI section at the top: it was \(offset) points down")
    }

    // MARK: Launching

    private func launch(port: UInt16, keepingSettings: Bool) {
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(en)", "-AppleLocale", "en",
            // Real organizing, with the test's own service and a made-up key.
            "-MomentsUITestOrganizeWithAI", "-MomentsUITestAIKey", "test-key-0000",
            "-moments.ai.engine", "cloud",
            "-moments.ai.cloudProvider", "openAICompatible",
            "-moments.ai.cloudBaseURL", "http://127.0.0.1:\(port)/v1",
            "-moments.ai.cloudModel", "e401",
        ]
        if keepingSettings { app.launchArguments.append("-MomentsUITestKeepAISettings") }
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments opened no window")
        app.openMomentsLibrary(timeout: timeout)
    }

    // MARK: Reading

    private var settingsWindow: XCUIElement {
        app.windows.containing(.any, identifier: "settings.page").firstMatch
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Whether any element of the window says `text`, read from snapshots of
    /// the window: a label inside a Form row is not always reachable by its
    /// identifier.
    private func waitForText(_ text: String, in window: XCUIElement, timeout wait: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(wait)
        repeat {
            if let root = try? window.snapshot() {
                var stack: [XCUIElementSnapshot] = [root]
                while let node = stack.popLast() {
                    let words: [String] = [node.label, node.title, node.value as? String ?? ""]
                    if words.contains(where: { (said: String) -> Bool in said.contains(text) }) { return true }
                    stack.append(contentsOf: node.children)
                }
            }
            settle(0.5)
        } while Date() < deadline
        return false
    }

    private func waitForTextToGo(_ text: String, in window: XCUIElement, timeout wait: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(wait)
        repeat {
            if !waitForText(text, in: window, timeout: 0) { return true }
            settle(0.5)
        } while Date() < deadline
        return false
    }

    /// How far below the top of the Settings page the AI section starts, or
    /// nil when its switch is not on the page.
    private func offsetOfAISection() -> CGFloat? {
        let page = element("settings.page")
        let toggle = element("settings.ai-enabled")
        guard page.waitForExistence(timeout: 5) else { return nil }
        // Once the page has scrolled (the app tries again for about 1.5 s).
        settle(2.5)
        guard toggle.waitForExistence(timeout: 2) else { return nil }
        return toggle.frame.minY - page.frame.minY
    }

    /// Scrolls until the AI section starts near the top of the page: a
    /// GitHub Mac's screen is shorter than the Settings window, and rows
    /// below what shows are not read.
    private func showAISection() {
        let page = element("settings.page")
        let toggle = element("settings.ai-enabled")
        guard page.waitForExistence(timeout: 5) else { return }
        for _ in 0..<20 {
            app.assertForeground()
            guard toggle.exists else {
                // Not read yet: further down.
                page.scroll(byDeltaX: 0, deltaY: -120)
                settle(0.3)
                continue
            }
            let offset: CGFloat = toggle.frame.minY - page.frame.minY
            if offset >= 0 && offset <= 160 { return }
            page.scroll(byDeltaX: 0, deltaY: offset < 0 ? 120 : -120)
            settle(0.3)
        }
    }

    /// Fails with what the AI section says when Settings never says `text`.
    /// Only the AI section's own elements are read for the message: their
    /// words are this test's (the logs of the owner's Mac are public too).
    private func expectSettings(_ text: String, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        guard !waitForText(text, in: settingsWindow) else { return }
        var words: [String] = []
        if let root = try? settingsWindow.snapshot() {
            var stack: [XCUIElementSnapshot] = [root]
            while let node = stack.popLast() {
                if node.identifier.hasPrefix("settings.ai") {
                    let value: String = node.value as? String ?? ""
                    words.append("\(node.identifier): \(node.label) \(value)")
                }
                stack.append(contentsOf: node.children)
            }
        }
        let offset: String = offsetOfAISection().map { (points: CGFloat) -> String in "\(points)" } ?? "no switch"
        XCTFail("\(message). AI section at \(offset) points; it reads: \(words.isEmpty ? "nothing" : words.joined(separator: " | "))", file: file, line: line)
    }

    /// The window as it reads now, kept with the results and, on a GitHub
    /// Mac, printed in the log, to compare with the approved after-image.
    private func keepShot(_ window: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: window.exists ? window.screenshot() : app.screenshot())
        attachment.name = "ai-line-\(name)-evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
