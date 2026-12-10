import XCTest

/// How long the chapter judge takes for 200 synthetic chapters against the
/// test's own slow service (`FakeAIService`, model "paced": two seconds a
/// question, more than twelve at once turned down with a 429 that names no
/// wait), asked one at a time as before the throttle
/// (`-MomentsUITestJudgeOneAtATime`) and as many at once as the throttle
/// lets (the 12-06 throttling plan). Each prints a `JUDGE-TIMING` line for
/// the pull request: the time, the questions, how many were turned down,
/// chapters not judged and chapters asked twice. Several minutes each, so
/// they run only in a run of a few named tests (`MOMENTS_AI_TIMING`, set by
/// `ui-tests.yml` for `only_testing`). The key is made up and stays in
/// memory; nothing is sent anywhere else.
final class MomentsJudgeTimingUITests: XCTestCase {
    private let chapters = 200
    private let timeout: TimeInterval = 30
    private var app = XCUIApplication()
    private var service: FakeAIService?

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MOMENTS_AI_TIMING"] == "1",
            "Timing the chapter judge runs only in a run of a few named tests (ui-tests.yml, only_testing)"
        )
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

    func testTwoHundredChaptersAskedOneAtATime() throws {
        try time(oneAtATime: true)
    }

    func testTwoHundredChaptersAskedAsTheThrottleLets() throws {
        try time(oneAtATime: false)
    }

    private func time(oneAtATime: Bool) throws {
        let service = try XCTUnwrap(service)
        launch(port: service.port, oneAtATime: oneAtATime)
        let sidebar = element("sidebar.trips")
        XCTAssertTrue(sidebar.waitForExistence(timeout: timeout), "No Chapters in the sidebar")
        app.assertForeground()
        sidebar.click()

        let progress = element("chapters.judge.progress")
        XCTAssertTrue(progress.waitForExistence(timeout: 60), "The judge never started")
        let start = Date()
        // The synthetic chapters and the demo library's own.
        let total = try XCTUnwrap(chaptersInPass(), "The progress says no count")
        XCTAssertGreaterThanOrEqual(total, chapters)
        // At two seconds a question, one at a time takes 400 seconds and more.
        XCTAssertTrue(progress.waitForNonExistence(timeout: 1_200), "The judge never finished")
        let seconds = Date().timeIntervalSince(start)
        settle(3)

        let tally = service.pacedTally()
        let judged = tally.answered.count
        let repeats = tally.answered.values.reduce(0) { (sum: Int, count: Int) -> Int in sum + max(0, count - 1) }
        let mode = oneAtATime ? "one-at-a-time" : "throttle"
        print("JUDGE-TIMING mode=\(mode) chapters=\(total) seconds=\(Int(seconds.rounded())) asked=\(tally.asked) refused429=\(tally.refused) answered=\(judged) notJudged=\(max(0, total - judged)) askedTwice=\(repeats) mostAtOnce=\(tally.mostOut)")
        XCTAssertGreaterThanOrEqual(judged, total, "Chapters went unjudged")
        XCTAssertEqual(repeats, 0, "A chapter was answered twice")
        XCTAssertLessThanOrEqual(tally.mostOut, FakeAIService.pacedLimit)
        if oneAtATime {
            XCTAssertEqual(tally.refused, 0, "One at a time was turned down")
        } else {
            // The plan's case: more than the service takes, turned down, waited out.
            XCTAssertGreaterThan(tally.refused, 0, "The service's limit was never met")
        }
        XCTAssertFalse(element("chapters.judge.missed").exists, "Chapters are marked as not judged")
    }

    // MARK: Launching

    private func launch(port: UInt16, oneAtATime: Bool) {
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            // The real judge, with the test's own service and a made-up key;
            // missed chapters marked, so a miss shows.
            "-MomentsUITestJudgeWithAI", "-MomentsChapterJudgeAsksAgain", "YES", "-MomentsUITestJudgeAskLess",
            "-MomentsUITestChapters", "\(chapters)",
            "-MomentsUITestAIKey", "test-key-1111",
            "-moments.ai.engine", "cloud",
            "-moments.ai.cloudProvider", "openAICompatible",
            "-moments.ai.cloudBaseURL", "http://127.0.0.1:\(port)/v1",
            "-moments.ai.cloudModel", "paced",
        ] + (oneAtATime ? ["-MomentsUITestJudgeOneAtATime"] : [])
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments opened no window")
    }

    /// The chapters this pass judges, from the progress ("… 0 of 205").
    private func chaptersInPass() -> Int? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let root = try? app.windows.containing(.any, identifier: "sidebar.trips").firstMatch.snapshot() {
                var stack: [XCUIElementSnapshot] = [root]
                while let node = stack.popLast() {
                    for words in [node.label, node.title, node.value as? String ?? ""] where words.contains("Looking at what each chapter was") {
                        if let last = words.split(separator: " ").last, let count = Int(last) { return count }
                    }
                    stack.append(contentsOf: node.children)
                }
            }
            settle(0.2)
        } while Date() < deadline
        return nil
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
