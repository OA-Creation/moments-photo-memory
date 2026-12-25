import XCTest

/// UI tests for the iPhone Chapters page and its glass filter sheet (package U1).
final class ChaptersUITests: PhoneUITestCase {
    func testChaptersListShowsCardsAndOpensChapter() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")

        let firstCard: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        let cards: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapters.card")
        XCTAssertEqual(cards.count, 3, "threeChapters scenario should show three chapter cards")
        XCTAssertTrue(firstCard.label.contains("Shared"), "shared chapter card should announce Shared: \(firstCard.label)")

        _ = expectRootTitle(for: "tab.chapters", "Chapters navigation title is missing")

        firstCard.tap()
        expect("chapter.photo", "tapping a chapter card did not open the chapter reading page")
    }

    /// The whole card opens into the chapter and closes back into its place:
    /// turned round at once, tapped twice or left from further down the page,
    /// every card is back where it was and opens again.
    func testChapterCardComesBackAfterQuickReturnDoubleTapAndScrolledClose() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        let card: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        let resting: CGRect = card.frame

        func expectShelfAtRest(_ moment: String) {
            _ = expectRootTitle(for: "tab.chapters", "\(moment): the chapter did not close")
            settle(0.8)
            XCTAssertTrue(card.isHittable, "\(moment): the card did not come back")
            XCTAssertEqual(card.frame.minX, resting.minX, accuracy: 1, moment)
            XCTAssertEqual(card.frame.minY, resting.minY, accuracy: 1, moment)
            XCTAssertEqual(card.frame.width, resting.width, accuracy: 1, moment)
            XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "chapters.card").count, 3, moment)
        }

        card.tap()
        expect("chapter.back", "the chapter did not open").tap()
        expectShelfAtRest("closed at once")

        card.doubleTap()
        expect("chapter.photo", "a double tap did not open the chapter")
        settle(0.8)
        expect("chapter.back", "the chapter has no back button").tap()
        expectShelfAtRest("after a double tap")

        card.tap()
        expect("chapter.photo", "the chapter did not open again")
        app.swipeUp()
        settle(0.5)
        expect("chapter.back", "scrolled down, the chapter has no back button").tap()
        expectShelfAtRest("closed from further down")
    }

    func testFilterSheetFiltersChaptersAndUpdatesBadge() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card")

        let filterButton: XCUIElement = expect("chapters.filter.open", "Filter toolbar button is missing")
        XCTAssertEqual(filterButton.label, "Filter")
        filterButton.tap()

        expect("chapters.filter.sheet", "Filter sheet did not appear")
        // The memory row is the system segmented control (maple 2026-12-12).
        let unwritten: XCUIElement = app.segmentedControls.buttons["Not written yet"].firstMatch
        XCTAssertTrue(unwritten.waitForExistence(timeout: timeout), "Unwritten memory segment is missing")
        unwritten.tap()

        expect("chapters.filter.date", "Date row is missing in filter sheet").tap()
        expect("chapters.filter.choice.all", "Date picker did not open")
        let firstDateOption: XCUIElement = app.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "chapters.filter.choice.date."))
            .firstMatch
        XCTAssertTrue(firstDateOption.waitForExistence(timeout: timeout), "Date picker has no month options")
        firstDateOption.tap()

        let showButton: XCUIElement = expect("chapters.filter.show", "Show photos button is missing")
        showButton.tap()

        let updatedFilterButton: XCUIElement = expect("chapters.filter.open", "Filter button disappeared after applying")
        XCTAssertEqual(updatedFilterButton.label, "Filter (2)")

        let filteredCards: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapters.card")
        XCTAssertEqual(filteredCards.count, 1, "Filtering by one month should show one chapter")

        // Turning on favorites with no favorited demo photos shows the empty filtered state and Clear filters.
        updatedFilterButton.tap()
        expect("chapters.filter.sheet", "Filter sheet did not reopen")
        let favoritesSwitch: XCUIElement = app.switches["chapters.filter.favorites"].firstMatch
        if favoritesSwitch.waitForExistence(timeout: 5) {
            let innerSwitch: XCUIElement = favoritesSwitch.switches.firstMatch
            if innerSwitch.exists {
                innerSwitch.tap()
            } else {
                favoritesSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
            }
        } else {
            expect("chapters.filter.favorites", "Favorites toggle is missing").tap()
        }
        expect("chapters.filter.apply", "Apply button is missing").tap()

        expect("chapters.emptyFiltered", "Empty filtered state did not appear")
        expect("chapters.filter.clear", "Clear filters button is missing").tap()

        expect("chapters.card", "Chapters did not return after clearing filters")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "chapters.card").count, 3)
        XCTAssertEqual(expect("chapters.filter.open", "Filter button missing after clearing").label, "Filter")
    }

    /// The filter sheet's Date and Place rows push their page inside the
    /// sheet with the system's title, and a swipe from the sheet's left edge
    /// goes back without closing it (maple 2026-12-12).
    func testFilterSubpagesPushInsideTheSheetAndSwipeBack() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.filter.open", "Filter toolbar button is missing").tap()
        expect("chapters.filter.sheet", "Filter sheet did not appear")
        XCTAssertTrue(app.navigationBars["Filter"].waitForExistence(timeout: timeout), "the sheet has no system title")

        expect("chapters.filter.place", "Place row is missing in filter sheet").tap()
        expect("chapters.filter.choice.all", "the Place page did not push in")
        XCTAssertTrue(app.navigationBars["Place"].waitForExistence(timeout: timeout), "the Place page has no system title")
        XCTAssertNil(find("chapters.filter.show", timeout: 0.5), "the Show button stayed on the Place page")

        let sheetFrame: CGRect = expect("chapters.filter.choice.all", "Place choices vanished").frame
        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame
        let y: CGFloat = (sheetFrame.minY + 30 - windowFrame.minY) / max(windowFrame.height, 1)
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 14.0 / max(windowFrame.width, 1), dy: y))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: y))
        start.press(forDuration: 0.02, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0)

        expect("chapters.filter.show", "a swipe from the left edge did not go back to the main filter page")
        XCTAssertTrue(app.navigationBars["Filter"].exists, "going back left the Filter page title")

        expect("chapters.filter.date", "Date row is missing in filter sheet").tap()
        XCTAssertTrue(app.navigationBars["Date"].waitForExistence(timeout: timeout), "the Date page did not push in")
        app.navigationBars["Date"].buttons.firstMatch.tap()
        expect("chapters.filter.show", "the system back button did not go back to the main filter page")
        expect("chapters.filter.close", "the close button is missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapters.filter.sheet"].waitForNonExistence(timeout: timeout),
            "the close button did not close the filter sheet"
        )
    }

    /// Search is the system search field (maple 2026-12-12); typing filters
    /// the chapter cards.
    func testSystemSearchFieldFiltersChapters() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card")
        XCTAssertNil(find("chapters.search", timeout: 0.5), "the drawn search capsule is still on the page")

        let field: XCUIElement = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: timeout), "Chapters has no system search field")
        field.tap()
        field.typeText("journeyA")
        settle(0.5)
        XCTAssertEqual(
            app.descendants(matching: .any).matching(identifier: "chapters.card").count, 1,
            "searching a chapter's name should leave one card"
        )
    }

    /// Product #18 (IT3): tapping a chapter from search results opens the
    /// chapter on its keyword locate bar with highlighted hit photo cards,
    /// taps through to the photo page, and restores the full chapter on "Show all".
    func testSearchIntoChapterShowsLocateBarHighlightedPhotoAndShowAll() {
        let captureAppearance = ProcessInfo.processInfo.environment["IT3_APPEARANCE"]
        let shouldCapture = ProcessInfo.processInfo.environment["IT3_CAPTURE_SHOTS"] == "1"
        if let captureAppearance {
            XCUIDevice.shared.appearance = captureAppearance == "dark" ? .dark : .light
        }
        defer {
            if captureAppearance != nil { XCUIDevice.shared.appearance = .light }
        }
        func attachShot(_ name: String) {
            guard shouldCapture else { return }
            settle(0.8)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let suffix = captureAppearance == "dark" ? "dark" : "light"

        if shouldCapture {
            launch(language: "zh-Hans")
        } else {
            launch()
        }
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card")

        let field: XCUIElement = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: timeout), "Chapters has no system search field")
        field.tap()
        field.typeText(shouldCapture ? "Synthetic" : "morning")
        settle(0.6)

        let firstCard: XCUIElement = expect("chapters.card", "Search did not leave a matching chapter card")
        if !shouldCapture {
            XCTAssertEqual(
                app.descendants(matching: .any).matching(identifier: "chapters.card").count, 1,
                "searching 'morning' should narrow to the matching chapter"
            )
        }
        firstCard.tap()

        let locateBar: XCUIElement = expect("chapter.search.locateBar", "Opening a chapter from search did not show the keyword locate bar")
        let backButton: XCUIElement = expect("chapter.back", "Collapsed chapter back button is missing in search locate mode")
        let filterButton: XCUIElement = expect("chapter.filter", "Collapsed chapter filter button is missing in search locate mode")
        let barTitle: XCUIElement = expect("chapter.bar.title", "Collapsed chapter top bar title is missing in search locate mode")
        XCTAssertGreaterThan(locateBar.frame.height, 30, "Locate bar must have a real non-zero frame: \(locateBar.frame)")
        XCTAssertGreaterThanOrEqual(backButton.frame.height, 40, "Back button must have a real top-bar frame: \(backButton.frame)")
        XCTAssertGreaterThanOrEqual(filterButton.frame.height, 40, "Filter button must have a real top-bar frame: \(filterButton.frame)")
        XCTAssertGreaterThanOrEqual(
            locateBar.frame.minY, backButton.frame.maxY,
            "Locate bar (\(locateBar.frame)) must sit cleanly below the 44pt back button (\(backButton.frame))"
        )
        XCTAssertGreaterThanOrEqual(
            locateBar.frame.minY, filterButton.frame.maxY,
            "Locate bar (\(locateBar.frame)) must sit cleanly below the 44pt filter button (\(filterButton.frame))"
        )
        XCTAssertGreaterThanOrEqual(
            locateBar.frame.minY, barTitle.frame.maxY,
            "Locate bar (\(locateBar.frame)) must sit cleanly below top bar title (\(barTitle.frame))"
        )
        let navBar = app.navigationBars.firstMatch
        if navBar.exists && navBar.frame.height > 1 {
            XCTAssertFalse(
                navBar.frame.intersects(backButton.frame),
                "System navigation bar (\(navBar.frame)) must not overlap chapter.back (\(backButton.frame))"
            )
            XCTAssertFalse(
                navBar.frame.intersects(locateBar.frame),
                "System navigation bar (\(navBar.frame)) must not overlap locateBar (\(locateBar.frame))"
            )
        }
        let locateTitle: XCUIElement = expect("chapter.search.locateBar.title", "Keyword locate bar title is missing")
        if shouldCapture {
            XCTAssertTrue(locateTitle.label.contains("Synthetic"), "Locate bar should echo the query: \(locateTitle.label)")
            XCTAssertTrue(locateTitle.label.contains("关于"), "Chinese locate bar should use zh-Hans wording: \(locateTitle.label)")
        } else {
            XCTAssertTrue(locateTitle.label.contains("morning"), "Locate bar should echo the query: \(locateTitle.label)")
        }

        let hitRow: XCUIElement = expect("chapter.search.hit", "Keyword locate mode did not show a hit photo card")
        let snippet: XCUIElement = expect("chapter.search.hit.snippet", "Hit photo card did not show the highlighted memory snippet")
        XCTAssertTrue(
            snippet.label.localizedCaseInsensitiveContains(shouldCapture ? "Synthetic" : "morning"),
            "Hit snippet should contain the matched keyword: \(snippet.label)"
        )
        attachShot("it3-locate-\(suffix)")

        hitRow.tap()
        expect("writing.back", "Tapping a hit photo card did not open the photo page")
        expect("writing.back", "Back button missing on photo page").tap()

        XCTAssertTrue(locateBar.waitForExistence(timeout: timeout), "Returning from photo lost the keyword locate bar")
        let showAll: XCUIElement = expect("chapter.search.showAll", "Show all button missing from locate bar")
        showAll.tap()

        XCTAssertTrue(
            locateBar.waitForNonExistence(timeout: timeout),
            "Tapping Show all did not dismiss the keyword locate bar"
        )
        expect("chapter.cover", "Tapping Show all did not restore the full chapter cover")
        expect("chapter.photo", "Tapping Show all did not restore chapter photos")
        attachShot("it3-all-\(suffix)")

        expect("chapter.back", "Back button missing after Show all").tap()
        expect("chapters.card", "Returning from ChapterReadPage did not restore Chapters list")
        XCTAssertTrue(
            app.searchFields.firstMatch.waitForExistence(timeout: timeout),
            "Returning from ChapterReadPage lost the Chapters search field"
        )
    }

    /// A long press on a chapter card lifts the chapter above its menu
    /// (maple 2026-12-12) and the menu keeps Rename.
    func testLongPressOnChapterCardShowsPreviewAndMenu() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        let card: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        card.press(forDuration: 1.2)

        let rename: XCUIElement = app.buttons["Rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: timeout), "a long press on a card did not open its menu")
        XCTAssertFalse(app.buttons["Rename for me…"].firstMatch.exists, "The owner's card menu must never offer Rename for me…")
        expect("chapters.card.preview", "the chapter was not lifted above its menu")
        rename.tap()
        let renameAlert: XCUIElement = app.alerts.firstMatch
        XCTAssertTrue(renameAlert.waitForExistence(timeout: timeout), "Rename from the card menu did not open the native rename alert")
        XCTAssertTrue(renameAlert.textFields.firstMatch.waitForExistence(timeout: timeout), "Native rename alert did not contain a text field")
    }

    func testChapterRenameUsesNativeAlertAndSavesNewName() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        let card: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        card.press(forDuration: 1.2)

        let rename: XCUIElement = app.buttons["Rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: timeout), "a long press on a card did not open its menu")
        rename.tap()

        let alert: XCUIElement = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: timeout), "Rename should present a native system alert")
        let field: XCUIElement = alert.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: timeout), "Rename alert should contain a TextField")

        // Clear existing name and enter a fresh title.
        field.tap()
        if let existing = field.value as? String, !existing.isEmpty {
            let deleteAll = String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count)
            field.typeText(deleteAll)
        }
        field.typeText("Golden Coast")

        let saveButton: XCUIElement = alert.buttons["Save"].firstMatch
        XCTAssertTrue(saveButton.waitForExistence(timeout: timeout), "Rename alert should have a Save button")
        saveButton.tap()

        XCTAssertTrue(alert.waitForNonExistence(timeout: timeout), "Rename alert should dismiss after Save")
        XCTAssertTrue(
            app.staticTexts["Golden Coast"].firstMatch.waitForExistence(timeout: timeout),
            "renamed chapter title should appear on the chapter card"
        )
    }

    func testNotSharedAndJoiningStates() {
        launch(scenario: "notShared")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.noShared", "notShared scenario should show NoSharedChaptersView")

        app.terminate()
        launch(scenario: "joining")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.joining", "joining scenario should show JoiningBanner")
    }

    func testFootprintsBarOpensWorldMapAndSwitchesAllAndTogetherInChinese() {
        let captureAppearance = ProcessInfo.processInfo.environment["M3_APPEARANCE"]
        let shouldCapture = ProcessInfo.processInfo.environment["M3_CAPTURE_SHOTS"] == "1"
        if let captureAppearance {
            XCUIDevice.shared.appearance = captureAppearance == "dark" ? .dark : .light
        }
        defer {
            if captureAppearance != nil { XCUIDevice.shared.appearance = .light }
        }
        func attachShot(_ name: String) {
            guard shouldCapture else { return }
            settle(0.8)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let suffix = captureAppearance == "dark" ? "dark" : "light"

        launch(language: "zh-Hans", more: ["-MomentsPhoneUITestFootprintsSamples"])
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")

        let bar: XCUIElement = expect("chapters.footprints.bar", "Chapters should show the 42 pt footprints bar")
        XCTAssertTrue(bar.label.contains("足迹"), "Footprints bar should include 足迹: \(bar.label)")
        XCTAssertTrue(bar.label.contains("5 国"), "Footprints bar should show country count: \(bar.label)")
        XCTAssertTrue(bar.label.contains("5 城"), "Footprints bar should show city count: \(bar.label)")
        XCTAssertTrue(bar.label.contains("一起 4 国"), "Footprints bar should show together count: \(bar.label)")
        XCTAssertFalse(bar.label.contains("想去"), "Footprints bar must omit wishlist count: \(bar.label)")
        attachShot("m3-bar-\(suffix)")

        bar.tap()
        expect("footprints.map.screen", "Tapping footprints bar did not open full-screen world map")
        let scopeSwitch: XCUIElement = expect("footprints.map.scope", "World map should show All footprints | Together switch")
        let allHeadline: XCUIElement = expect("footprints.map.headline", "World map headline missing")
        XCTAssertTrue(allHeadline.label.contains("5 个国家"), "All scope headline mismatch: \(allHeadline.label)")
        let windowFrame: CGRect = app.windows.firstMatch.frame
        let soloPin: XCUIElement = app.buttons["雷克雅未克"].firstMatch
        let sharedPin: XCUIElement = app.buttons["慕尼黑"].firstMatch
        XCTAssertTrue(soloPin.waitForExistence(timeout: timeout), "Solo city pin should appear on All footprints map")
        XCTAssertTrue(sharedPin.waitForExistence(timeout: timeout), "Shared city pin should appear on All footprints map")
        XCTAssertTrue(windowFrame.intersects(soloPin.frame), "Solo pin should be framed on-screen: \(soloPin.frame)")
        XCTAssertTrue(windowFrame.intersects(sharedPin.frame), "Shared pin should be framed on-screen: \(sharedPin.frame)")
        attachShot("m3-map-all-\(suffix)")

        let togetherButton: XCUIElement = scopeSwitch.buttons["一起去过"].firstMatch
        XCTAssertTrue(togetherButton.waitForExistence(timeout: timeout), "Together segment button missing")
        togetherButton.tap()
        settle(0.6)

        let togetherHeadline: XCUIElement = expect("footprints.map.headline", "Together headline missing")
        XCTAssertTrue(togetherHeadline.label.contains("4 国"), "Together scope headline should filter solo cities: \(togetherHeadline.label)")
        XCTAssertTrue(soloPin.waitForNonExistence(timeout: timeout), "Solo city pin should disappear in Together scope")
        XCTAssertTrue(sharedPin.waitForExistence(timeout: timeout), "Shared city pin should remain visible in Together scope")
        XCTAssertTrue(windowFrame.intersects(sharedPin.frame), "Shared pin should remain framed on-screen in Together scope: \(sharedPin.frame)")
        attachShot("m3-map-together-\(suffix)")

        let allButton: XCUIElement = scopeSwitch.buttons["全部足迹"].firstMatch
        allButton.tap()
        settle(0.3)

        expect("footprints.map.countriesButton", "Visited countries button missing").tap()
        expect("footprints.countries.sheet", "Visited countries sheet did not appear")
        expect("footprints.countries.close", "Visited countries close button missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["footprints.countries.sheet"].waitForNonExistence(timeout: timeout),
            "Visited countries sheet did not close"
        )

        expect("footprints.map.close", "Close button missing on world map").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["footprints.map.screen"].waitForNonExistence(timeout: timeout),
            "World map did not dismiss"
        )
    }

    func testFootprintsMapHidesTogetherSwitchWithoutPartnerOrSharing() {
        launch(language: "zh-Hans", more: ["-MomentsPhoneUITestFootprintsSamples", "-MomentsPhoneUITestFootprintsSolo"])
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")

        let bar: XCUIElement = expect("chapters.footprints.bar", "Solo user with geotagged chapters should still see footprints bar")
        XCTAssertFalse(bar.label.contains("一起"), "Solo bar must omit together count: \(bar.label)")

        bar.tap()
        expect("footprints.map.screen", "World map did not open in solo mode")
        XCTAssertNil(find("footprints.map.scope", timeout: 1.0), "Together switch must stay hidden without partner or sharing")
        expect("footprints.map.close", "Close button missing").tap()
    }

    func testFootprintsWishlistDashedPinsHalfSheetAddAndArrivalLoopInChinese() {
        let captureAppearance = ProcessInfo.processInfo.environment["CB2_APPEARANCE"]
        let shouldCapture = ProcessInfo.processInfo.environment["CB2_CAPTURE_SHOTS"] == "1"
        if let captureAppearance {
            XCUIDevice.shared.appearance = captureAppearance == "dark" ? .dark : .light
        }
        defer {
            if captureAppearance != nil { XCUIDevice.shared.appearance = .light }
        }
        func attachShot(_ name: String) {
            guard shouldCapture else { return }
            settle(0.8)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let suffix = captureAppearance == "dark" ? "dark" : "light"

        launch(
            language: "zh-Hans",
            more: [
                "-MomentsCoupleRituals", "YES",
                "-MomentsPhoneUITestFootprintsSamples",
                "-MomentsPhoneUITestWishlistSamples",
            ]
        )
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.footprints.bar", "Footprints bar missing").tap()
        expect("footprints.map.screen", "World map did not open")

        // Dashed wishlist pins, top-right To visit button, bottom wishlist link, and arrival banner.
        let wishlistBtn = expect("footprints.map.wishlist", "Top-right wishlist button missing")
        XCTAssertTrue(wishlistBtn.label.contains("想去 3"), "Wishlist count mismatch: \(wishlistBtn.label)")
        expect("footprints.map.wishlistLink", "Bottom card wishlist link missing")
        expect("footprints.wishlist.pin.wish-zurich", "Dashed Zurich wishlist pin missing")
        expect("footprints.wishlist.pin.wish-santorini", "Dashed Santorini wishlist pin missing")
        let arrivalBanner = expect("footprints.wishlist.arrival", "Arrival prompt banner missing for Lisbon")
        XCTAssertTrue(arrivalBanner.exists)
        let acceptBtn = expect("footprints.wishlist.arrival.accept", "Accept arrival CTA missing")
        let dismissBtn = expect("footprints.wishlist.arrival.dismiss", "Dismiss arrival CTA missing")
        XCTAssertGreaterThanOrEqual(acceptBtn.frame.height, 44.0, "Accept arrival button must be at least 44 pt tall: \(acceptBtn.frame)")
        XCTAssertGreaterThanOrEqual(dismissBtn.frame.height, 44.0, "Dismiss arrival button must be at least 44 pt tall: \(dismissBtn.frame)")
        attachShot("cb2-map-arrival-\(suffix)")

        // Open half-height wishlist sheet and inspect active rows + arrival strip + visited toggle.
        wishlistBtn.tap()
        expect("footprints.wishlist.sheet", "Half-height wishlist sheet did not appear")
        expect("footprints.wishlist.row.wish-lisbon", "Lisbon active row missing")
        expect("footprints.wishlist.row.wish-zurich", "Zurich active row missing")
        expect("footprints.wishlist.row.wish-santorini", "Santorini active row missing")
        expect("footprints.wishlist.sheet.arrivalStrip", "Arrival strip inside sheet missing")
        expect("footprints.wishlist.visitedToggle", "Visited wishes collapsible header missing")
        expect("footprints.wishlist.togglePins", "Show wishlist pins toggle missing")
        attachShot("cb2-sheet-\(suffix)")

        // Push Add page (strictly 3 inputs: place + who suggested it + optional reason).
        expect("footprints.wishlist.add", "Add wishlist button missing").tap()
        expect("footprints.wishlist.add.page", "Add wishlist page did not push")
        let queryField = expect("footprints.wishlist.add.query", "Place search input missing")
        expect("footprints.wishlist.add.proposer", "Who suggested it picker missing")
        let reasonField = expect("footprints.wishlist.add.reason", "Optional reason input missing")

        queryField.tap()
        queryField.typeText("小樽")
        expect("footprints.wishlist.add.candidate.syn-otaru", "Synthetic Otaru candidate missing").tap()
        reasonField.tap()
        reasonField.typeText("想在冬天看一场大雪，吃热腾腾的汤咖喱。")
        attachShot("cb2-add-\(suffix)")

        expect("footprints.wishlist.add.save", "Jot down save button missing").tap()
        expect("footprints.wishlist.sheet", "Did not return to wishlist sheet after saving")
        XCTAssertTrue(
            app.staticTexts["北海道 · 小樽"].firstMatch.waitForExistence(timeout: timeout),
            "Newly added wish should appear in active list"
        )

        // Arrival archive loop: tap arrival strip inside sheet -> sage confirmation + Visited wishes expanded.
        expect("footprints.wishlist.sheet.arrivalStrip", "Arrival strip missing before archive").tap()
        expect("footprints.wishlist.sheet.confirmed", "Sage confirmation missing after archiving arrival")
        expect("footprints.wishlist.visited.wish-lisbon", "Archived Lisbon wish missing under Visited wishes")
        expect("footprints.wishlist.visited.chapter.wish-lisbon", "Linked chapter button missing on archived wish")
        attachShot("cb2-archived-\(suffix)")

        expect("footprints.wishlist.close", "Close wishlist sheet button missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["footprints.wishlist.sheet"].waitForNonExistence(timeout: timeout),
            "Wishlist sheet did not close"
        )
        expect("footprints.map.close", "Close map button missing").tap()
    }

    func testFootprintsWishlistDismissArrivalStaysLocalAndHiddenWhenFlagOff() {
        launch(
            language: "zh-Hans",
            more: [
                "-MomentsCoupleRituals", "YES",
                "-MomentsPhoneUITestFootprintsSamples",
                "-MomentsPhoneUITestWishlistSamples",
            ]
        )
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.footprints.bar", "Footprints bar missing").tap()
        expect("footprints.map.screen", "World map did not open")

        expect("footprints.wishlist.arrival", "Arrival banner should show before dismiss")
        expect("footprints.wishlist.arrival.dismiss", "Keep for now button missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["footprints.wishlist.arrival"].waitForNonExistence(timeout: timeout),
            "Arrival banner should stay hidden after tapping Keep for now"
        )
        let wishlistBtn = expect("footprints.map.wishlist", "Wishlist button missing after dismiss")
        XCTAssertTrue(wishlistBtn.label.contains("想去 3"), "Dismissed wish must stay active: \(wishlistBtn.label)")

        // Explicit flag off hides all wishlist UI cleanly (overrides any persisted shared-simulator default).
        app.terminate()
        launch(language: "zh-Hans", more: ["-MomentsCoupleRituals", "NO", "-MomentsPhoneUITestFootprintsSamples"])
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.footprints.bar", "Footprints bar missing with flag off").tap()
        expect("footprints.map.screen", "World map did not open with flag off")
        XCTAssertNil(find("footprints.map.wishlist", timeout: 1.0), "Wishlist button must stay hidden when CoupleRitualsFlag is off")
        XCTAssertNil(find("footprints.wishlist.arrival", timeout: 0.5), "Arrival banner must stay hidden when CoupleRitualsFlag is off")
        expect("footprints.map.fitAll", "Standard All button should appear when flag is off")
        expect("footprints.map.close", "Close button missing").tap()
    }

    /// Batch 5 R4: Chapters top `书架 | 回顾` switch, Dec–Jan collapsible hint strip,
    /// permanent Year Recap reading page, and three automatic collections (light & dark zh-Hans).
    func testChaptersShelfRecapSwitchDecJanHintAndSmartCollections() {
        let captureAppearance = ProcessInfo.processInfo.environment["R4_APPEARANCE"]
        let shouldCapture = ProcessInfo.processInfo.environment["R4_CAPTURE_SHOTS"] == "1"
        if let captureAppearance {
            XCUIDevice.shared.appearance = captureAppearance == "dark" ? .dark : .light
        }
        defer {
            if captureAppearance != nil { XCUIDevice.shared.appearance = .light }
        }
        func attachShot(_ name: String) {
            guard shouldCapture else { return }
            settle(0.8)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let suffix = captureAppearance == "dark" ? "dark" : "light"

        launch(
            language: "zh-Hans",
            more: [
                "-MomentsUITestRecapHintDate", "2000-12-15",
                "-MomentsPhoneUITestRecapSamples",
            ]
        )
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card")

        let modePicker = expect("chapters.modePicker", "Missing Shelf | Recap segmented control")
        XCTAssertTrue(modePicker.exists)

        let hint = expect("chapters.recapHint", "Expected Dec–Jan light hint strip at shelf top in December")
        XCTAssertTrue(hint.exists)
        attachShot("r4-shelf-hint-\(suffix)")

        // Open Recap via the Dec–Jan hint CTA.
        expect("chapters.recapHint.open", "Missing Open Recap button on hint bar").tap()
        expect("recap.page", "Year Recap page did not appear")
        let heading = expect("recap.heading", "Missing Year Recap heading")
        XCTAssertTrue(heading.label.contains("2000"), "Expected year 2000 in recap heading: \(heading.label)")
        expect("recap.stats", "Missing Year Recap stats strip")
        expect("recap.months", "Missing monthly representative prints strip")
        expect("recap.smartCollections", "Missing three automatic collections section")
        expect("recap.smart.bothOfUsInFrame", "Missing The Two of Us collection card")
        let bothFavCard = expect("recap.smart.bothFavorited", "Missing Both Favorited collection card")
        expect("recap.smart.fullOfStories", "Missing Full of Stories collection card")
        attachShot("r4-recap-\(suffix)")

        // Drill into "两人都收藏" smart collection and verify 2-column grid + photo opening.
        bothFavCard.tap()
        expect("recap.smart.page", "Smart collection detail page did not appear")
        expect("recap.smart.heading", "Smart collection heading missing")
        let firstPhoto = app.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "recap.smart.photo."))
            .firstMatch
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: timeout), "Expected photo cards in Both Favorited collection")
        attachShot("r4-smart-\(suffix)")

        firstPhoto.tap()
        expect("writing.back", "Tapping a smart collection photo did not open WritingPage").tap()
        expect("recap.smart.page", "Returning from WritingPage did not restore smart collection view")

        expect("recap.smart.back", "Missing Back to Recap button").tap()
        expect("recap.page", "Did not return to Recap overview")

        // Switch back to Shelf via the segmented control and collapse the Dec–Jan hint.
        let backPicker = expect("chapters.modePicker", "Missing Shelf | Recap switcher in Recap mode")
        XCTAssertGreaterThanOrEqual(backPicker.buttons.count, 2, "Expected 2 segments in Shelf | Recap switcher")
        backPicker.buttons.element(boundBy: 0).tap()

        expect("chapters.recapHint", "Hint should still show on Shelf before dismissal")
        expect("chapters.recapHint.dismiss", "Missing dismiss button on Dec–Jan hint bar").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapters.recapHint"].waitForNonExistence(timeout: timeout),
            "Hint bar should stay hidden after dismissal"
        )
    }

    func testChaptersShelfHidesRecapHintOutsideDecJanWhileRecapRemainsAccessible() {
        launch(
            language: "zh-Hans",
            more: [
                "-MomentsUITestRecapHintDate", "2000-06-15",
                "-MomentsPhoneUITestRecapSamples",
            ]
        )
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card")
        XCTAssertNil(find("chapters.recapHint", timeout: 1.0), "Shelf hint must stay hidden outside Dec–Jan")

        let recapPicker = expect("chapters.modePicker", "Missing Shelf | Recap switcher outside Dec–Jan")
        XCTAssertGreaterThanOrEqual(recapPicker.buttons.count, 2, "Expected 2 segments in Shelf | Recap switcher")
        recapPicker.buttons.element(boundBy: 1).tap()
        expect("recap.page", "Recap must remain permanently accessible outside Dec–Jan")
        expect("recap.heading", "Missing Year Recap heading")
    }

    func testChaptersShareThisChapterBeforeSharingOpensSettingsWithChapterChosen() {
        launch(language: "zh-Hans", more: ["-MomentsPhoneSharingDemo", "notSharedOwnChapters"])
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card").press(forDuration: 1.2)
        let shareItem = app.buttons["共享此篇章"].firstMatch
        XCTAssertTrue(shareItem.waitForExistence(timeout: timeout), "own chapter should offer Share this chapter before sharing starts")
        shareItem.tap()

        _ = expect("settings.sharing.page", "Share this chapter did not open Settings › Sharing")
        let row = expect("sharing.not-shared.chapter.journeyC", "the long-pressed chapter is missing from the checklist")
        XCTAssertEqual(row.value as? String, "selected", "the long-pressed chapter should arrive chosen")
        // Below the field for the partner's account, so a small screen scrolls to it.
        if find("sharing.invite", timeout: 1) == nil { app.swipeUp() }
        let invite = expect("sharing.invite", "Invite button is missing")
        XCTAssertTrue(invite.isEnabled, "Invite should be ready with the preselected chapter")
    }

    func testChaptersContextMenuOffersShareOnlyForOwnChaptersNotPartner() {
        launch(language: "zh-Hans", more: ["-MomentsPhoneSharingDemo", "ownerMixedChapters"])
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        _ = expect("chapters.card", "Chapters did not show any chapter card")
        let cards = app.descendants(matching: .any).matching(identifier: "chapters.card")
        XCTAssertGreaterThanOrEqual(cards.count, 3, "ownerMixedChapters should show 3 chapters")

        // Card 0 (journeyC): own + already shared -> offers "不再共享此篇章…", not "共享此篇章".
        cards.element(boundBy: 0).press(forDuration: 1.2)
        let unshareItem = app.buttons["不再共享此篇章…"].firstMatch
        XCTAssertTrue(unshareItem.waitForExistence(timeout: timeout), "shared own chapter should offer Stop sharing this chapter…")
        XCTAssertFalse(app.buttons["共享此篇章"].firstMatch.exists, "already-shared own chapter must not offer Share this chapter")
        unshareItem.tap()
        let confirmUnshare = app.buttons["不再共享"].firstMatch
        XCTAssertTrue(confirmUnshare.waitForExistence(timeout: timeout), "Stop sharing this chapter… must open confirmation dialog")
        let dismissRegion = app.otherElements["PopoverDismissRegion"].firstMatch
        if dismissRegion.exists {
            dismissRegion.tap()
        } else if app.buttons["取消"].firstMatch.exists {
            app.buttons["取消"].firstMatch.tap()
        }
        settle(0.4)

        // Card 1 (journeyB): own + unshared -> offers "共享此篇章", tapping shares it.
        cards.element(boundBy: 1).press(forDuration: 1.2)
        let shareItem = app.buttons["共享此篇章"].firstMatch
        XCTAssertTrue(shareItem.waitForExistence(timeout: timeout), "unshared own chapter should offer Share this chapter")
        XCTAssertFalse(app.buttons["不再共享此篇章…"].firstMatch.exists, "unshared own chapter must not offer Stop sharing this chapter…")
        shareItem.tap()
        settle(0.4)
        cards.element(boundBy: 1).press(forDuration: 1.2)
        let unshareAfterShare = app.buttons["不再共享此篇章…"].firstMatch
        XCTAssertTrue(unshareAfterShare.waitForExistence(timeout: timeout), "chapter should show Stop sharing after sharing it from context menu")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.18)).tap()
        XCTAssertTrue(unshareAfterShare.waitForNonExistence(timeout: timeout), "context menu did not dismiss before inspecting partner chapter")

        // Card 2 (journeyA): partner-only chapter -> neither share nor unshare appears.
        app.swipeUp()
        let partnerCard = cards.element(boundBy: 2)
        partnerCard.press(forDuration: 1.2)
        let partnerMenuOpened = app.buttons["重命名"].firstMatch.waitForExistence(timeout: timeout)
            || app.buttons["只给自己改名…"].firstMatch.waitForExistence(timeout: 1)
        XCTAssertTrue(partnerMenuOpened, "context menu did not open on partner chapter")
        XCTAssertFalse(app.buttons["共享此篇章"].firstMatch.exists, "partner chapter must never offer Share this chapter")
        XCTAssertFalse(app.buttons["不再共享此篇章…"].firstMatch.exists, "partner chapter must never offer Stop sharing this chapter…")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.18)).tap()

        // Partner role: never sees share/unshare items on any chapter.
        app.terminate()
        launch(language: "zh-Hans", more: ["-MomentsPhoneSharingDemo", "partnerClean"])
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "Chapters did not show any chapter card").press(forDuration: 1.2)
        let menuOpened = app.buttons["重命名"].firstMatch.waitForExistence(timeout: timeout)
            || app.buttons["只给自己改名…"].firstMatch.waitForExistence(timeout: 1)
        XCTAssertTrue(menuOpened, "context menu did not open in partner role")
        XCTAssertFalse(app.buttons["共享此篇章"].firstMatch.exists, "partner role must never see Share this chapter")
        XCTAssertFalse(app.buttons["不再共享此篇章…"].firstMatch.exists, "partner role must never see Stop sharing this chapter…")
    }

    /// PS-6: Partner on a received shared chapter sees "Rename for me…" (never real Rename / Use automatic cover),
    /// saves a private name with the owner grey line visible on the card, searches by both alias and real name,
    /// verifies the reading page menu, and restores the original name.
    func testPartnerPrivateChapterAliasRenameSearchGreyLineAndRestore() {
        let shouldCapture = ProcessInfo.processInfo.environment["PS6_CAPTURE_SHOTS"] == "1"
        func attachShot(_ name: String) {
            guard shouldCapture else { return }
            settle(0.6)
            let att = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            att.name = name
            att.lifetime = .keepAlways
            add(att)
        }
        launch(
            more: [
                "-MomentsPhoneUITestPartnerAlias",
                "-moments.people.partnerName", "Lin",
            ]
        )
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        let card: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        let initialCardLabel = card.label

        // Long-press shows "Rename for me…" and hides "Rename" & "Use automatic cover".
        card.press(forDuration: 1.2)
        let renameForMe: XCUIElement = app.buttons["Rename for me…"].firstMatch
        XCTAssertTrue(renameForMe.waitForExistence(timeout: timeout), "Partner card menu must offer Rename for me…")
        XCTAssertFalse(app.buttons["Rename"].firstMatch.exists, "Partner card menu must hide Rename")
        XCTAssertFalse(app.buttons["Use automatic cover"].firstMatch.exists, "Partner card menu must hide Use automatic cover")
        XCTAssertFalse(app.buttons["Share this chapter"].firstMatch.exists, "Partner card menu must never offer Share this chapter")
        attachShot("ps6-chapters-longpress-menu")
        renameForMe.tap()

        // Sheet opens prefilled with the current display name, grey real-name line, and no Restore button yet.
        expect("chapter.alias.sheet", "Rename for me sheet did not open")
        let field: XCUIElement = expect("chapter.alias.field", "Alias text field missing")
        let originalRealName = (field.value as? String) ?? ""
        XCTAssertFalse(originalRealName.isEmpty, "Alias field must be prefilled with current chapter title (card: \(initialCardLabel))")
        let greyLine = expect("chapter.alias.greyLine", "Grey owner-name line missing in alias sheet")
        XCTAssertTrue(greyLine.label.contains("Named by Lin:"), "Unexpected sheet grey line: \(greyLine.label)")
        XCTAssertNil(find("chapter.alias.restore", timeout: 0.5), "Restore original name must stay hidden before an alias exists")

        // Enter private alias and save.
        expect("chapter.alias.clear", "Clear button missing in alias field").tap()
        field.typeText("Autumn Walk")
        expect("chapter.alias.save", "Save button missing in alias sheet").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapter.alias.sheet"].waitForNonExistence(timeout: timeout),
            "Alias sheet did not dismiss after Save"
        )

        // Card displays private alias and grey line underneath (NQ1 A).
        XCTAssertTrue(
            app.staticTexts["Autumn Walk"].firstMatch.waitForExistence(timeout: timeout),
            "Private alias did not appear on the chapter card"
        )
        let aliasedCard = expect("chapters.card", "Aliased chapter card disappeared")
        XCTAssertTrue(aliasedCard.label.contains("Named by Lin:"), "Card must announce owner grey line: \(aliasedCard.label)")
        attachShot("ps6-chapters-aliased-card")

        // Search matches both private alias and original real name.
        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: timeout), "Search field missing")
        func clearSearchField() {
            let clearBtn = searchField.buttons["Clear text"].firstMatch
            if clearBtn.exists {
                clearBtn.tap()
            } else if let text = searchField.value as? String, !text.isEmpty, text != "Search" {
                searchField.tap()
                searchField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count))
            }
            settle(0.4)
        }
        searchField.tap()
        searchField.typeText("Autumn Walk")
        settle(0.6)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "chapters.card").count, 1, "Search must match private alias")

        clearSearchField()
        searchField.tap()
        searchField.typeText(originalRealName)
        settle(0.6)
        let realNameHit = app.descendants(matching: .any).matching(identifier: "chapters.card")
            .matching(NSPredicate(format: "label CONTAINS %@", "Autumn Walk")).firstMatch
        XCTAssertTrue(realNameHit.waitForExistence(timeout: timeout), "Search by the real name must find the aliased chapter")
        clearSearchField()
        let cancelSearch = app.buttons["Cancel"].firstMatch
        if cancelSearch.exists { cancelSearch.tap() }
        let dismissKeyboard = app.keyboards.buttons["Search"].firstMatch
        if dismissKeyboard.exists { dismissKeyboard.tap() }
        settle(0.4)

        // Open chapter reading page, verify alias on cover and ⋯ menu, then restore original name.
        let cardToOpen = app.descendants(matching: .any).matching(identifier: "chapters.card")
            .matching(NSPredicate(format: "label CONTAINS %@", "Autumn Walk")).firstMatch
        XCTAssertTrue(cardToOpen.waitForExistence(timeout: timeout), "Could not locate aliased card after clearing search")
        cardToOpen.tap()
        let coverTitle = expect("chapter.cover.title", "Chapter cover title missing")
        XCTAssertEqual(coverTitle.label, "Autumn Walk", "Chapter reading cover must display private alias")
        settle(0.6)

        let moreButton = expect("chapter.more", "More menu button missing on ChapterReadPage")
        moreButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let readRenameForMe = expect("chapter.more.renameForMe", "Partner reading ⋯ menu must offer Rename for me…")
        XCTAssertFalse(app.buttons["Rename"].firstMatch.exists, "Partner reading ⋯ menu must hide Rename")
        // Tap lower band of Row 0 so the iOS 27 Liquid Glass menu top-cap does not swallow XCTest's hit point.
        readRenameForMe.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88)).tap()

        expect("chapter.alias.sheet", "Rename for me sheet did not open from ChapterReadPage")
        expect("chapter.alias.restore", "Restore original name button missing when alias exists").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapter.alias.sheet"].waitForNonExistence(timeout: timeout),
            "Alias sheet did not dismiss after Restore"
        )
        settle(0.4)
        let restoredCoverTitle = app.staticTexts["chapter.cover.title.text"].firstMatch.exists
            ? app.staticTexts["chapter.cover.title.text"].firstMatch
            : expect("chapter.cover.title", "Cover title missing after restore")
        XCTAssertEqual(restoredCoverTitle.label, originalRealName)
    }
}
