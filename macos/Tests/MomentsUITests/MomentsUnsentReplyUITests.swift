import XCTest

/// Words written on a notification that were not sent: shown with the
/// reason, kept when the sheet is only closed, gone once let go.
final class MomentsUnsentReplyUITests: XCTestCase {
    private var app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-MomentsUITestUnsentReply", "targetGone",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
        ]
        app.launch()
        app.activate()
        app.assertForeground()
    }

    override func tearDown() {
        app.terminate()
        super.tearDown()
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    func testUnsentWordsAreShownWithTheReasonAndLetGo() {
        XCTAssertTrue(element("unsentReply.words").waitForExistence(timeout: 20), "the words are not on show")
        for text in ["你写的这句还在", "原来那条已经不在了，所以这句没有发出去。", "下次一定带"] {
            let shown = app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", text, text)).firstMatch
            XCTAssertTrue(shown.exists, "missing: \(text)")
        }
        XCTAssertTrue(app.buttons["拷贝这句话"].exists)
        app.buttons["不要了"].click()
        XCTAssertTrue(element("unsentReply.words").waitForNonExistence(timeout: 6))
    }

    func testClosingWithEscapeLeavesTheApp() {
        XCTAssertTrue(element("unsentReply.words").waitForExistence(timeout: 20), "the words are not on show")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("unsentReply.words").waitForNonExistence(timeout: 6), "closed and not back on this visit")
        XCTAssertTrue(app.windows.firstMatch.exists)
    }
}
