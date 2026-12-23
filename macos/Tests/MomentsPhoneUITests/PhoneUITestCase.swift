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

    /// Accessibility text sizes as launch arguments. UIKit names them this way
    /// and silently keeps the usual size for a name it does not know, such as
    /// the ones spelled like `UIContentSizeCategory`'s constants; so a test
    /// also checks with `expectLargeText` that the text really grew.
    enum TextSize: String {
        case accessibility2 = "UICTContentSizeCategoryAccessibilityL"
        case accessibility3 = "UICTContentSizeCategoryAccessibilityXL"
        case accessibility5 = "UICTContentSizeCategoryAccessibilityXXXL"

        var arguments: [String] { ["-UIPreferredContentSizeCategoryName", rawValue] }
    }

    /// `height` is one that `element` reaches only with a larger text size.
    func expectLargeText(_ element: XCUIElement, tallerThan height: CGFloat) {
        XCTAssertGreaterThan(element.frame.height, height, "The app did not take the larger text size")
    }

    /// Localized title of one of the three root tabs (`tab.recent`, `tab.chapters`, `tab.moments`).
    func rootTitle(for tabIdentifier: String) -> String {
        Self.tabTitles[tabIdentifier]?[launchedLanguage]
            ?? Self.tabTitles[tabIdentifier]?["en"]
            ?? tabIdentifier
    }

    /// Native `NavigationStack` title text inside the navigation bar for one of the three root tabs.
    func findRootTitle(for tabIdentifier: String, timeout wait: TimeInterval? = nil) -> XCUIElement? {
        let title: String = rootTitle(for: tabIdentifier)
        let limit: TimeInterval = wait ?? timeout
        let barTitle: XCUIElement = app.navigationBars.staticTexts[title].firstMatch
        if barTitle.waitForExistence(timeout: limit) {
            return barTitle
        }
        let bar: XCUIElement = app.navigationBars[title].firstMatch
        return bar.waitForExistence(timeout: 0.5) ? bar : nil
    }

    /// Fails the test if the native root tab title does not appear in the navigation bar.
    /// When UIKit exposes both inline and large title elements in the navigation bar,
    /// returns the tallest visible matching label so callers measure the active title.
    @discardableResult
    func expectRootTitle(for tabIdentifier: String, _ message: String, timeout wait: TimeInterval? = nil) -> XCUIElement {
        let title: String = rootTitle(for: tabIdentifier)
        let query: XCUIElementQuery = app.navigationBars.staticTexts.matching(identifier: title)
        let first: XCUIElement = query.firstMatch
        if first.waitForExistence(timeout: wait ?? timeout) {
            let candidates: [XCUIElement] = query.allElementsBoundByIndex.filter { $0.exists && $0.frame.height > 0 }
            if let tallest = candidates.max(by: { $0.frame.height < $1.frame.height }) {
                return tallest
            }
            return first
        }
        let bar: XCUIElement = app.navigationBars[title].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 0.5), message)
        return bar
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
