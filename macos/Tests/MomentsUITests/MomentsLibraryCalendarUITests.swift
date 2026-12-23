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

    private func launchMoments(language: String = "en", smallWindow: Bool = false, windowWidth: Int? = nil, extraArguments: [String] = []) -> XCUIApplication {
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
        ] + extraArguments
        if smallWindow { app.launchArguments += ["-MomentsUITestSmallWindow"] }
        if let windowWidth { app.launchArguments += ["-MomentsUITestWindowWidth", String(windowWidth)] }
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

    /// The month and the year zoom into each other, and only one of them is
    /// left afterwards. December's card starts below a small window's edge.
    func testMonthAndYearZoomLeavesOnePage() {
        for motion in ["-MomentsUITestForceMotion", "-MomentsUITestReduceMotion"] {
            let app = launchMoments(smallWindow: true, extraArguments: [motion])
            defer { app.terminate() }
            switchBrowseMode(app, to: "Calendar")
            func element(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
            XCTAssertTrue(element("calendar.month.grid").waitForExistence(timeout: timeout))

            for _ in 0..<3 {
                element("calendar.year.open").click()
                XCTAssertTrue(element("calendar.year.back").waitForExistence(timeout: timeout), "The year did not open")
                element("calendar.year.back").click()
                XCTAssertTrue(element("calendar.year.open").waitForExistence(timeout: timeout), "The month did not come back")
            }
            XCTAssertTrue(element("calendar.year").waitForNonExistence(timeout: timeout), "The year stayed behind the month")

            // February back to December: a month without photos opens like any other.
            element("calendar.month.prev").click()
            element("calendar.month.prev").click()
            // Where the button stands on August at rest: read just after the
            // card is clicked, its frame is already old when the click comes. Not
            // December's: that title is longer, and in a small window the
            // buttons go to a line of their own.
            for _ in 0..<4 { element("calendar.month.prev").click() }
            XCTAssertTrue(element("calendar.day.1999-08-31").waitForExistence(timeout: timeout), "August did not open")
            let open: CGRect = element("calendar.year.open").frame
            let corner: CGPoint = app.windows.firstMatch.frame.origin
            let openPlace: XCUICoordinate = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: open.midX - corner.x, dy: open.midY - corner.y))
            for _ in 0..<4 { element("calendar.month.next").click() }
            XCTAssertTrue(element("calendar.day.1999-12-31").waitForExistence(timeout: timeout), "December did not come back")
            element("calendar.year.open").click()
            let december = element("calendar.year.month.12")
            XCTAssertTrue(december.waitForExistence(timeout: timeout), "December's card is not in sight")
            XCTAssertTrue(element("calendar.month").waitForNonExistence(timeout: timeout), "The month stayed over the year")
            let window: CGRect = app.windows.firstMatch.frame
            XCTAssertTrue(window.contains(december.frame), "December's card \(december.frame) is outside \(window)")
            // A month above the lower edge, and straight back. The click comes about when August has
            // landed, so this does not show a zoom turned around on its way, and the year opens anew.
            let august = element("calendar.year.month.8")
            let before: CGRect = august.frame
            august.click()
            openPlace.click()
            XCTAssertTrue(element("calendar.year.back").waitForExistence(timeout: timeout), "The button did not take a click right after August opened")
            XCTAssertTrue(element("calendar.month").waitForNonExistence(timeout: timeout), "The month stayed over the year")
            if motion == "-MomentsUITestForceMotion" { print("CALENDAR-TURN august \(before) -> \(august.frame)") }
            december.click()
            XCTAssertTrue(element("calendar.month.grid").waitForExistence(timeout: timeout), "December did not open")
            XCTAssertTrue(element("calendar.year").waitForNonExistence(timeout: timeout))
        }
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

    /// RC2 N2 regression & wide-window parity:
    /// - 900×600 German Grid keeps the search field expanded ("Suchen") and zoom slider reachable;
    ///   switching Grid -> Calendar resets Picker identity cleanly (no stale icons on text segments).
    /// - 1140 pt (expansion threshold) and 1360 pt (wide window) restore full text labels, 90 pt
    ///   zoom slider, centered `.principal` Grid | Calendar placement (left of Filter), and
    ///   expanded localized search placeholders ("Suchen" / "搜索").
    func testToolbarSearchPlaceholderAndBrowseModeAcrossNarrowAndWideWindows() {
        // 1. 900x600 German Grid + Grid -> Calendar transition.
        do {
            let app = launchMoments(language: "de", smallWindow: true)
            defer { app.terminate() }

            let window = app.windows.firstMatch.frame
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: timeout), "Search field missing in 900x600 German Grid")
            XCTAssertEqual(search.placeholderValue, "Suchen", "900x600 German Grid search field collapsed")
            XCTAssertTrue(window.contains(search.frame), "Search field spills outside 900x600 window")

            let slider = app.sliders["library.zoom"]
            XCTAssertTrue(slider.waitForExistence(timeout: timeout), "Zoom slider missing at 900x600")
            let filter = app.descendants(matching: .any).matching(identifier: "toolbar.filter").firstMatch
            let picker = app.descendants(matching: .any).matching(identifier: "library.browseMode").firstMatch
            XCTAssertTrue(filter.waitForExistence(timeout: timeout) && picker.waitForExistence(timeout: timeout))
            XCTAssertFalse(picker.frame.intersects(search.frame), "Browse mode picker overlaps search field")
            attachScreenshot(app, name: "rc2-search-de-grid-900x600")

            switchBrowseMode(app, to: "Kalender")
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "calendar.month.grid").firstMatch.waitForExistence(timeout: timeout))
            XCTAssertEqual(search.placeholderValue, "Suchen", "900x600 German Calendar search field collapsed")
            // Clean text-only segments after compact -> text transition (no bloated icon+text hybrid).
            let pickerAfter = app.descendants(matching: .any).matching(identifier: "library.browseMode").firstMatch
            XCTAssertTrue(pickerAfter.radioButtons["Raster"].exists && pickerAfter.radioButtons["Kalender"].exists, "Text segments missing in German Calendar")
            XCTAssertLessThan(pickerAfter.frame.width, 175, "Stale SF Symbol icons bloated German Calendar picker: \(pickerAfter.frame)")
            attachScreenshot(app, name: "rc2-search-de-calendar-900x600")
        }

        // 2. 1140 pt German Grid & Calendar (expansion threshold).
        do {
            let app = launchMoments(language: "de", windowWidth: 1140)
            defer { app.terminate() }

            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: timeout))
            XCTAssertEqual(search.placeholderValue, "Suchen", "1140 pt German Grid search field collapsed")

            let slider = app.sliders["library.zoom"]
            XCTAssertTrue(slider.waitForExistence(timeout: timeout))
            XCTAssertGreaterThanOrEqual(slider.frame.width, 80, "1140 pt Grid should restore 90 pt zoom slider: \(slider.frame)")

            let picker = app.descendants(matching: .any).matching(identifier: "library.browseMode").firstMatch
            XCTAssertTrue(picker.radioButtons["Raster"].exists && picker.radioButtons["Kalender"].exists)
            XCTAssertLessThan(picker.frame.width, 175, "1140 pt German picker unexpectedly bloated: \(picker.frame)")

            switchBrowseMode(app, to: "Kalender")
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "calendar.month.grid").firstMatch.waitForExistence(timeout: timeout))
            let filter = app.descendants(matching: .any).matching(identifier: "toolbar.filter").firstMatch
            let calendarPicker = app.descendants(matching: .any).matching(identifier: "library.browseMode").firstMatch
            XCTAssertLessThan(calendarPicker.frame.maxX, filter.frame.minX, "1140 pt Calendar picker should sit in .principal left of Filter: picker=\(calendarPicker.frame) filter=\(filter.frame)")
            XCTAssertEqual(search.placeholderValue, "Suchen", "1140 pt German Calendar search field collapsed")
            attachScreenshot(app, name: "rc2-search-de-calendar-1140")
        }

        // 3. 1360 pt wide windows in German and Chinese: approved `.principal` Grid | Calendar layout + expanded Search.
        let wideCases: [(lang: String, gridTitle: String, calTitle: String, placeholder: String, shot: String)] = [
            ("de", "Raster", "Kalender", "Suchen", "rc2-search-wide-de-1360"),
            ("zh-Hans", "网格", "月历", "搜索", "rc2-search-wide-zh-1360"),
        ]
        for c in wideCases {
            let app = launchMoments(language: c.lang, windowWidth: 1360)
            defer { app.terminate() }

            let window = app.windows.firstMatch.frame
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: timeout))
            XCTAssertEqual(search.placeholderValue, c.placeholder, "1360 pt \(c.lang) Grid search field collapsed")

            let picker = app.descendants(matching: .any).matching(identifier: "library.browseMode").firstMatch
            let filter = app.descendants(matching: .any).matching(identifier: "toolbar.filter").firstMatch
            let slider = app.sliders["library.zoom"]
            XCTAssertTrue(picker.waitForExistence(timeout: timeout) && filter.waitForExistence(timeout: timeout) && slider.waitForExistence(timeout: timeout))
            XCTAssertTrue(picker.radioButtons[c.gridTitle].exists && picker.radioButtons[c.calTitle].exists, "Wide \(c.lang) text segments missing")
            XCTAssertLessThan(picker.frame.maxX, filter.frame.minX, "Wide \(c.lang) Grid picker must sit in .principal left of Filter: picker=\(picker.frame) filter=\(filter.frame)")
            XCTAssertGreaterThanOrEqual(slider.frame.width, 80, "Wide \(c.lang) Grid zoom slider not full width: \(slider.frame)")
            XCTAssertTrue(window.contains(search.frame) && !filter.frame.intersects(search.frame))
            attachScreenshot(app, name: c.shot)
        }
    }
}
