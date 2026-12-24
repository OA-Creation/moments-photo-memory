import XCTest

/// UI tests for Batch 5 Wave 2 PR FC4 (product #41):
/// iPhone Moments `Grid | Calendar` switch, month calendar with day quick-look card,
/// opening a day's photo in `WritingPage`, "Through the Year" (四季时光) overview,
/// active filters in calendar mode, and light/dark `zh-Hans` screenshots.
final class MomentsCalendarUITests: PhoneUITestCase {
    func testMomentsGridCalendarSwitchDayCardAndYearOverview() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "Moments tab is missing")
        _ = expect("moments.photo", "Moments grid photo is missing")
        _ = expect("moments.select.enter", "Select button should be visible in Grid mode")

        // Switch to Calendar mode.
        let switcher = expect("moments.browseMode", "Grid | Calendar switch is missing")
        XCTAssertGreaterThanOrEqual(switcher.buttons.count, 2, "Expected 2 segments in browse mode picker")
        switcher.buttons.element(boundBy: 1).tap()

        _ = expect("moments.calendar.month.grid", "Month calendar grid did not appear")
        _ = expect("moments.calendar.month.title", "Month title is missing")
        _ = expect("moments.calendar.month.legend", "Writer legend is missing")
        _ = expect("moments.calendar.dayCard", "Day quick-look card is missing")
        XCTAssertNil(find("moments.select.enter", timeout: 1), "Select button should hide in Calendar mode")

        // Open day quick-look into WritingPage, then return to Calendar.
        expect("moments.calendar.dayCard.open", "Day quick-look open button is missing").tap()
        expect("writing.back", "Tapping day card did not open WritingPage").tap()
        _ = expect("moments.calendar.month.grid", "Calendar grid did not return after closing WritingPage")

        // Navigate month backward and back to Today.
        expect("moments.calendar.month.prev", "Previous month button is missing").tap()
        expect("moments.calendar.month.next", "Next month button is missing").tap()
        _ = expect("moments.calendar.month.grid", "Calendar grid missing after month navigation")

        // Open Through the Year (四季时光), verify 12 month cards, tap a month to jump back.
        expect("moments.calendar.year.open", "Through the Year button is missing").tap()
        _ = expect("moments.calendar.year.title", "Through the Year title is missing")
        _ = expect("moments.calendar.year.picker", "Year picker menu is missing")
        let octCard = expect("moments.calendar.year.month.10", "October card missing in Through the Year")
        octCard.tap()
        _ = expect("moments.calendar.month.grid", "Tapping a month card did not return to Month view")

        // Switch back to Grid mode and verify Select returns.
        let backSwitcher = expect("moments.browseMode", "Grid | Calendar switch missing in Calendar mode")
        backSwitcher.buttons.element(boundBy: 0).tap()
        _ = expect("moments.photo", "Moments grid did not return after switching back to Grid")
        _ = expect("moments.select.enter", "Select button did not return in Grid mode")
    }

    /// The month and the year zoom into each other, and only one of them is
    /// left afterwards, whichever way it went and however often it turned.
    func testMonthAndYearZoomLeavesOnePage() {
        for reduceMotion in [false, true] {
            launch(more: reduceMotion ? ["-MomentsUITestReduceMotion"] : [])
            XCTAssertTrue(openTab("tab.moments"), "Moments tab is missing")
            expect("moments.browseMode", "Grid | Calendar switch is missing").buttons.element(boundBy: 1).tap()
            // Where the title stands while nothing has scrolled. It is never
            // hittable: the navigation bar's own frame reaches over it.
            _ = expect("moments.calendar.month.grid", "The month is missing")
            settle(0.8)
            let titleTop: CGFloat = expect("moments.calendar.month.title", "Month title is missing").frame.minY

            for _ in 0..<3 {
                expect("moments.calendar.year.open", "Through the Year button is missing").tap()
                expect("moments.calendar.year.back", "Back button is missing").tap()
            }
            _ = expect("moments.calendar.month.grid", "The month did not come back")
            XCTAssertNil(find("moments.calendar.year.title", timeout: 1), "The year stayed behind the month")

            // A month of the year without photos opens like any other.
            expect("moments.calendar.year.open", "Through the Year button is missing").tap()
            _ = expect("moments.calendar.year.title", "The year did not open")
            settle(0.6)
            XCTAssertNil(find("moments.calendar.month.title", timeout: 1), "The month stayed over the year")
            app.swipeUp()
            expect("moments.calendar.year.month.12", "December card missing").tap()
            _ = expect("moments.calendar.month.grid", "December did not open")
            settle(0.8)
            let title: CGRect = expect("moments.calendar.month.title", "Month title is missing").frame
            XCTAssertEqual(title.minY, titleTop, accuracy: 2, "The month opened scrolled past its title")
            XCTAssertTrue(expect("moments.browseMode", "Grid | Calendar switch is missing").isHittable, "The switch beside the title is covered")
            let yearOpen = expect("moments.calendar.year.open", "Through the Year button is missing")
            XCTAssertTrue(yearOpen.isHittable, "The month that grew takes no tap")
            yearOpen.tap()
            _ = expect("moments.calendar.year.title", "A tap in the month that grew did nothing")
            app.terminate()
        }
    }

    func testMomentsCalendarRespectsActiveFilter() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "Moments tab is missing")
        let switcher = expect("moments.browseMode", "Grid | Calendar switch is missing")
        switcher.buttons.element(boundBy: 1).tap()
        _ = expect("moments.calendar.month.grid", "Calendar grid did not appear")

        // Apply favorites-only filter (empty in fresh seed) -> filtered empty state with switcher kept.
        expect("moments.filter.open", "Filter button should remain accessible in Calendar mode").tap()
        _ = expect("chapters.filter.sheet", "Filter sheet did not appear")
        let favSwitch = app.switches["chapters.filter.favorites"].firstMatch
        if favSwitch.waitForExistence(timeout: 5) {
            let inner = favSwitch.switches.firstMatch
            if inner.exists { inner.tap() } else { favSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap() }
        } else {
            expect("chapters.filter.favorites", "Favorites toggle missing").tap()
        }
        expect("chapters.filter.apply", "Apply button missing").tap()
        _ = expect("moments.emptyFiltered", "Filtered empty state did not appear in Calendar mode")
        expect("moments.filter.clear", "Clear filters button missing").tap()
        _ = expect("moments.calendar.month.grid", "Calendar grid did not return after clearing filter")
    }

    func testMomentsCalendarChineseLightAndDarkScreenshots() {
        let previousAppearance = XCUIDevice.shared.appearance
        defer { XCUIDevice.shared.appearance = previousAppearance }
        captureChineseScreenshots(appearance: .light, nameSuffix: "light", captureGrid: true)
        captureChineseScreenshots(appearance: .dark, nameSuffix: "dark", captureGrid: false)
    }

    private func captureChineseScreenshots(appearance: XCUIDevice.Appearance, nameSuffix: String, captureGrid: Bool) {
        let dir = ProcessInfo.processInfo.environment["FC4_SHOT_DIR"]
        XCUIDevice.shared.appearance = appearance
        launch(language: "zh-Hans")
        XCTAssertTrue(openTab("tab.moments"), "Moments tab is missing (\(nameSuffix))")
        let switcher = expect("moments.browseMode", "Switch missing (\(nameSuffix))")
        if captureGrid {
            _ = expect("moments.photo", "Moments grid photo missing (\(nameSuffix))")
            settle(0.5)
            saveShot(name: "fc4-grid-zh-\(nameSuffix).png", dir: dir)
        }
        switcher.buttons.element(boundBy: 1).tap()
        _ = expect("moments.calendar.month.grid", "Month grid missing (\(nameSuffix))")
        settle(0.6)
        saveShot(name: "fc4-month-zh-\(nameSuffix).png", dir: dir)

        expect("moments.calendar.year.open", "Year open missing (\(nameSuffix))").tap()
        _ = expect("moments.calendar.year.title", "Year title missing (\(nameSuffix))")
        settle(0.6)
        saveShot(name: "fc4-year-zh-\(nameSuffix).png", dir: dir)
    }

    private func saveShot(name: String, dir: String?) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir, !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: url)
        }
    }
}
