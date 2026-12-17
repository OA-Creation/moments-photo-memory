import XCTest

/// Focused Mac UI tests for Batch 5 Wave 1 PR FC3 (product #41):
/// - Moments toolbar native segmented Grid | Calendar switch
/// - Month grid with cover thumbnails, day selection, right-hand quick-look drawer -> viewer
/// - "Through the Year" (四季时光) 12-month gentle tone overview & month drill-down
/// - Active filter applies to calendar mode
/// - Chinese (zh-Hans) screenshots of both Month and Through the Year views.
final class MomentsLibraryCalendarUITests: XCTestCase {
    private let timeout: TimeInterval = 15

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchMoments(language: String = "en", smallWindow: Bool = false) -> XCUIApplication {
        let locale: String
        switch language {
        case "zh-Hans": locale = "zh_CN"
        case "de": locale = "de_DE"
        default: locale = "en_US"
        }
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsUITestPeople",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ]
        if smallWindow { app.launchArguments += ["-MomentsUITestSmallWindow"] }
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments window did not open")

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

    private func switchBrowseMode(_ app: XCUIApplication, to title: String) {
        let picker = app.descendants(matching: .any).matching(identifier: "library.browseMode").firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: timeout), "Toolbar Grid/Calendar switch missing")
        let button = picker.radioButtons[title].firstMatch
        if button.waitForExistence(timeout: 3) {
            button.click()
        } else {
            let fallback = picker.buttons[title].firstMatch
            XCTAssertTrue(fallback.waitForExistence(timeout: 5), "Segment '\(title)' missing in browseMode switch")
            fallback.click()
        }
    }

    private func photoCount(_ app: XCUIApplication, becomes expected: Int? = nil) -> Int {
        let label = app.descendants(matching: .any).matching(identifier: "library.photoCount").firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: timeout))
        if let expected {
            let pred = NSPredicate { _, _ in
                let raw = (label.value as? String) ?? label.label
                return Int(raw.filter(\.isNumber)) == expected
            }
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: pred, object: label)], timeout: timeout)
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

    func testMomentsSegmentedSwitchMonthGridDayDrawerYearOverviewAndFilters() {
        let app = launchMoments(language: "en")
        defer { app.terminate() }

        let allCount = photoCount(app)
        switchBrowseMode(app, to: "Calendar")

        // Month grid & day quick-look drawer appear.
        let grid = app.descendants(matching: .any).matching(identifier: "calendar.month.grid").firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: timeout), "Calendar month grid did not appear")
        let drawer = app.descendants(matching: .any).matching(identifier: "calendar.drawer").firstMatch
        XCTAssertTrue(drawer.waitForExistence(timeout: timeout), "Day quick-look drawer missing")

        // Demo photos live in Feb 2000 (2000-02-01..07); click day 1 and verify drawer opens viewer.
        let day1 = app.descendants(matching: .any).matching(identifier: "calendar.day.2000-02-01").firstMatch
        if day1.waitForExistence(timeout: 5) && day1.isEnabled {
            day1.click()
        }
        let openCTA = app.descendants(matching: .any).matching(identifier: "calendar.drawer.open").firstMatch
        XCTAssertTrue(openCTA.waitForExistence(timeout: timeout), "Browse day photos CTA missing")
        openCTA.click()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "viewer.close").firstMatch.waitForExistence(timeout: timeout),
            "Clicking drawer CTA did not open photo viewer"
        )
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(grid.waitForExistence(timeout: timeout), "Closing viewer did not return to calendar")

        // Open Through the Year (12 month cards), then tap Feb to return to month view.
        let yearOpen = app.descendants(matching: .any).matching(identifier: "calendar.year.open").firstMatch
        XCTAssertTrue(yearOpen.waitForExistence(timeout: timeout), "Through the Year button missing")
        yearOpen.click()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "calendar.year").firstMatch.waitForExistence(timeout: timeout),
            "Through the Year overview did not appear"
        )
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "calendar.year.month.1").firstMatch.exists)
        let febCard = app.descendants(matching: .any).matching(identifier: "calendar.year.month.2").firstMatch
        XCTAssertTrue(febCard.exists, "Month 2 card missing in Through the Year")
        febCard.click()
        XCTAssertTrue(grid.waitForExistence(timeout: timeout), "Clicking month card did not return to month calendar")

        // Filter applies to calendar view too.
        let filterButton = app.descendants(matching: .any).matching(identifier: "toolbar.filter").firstMatch
        XCTAssertTrue(filterButton.waitForExistence(timeout: timeout))
        filterButton.click()
        let alex = app.popovers.firstMatch.descendants(matching: .any).matching(identifier: "filter.person.demo-person-alex").firstMatch
        XCTAssertTrue(alex.waitForExistence(timeout: timeout), "Inline Alex chip missing while in calendar mode")
        alex.click()
        XCTAssertEqual(photoCount(app, becomes: 2), 2, "Alex filter did not narrow calendar mode to 2 photos")
        app.popovers.firstMatch.descendants(matching: .any).matching(identifier: "filter.clear").firstMatch.click()
        XCTAssertEqual(photoCount(app, becomes: allCount), allCount)
        app.typeKey(.escape, modifierFlags: [])

        // Switch back to Grid.
        switchBrowseMode(app, to: "Grid")
        XCTAssertTrue(grid.waitForNonExistence(timeout: timeout), "Switching back to Grid left calendar visible")
    }

    func testMomentsCalendarChineseScreenshots() {
        let app = launchMoments(language: "zh-Hans")
        defer { app.terminate() }

        switchBrowseMode(app, to: "月历")
        let grid = app.descendants(matching: .any).matching(identifier: "calendar.month.grid").firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: timeout), "Chinese month grid did not appear")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "calendar.drawer.open").firstMatch.waitForExistence(timeout: timeout))
        Thread.sleep(forTimeInterval: 1.0)
        attachScreenshot(app, name: "fc3-month-zh-light")

        app.descendants(matching: .any).matching(identifier: "calendar.year.open").firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "calendar.year").firstMatch.waitForExistence(timeout: timeout))
        Thread.sleep(forTimeInterval: 0.8)
        attachScreenshot(app, name: "fc3-year-zh-light")
    }

    func testCalendarSmallWindowEnglishAndGermanHaveNoOverlaps() {
        let cases: [(lang: String, segment: String, photoWord: String, previewPrefix: String, shot: String)] = [
            ("en", "Calendar", "photo", "Photo 1 of ", "fc3-month-en-small"),
            ("de", "Kalender", "Foto", "Foto 1 von ", "fc3-month-de-small"),
        ]
        for c in cases {
            let app = launchMoments(language: c.lang, smallWindow: true)
            defer { app.terminate() }

            switchBrowseMode(app, to: c.segment)
            let grid = app.descendants(matching: .any).matching(identifier: "calendar.month.grid").firstMatch
            XCTAssertTrue(grid.waitForExistence(timeout: timeout), "Calendar grid missing in \(c.lang)")

            let windowFrame = app.windows.firstMatch.frame
            let drawer = app.descendants(matching: .any).matching(identifier: "calendar.drawer").firstMatch
            XCTAssertTrue(drawer.waitForExistence(timeout: timeout), "Drawer missing in \(c.lang)")
            let drawerFrame = drawer.frame

            let title = app.descendants(matching: .any).matching(identifier: "calendar.month.title").firstMatch
            let prev = app.descendants(matching: .any).matching(identifier: "calendar.month.prev").firstMatch
            let today = app.descendants(matching: .any).matching(identifier: "calendar.month.today").firstMatch
            let next = app.descendants(matching: .any).matching(identifier: "calendar.month.next").firstMatch
            let yearOpen = app.descendants(matching: .any).matching(identifier: "calendar.year.open").firstMatch
            let legend = app.descendants(matching: .any).matching(identifier: "calendar.month.legend").firstMatch
            for el in [title, prev, today, next, yearOpen, legend] {
                XCTAssertTrue(el.waitForExistence(timeout: timeout), "Element \(el.identifier) missing in \(c.lang)")
                XCTAssertTrue(windowFrame.contains(el.frame), "\(el.identifier) \(el.frame) spills outside \(windowFrame) in \(c.lang)")
                XCTAssertFalse(el.frame.intersects(drawerFrame), "\(el.identifier) \(el.frame) overlaps drawer \(drawerFrame) in \(c.lang)")
            }
            XCTAssertFalse(title.frame.intersects(prev.frame), "Month title overlaps prev pill in \(c.lang)")
            XCTAssertFalse(title.frame.intersects(yearOpen.frame), "Month title overlaps year button in \(c.lang)")
            XCTAssertLessThan(yearOpen.frame.height, 44, "Through the Year pill wrapped onto multiple lines in \(c.lang): \(yearOpen.frame)")

            // VoiceOver labels on day tile and drawer preview thumbnail.
            let day1 = app.descendants(matching: .any).matching(identifier: "calendar.day.2000-02-01").firstMatch
            XCTAssertTrue(day1.waitForExistence(timeout: timeout))
            XCTAssertTrue(day1.label.contains(c.photoWord), "Day tile VoiceOver label '\(day1.label)' missing '\(c.photoWord)' in \(c.lang)")
            day1.click()
            let preview = drawer.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'calendar.drawer.photo.'")).firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: timeout), "Drawer preview thumbnail missing in \(c.lang)")
            XCTAssertTrue(preview.label.hasPrefix(c.previewPrefix), "Drawer preview VoiceOver label '\(preview.label)' missing '\(c.previewPrefix)' in \(c.lang)")

            Thread.sleep(forTimeInterval: 0.6)
            attachScreenshot(app, name: c.shot)
        }
    }
}
