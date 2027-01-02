import XCTest

/// Chapter kinds the AI couldn't judge (12-05 review, item 7), as Moments
/// comes (its switch on by default): with a key the test's own service
/// on this Mac turns down (`FakeAIService`, model "wrongkey"), the chapters
/// keep the rules' kinds and a banner says why, "Go to Settings" opens
/// Settings, and once another key is typed there and the service takes it,
/// the chapters are judged again and the banner goes. In Chinese, as the
/// approved after-image. The keys are made up and stay in memory; nothing
/// is sent anywhere else. The key is what changes because a launch
/// argument (the model's name here) can't be changed by typing in Settings:
/// it outranks what Settings writes.
final class MomentsChapterJudgeMissUITests: XCTestCase {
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

    func testChaptersTheAICouldNotJudgeSaySoAndAreJudgedAgainOnceItWorks() throws {
        let service = try XCTUnwrap(service)
        launch(port: service.port)
        let chapters = element("sidebar.trips")
        XCTAssertTrue(chapters.waitForExistence(timeout: timeout), "No Chapters in the sidebar")
        app.assertForeground()
        chapters.click()

        // The service turns the key down: the banner says so, once for all.
        let goToSettings = element("chapters.judge.missed.settings")
        XCTAssertTrue(goToSettings.waitForExistence(timeout: 90), "No banner saying the AI couldn't judge the chapters' kinds")
        XCTAssertTrue(waitForText("AI 没判成", in: mainWindow), "The banner doesn't say the AI couldn't judge")
        XCTAssertTrue(waitForText("（密钥不对）", in: mainWindow), "The banner doesn't say why")
        XCTAssertTrue(waitForText("先按规则写着。修好以后会重新判断。", in: mainWindow), "The banner doesn't say what happens next")
        // That the chapters after the first aren't asked is for the unit
        // tests: a pass started again as the page settles can ask once more.
        XCTAssertGreaterThan(service.chapterQuestionCount(model: "wrongkey"), 0, "The service was never asked about a chapter")
        XCTAssertEqual(service.chapterAnswerCount(), 0)
        settle(1)
        keepShot(mainWindow, "missed")

        // The rules' kind shows meanwhile. A card names its kind only when
        // it isn't a plain trip, so it is read on the chapter's own page.
        let card = element("trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: timeout), "No card for the first chapter")
        card.click()
        XCTAssertTrue(element("chapters.kind.tag").waitForExistence(timeout: timeout), "The chapter's page shows no kind while the AI couldn't judge it")
        let back = element("window.back")
        XCTAssertTrue(back.waitForExistence(timeout: timeout), "The chapter's page has no Back")
        back.click()
        XCTAssertTrue(goToSettings.waitForExistence(timeout: timeout), "Back did not return to the banner")

        // "Go to Settings" opens Settings at AI.
        app.assertForeground()
        goToSettings.click()
        XCTAssertTrue(element("settings.page").waitForExistence(timeout: timeout), "Go to Settings did not open Settings")
        settle(2)
        showAISection()
        keepShot(settingsWindow, "settings")

        // A key the service takes, then Test connection (a new key alone
        // asks nothing, 12-05 review item 25): Settings finds the setup
        // working, and the chapters are asked again.
        let key = try XCTUnwrap(find("settings.ai-key"), "Settings has no API key field")
        replace(key, with: "test-key-1111")
        let test = try XCTUnwrap(find("settings.ai-test"), "Settings has no Test connection")
        reveal(test)
        test.click()
        XCTAssertTrue(goToSettings.waitForNonExistence(timeout: 90), "The banner stayed after the setup worked")
        // The banner goes when the setup works; the answers follow a moment later.
        let answersDue = Date().addingTimeInterval(timeout)
        while service.chapterAnswerCount() == 0, Date() < answersDue { settle(0.2) }
        XCTAssertGreaterThan(service.chapterAnswerCount(), 0, "The chapters were not asked again")
        XCTAssertFalse(waitForText("AI 没判成", in: mainWindow, timeout: 2), "The banner still shows")

        // Settings closed: the chapters show what the model said.
        app.assertForeground()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(element("settings.page").waitForNonExistence(timeout: timeout), "Settings did not close")
        settle(1)
        keepShot(mainWindow, "judged-again")
    }

    // MARK: Launching

    private func launch(port: UInt16) {
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            // The real judge, with the test's own service and a made-up key;
            // the switch for asking missed chapters again is on by default.
            "-MomentsUITestJudgeWithAI", "-MomentsUITestJudgeAskLess",
            "-MomentsUITestAIKey", FakeAIService.refusedKey,
            "-moments.ai.engine", "cloud",
            "-moments.ai.cloudProvider", "openAICompatible",
            "-moments.ai.cloudBaseURL", "http://127.0.0.1:\(port)/v1",
            "-moments.ai.cloudModel", "wrongkey",
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments opened no window")
    }

    // MARK: Reading

    private var mainWindow: XCUIElement {
        app.windows.containing(.any, identifier: "sidebar.trips").firstMatch
    }

    private var settingsWindow: XCUIElement {
        app.windows.containing(.any, identifier: "settings.page").firstMatch
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func find(_ identifier: String) -> XCUIElement? {
        let found: XCUIElement = element(identifier)
        return found.waitForExistence(timeout: timeout) ? found : nil
    }

    /// Whether any element of the window says `text`, read from snapshots of
    /// the window.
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

    // MARK: Settings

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

    /// Scrolls the Settings page, up or down, until the control can be clicked.
    private func reveal(_ control: XCUIElement) {
        let page = element("settings.page")
        guard page.waitForExistence(timeout: 5) else { return }
        for _ in 0..<14 {
            app.assertForeground()
            if control.exists && control.isHittable { return }
            let above: Bool = control.exists && control.frame.midY < page.frame.midY
            page.scroll(byDeltaX: 0, deltaY: above ? 250 : -250)
            settle(0.4)
        }
    }

    private func replace(_ field: XCUIElement, with text: String) {
        reveal(field)
        app.assertForeground()
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    /// The window as it reads now, kept with the results and, on a GitHub
    /// Mac, printed in the log, to compare with the approved after-image.
    private func keepShot(_ window: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: window.exists ? window.screenshot() : app.screenshot())
        attachment.name = "chapter-judge-\(name)-evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
