import XCTest

/// Verifies the Mac photo viewer's bottom thumbnail strip (`⌥S`), aligned 1:1
/// with Apple Photos (parity checklist item #10, Mac half):
/// - `⌥S` shows and hides the bottom thumbnail strip inside the viewer card
/// - View menu shows localized "Show Thumbnails" / "Hide Thumbnails" (zh-Hans, en, de)
/// - Text fields keep `⌥S` while typing
/// - Clicking a thumbnail switches the open photo
/// - Dragging horizontally across the strip scrubs through photos
/// - Arrow-key paging (`←`/`→`) and the strip stay bidirectionally synchronized
/// - Strip never overlaps the photo body and fits a 900×600 small window
/// - Large 4,000-photo synthetic library virtualizes and only materializes visible tiles
final class MomentsViewerFilmstripUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testOptionSTogglesFilmstripAndMenusShowLocalizedTitles() {
        // 1. Simplified Chinese: ⌥S show/hide, non-overlapping layout, View menu toggle, typing guard
        let app = launch(language: "zh-Hans", locale: "zh_CN")
        let image = openFirstPhoto(app)
        let viewer = element(in: app, identifier: "viewer")
        let filmstrip = element(in: app, identifier: "viewer.filmstrip")
        let toggleButton = element(in: app, identifier: "viewer.thumbnails")

        XCTAssertTrue(toggleButton.waitForExistence(timeout: timeout), "Viewer header has no thumbnail strip button")
        XCTAssertEqual(toggleButton.value as? String, "0")
        XCTAssertFalse(filmstrip.exists, "Filmstrip should start hidden by default")

        // ⌥S shows the bottom thumbnail strip
        app.typeKey("s", modifierFlags: .option)
        XCTAssertTrue(filmstrip.waitForExistence(timeout: timeout), "⌥S did not show the bottom thumbnail strip")
        XCTAssertTrue(wait(for: toggleButton, value: "1"))
        settle(0.4)

        // Strip sits inside the viewer card and does not occlude the photo body
        XCTAssertTrue(viewer.frame.contains(filmstrip.frame), "Filmstrip spills outside the viewer card")
        XCTAssertFalse(image.frame.intersects(filmstrip.frame), "Filmstrip overlaps the main photo body")
        capture(app, "viewer-filmstrip-01-shown-zh")

        // View menu reflects active state ("隐藏缩略图") and toggles it off
        let viewMenu = app.menuBars.menuBarItems["显示"]
        XCTAssertTrue(viewMenu.waitForExistence(timeout: timeout), "Missing 显示 menu")
        viewMenu.click()
        let hideItem = viewMenu.menuItems["隐藏缩略图"]
        XCTAssertTrue(hideItem.waitForExistence(timeout: timeout) && hideItem.isEnabled, "Missing enabled 隐藏缩略图 menu item")
        capture(app, "viewer-filmstrip-02-menu-zh")
        hideItem.click()
        XCTAssertTrue(filmstrip.waitForNonExistence(timeout: timeout), "Clicking 显示 › 隐藏缩略图 did not hide the strip")
        XCTAssertTrue(wait(for: toggleButton, value: "0"))

        // Menu title flips back to "显示缩略图"
        viewMenu.click()
        let showItem = viewMenu.menuItems["显示缩略图"]
        XCTAssertTrue(showItem.waitForExistence(timeout: timeout) && showItem.isEnabled, "Menu did not update to 显示缩略图")
        showItem.click()
        XCTAssertTrue(filmstrip.waitForExistence(timeout: timeout), "Clicking 显示 › 显示缩略图 did not show the strip")
        XCTAssertTrue(wait(for: toggleButton, value: "1"))

