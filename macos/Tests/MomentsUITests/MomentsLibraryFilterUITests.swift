import XCTest

/// Focused Mac UI tests for Batch 5 Wave 1 PR FC2 (product #40):
/// - Inline person avatar chips with multi-select (stays open while picking)
/// - "More ›" popover for overflow people when a library exceeds the inline cap
/// - Flat date quick picks ("Last 30 days", "This year", "Last year") + "Custom…" 5-mode picker
/// - Chinese (zh-Hans) screenshot evidence of the redesigned filter popover.
final class MomentsLibraryFilterUITests: XCTestCase {
    private let timeout: TimeInterval = 15

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchMoments(language: String = "en", extraArguments: [String] = []) -> XCUIApplication {
        let locale = language == "zh-Hans" ? "zh_CN" : "en_US"
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsUITestPeople",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ] + extraArguments
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments window did not open")

        // Post-IA-1b default landing is Recent when photos exist; switch to Moments.
        let momentsRow = app.descendants(matching: .any).matching(identifier: "sidebar.library").firstMatch
        if momentsRow.waitForExistence(timeout: 5) {
            momentsRow.click()
        }
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "library.photoCount").firstMatch.waitForExistence(timeout: timeout),
            "Moments grid did not open"
        )
        return app
    }

    private func openFilterPopover(_ app: XCUIApplication) -> XCUIElement {
        let button = app.descendants(matching: .any).matching(identifier: "toolbar.filter").firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: timeout), "Toolbar Filter button missing")
        let popover = app.popovers.firstMatch
        if !popover.exists {
            button.click()
        }
        XCTAssertTrue(popover.waitForExistence(timeout: timeout), "Filter popover did not open")
        return popover
    }

    private func photoCount(_ app: XCUIApplication, becomes expected: Int? = nil) -> Int {
        let label = app.descendants(matching: .any).matching(identifier: "library.photoCount").firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: timeout))
        if let expected {
            let pred = NSPredicate { _, _ in
                let raw = (label.value as? String) ?? label.label
                return Int(raw.filter(\.isNumber)) == expected
            }
            let exp = XCTNSPredicateExpectation(predicate: pred, object: label)
            _ = XCTWaiter.wait(for: [exp], timeout: timeout)
        }
        let raw = (label.value as? String) ?? label.label
        return Int(raw.filter(\.isNumber)) ?? -1
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testInlinePeopleMultiSelectAndMorePopover() {
        let app = launchMoments(language: "en")
        defer { app.terminate() }

        let allCount = photoCount(app)
        let popover = openFilterPopover(app)

        // Inline chips for Alex and Sam are directly clickable without opening a dropdown.
        let alex = popover.descendants(matching: .any).matching(identifier: "filter.person.demo-person-alex").firstMatch
        let sam = popover.descendants(matching: .any).matching(identifier: "filter.person.demo-person-sam").firstMatch
        XCTAssertTrue(alex.waitForExistence(timeout: timeout), "Inline Alex chip missing")
        XCTAssertTrue(sam.exists, "Inline Sam chip missing")

        alex.click()
        XCTAssertEqual(photoCount(app, becomes: 2), 2, "Alex should narrow Moments to 2 photos")
        XCTAssertTrue(popover.exists, "Filter popover should stay open for multi-select")

        // Multi-select a second person right in the same popover.
        sam.click()
        XCTAssertEqual(photoCount(app, becomes: 0), 0, "Alex + Sam AND filter should match 0 synthetic photos")
        XCTAssertTrue(popover.descendants(matching: .any).matching(identifier: "filter.person.summary").firstMatch.waitForExistence(timeout: 5), "Multi-select summary missing")

        let clearPeople = popover.descendants(matching: .any).matching(identifier: "filter.person.all").firstMatch
        XCTAssertTrue(clearPeople.exists, "All people reset link missing")
        clearPeople.click()
        XCTAssertEqual(photoCount(app, becomes: allCount), allCount, "All people should clear selected people")
        app.terminate()

        // Overflow cap = 1 forces Sam into "More ›" popover.
        let overflowApp = launchMoments(language: "en", extraArguments: ["-MomentsUITestMaxInlinePeople", "1"])
        defer { overflowApp.terminate() }

        let overflowPopover = openFilterPopover(overflowApp)
        let moreButton = overflowPopover.descendants(matching: .any).matching(identifier: "filter.person.more").firstMatch
        XCTAssertTrue(moreButton.waitForExistence(timeout: timeout), "More button missing when people exceed inline cap")
        moreButton.click()

        let samRow = overflowApp.descendants(matching: .any).matching(identifier: "filter.person.more.demo-person-sam").firstMatch
        XCTAssertTrue(samRow.waitForExistence(timeout: timeout), "Sam missing inside More people popover")
        samRow.click()
        XCTAssertEqual(photoCount(overflowApp, becomes: 1), 1, "Picking Sam from More popover should narrow to 1 photo")
        // Popover remains open for further multi-select.
        XCTAssertTrue(samRow.exists, "More people popover should stay open after toggling a person")
    }

    func testDateQuickPicksAndCustomRangePopover() {
        let app = launchMoments(language: "en")
        defer { app.terminate() }

        let allCount = photoCount(app)
        let popover = openFilterPopover(app)

        for presetID in ["filter.date.last30Days", "filter.date.thisYear", "filter.date.lastYear", "filter.date"] {
            XCTAssertTrue(
                popover.descendants(matching: .any).matching(identifier: presetID).firstMatch.waitForExistence(timeout: 5),
                "Missing date filter button \(presetID)"
            )
        }

        // Toggle "Last year" on, then toggle off by clicking again.
        let lastYear = popover.descendants(matching: .any).matching(identifier: "filter.date.lastYear").firstMatch
        lastYear.click()
        XCTAssertTrue(
            popover.descendants(matching: .any).matching(identifier: "filter.date-chip").firstMatch.waitForExistence(timeout: 5),
            "Active date chip missing after clicking Last year"
        )
        let filterButton = app.descendants(matching: .any).matching(identifier: "toolbar.filter").firstMatch
        XCTAssertEqual(filterButton.value as? String, "1", "Toolbar filter badge did not count Last year")

        lastYear.click()
        XCTAssertEqual(photoCount(app, becomes: allCount), allCount, "Clicking active Last year preset again should clear it")

        // Open "Custom…" to reveal the 5-mode DateFilterPicker.
        popover.descendants(matching: .any).matching(identifier: "filter.date").firstMatch.click()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "date-filter.mode").firstMatch.waitForExistence(timeout: timeout),
            "Custom… did not open the 5-mode DateFilterPicker"
        )
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "date-filter.clear").firstMatch.exists,
            "DateFilterPicker Clear button missing"
        )
    }

    func testFilterPopoverChineseScreenshot() {
        let app = launchMoments(language: "zh-Hans")
        defer { app.terminate() }

        let popover = openFilterPopover(app)
        let alex = popover.descendants(matching: .any).matching(identifier: "filter.person.demo-person-alex").firstMatch
        XCTAssertTrue(alex.waitForExistence(timeout: timeout))
        alex.click()

        let lastYear = popover.descendants(matching: .any).matching(identifier: "filter.date.lastYear").firstMatch
        XCTAssertTrue(lastYear.waitForExistence(timeout: timeout))
        lastYear.click()
        Thread.sleep(forTimeInterval: 0.6)
        attachScreenshot(app, name: "mac-filter-zh-light")

        // Clear the year preset so Custom… opens in Days calendar mode with photo dots.
        lastYear.click()
        popover.descendants(matching: .any).matching(identifier: "filter.date").firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "date-filter.mode").firstMatch.waitForExistence(timeout: timeout))
        Thread.sleep(forTimeInterval: 0.6)
        attachScreenshot(app, name: "mac-filter-custom-zh-light")
    }
}
