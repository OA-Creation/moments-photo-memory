import XCTest

/// Chapters with friends on the Mac's Chapters page and joining by a link,
/// on made-up chapters (`FriendChaptersDemo`): no iCloud, no real request.
final class MomentsFriendChaptersUITests: XCTestCase {
    private let timeout: TimeInterval = 20
    private var app = XCUIApplication()

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    override func tearDown() {
        if app.state != .notRunning { app.terminate() }
        super.tearDown()
    }

    private func open(_ state: String?, link: String? = nil) {
        app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if let state { app.launchArguments += ["-MomentsFriendDemo", state] }
        if let link { app.launchArguments += ["-MomentsFriendDemoLink", "https://www.icloud.com/share/" + link] }
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        if link == nil { expect("sidebar.trips").click() }
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @discardableResult
    private func expect(_ identifier: String) -> XCUIElement {
        let found: XCUIElement = element(identifier)
        XCTAssertTrue(found.waitForExistence(timeout: timeout), "Missing \(identifier)")
        return found
    }

    func testWithoutTheSwitchNothingShows() {
        open(nil)
        expect("trips.new")
        XCTAssertFalse(element("friends.join").waitForExistence(timeout: 2))
        XCTAssertFalse(element("friends.section").exists)
    }

    /// m07: the button at the top right, the page, a wrong link, a request.
    func testAskingWithALink() {
        open("empty")
        expect("friends.join").click()
        let ask: XCUIElement = expect("friends.join.ask")
        XCTAssertFalse(ask.isEnabled, "An empty field can be asked with")
        expect("friends.join.whoSees")
        let field: XCUIElement = expect("friends.join.field")
        field.click()
        field.typeText("https://example.com/abc")
        ask.click()
        expect("friends.join.notice")
        XCTAssertFalse(ask.isEnabled)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("https://www.icloud.com/share/demo-ask")
        ask.click()
        XCTAssertTrue(element("friends.join.sheet").waitForNonExistence(timeout: timeout), "The page stayed open")
        // The shelf builds only what is near the window.
        for _ in 0 ..< 12 where !element("friends.asked").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.asked")
    }

    /// A link from outside opens the page; nobody goes in without a yes.
    func testALinkFromOutsideAsksBeforeGoingIn() {
        open("empty", link: "demo-yes")
        expect("friends.join.before")
        expect("friends.join.goIn").click()
        XCTAssertTrue(element("friends.join.sheet").waitForNonExistence(timeout: timeout), "The page stayed open")
        for _ in 0 ..< 12 where !element("friends.card").exists { expect("trips.shelf").scroll(byDeltaX: 0, deltaY: -600) }
        expect("friends.card")
    }
}
