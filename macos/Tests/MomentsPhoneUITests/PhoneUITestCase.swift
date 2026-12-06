import XCTest

/// What every iPhone UI test shares: the test app opened on an in-memory
/// library in one of the synthetic states (`DemoScenario`, Debug builds
/// only), so a test never touches a real library, its settings or iCloud.
///
/// Page threads put their tests in a file named after their page folder
/// (`ChaptersUITests.swift`) and their release-tour stops in
/// `<Page>TourUITests.swift` (see `PhoneTourCase`). Every test here runs on
/// each ready pull request that touches the iPhone app (ios.yml), on a
/// simulator of the job's own, so keep each one to a launch or two.
class PhoneUITestCase: XCTestCase {
    let timeout: TimeInterval = 15
    var app = XCUIApplication()

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    override func tearDown() {
        if app.state != .notRunning { app.terminate() }
        super.tearDown()
    }

    /// Opens the test app. `scenario` is one of `DemoScenario`'s names
    /// (`threeChapters` when nil); `open` a page link as a notification
    /// would carry it (`chapter/journeyA`, `photo/D0001`,
    /// `memory/demo-memory-D0017-me`).
    func launch(scenario: String? = nil, open link: String? = nil, language: String = "en", more: [String] = []) {
        let locale: String = Self.locale(for: language)
        var arguments: [String] = ["-MomentsUITesting", "-AppleLanguages", "(\(language))", "-AppleLocale", locale]
        if let scenario { arguments += ["-MomentsPhoneScenario", scenario] }
        if let link { arguments += ["-MomentsPhoneOpen", link] }
        app = XCUIApplication()
        app.launchArguments = arguments + more
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments did not come to the front")
    }

    static func locale(for language: String) -> String {
        switch language {
        case "zh-Hans": "zh_CN"
        case "de": "de_DE"
        default: "en_US"
        }
    }

    /// The first element with this accessibility identifier, once it shows.
    func find(_ identifier: String, timeout wait: TimeInterval? = nil) -> XCUIElement? {
        let element: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        return element.waitForExistence(timeout: wait ?? timeout) ? element : nil
    }

    /// Like `find`, but fails the test when it does not show.
    @discardableResult
    func expect(_ identifier: String, _ message: String, timeout wait: TimeInterval? = nil) -> XCUIElement {
        let element: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: wait ?? timeout), message)
        return element
    }

    /// The tabs in the order of `PhoneTab`.
    static let tabs: [String] = ["tab.recent", "tab.chapters", "tab.moments"]

    /// A tab of the tab bar (`PhoneTab.identifier`: tab.recent,
    /// tab.chapters, tab.moments). When the system does not pass the
    /// identifier on to the tab bar button, the button in the same place.
    func openTab(_ identifier: String) -> Bool {
        let byIdentifier: XCUIElement = app.tabBars.buttons.matching(identifier: identifier).firstMatch
        if byIdentifier.waitForExistence(timeout: timeout) {
            byIdentifier.tap()
            return true
        }
        let anywhere: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        if anywhere.exists {
            anywhere.tap()
            return true
        }
        guard let index = Self.tabs.firstIndex(of: identifier) else { return false }
        let buttons: XCUIElementQuery = app.tabBars.buttons
        guard buttons.count == Self.tabs.count else { return false }
        print("TAB \(identifier): no identifier on the tab bar, tapping button \(index)")
        buttons.element(boundBy: index).tap()
        return true
    }

    func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