        // Typing in the place text field must not let ⌥S toggle the filmstrip
        let date = app.buttons["viewer.date"]
        XCTAssertTrue(date.waitForExistence(timeout: timeout))
        date.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1)).withOffset(CGVector(dx: 30, dy: 47)).click()
        settle(0.3)
        app.typeKey("s", modifierFlags: .option)
        settle(0.3)
        XCTAssertTrue(filmstrip.exists, "⌥S toggled the filmstrip while typing in a text field")

        // Leave the field with Esc, then ⌥S hides the strip again
        app.typeKey(.escape, modifierFlags: [])
        settle(0.3)
        app.typeKey("s", modifierFlags: .option)
        XCTAssertTrue(filmstrip.waitForNonExistence(timeout: timeout), "Second ⌥S did not hide the strip")
        XCTAssertTrue(wait(for: toggleButton, value: "0"))
        app.terminate()

        // 2. English View menu wording matches Apple Photos
        let enApp = launch(language: "en", locale: "en_US")
        _ = openFirstPhoto(enApp)
        let enView = enApp.menuBars.menuBarItems["View"]
        XCTAssertTrue(enView.waitForExistence(timeout: timeout))
        enView.click()
        XCTAssertTrue(enView.menuItems["Show Thumbnails"].waitForExistence(timeout: timeout), "Missing Show Thumbnails in English View menu")
        enView.menuItems["Show Thumbnails"].click()
        XCTAssertTrue(element(in: enApp, identifier: "viewer.filmstrip").waitForExistence(timeout: timeout))
        enView.click()
        XCTAssertTrue(enView.menuItems["Hide Thumbnails"].waitForExistence(timeout: timeout), "Missing Hide Thumbnails in English View menu")
        enApp.typeKey(.escape, modifierFlags: [])
        enApp.terminate()

        // 3. German View menu wording matches Apple Photos
        let deApp = launch(language: "de", locale: "de_DE")
        _ = openFirstPhoto(deApp)
        let deView = deApp.menuBars.menuBarItems["Darstellung"]
        XCTAssertTrue(deView.waitForExistence(timeout: timeout))
        deView.click()
        XCTAssertTrue(deView.menuItems["Miniaturen einblenden"].waitForExistence(timeout: timeout), "Missing Miniaturen einblenden in German View menu")
        deView.menuItems["Miniaturen einblenden"].click()
        XCTAssertTrue(element(in: deApp, identifier: "viewer.filmstrip").waitForExistence(timeout: timeout))
        deView.click()
        XCTAssertTrue(deView.menuItems["Miniaturen ausblenden"].waitForExistence(timeout: timeout), "Missing Miniaturen ausblenden in German View menu")
        deApp.typeKey(.escape, modifierFlags: [])
        deApp.terminate()
    }

    func testClickDragScrubbingAndArrowKeyBidirectionalSync() {
        let app = launch()
        _ = openFirstPhoto(app)
        let counter = element(in: app, identifier: "viewer.counter")
        XCTAssertTrue(counter.waitForExistence(timeout: timeout))
        XCTAssertEqual(counter.value as? String, "1")

        // Show filmstrip
        app.typeKey("s", modifierFlags: .option)
        let filmstrip = element(in: app, identifier: "viewer.filmstrip")
        XCTAssertTrue(filmstrip.waitForExistence(timeout: timeout))
        settle(0.4)

        let tiles = filmstripTiles(in: app)
        XCTAssertGreaterThanOrEqual(tiles.count, 6, "Expected at least 6 visible filmstrip tiles in demo library")
        XCTAssertEqual(tiles[0].value as? String, "Current", "First thumbnail should be marked Current")

        // 1. Click the 4th thumbnail (index 3) -> viewer switches to photo 4 and marks it Current
        let fourthTile = tiles[3]
        let fourthID = fourthTile.identifier
        fourthTile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertTrue(wait(for: element(in: app, identifier: fourthID), value: "Current"), "Clicking 4th thumbnail did not mark it Current")
        XCTAssertNotEqual(counter.value as? String, "1", "Clicking 4th thumbnail did not advance the viewer")
        let clickedCounter = counter.value as? String ?? ""
        capture(app, "viewer-filmstrip-03-clicked")

        // 2. Arrow keys stay in bidirectional sync with the strip
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(wait(for: counter, valueNot: clickedCounter), "Right arrow did not advance after filmstrip click")
        settle(0.4)
        let afterRightID = currentFilmstripTileIdentifier(in: app)
        XCTAssertNotNil(afterRightID)
        XCTAssertNotEqual(afterRightID, fourthID, "Filmstrip active tile did not follow right arrow")

        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(wait(for: element(in: app, identifier: fourthID), value: "Current"), "Left arrow did not sync back to 4th tile")

        // 3. Drag horizontally across the strip from tile 2 to tile 7 -> scrubs cleanly
        let refreshedTiles = filmstripTiles(in: app)
        let startTile = refreshedTiles[1]
        let endTile = refreshedTiles[min(6, refreshedTiles.count - 1)]
        let endID = endTile.identifier
        let startCoord = windowPoint(app, x: startTile.frame.midX, y: startTile.frame.midY)
        let endCoord = windowPoint(app, x: endTile.frame.midX, y: endTile.frame.midY)
        startCoord.click(forDuration: 0.1, thenDragTo: endCoord, withVelocity: .default, thenHoldForDuration: 0.05)
        settle(0.5)

        let scrubbedActive = currentFilmstripTileIdentifier(in: app)
        XCTAssertNotNil(scrubbedActive, "No active tile after drag scrubbing")
        XCTAssertNotEqual(scrubbedActive, fourthID, "Dragging across the filmstrip did not change the active photo")
        XCTAssertTrue(
            scrubbedActive == endID || (counter.value as? String) != clickedCounter,
            "Expected drag scrub to advance toward \(endID), got \(scrubbedActive ?? "nil")"
        )
        capture(app, "viewer-filmstrip-04-drag-scrubbed")

        // Arrow key left after drag scrubbing stays bidirectionally synced
        let counterAfterDrag = counter.value as? String ?? ""
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(wait(for: counter, valueNot: counterAfterDrag), "Left arrow did not step back after drag scrubbing")
    }

    func testFilmstripFitsSmallWindowAndVirtualizes4000Photos() {
        // 1. Small 900x600 window
        let smallApp = launch(extra: ["-MomentsUITestSmallWindow"])
        let smallImage = openFirstPhoto(smallApp)
        smallApp.typeKey("s", modifierFlags: .option)
        let smallStrip = element(in: smallApp, identifier: "viewer.filmstrip")
        XCTAssertTrue(smallStrip.waitForExistence(timeout: timeout), "Filmstrip did not appear in 900×600 window")
        settle(0.4)
        XCTAssertTrue(smallApp.windows.firstMatch.frame.contains(smallStrip.frame), "Filmstrip spills outside 900×600 window")
        XCTAssertFalse(smallImage.frame.intersects(smallStrip.frame), "Filmstrip overlaps photo in 900×600 window")
        capture(smallApp, "viewer-filmstrip-05-small-window")
        smallApp.terminate()

        // 2. 4,000-photo synthetic library: only visible thumbnails are materialized
        let stressApp = launch(extra: ["-MomentsUITestStressCount", "4000"])
        let firstPhoto = stressApp.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo.")).element(boundBy: 0)
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: 60), "4,000-photo synthetic library did not load")
        settle(1.0)
        stressApp.assertForeground()
        firstPhoto.doubleClick()
        let stressImage = element(in: stressApp, identifier: "viewer.image")
        XCTAssertTrue(stressImage.waitForExistence(timeout: timeout), "Viewer did not open in 4,000-photo library")
        settle(0.8)

        stressApp.typeKey("s", modifierFlags: .option)
        let stressStrip = element(in: stressApp, identifier: "viewer.filmstrip")
        XCTAssertTrue(stressStrip.waitForExistence(timeout: timeout), "Filmstrip did not appear in 4,000-photo library")
        settle(0.5)

        let debugMetrics = element(in: stressApp, identifier: "debug.viewerFilmstrip")
        XCTAssertTrue(debugMetrics.waitForExistence(timeout: timeout), "Missing debug.viewerFilmstrip")
        let parsed = parseMetrics(debugMetrics.label)
        // 4,000 synthetic items seed ~3,985 visible photos (screenshots/deleted excluded by Library).
        XCTAssertGreaterThanOrEqual(parsed["count"] ?? 0, 3900, "Expected ~4,000 synthetic photos, got: \(debugMetrics.label)")
        XCTAssertLessThanOrEqual(parsed["materialized"] ?? 9999, 75, "Filmstrip materialized too many tiles: \(debugMetrics.label)")
        XCTAssertLessThanOrEqual(parsed["loads"] ?? 9999, 100, "Filmstrip requested too many thumbnail loads: \(debugMetrics.label)")
        capture(stressApp, "viewer-filmstrip-06-4000-library")
        stressApp.terminate()
    }

    func testBurstViewerHidesStackStripWhenFilmstripIsShownInSmallWindow() {
        let app = launch(extra: ["-MomentsUITestSmallWindow", "-MomentsUITestBurst"])
        let burstCell = element(in: app, identifier: "library.photo.demo-burst-1")
        XCTAssertTrue(burstCell.waitForExistence(timeout: timeout), "Synthetic burst stack did not load")
        app.assertForeground()
        burstCell.doubleClick()

        let image = element(in: app, identifier: "viewer.image")
        let viewer = element(in: app, identifier: "viewer")
        let stackStrip = element(in: app, identifier: "viewer.stack")
        let filmstrip = element(in: app, identifier: "viewer.filmstrip")
        XCTAssertTrue(image.waitForExistence(timeout: timeout), "Burst did not open in viewer")
        XCTAssertTrue(stackStrip.waitForExistence(timeout: timeout), "Stack strip should show while filmstrip is off")
        XCTAssertFalse(filmstrip.exists, "Filmstrip should start hidden")
        settle(0.4)

        // Pressing ⌥S opens the filmstrip and hides the duplicate stack strip so they never stack to 127 pt.
        app.typeKey("s", modifierFlags: .option)
        XCTAssertTrue(filmstrip.waitForExistence(timeout: timeout), "⌥S did not show the filmstrip on a burst")
        XCTAssertTrue(stackStrip.waitForNonExistence(timeout: timeout), "Stack strip stayed visible above filmstrip in small window")
        settle(0.4)
        XCTAssertTrue(viewer.frame.contains(filmstrip.frame), "Filmstrip spills outside 900×600 burst viewer")
        XCTAssertFalse(image.frame.intersects(filmstrip.frame), "Filmstrip overlaps burst photo in 900×600 window")
        capture(app, "viewer-filmstrip-07-burst-small-window")

        // Hiding the filmstrip restores the stack strip.
        app.typeKey("s", modifierFlags: .option)
        XCTAssertTrue(filmstrip.waitForNonExistence(timeout: timeout), "Second ⌥S did not hide the filmstrip")
        XCTAssertTrue(stackStrip.waitForExistence(timeout: timeout), "Stack strip did not return after hiding filmstrip")
        app.terminate()
    }

    // MARK: Helpers

    private func launch(
        language: String = "zh-Hans",
        locale: String = "zh_CN",
        extra: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale
        ] + extra
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        app.openMomentsLibrary(timeout: timeout)
        return app
    }

    private func openFirstPhoto(_ app: XCUIApplication) -> XCUIElement {
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo.")).element(boundBy: 0)
        XCTAssertTrue(photo.waitForExistence(timeout: timeout), "The Library shows no photos")
        app.assertForeground()
        photo.doubleClick()
        let image = element(in: app, identifier: "viewer.image")
        XCTAssertTrue(image.waitForExistence(timeout: timeout), "The photo did not open")
        settle(0.8)
        return image
    }

    private func filmstripTiles(in app: XCUIApplication) -> [XCUIElement] {
        let query = app.descendants(matching: .button)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "viewer.filmstrip.item."))
        return query.allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }
    }

    private func currentFilmstripTileIdentifier(in app: XCUIApplication) -> String? {
        filmstripTiles(in: app).first { ($0.value as? String) == "Current" }?.identifier
    }

    private func parseMetrics(_ label: String) -> [String: Int] {
        var result: [String: Int] = [:]
        for part in label.split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, let value = Int(pair[1]) {
                result[String(pair[0])] = value
            }
        }
        return result
    }

    private func windowPoint(_ app: XCUIApplication, x: CGFloat, y: CGFloat) -> XCUICoordinate {
        let window = app.windows.firstMatch
        let frame = window.frame
        return window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: x - frame.minX, dy: y - frame.minY))
    }

    private func element(in app: XCUIApplication, identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func wait(for element: XCUIElement, value: String) -> Bool {
        wait(for: element, NSPredicate(format: "value == %@", value))
    }

    private func wait(for element: XCUIElement, valueNot value: String?) -> Bool {
        wait(for: element, NSPredicate(format: "value != %@", value ?? ""))
    }

    private func wait(for element: XCUIElement, _ predicate: NSPredicate) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
