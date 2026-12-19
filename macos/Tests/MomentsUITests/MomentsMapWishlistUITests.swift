import XCTest

/// Verifies Batch 5 CB1 Mac Footprints wishlist: dashed pins, `N 想去` popover
/// merged into the top-left stats bar, minimal add sheet, arrival light-up &
/// dismiss flow, feature-flag gating, and small-window non-overlap.
final class MomentsMapWishlistUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testFootprintsWishlistPopoverAndPinsInChinese() {
        let app = launch(
            language: "zh-Hans",
            extraArguments: [
                "-MomentsCoupleRituals", "YES",
                "-MomentsUITestPlacesOffline",
                "-MomentsUITestPlaceSamples",
                "-MomentsUITestWishlistSamples"
            ]
        )
        openFootprints(app)

        let wishlistStat = element(in: app, identifier: "map.stats.wishlist")
        XCTAssertTrue(wishlistStat.waitForExistence(timeout: 30), "Top-left stats bar has no wishlist button")
        let arrival = element(in: app, identifier: "map.wishlist.arrival")
        XCTAssertTrue(arrival.waitForExistence(timeout: 30), "Arrival banner did not appear for matched Kyoto wish")
        XCTAssertTrue(element(in: app, identifier: "map.wishlist.pin.demo-wish-lisbon").waitForExistence(timeout: timeout), "Dashed wishlist pin for Lisbon is missing")
        Thread.sleep(forTimeInterval: 1.0)
        capture(app, named: "cb1-arrival-banner-zh")

