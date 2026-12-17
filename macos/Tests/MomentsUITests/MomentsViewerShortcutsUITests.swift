import XCTest

/// Verifies the Mac photo viewer keyboard shortcuts and menu bar commands aligned
/// with Apple Photos (parity checklist item #6, viewer half):
/// - ⌘↑ closes the viewer back to the grid
/// - Z toggles between the current zoom level and 100% actual size
/// - Period (.) toggles favorite on the open photo
/// - ⌘I shows or hides the right-hand info column
/// - Text fields keep ., Z, and ⌘↑ while focused
/// - Image and View menus show localized titles and shortcuts (zh-Hans, en, de)
final class MomentsViewerShortcutsUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testCommandUpArrowClosesViewerToGrid() {
        let app = launch()
        _ = openFirstPhoto(app)
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(viewer.exists)

        app.typeKey(.upArrow, modifierFlags: .command)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: timeout), "⌘↑ did not close the viewer")

        let gridPhoto = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo.")).element(boundBy: 0)
        XCTAssertTrue(gridPhoto.waitForExistence(timeout: timeout), "Grid did not return after ⌘↑")
        capture(app, "viewer-shortcuts-01-after-cmd-up")
    }

    func testZKeyTogglesBetweenCurrentZoomAndActualSize() {
        let app = launch()
        let image = openFirstPhoto(app)
        XCTAssertEqual(image.value as? String, "100%")

        // From fit (100% of frame) -> jumps to actual size (or 200% fallback for small demo images).
        app.typeKey("z", modifierFlags: [])
        XCTAssertTrue(wait(for: image, valueNot: "100%"), "Z did not zoom in from fit: \(image.value ?? "-")")
        let actualValue = image.value as? String
        capture(app, "viewer-shortcuts-02-after-z-zoom")

        // Second Z returns to fit (100%).
        app.typeKey("z", modifierFlags: [])
        XCTAssertTrue(wait(for: image, value: "100%"), "Second Z did not toggle back to fit: \(image.value ?? "-")")

        // Custom zoom (⌘= -> 150%) -> Z jumps to actual size -> Z returns to 150%.
        app.typeKey("=", modifierFlags: .command)
        XCTAssertTrue(wait(for: image, value: "150%"), "⌘= did not zoom to 150%: \(image.value ?? "-")")
        app.typeKey("z", modifierFlags: [])
        XCTAssertTrue(wait(for: image, value: actualValue ?? ""), "Z from 150% did not jump to actual size (\(actualValue ?? "-")): \(image.value ?? "-")")
        app.typeKey("z", modifierFlags: [])
        XCTAssertTrue(wait(for: image, value: "150%"), "Second Z did not return to remembered 150% zoom: \(image.value ?? "-")")
    }

    func testPeriodKeyTogglesFavorite() {
        let app = launch()
        _ = openFirstPhoto(app)
        let favorite = element(in: app, identifier: "viewer.favorite")
        XCTAssertTrue(favorite.waitForExistence(timeout: timeout), "Viewer header has no favorite button")
        XCTAssertEqual(favorite.value as? String, "0")

        app.typeKey(".", modifierFlags: [])
        XCTAssertTrue(wait(for: favorite, value: "1"), "Period (.) did not mark the photo as favorite")
        XCTAssertEqual(favorite.label, "取消收藏")
        capture(app, "viewer-shortcuts-03-favorited")

        app.typeKey(".", modifierFlags: [])
        XCTAssertTrue(wait(for: favorite, value: "0"), "Second period (.) did not remove favorite")
        XCTAssertEqual(favorite.label, "收藏")
    }

    func testCommandITogglesInfoColumn() {
        let app = launch()
        _ = openFirstPhoto(app)
        let infoButton = element(in: app, identifier: "viewer.info")
        let dateButton = app.buttons["viewer.date"]
        let placeField = app.textFields["viewer.place"]
        XCTAssertTrue(infoButton.waitForExistence(timeout: timeout), "Viewer header has no info toggle button")
        XCTAssertTrue(dateButton.waitForExistence(timeout: timeout), "Info column did not start visible")
        XCTAssertTrue(placeField.exists)
        XCTAssertEqual(infoButton.value as? String, "1")

        app.typeKey("i", modifierFlags: .command)
        XCTAssertTrue(dateButton.waitForNonExistence(timeout: timeout), "⌘I did not hide the info column")
        XCTAssertFalse(placeField.exists)
        XCTAssertTrue(wait(for: infoButton, value: "0"))
        capture(app, "viewer-shortcuts-04-info-hidden")

        app.typeKey("i", modifierFlags: .command)
        XCTAssertTrue(dateButton.waitForExistence(timeout: timeout), "Second ⌘I did not restore the info column")
        XCTAssertTrue(placeField.waitForExistence(timeout: timeout))
        XCTAssertTrue(wait(for: infoButton, value: "1"))
        capture(app, "viewer-shortcuts-05-info-restored")
    }

    func testTypingInTextFieldDoesNotInterceptViewerShortcuts() {
        let app = launch()
        let image = openFirstPhoto(app)
        let viewer = element(in: app, identifier: "viewer")
        let favorite = element(in: app, identifier: "viewer.favorite")
        let infoButton = element(in: app, identifier: "viewer.info")
        let place = app.textFields["viewer.place"]
        let date = app.buttons["viewer.date"]
        XCTAssertTrue(place.waitForExistence(timeout: timeout), "Place text field is missing")
        XCTAssertTrue(date.waitForExistence(timeout: timeout), "Date button is missing")
        XCTAssertEqual(infoButton.value as? String, "1")

        // SwiftUI reports the field with its scroll view's frame, which has no
        // hit point; click the place line by its position under the date.
        date.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1)).withOffset(CGVector(dx: 30, dy: 47)).click()
        settle(0.3)
        app.typeText("z.")
        app.typeKey("=", modifierFlags: .command)
        app.typeKey(.upArrow, modifierFlags: .command)
        app.typeKey("i", modifierFlags: .command)
        settle(0.4)

        XCTAssertTrue(viewer.exists, "⌘↑ closed the viewer while typing in a text field")
        XCTAssertEqual(image.value as? String, "100%", "Z or ⌘= zoomed the photo while typing in a text field")
        XCTAssertEqual(favorite.value as? String, "0", "Period toggled favorite while typing in a text field")
        XCTAssertEqual(infoButton.value as? String, "1", "⌘I hid the info column while typing in a text field")
        XCTAssertTrue(date.exists && place.exists, "Info column controls vanished when pressing ⌘I in a text field")
        let typed = (place.value as? String) ?? ""
        XCTAssertTrue(typed.contains("z."), "Text field did not receive 'z.': got '\(typed)'")

        // Leaving the field with Esc restores viewer shortcuts, including ⌘I.
        app.typeKey(.escape, modifierFlags: [])
        settle(0.3)
        app.typeKey("i", modifierFlags: .command)
        XCTAssertTrue(date.waitForNonExistence(timeout: timeout), "⌘I did not work after leaving the text field")
    }

    func testModalSheetBlocksViewerShortcutsAndDisablesMenus() {
        let app = launch(extra: ["-MomentsUITestUnlocated"])
        let unlocated = element(in: app, identifier: "library.photo.demo-unlocated-1")
        XCTAssertTrue(unlocated.waitForExistence(timeout: timeout), "Unlocated demo photo is missing")
        app.assertForeground()
        unlocated.doubleClick()

        let image = element(in: app, identifier: "viewer.image")
        let viewer = element(in: app, identifier: "viewer")
        let favorite = element(in: app, identifier: "viewer.favorite")
        let infoButton = element(in: app, identifier: "viewer.info")
        let filmstrip = element(in: app, identifier: "viewer.filmstrip")
        XCTAssertTrue(image.waitForExistence(timeout: timeout), "Unlocated photo did not open in viewer")
        settle(0.8)

        // Open ManualLocationSheet from the viewer's info panel.
        let setLocation = element(in: app, identifier: "viewer.location.set")
        XCTAssertTrue(setLocation.waitForExistence(timeout: timeout), "Missing Set on Map… button in viewer")
        setLocation.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let locationSearch = element(in: app, identifier: "location.search")
        XCTAssertTrue(locationSearch.waitForExistence(timeout: timeout), "ManualLocationSheet did not open")
        settle(0.3)

        // Viewer menu items must be disabled while ManualLocationSheet is open.
        let imageMenu = app.menuBars.menuBarItems["图像"]
        XCTAssertTrue(imageMenu.waitForExistence(timeout: timeout))
        imageMenu.click()
        XCTAssertFalse(imageMenu.menuItems["关闭检视器"].isEnabled, "关闭检视器 stayed enabled during ManualLocationSheet")
        XCTAssertFalse(imageMenu.menuItems["收藏"].isEnabled, "收藏 stayed enabled during ManualLocationSheet")
        app.typeKey(.escape, modifierFlags: [])
        settle(0.2)

        let viewMenu = app.menuBars.menuBarItems["显示"]
        XCTAssertTrue(viewMenu.waitForExistence(timeout: timeout))
        viewMenu.click()
        XCTAssertFalse(viewMenu.menuItems["缩放"].isEnabled, "缩放 stayed enabled during ManualLocationSheet")
        XCTAssertFalse(viewMenu.menuItems["隐藏信息"].isEnabled, "隐藏信息 stayed enabled during ManualLocationSheet")
        XCTAssertFalse(viewMenu.menuItems["显示缩略图"].isEnabled, "显示缩略图 stayed enabled during ManualLocationSheet")
        app.typeKey(.escape, modifierFlags: [])
        settle(0.2)

        // Pressing viewer shortcuts while the sheet is open must not affect the viewer.
        app.typeKey("=", modifierFlags: .command)
        app.typeKey("i", modifierFlags: .command)
        app.typeKey("s", modifierFlags: .option)
        app.typeKey(.upArrow, modifierFlags: .command)
        settle(0.3)
        XCTAssertTrue(viewer.exists, "⌘↑ closed viewer while ManualLocationSheet was open")
        XCTAssertEqual(image.value as? String, "100%", "⌘= zoomed photo while ManualLocationSheet was open")
        XCTAssertEqual(infoButton.value as? String, "1", "⌘I toggled info while ManualLocationSheet was open")
        XCTAssertFalse(filmstrip.exists, "⌥S opened filmstrip while ManualLocationSheet was open")
        XCTAssertEqual(favorite.value as? String, "0", "Favorite changed while ManualLocationSheet was open")

        // Dismiss the sheet with Esc; viewer stays open and shortcuts resume.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(locationSearch.waitForNonExistence(timeout: timeout), "Esc did not dismiss ManualLocationSheet")
        settle(0.3)
        XCTAssertTrue(viewer.exists, "Dismissing ManualLocationSheet also closed the viewer")
        app.typeKey(".", modifierFlags: [])
        XCTAssertTrue(wait(for: favorite, value: "1"), "Viewer shortcuts did not resume after dismissing ManualLocationSheet")
        app.terminate()
    }

    func testMKeyOpensInfoColumnAndFocusesMemoryEditor() {
        let app = launch()
        let image = openFirstPhoto(app)
        let viewer = element(in: app, identifier: "viewer")
        let infoButton = element(in: app, identifier: "viewer.info")
        let favorite = element(in: app, identifier: "viewer.favorite")
        XCTAssertTrue(infoButton.waitForExistence(timeout: timeout))
        XCTAssertEqual(infoButton.value as? String, "1")

        // Hide the info column with ⌘I, then press M to reopen it and jump straight into the memory box.
        app.typeKey("i", modifierFlags: .command)
        XCTAssertTrue(wait(for: infoButton, value: "0"), "⌘I did not hide info column before M test")
        app.typeKey("m", modifierFlags: [])
        XCTAssertTrue(wait(for: infoButton, value: "1"), "M key did not reopen the info column")
        settle(0.5)

        // While the memory editor is focused, typing 'z.' writes text instead of zooming or favoriting.
        app.typeText("z.")
        settle(0.3)
        XCTAssertTrue(viewer.exists, "Viewer closed unexpectedly while typing after M")
        XCTAssertEqual(image.value as? String, "100%", "Memory editor was not focused after M (Z zoomed the photo)")
        XCTAssertEqual(favorite.value as? String, "0", "Memory editor was not focused after M (. toggled favorite)")
    }

    func testCommentComposerEscRestoresViewerArrowPagingFocus() {
        let app = launch()
        let firstPhoto = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.photo.")).element(boundBy: 0)
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: timeout), "The Library shows no photos")
        let photoID = String(firstPhoto.identifier.dropFirst("library.photo.".count))
        let memoryField = element(in: app, identifier: "library.memory.\(photoID)")
        XCTAssertTrue(memoryField.waitForExistence(timeout: timeout), "Missing memory field for \(photoID)")
        app.assertForeground()
        memoryField.click()
        memoryField.typeText("Synthetic memory for comment focus check")
        memoryField.typeKey(.return, modifierFlags: [])
        settle(1.5)

        firstPhoto.doubleClick()
        let image = element(in: app, identifier: "viewer.image")
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(image.waitForExistence(timeout: timeout), "Photo did not open in viewer")
        settle(1.0)

        let counter = element(in: app, identifier: "viewer.counter")
        XCTAssertTrue(counter.waitForExistence(timeout: timeout))
        let initialCounter = counter.value as? String ?? ""

        let writeBackPredicate = NSPredicate(
            format: "identifier BEGINSWITH %@ OR label == %@ OR title == %@",
            "library.comment.new.", "留言", "留言"
        )
        let writeBack = app.descendants(matching: .any).matching(writeBackPredicate).firstMatch
        XCTAssertTrue(
            writeBack.waitForExistence(timeout: timeout),
            "Missing Write back button on photo memory (comments: \(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.comments.")).count))"
        )
        // Scroll the info column if the button sits below the visible fold.
        if writeBack.frame.maxY > viewer.frame.maxY - 12 {
            let date = app.buttons["viewer.date"]
            if date.exists {
                date.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).scroll(byDeltaX: 0, deltaY: -300)
                settle(0.3)
            }
        }
        writeBack.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()

        let composerHint = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@", "回车发出 · Esc 取消", "回车发出 · Esc 取消")).firstMatch
        XCTAssertTrue(composerHint.waitForExistence(timeout: timeout), "CommentComposer did not open")
        settle(0.3)

        // ⌘I must not hide the info panel while typing in CommentComposer.
        let infoButton = element(in: app, identifier: "viewer.info")
        app.typeKey("i", modifierFlags: .command)
        settle(0.3)
        XCTAssertEqual(infoButton.value as? String, "1", "⌘I hid info panel while CommentComposer was focused")

        // Esc cancels CommentComposer and immediately restores viewer focus so → pages.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(composerHint.waitForNonExistence(timeout: timeout), "Esc did not cancel CommentComposer")
        settle(0.3)
        XCTAssertTrue(viewer.exists, "Esc closed viewer instead of only cancelling CommentComposer")

        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(wait(for: counter, valueNot: initialCounter), "Arrow-key paging did not resume immediately after cancelling CommentComposer with Esc")
        app.terminate()
    }

    func testMenusDisplayLocalizedTitlesAndShortcuts() {
        // 1. Simplified Chinese: verify titles, state transitions, and live menu actions.
        let zhApp = launch(language: "zh-Hans", locale: "zh_CN")
        let image = openFirstPhoto(zhApp)
        let viewer = element(in: zhApp, identifier: "viewer")
        let favorite = element(in: zhApp, identifier: "viewer.favorite")
        let dateButton = zhApp.buttons["viewer.date"]

        let imageMenu = zhApp.menuBars.menuBarItems["图像"]
        XCTAssertTrue(imageMenu.waitForExistence(timeout: timeout), "Missing 图像 menu")
        imageMenu.click()
        let closeItem = imageMenu.menuItems["关闭检视器"]
        let favoriteItem = imageMenu.menuItems["收藏"]
        XCTAssertTrue(closeItem.waitForExistence(timeout: timeout), "Missing 关闭检视器 menu item")
        XCTAssertTrue(closeItem.isEnabled)
        XCTAssertTrue(favoriteItem.exists && favoriteItem.isEnabled, "Missing enabled 收藏 menu item")
        capture(zhApp, "viewer-shortcuts-06-menu-image-zh")
        favoriteItem.click()
        XCTAssertTrue(wait(for: favorite, value: "1"), "Clicking 图像 › 收藏 did not favorite the photo")

        // Menu title flips to 取消收藏 once favorited.
        imageMenu.click()
        XCTAssertTrue(imageMenu.menuItems["取消收藏"].waitForExistence(timeout: timeout), "Menu did not update to 取消收藏")
        zhApp.typeKey(.escape, modifierFlags: [])
        settle(0.2)

        let viewMenu = zhApp.menuBars.menuBarItems["显示"]
        XCTAssertTrue(viewMenu.waitForExistence(timeout: timeout), "Missing 显示 menu")
        viewMenu.click()
        let zoomItem = viewMenu.menuItems["缩放"]
        let hideInfoItem = viewMenu.menuItems["隐藏信息"]
        XCTAssertTrue(zoomItem.waitForExistence(timeout: timeout) && zoomItem.isEnabled, "Missing enabled 缩放 menu item")
        XCTAssertTrue(hideInfoItem.exists && hideInfoItem.isEnabled, "Missing enabled 隐藏信息 menu item")
        capture(zhApp, "viewer-shortcuts-07-menu-view-zh")
        hideInfoItem.click()
        XCTAssertTrue(dateButton.waitForNonExistence(timeout: timeout), "Clicking 显示 › 隐藏信息 did not hide info")

        // Menu title flips to 显示信息, and clicking 缩放 toggles zoom.
        viewMenu.click()
        XCTAssertTrue(viewMenu.menuItems["显示信息"].waitForExistence(timeout: timeout), "Menu did not update to 显示信息")
        viewMenu.menuItems["缩放"].click()
        XCTAssertTrue(wait(for: image, valueNot: "100%"), "Clicking 显示 › 缩放 did not zoom the photo")

        // Clicking 图像 › 关闭检视器 closes the viewer.
        imageMenu.click()
        imageMenu.menuItems["关闭检视器"].click()
        XCTAssertTrue(viewer.waitForNonExistence(timeout: timeout), "Clicking 图像 › 关闭检视器 did not close viewer")
        zhApp.terminate()

        // 2. English menu titles
        let enApp = launch(language: "en", locale: "en_US")
        _ = openFirstPhoto(enApp)
        let enImage = enApp.menuBars.menuBarItems["Image"]
        XCTAssertTrue(enImage.waitForExistence(timeout: timeout), "Missing Image menu in English")
        enImage.click()
        XCTAssertTrue(enImage.menuItems["Close Viewer"].waitForExistence(timeout: timeout))
        XCTAssertTrue(enImage.menuItems["Favorite"].exists)
        enApp.typeKey(.escape, modifierFlags: [])
        let enView = enApp.menuBars.menuBarItems["View"]
        XCTAssertTrue(enView.waitForExistence(timeout: timeout), "Missing View menu in English")
        enView.click()
        XCTAssertTrue(enView.menuItems["Zoom"].waitForExistence(timeout: timeout))
        XCTAssertTrue(enView.menuItems["Hide Info"].exists)
        enApp.typeKey(.escape, modifierFlags: [])
        enApp.terminate()

        // 3. German menu titles
        let deApp = launch(language: "de", locale: "de_DE")
        _ = openFirstPhoto(deApp)
        let deImage = deApp.menuBars.menuBarItems["Bild"]
        XCTAssertTrue(deImage.waitForExistence(timeout: timeout), "Missing Bild menu in German")
        deImage.click()
        XCTAssertTrue(deImage.menuItems["Viewer schließen"].waitForExistence(timeout: timeout))
        XCTAssertTrue(deImage.menuItems["Favorit"].exists)
        deApp.typeKey(.escape, modifierFlags: [])
        let deView = deApp.menuBars.menuBarItems["Darstellung"]
        XCTAssertTrue(deView.waitForExistence(timeout: timeout), "Missing Darstellung menu in German")
        deView.click()
        XCTAssertTrue(deView.menuItems["Zoomen"].waitForExistence(timeout: timeout))
        XCTAssertTrue(deView.menuItems["Informationen ausblenden"].exists)
        deApp.typeKey(.escape, modifierFlags: [])
        deApp.terminate()
    }

    /// Regression for PR #629: main-window ⌘1/⌘2/⌘3, ⌘F, and ⌘+/⌘− must work
    /// when the main window is key, and stay disabled when Settings is key so
    /// Settings ⌘1–⌘4 switches Settings tabs without switching the main window.
    func testMainWindowShortcutsYieldToSettingsAndWorkInMainWindow() {
        let app = launch(language: "en", locale: "en_US")
        let photoCount = element(in: app, identifier: "library.photoCount")
        let tripsNew = element(in: app, identifier: "trips.new")
        XCTAssertTrue(photoCount.waitForExistence(timeout: timeout), "Library did not load")

        // 1. Main window: ⌘F focuses search, ⌘2 switches to Chapters, ⌘1 returns to Moments.
        app.typeKey("f", modifierFlags: .command)
        settle(0.3)
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: timeout), "Search field missing")
        app.typeKey(.escape, modifierFlags: [])
        settle(0.2)

        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(tripsNew.waitForExistence(timeout: timeout), "⌘2 did not switch main window to Chapters")

        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(photoCount.waitForExistence(timeout: timeout), "⌘1 did not return main window to Moments")

        // Leave the main window on Chapters so pressing ⌘1 in Settings proves the
        // background main window is untouched.
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(tripsNew.waitForExistence(timeout: timeout), "⌘2 did not switch main window to Chapters before opening Settings")

        // 2. Open Settings in the foreground.
        let gear = element(in: app, identifier: "sidebar.settings")
        XCTAssertTrue(gear.waitForExistence(timeout: timeout))
        gear.click()
        let settingsPage = element(in: app, identifier: "settings.page")
        XCTAssertTrue(settingsPage.waitForExistence(timeout: timeout), "Settings window did not open")
        XCTAssertTrue(element(in: app, identifier: "settings.language.picker").waitForExistence(timeout: timeout), "Settings did not open on General tab")

        // 3. While Settings is key, View › Moments/Chapters and Edit › Find… are disabled.
        let viewMenu = app.menuBars.menuBarItems["View"]
        XCTAssertTrue(viewMenu.waitForExistence(timeout: timeout))
        viewMenu.click()
        XCTAssertFalse(viewMenu.menuItems["Moments"].isEnabled, "View › Moments (⌘1) must be disabled while Settings is key")
        XCTAssertFalse(viewMenu.menuItems["Chapters"].isEnabled, "View › Chapters (⌘2) must be disabled while Settings is key")
        XCTAssertFalse(viewMenu.menuItems["Zoom In"].isEnabled, "View › Zoom In must be disabled while Settings is key")
        XCTAssertFalse(viewMenu.menuItems["Zoom Out"].isEnabled, "View › Zoom Out must be disabled while Settings is key")
        app.typeKey(.escape, modifierFlags: [])
        settle(0.2)

        let editMenu = app.menuBars.menuBarItems["Edit"]
        XCTAssertTrue(editMenu.waitForExistence(timeout: timeout))
        editMenu.click()
        XCTAssertFalse(editMenu.menuItems["Find…"].isEnabled, "Edit › Find… (⌘F) must be disabled while Settings is key")
        app.typeKey(.escape, modifierFlags: [])
        settle(0.2)

        // 4. Pressing ⌘3 and ⌘1 in Settings switches Settings tabs, not the main window.
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(element(in: app, identifier: "settings.ai-enabled").waitForExistence(timeout: timeout), "⌘3 in Settings did not switch to AI & Films tab")

        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(element(in: app, identifier: "settings.language.picker").waitForExistence(timeout: timeout), "⌘1 in Settings did not switch back to General tab")

        // 5. Close Settings and verify the main window stayed on Chapters.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settingsPage.waitForNonExistence(timeout: timeout), "⌘W did not close Settings")
        XCTAssertTrue(tripsNew.waitForExistence(timeout: timeout), "Pressing ⌘1 in Settings hijacked the background main window away from Chapters")

        app.terminate()
    }

    // MARK: Helpers

    private func launch(language: String = "zh-Hans", locale: String = "zh_CN", extra: [String] = []) -> XCUIApplication {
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
        settle(1.0)
        return image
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
