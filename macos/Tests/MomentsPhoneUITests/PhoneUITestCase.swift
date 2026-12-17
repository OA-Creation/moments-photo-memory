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
    func launch(
        scenario: String? = nil,
        open link: String? = nil,
        language: String = "en",
        weatherKillSwitch: Bool = true,
        more: [String] = []
    ) {
        let locale: String = Self.locale(for: language)
        var arguments: [String] = ["-MomentsUITesting", "-AppleLanguages", "(\(language))", "-AppleLocale", locale]
        if weatherKillSwitch { arguments += ["-MomentsWeather", "NO"] }
        if let scenario { arguments += ["-MomentsPhoneScenario", scenario] }
        if let link { arguments += ["-MomentsPhoneOpen", link] }
        launchedLanguage = language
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

    /// The tabs in the order of `PhoneTab`, with their titles in each
    /// language the tests open the app in (the String Catalog's words).
    static let tabs: [String] = ["tab.recent", "tab.chapters", "tab.moments"]
    static let tabTitles: [String: [String: String]] = [
        "tab.recent": ["en": "Recent", "zh-Hans": "最近", "de": "Zuletzt"],
        "tab.chapters": ["en": "Chapters", "zh-Hans": "篇章", "de": "Kapitel"],
        "tab.moments": ["en": "Moments", "zh-Hans": "时刻", "de": "Momente"],
    ]
    /// The language of the last launch.
    private(set) var launchedLanguage = "en"

    /// A tab of the tab bar (`PhoneTab.identifier`: tab.recent,
    /// tab.chapters, tab.moments). iOS 26 does not always pass the
    /// identifier set on a `Tab` on to its button, so after the identifier
    /// it looks for the button by its title.
    func openTab(_ identifier: String) -> Bool {
        // The tabs are up once the toolbar's settings button shows.
        _ = find("settings.open")
        let byIdentifier: XCUIElement = app.tabBars.buttons.matching(identifier: identifier).firstMatch
        if byIdentifier.waitForExistence(timeout: 5) {
            byIdentifier.tap()
            return true
        }
        let anywhere: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        if anywhere.exists, anywhere.isHittable {
            anywhere.tap()
            return true
        }
        if let title = Self.tabTitles[identifier]?[launchedLanguage] {
            let inBar: XCUIElement = app.tabBars.buttons[title].firstMatch
            if inBar.exists {
                inBar.tap()
                return true
            }
            let button: XCUIElement = app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
            if button.exists {
                button.tap()
                return true
            }
        }
        print("TAB \(identifier) not found. The screen:\n\(app.debugDescription)")
        return false
    }

    /// A point given in the window's points, as a coordinate of `window`.
    func point(x: CGFloat, y: CGFloat, in window: XCUIElement) -> XCUICoordinate {
        let frame: CGRect = window.frame
        return window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: x - frame.minX, dy: y - frame.minY))
    }

    /// The hittable element with `identifier` nearest the middle of the
    /// window, so a swipe from it has room on both sides and stays clear of
    /// the bars.
    func middlePhoto(identifier: String) -> XCUIElement {
        let window: CGRect = app.windows.firstMatch.frame
        let middle = CGPoint(x: window.midX, y: window.midY)
        let all: [XCUIElement] = app.descendants(matching: .any).matching(identifier: identifier).allElementsBoundByIndex
        let hittable: [XCUIElement] = all.filter { $0.exists && $0.isHittable }
        let nearest: XCUIElement? = hittable.min { (a: XCUIElement, b: XCUIElement) -> Bool in
            hypot(a.frame.midX - middle.x, a.frame.midY - middle.y) < hypot(b.frame.midX - middle.x, b.frame.midY - middle.y)
        }
        return nearest ?? app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