        // Open native popover from top-left stats bar.
        wishlistStat.click()
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: timeout), "Wishlist popover did not open")
        XCTAssertTrue(element(in: app, identifier: "map.wishlist.row.demo-wish-kyoto").waitForExistence(timeout: timeout))
        XCTAssertTrue(element(in: app, identifier: "map.wishlist.row.demo-wish-lisbon").waitForExistence(timeout: timeout))
        XCTAssertTrue(element(in: app, identifier: "map.wishlist.row.demo-wish-chiangmai").waitForExistence(timeout: timeout))
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, named: "cb1-popover-zh")

        // Expand collapsed "Visited wishes" section.
        let visitedToggle = element(in: app, identifier: "map.wishlist.visitedToggle")
        XCTAssertTrue(visitedToggle.waitForExistence(timeout: timeout))
        visitedToggle.click()
        XCTAssertTrue(element(in: app, identifier: "map.wishlist.visited.demo-wish-nara").waitForExistence(timeout: timeout))

        // Add a new wished place via the minimal two-field sheet.
        let addButton = element(in: app, identifier: "map.wishlist.add")
        XCTAssertTrue(addButton.waitForExistence(timeout: timeout))
        addButton.click()

        let queryField = element(in: app, identifier: "map.wishlist.add.query")
        XCTAssertTrue(queryField.waitForExistence(timeout: timeout), "Add wishlist sheet did not open")
        queryField.click()
        queryField.typeText("Reykjavik")
        let candidate = element(in: app, identifier: "map.wishlist.add.candidate.syn-reykjavik")
        XCTAssertTrue(candidate.waitForExistence(timeout: timeout), "Synthetic Reykjavik candidate did not appear")
        candidate.click()

        let reasonField = element(in: app, identifier: "map.wishlist.add.reason")
        reasonField.click()
        reasonField.typeText("Watch the aurora from a warm spring.")
        element(in: app, identifier: "map.wishlist.add.save").click()
        XCTAssertTrue(queryField.waitForNonExistence(timeout: timeout), "Add sheet did not close after saving")

        // Reopen popover and verify Reykjavik was added.
        wishlistStat.click()
        XCTAssertTrue(popover.waitForExistence(timeout: timeout))
        let reykjavikRow = popover.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@", "Reykjavik", "Reykjavik", "Reykjavik"))
            .firstMatch
        XCTAssertTrue(reykjavikRow.waitForExistence(timeout: timeout), "Newly added wish Reykjavik missing from popover")
        app.typeKey(.escape, modifierFlags: [])
    }

    func testFootprintsWishlistArrivalLightUpAndDismissInChinese() {
        // 1) Accept arrival ("划进足迹"): sage confirmation + archives into visited wishes.
        let acceptApp = launch(
            language: "zh-Hans",
            extraArguments: [
                "-MomentsCoupleRituals", "YES",
                "-MomentsUITestPlacesOffline",
                "-MomentsUITestPlaceSamples",
                "-MomentsUITestWishlistSamples"
            ]
        )
        openFootprints(acceptApp)

        let arrival = element(in: acceptApp, identifier: "map.wishlist.arrival")
        XCTAssertTrue(arrival.waitForExistence(timeout: 30))
        element(in: acceptApp, identifier: "map.wishlist.arrival.accept").click()
        XCTAssertTrue(element(in: acceptApp, identifier: "map.wishlist.arrival.confirmed").waitForExistence(timeout: timeout), "Sage confirmation did not appear")
        capture(acceptApp, named: "cb1-arrival-litup-zh")
        XCTAssertTrue(arrival.waitForNonExistence(timeout: timeout), "Arrival prompt stayed open after accepting")

        element(in: acceptApp, identifier: "map.stats.wishlist").click()
        XCTAssertTrue(acceptApp.popovers.firstMatch.waitForExistence(timeout: timeout))
        XCTAssertFalse(element(in: acceptApp, identifier: "map.wishlist.row.demo-wish-kyoto").exists, "Accepted Kyoto wish must leave active list")
        element(in: acceptApp, identifier: "map.wishlist.visitedToggle").click()
        XCTAssertTrue(element(in: acceptApp, identifier: "map.wishlist.visited.demo-wish-kyoto").waitForExistence(timeout: timeout), "Accepted Kyoto wish must appear in Visited wishes")
        acceptApp.terminate()

        // 2) Dismiss arrival ("先留着"): hides banner while keeping Kyoto in active wishlist.
        let dismissApp = launch(
            language: "zh-Hans",
            extraArguments: [
                "-MomentsCoupleRituals", "YES",
                "-MomentsUITestPlacesOffline",
                "-MomentsUITestPlaceSamples",
                "-MomentsUITestWishlistSamples"
            ]
        )
        openFootprints(dismissApp)

        let dismissBanner = element(in: dismissApp, identifier: "map.wishlist.arrival")
        XCTAssertTrue(dismissBanner.waitForExistence(timeout: 30))
        element(in: dismissApp, identifier: "map.wishlist.arrival.dismiss").click()
        XCTAssertTrue(dismissBanner.waitForNonExistence(timeout: timeout), "Arrival prompt did not dismiss on Keep for now")

        element(in: dismissApp, identifier: "map.stats.wishlist").click()
        XCTAssertTrue(dismissApp.popovers.firstMatch.waitForExistence(timeout: timeout))
        XCTAssertTrue(element(in: dismissApp, identifier: "map.wishlist.row.demo-wish-kyoto").waitForExistence(timeout: timeout), "Dismissed Kyoto wish must stay in active wishlist")
    }

    func testFootprintsWishlistHiddenWhenFeatureFlagOff() {
        let app = launch(
            language: "zh-Hans",
            extraArguments: [
                "-MomentsCoupleRituals", "NO",
                "-MomentsUITestPlacesOffline",
                "-MomentsUITestPlaceSamples",
                "-MomentsUITestWishlistSamples"
            ]
        )
        openFootprints(app)

        XCTAssertTrue(element(in: app, identifier: "map.stats").waitForExistence(timeout: 30))
        XCTAssertFalse(element(in: app, identifier: "map.stats.wishlist").exists, "Wishlist button must be hidden when CoupleRitualsFlag is off")
        XCTAssertFalse(element(in: app, identifier: "map.wishlist.arrival").exists, "Arrival banner must be hidden when CoupleRitualsFlag is off")
        XCTAssertFalse(element(in: app, identifier: "map.wishlist.pin.demo-wish-lisbon").exists, "Dashed pins must be hidden when CoupleRitualsFlag is off")
    }

    func testFootprintsWishlistSmallWindowNoOverlapInGerman() {
        let app = launch(
            language: "de",
            smallWindow: true,
            extraArguments: [
                "-MomentsCoupleRituals", "YES",
                "-MomentsUITestPlacesOffline",
                "-MomentsUITestPlaceSamples",
                "-MomentsUITestTogetherPlaceSamples",
                "-MomentsUITestWishlistSamples"
            ]
        )
        openFootprints(app)

        let windowFrame = app.windows.firstMatch.frame
        let stats = element(in: app, identifier: "map.stats")
        let scope = element(in: app, identifier: "map.scope")
        let toolbar = element(in: app, identifier: "map.toolbar")
        XCTAssertTrue(stats.waitForExistence(timeout: 30))
        XCTAssertTrue(element(in: app, identifier: "map.stats.wishlist").waitForExistence(timeout: timeout))
        XCTAssertTrue(scope.waitForExistence(timeout: timeout))
        XCTAssertTrue(toolbar.waitForExistence(timeout: timeout))
        XCTAssertTrue(windowFrame.contains(stats.frame), "Stats \(stats.frame) spills outside \(windowFrame)")
        XCTAssertTrue(windowFrame.contains(scope.frame), "Scope \(scope.frame) spills outside \(windowFrame)")
        XCTAssertTrue(windowFrame.contains(toolbar.frame), "Toolbar \(toolbar.frame) spills outside \(windowFrame)")
        XCTAssertFalse(stats.frame.intersects(scope.frame), "Stats overlaps scope in small German window")
        XCTAssertFalse(stats.frame.intersects(toolbar.frame), "Stats overlaps toolbar in small German window")
        XCTAssertFalse(scope.frame.intersects(toolbar.frame), "Scope overlaps toolbar in small German window")
    }

    func testZoomedInWishlistPinClickOpensPopoverAndReturnsCleanlyToWorldView() {
        let app = launch(
            language: "zh-Hans",
            extraArguments: [
                "-MomentsCoupleRituals", "YES",
                "-MomentsUITestPlacesOffline",
                "-MomentsUITestPlaceSamples",
                "-MomentsUITestWishlistSamples"
            ]
        )
        openFootprints(app)

        let wishlistStat = element(in: app, identifier: "map.stats.wishlist")
        XCTAssertTrue(wishlistStat.waitForExistence(timeout: 30))
        wishlistStat.click()

        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: timeout))
        let lisbonRow = element(in: app, identifier: "map.wishlist.row.demo-wish-lisbon")
        XCTAssertTrue(lisbonRow.waitForExistence(timeout: timeout))
        lisbonRow.click()

        // Selecting Lisbon zooms below worldDistanceMetres so top-left worldSummary unmounts.
        XCTAssertTrue(wishlistStat.waitForNonExistence(timeout: timeout), "Expected zoomed-in camera to hide worldSummary")

        let lisbonPin = element(in: app, identifier: "map.wishlist.pin.demo-wish-lisbon")
        XCTAssertTrue(lisbonPin.waitForExistence(timeout: timeout), "Dashed Lisbon pin missing while zoomed in")
        lisbonPin.click()

        XCTAssertTrue(popover.waitForExistence(timeout: timeout), "Zoomed-in wishlist pin click must open popover")
        XCTAssertTrue(element(in: app, identifier: "map.wishlist.row.demo-wish-lisbon").waitForExistence(timeout: timeout), "Zoomed-in popover missing Lisbon row")

        // Close popover, return to Whole world, and verify stats popover is NOT stuck open and arrival banner is visible.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(popover.waitForNonExistence(timeout: timeout))

        element(in: app, identifier: "map.globe").click()
        XCTAssertTrue(wishlistStat.waitForExistence(timeout: timeout), "Whole world did not restore stats bar")
        XCTAssertFalse(popover.exists, "Stats popover must not pop open unexpectedly when returning to Whole world")
        XCTAssertTrue(element(in: app, identifier: "map.wishlist.arrival").waitForExistence(timeout: timeout), "Arrival banner must remain visible after returning to Whole world")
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
