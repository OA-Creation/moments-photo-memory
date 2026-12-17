import XCTest

/// Verifies the Mac Footprints top-bar `全部足迹 | 一起去过` segmented switch:
/// filtering countries/cities/pins to together-only places, narrow-window layout
/// without overlap, and staying hidden when a user has no partner or sharing.
final class MomentsMapTogetherUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// In Chinese, offline synthetic samples include Shanghai (solo, CN), Tokyo (solo, JP),
    /// and Kyoto (both owners on the same day, JP). Switching to「一起去过」keeps only Japan / Kyoto
    /// and updates the top-left stats card and popovers; switching back restores China & Shanghai.
    func testFootprintsTogetherSwitchFiltersPlacesAndCountsInChinese() {
        let app = launch(
            language: "zh-Hans",
            extraArguments: [
                "-MomentsUITestPlacesOffline",
                "-MomentsUITestPlaceSamples",
                "-MomentsUITestTogetherPlaceSamples"
            ]
        )
        openFootprints(app)

        let scope = element(in: app, identifier: "map.scope")
        XCTAssertTrue(scope.waitForExistence(timeout: 30), "Footprints page has no All/Together segmented switch")
        let stats = element(in: app, identifier: "map.stats")
        XCTAssertTrue(stats.waitForExistence(timeout: 30), "Footprints page has no stats card")
        Thread.sleep(forTimeInterval: 1.5)
        capture(app, named: "m2-footprints-all-zh")

        // Default「全部足迹」lists both China and Japan.
        let countriesButton = element(in: app, identifier: "map.stats.countries")
        XCTAssertTrue(countriesButton.waitForExistence(timeout: timeout))
        countriesButton.click()
        let countriesPopover = app.popovers.firstMatch
        XCTAssertTrue(countriesPopover.waitForExistence(timeout: timeout))
        XCTAssertTrue(element(in: app, identifier: "map.country.CN").waitForExistence(timeout: timeout), "All footprints should include China")
        XCTAssertTrue(element(in: app, identifier: "map.country.JP").waitForExistence(timeout: timeout), "All footprints should include Japan")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(countriesPopover.waitForNonExistence(timeout: timeout))

        // Switch to「一起去过」.
        let togetherSegment = segmentButton(in: scope, title: "一起去过")
        XCTAssertTrue(togetherSegment.waitForExistence(timeout: timeout), "Segmented switch has no「一起去过」segment")
        togetherSegment.click()

        let togetherBadge = element(in: app, identifier: "map.stats.togetherBadge")
        XCTAssertTrue(togetherBadge.waitForExistence(timeout: timeout), "Stats card did not switch to「一起去过」state")
        Thread.sleep(forTimeInterval: 1.5)
        capture(app, named: "m2-footprints-together-zh")

        // Countries popover now has only Japan (no China).
        countriesButton.click()
        XCTAssertTrue(countriesPopover.waitForExistence(timeout: timeout))
        XCTAssertTrue(element(in: app, identifier: "map.country.JP").waitForExistence(timeout: timeout), "Together footprints should include Japan")
        XCTAssertFalse(element(in: app, identifier: "map.country.CN").exists, "Solo China must not appear under「一起去过」")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(countriesPopover.waitForNonExistence(timeout: timeout))

        // Cities popover now has only Kyoto (no Shanghai, no Tokyo).
        let citiesButton = element(in: app, identifier: "map.stats.cities")
        XCTAssertTrue(citiesButton.waitForExistence(timeout: timeout))
        citiesButton.click()
        let citiesPopover = app.popovers.firstMatch
        XCTAssertTrue(citiesPopover.waitForExistence(timeout: timeout))
        let kyoto = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "map.city.near-JP|Kyoto|"))
            .firstMatch
        let shanghai = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "map.city.near-CN|Shanghai|"))
            .firstMatch
        let tokyo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "map.city.near-JP|Tokyo|"))
            .firstMatch
        XCTAssertTrue(kyoto.waitForExistence(timeout: timeout), "Kyoto should appear under「一起去过」")
        XCTAssertFalse(shanghai.exists, "Solo Shanghai must not appear under「一起去过」")
        XCTAssertFalse(tokyo.exists, "Solo Tokyo must not appear under「一起去过」")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(citiesPopover.waitForNonExistence(timeout: timeout))

        // Switch back to「全部足迹」and verify China returns.
        let allSegment = segmentButton(in: scope, title: "全部足迹")
        XCTAssertTrue(allSegment.waitForExistence(timeout: timeout), "Segmented switch has no「全部足迹」segment")
        allSegment.click()
        XCTAssertTrue(togetherBadge.waitForNonExistence(timeout: timeout), "Together badge did not clear after returning to「全部足迹」")
        countriesButton.click()
        XCTAssertTrue(countriesPopover.waitForExistence(timeout: timeout))
        XCTAssertTrue(element(in: app, identifier: "map.country.CN").waitForExistence(timeout: timeout), "China did not return under「全部足迹」")
        app.typeKey(.escape, modifierFlags: [])
    }

    func testFootprintsTogetherSwitchDoesNotOverlapInSmallWindow() {
        assertSmallWindowNoOverlap(language: "zh-Hans", togetherTitle: "一起去过", screenshotPrefix: "m2-footprints-small-window-zh")
    }

    func testFootprintsTogetherSwitchDoesNotOverlapInSmallWindowGerman() {
        assertSmallWindowNoOverlap(language: "de", togetherTitle: "Gemeinsam", screenshotPrefix: "m2-footprints-small-window-de")
    }

    private func assertSmallWindowNoOverlap(language: String, togetherTitle: String, screenshotPrefix: String) {
        let app = launch(
            language: language,
            smallWindow: true,
            extraArguments: [
                "-MomentsUITestPlacesOffline",
                "-MomentsUITestPlaceSamples",
                "-MomentsUITestTogetherPlaceSamples"
            ]
        )
        openFootprints(app)

        let windowFrame = app.windows.firstMatch.frame
        let stats = element(in: app, identifier: "map.stats")
        let scope = element(in: app, identifier: "map.scope")
        let toolbar = element(in: app, identifier: "map.toolbar")
        XCTAssertTrue(stats.waitForExistence(timeout: 30))
        XCTAssertTrue(scope.waitForExistence(timeout: timeout))
        XCTAssertTrue(toolbar.waitForExistence(timeout: timeout))
        Thread.sleep(forTimeInterval: 1.0)
        capture(app, named: "\(screenshotPrefix)-all")
        assertTopBarGeometry(windowFrame: windowFrame, stats: stats, scope: scope, toolbar: toolbar, state: "\(language) all")

        let togetherSegment = segmentButton(in: scope, title: togetherTitle)
        XCTAssertTrue(togetherSegment.waitForExistence(timeout: timeout))
        togetherSegment.click()
        XCTAssertTrue(element(in: app, identifier: "map.stats.togetherBadge").waitForExistence(timeout: timeout))
        Thread.sleep(forTimeInterval: 1.0)
        capture(app, named: "\(screenshotPrefix)-together")
        assertTopBarGeometry(windowFrame: windowFrame, stats: stats, scope: scope, toolbar: toolbar, state: "\(language) together")
    }

    private func assertTopBarGeometry(windowFrame: CGRect, stats: XCUIElement, scope: XCUIElement, toolbar: XCUIElement, state: String) {
        XCTAssertTrue(windowFrame.contains(stats.frame), "[\(state)] Stats card \(stats.frame) spills outside \(windowFrame)")
        XCTAssertTrue(windowFrame.contains(scope.frame), "[\(state)] Scope switch \(scope.frame) spills outside \(windowFrame)")
        XCTAssertTrue(windowFrame.contains(toolbar.frame), "[\(state)] Toolbar \(toolbar.frame) spills outside \(windowFrame)")
        XCTAssertFalse(stats.frame.intersects(scope.frame), "[\(state)] Stats \(stats.frame) overlaps scope switch \(scope.frame)")
        XCTAssertFalse(stats.frame.intersects(toolbar.frame), "[\(state)] Stats \(stats.frame) overlaps toolbar \(toolbar.frame)")
        XCTAssertFalse(scope.frame.intersects(toolbar.frame), "[\(state)] Scope switch \(scope.frame) overlaps toolbar \(toolbar.frame)")
    }

    func testFootprintsTogetherSwitchHiddenWithoutPartnerOrSharing() {
        let app = launch(language: "zh-Hans")
        openFootprints(app)

        let stats = element(in: app, identifier: "map.stats")
        XCTAssertTrue(stats.waitForExistence(timeout: 30))
        XCTAssertFalse(element(in: app, identifier: "map.scope").exists, "Solo library without partner/sharing should hide the Together switch")
    }

    // MARK: Helpers

    private func launch(language: String, smallWindow: Bool = false, extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", language == "zh-Hans" ? "zh_CN" : language
        ]
        if smallWindow { app.launchArguments.append("-MomentsUITestSmallWindow") }
        app.launchArguments += extraArguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))
        return app
    }

    private func openFootprints(_ app: XCUIApplication) {
        let row = element(in: app, identifier: "sidebar.footprints")
        if !row.waitForExistence(timeout: 3) {
            app.typeKey("s", modifierFlags: [.command, .control])
        }
        XCTAssertTrue(row.waitForExistence(timeout: timeout), "Sidebar has no Footprints row")
        row.click()
        XCTAssertTrue(element(in: app, identifier: "map.view").waitForExistence(timeout: 30), "Footprints did not open MapScreen")
    }

    private func segmentButton(in container: XCUIElement, title: String) -> XCUIElement {
        let radio = container.radioButtons[title].firstMatch
        if radio.exists { return radio }
        let button = container.buttons[title].firstMatch
        if button.exists { return button }
        return container.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR title == %@", title, title))
            .firstMatch
    }

    private func element(in app: XCUIApplication, identifier: String) -> XCUIElement {
        app.assertForeground()
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func capture(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
