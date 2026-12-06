import AppKit
import XCTest

/// Chapters with a made-up year (`-MomentsUITestLongStay`): a three-month
/// stay in another city shows as a long stay with its two weekend trips
/// under it, and four visits to a nearby town as one frequent place.
/// Screenshots, in Chinese, are kept as evidence.
final class MomentsLongStayUITests: XCTestCase {
    private let timeout: TimeInterval = 12

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testChaptersShowALongStayAndAFrequentPlace() {
        let app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-MomentsUITestLongStay", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        // The hosted Mac's screen is about 1,024 pt wide: zoomed, the cards
        // have room for their side views (the weeks, the visits).
        zoomWindow(app)

        let trips = element(app, "sidebar.trips")
        XCTAssertTrue(trips.waitForExistence(timeout: timeout), "Missing sidebar.trips")
        trips.click()

        // Found a few seconds after the page settles. The frequent place's
        // newest visit is the newest chapter, so it comes first.
        let often = card(app, prefix: "trips.card.often.")
        XCTAssertTrue(often.waitForExistence(timeout: 45), "No frequent place card")
        Thread.sleep(forTimeInterval: 1.0)
        capture(app, "longstay-01-chapters-evidence")

        // Its page counts the days its card does: the visits' days only,
        // not the months between them.
        let line = card(app, prefix: "trips.often.line.")
        XCTAssertTrue(line.waitForExistence(timeout: timeout), "The frequent place card has no line")
        let cardDays: String = shownText(line).components(separatedBy: " · ").last ?? ""
        XCTAssertTrue(cardDays.hasSuffix("天"), "The card's line does not end with its days: \(shownText(line))")
        let oftenName = card(app, prefix: "trips.card.name.often.")
        XCTAssertTrue(oftenName.waitForExistence(timeout: timeout))
        oftenName.click()
        let summary = element(app, "trips.summary")
        XCTAssertTrue(summary.waitForExistence(timeout: timeout), "The frequent place's page has no summary line")
        // On the cover the line follows the dates after a "· ".
        let shown: String = shownText(summary)
        let pageLine: String = shown.hasPrefix("· ") ? String(shown.dropFirst(2)) : shown
        XCTAssertEqual(pageLine.components(separatedBy: " · ").first, cardDays, "The page and the card count the place's days differently: \(pageLine)")
        capture(app, "longstay-04-frequent-opened-evidence")
        element(app, "window.back").click()
        XCTAssertTrue(often.waitForExistence(timeout: timeout), "Back did not return to the chapters")

        // Further down: the long stay, with the trips made from it on its card.
        let stay = card(app, prefix: "trips.card.stay.")
        var scrolls = 0
        let shelf = element(app, "trips.shelf")
        while !stay.exists && scrolls < 8 {
            shelf.scroll(byDeltaX: 0, deltaY: -300)
            Thread.sleep(forTimeInterval: 0.5)
            scrolls += 1
        }
        XCTAssertTrue(stay.waitForExistence(timeout: timeout), "No long stay card")
        shelf.scroll(byDeltaX: 0, deltaY: -250)
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, "longstay-02-stay-card-evidence")
        let outings = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.stay.outing."))
        XCTAssertEqual(outings.count, 2, "two trips under the stay")

        // The name opens it; the rows under it open the trips made from it.
        let stayName = card(app, prefix: "trips.card.name.stay.")
        XCTAssertTrue(stayName.waitForExistence(timeout: timeout))
        stayName.click()
        if element(app, "window.back").waitForExistence(timeout: timeout) {
            Thread.sleep(forTimeInterval: 1.2)
            capture(app, "longstay-03-stay-opened-evidence")
            element(app, "window.back").click()
        }
    }

    /// Window > Zoom, in Chinese or English. Left as it is when the menu
    /// isn't found: the cards then show without their side views.
    private func zoomWindow(_ app: XCUIApplication) {
        let bar: XCUIElementQuery = app.menuBars.menuBarItems
        let menus: [XCUIElement] = ["窗口", "Window"].map { (title: String) -> XCUIElement in bar[title] }
        guard let menu = menus.first(where: { (item: XCUIElement) -> Bool in item.exists }) else { return }
        menu.click()
        let items: [XCUIElement] = ["缩放", "Zoom"].map { (title: String) -> XCUIElement in menu.menuItems[title] }
        guard let zoom = items.first(where: { (item: XCUIElement) -> Bool in item.exists }) else {
            app.typeKey(.escape, modifierFlags: [])
            return
        }
        zoom.click()
        Thread.sleep(forTimeInterval: 1.5)
    }

    /// What a text shows: macOS gives a SwiftUI text's words as its value,
    /// and sometimes as its label.
    private func shownText(_ element: XCUIElement) -> String {
        (element.value as? String).flatMap { (text: String) -> String? in text.isEmpty ? nil : text } ?? element.label
    }

    private func card(_ app: XCUIApplication, prefix: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
            .firstMatch
    }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.assertForeground()
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
