import XCTest

/// Verifies Mac chapter slideshow entry, warm-paper playback, top-bar Lights Off
/// (`关灯`) toggle, controls, warm end page, replay, and 900x600 EN/DE layout (Batch 5 PR SL2).
final class MomentsChapterSlideshowUITests: XCTestCase {
    private let timeout: TimeInterval = 15

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testChapterSlideshowPlayLightsOffAndEndPageInChinese() {
        let app = launchChapter(language: "zh-Hans", locale: "zh_CN", extraArguments: ["-MomentsUITestSharedChapter", "journeyA"])

        let entryButton = element(app, "trips.slideshow")
        XCTAssertTrue(entryButton.waitForExistence(timeout: timeout), "Missing Play Slideshow toolbar button")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app.windows.firstMatch, "sl2-entry-zh-light")

        entryButton.click()

        let stage = element(app, "slideshow.stage")
        XCTAssertTrue(stage.waitForExistence(timeout: timeout), "Slideshow stage did not open")
        let slideshowWindow = slideshowWindow(in: app)
        XCTAssertTrue(element(slideshowWindow, "slideshow.header").waitForExistence(timeout: timeout), "Missing slideshow header")
        XCTAssertTrue(element(slideshowWindow, "slideshow.controls").waitForExistence(timeout: timeout), "Missing slideshow bottom controls")
        XCTAssertTrue(element(slideshowWindow, "slideshow.music").waitForExistence(timeout: timeout), "Missing music button")
        XCTAssertTrue(element(slideshowWindow, "slideshow.airplay").waitForExistence(timeout: timeout), "Missing AirPlay control")

        let lightsOut = element(slideshowWindow, "slideshow.lightsOut")
        XCTAssertTrue(lightsOut.waitForExistence(timeout: timeout), "Missing Lights Off toggle in top bar")
        XCTAssertEqual(lightsOut.value as? String, "off", "Mac slideshow must start on warm paper")

        // Pause immediately and step back to slide 1 (which carries a memory caption) for deterministic screenshots.
        let playPause = element(slideshowWindow, "slideshow.playPause")
        XCTAssertTrue(playPause.waitForExistence(timeout: timeout), "Missing play/pause button")
        playPause.click()
        let prev = element(slideshowWindow, "slideshow.previous")
        let counterFirst = element(slideshowWindow, "slideshow.counter")
        for _ in 0..<5 {
            if shownText(counterFirst).hasPrefix("1 /") { break }
            if prev.exists && prev.isEnabled { prev.click() }
            Thread.sleep(forTimeInterval: 0.15)
        }
        XCTAssertTrue(element(slideshowWindow, "slideshow.captions").waitForExistence(timeout: timeout), "Expected caption card on slide 1")
        Thread.sleep(forTimeInterval: 0.6)
        capture(slideshowWindow, "sl2-playing-zh-light")

        // Toggle Lights Off (`关灯`) and capture warm-night mode.
        lightsOut.click()
        XCTAssertEqual(lightsOut.value as? String, "on", "Lights Off toggle did not activate warm-night backdrop")
        Thread.sleep(forTimeInterval: 0.6)
        capture(slideshowWindow, "sl2-lights-off-zh-dark")

        // Return to warm paper and step forward to the warm end page.
        lightsOut.click()
        XCTAssertEqual(lightsOut.value as? String, "off")
        let next = element(slideshowWindow, "slideshow.next")
        let endPage = element(slideshowWindow, "slideshow.end")
        for _ in 0..<30 {
            if endPage.exists { break }
            if next.exists { next.click() }
            Thread.sleep(forTimeInterval: 0.15)
        }
        XCTAssertTrue(endPage.waitForExistence(timeout: timeout), "Did not reach slideshow end page")
        XCTAssertTrue(element(slideshowWindow, "slideshow.end.back").exists, "Missing Back to Chapter button")
        let replay = element(slideshowWindow, "slideshow.end.replay")
        XCTAssertTrue(replay.exists, "Missing Play Again button")
        Thread.sleep(forTimeInterval: 0.6)
        capture(slideshowWindow, "sl2-end-zh-light")

        // Replay returns to slide 1.
        replay.click()
        let counter = element(slideshowWindow, "slideshow.counter")
        XCTAssertTrue(counter.waitForExistence(timeout: timeout), "Replay did not return to playback stage")
        XCTAssertTrue(shownText(counter).hasPrefix("1 /"), "Expected replay to restart at slide 1, got: \(shownText(counter))")

        // Close returns cleanly to the chapter view.
        let close = element(slideshowWindow, "slideshow.close")
        XCTAssertTrue(close.waitForExistence(timeout: timeout), "Missing End Slideshow button")
        close.click()
        XCTAssertTrue(waitUntilGone(stage, timeout: 6), "Slideshow did not close")
        XCTAssertTrue(entryButton.waitForExistence(timeout: timeout), "Chapter view did not remain accessible after closing slideshow")
    }

    /// Prints are drawn off a pile: quick taps both ways end on one print, the
    /// right one, in the middle of the stage.
    func testQuickTapsBothWaysEndOnTheRightPrint() {
        for motion in ["-MomentsUITestForceMotion", "-MomentsUITestReduceMotion"] {
            let app = launchChapter(language: "en", locale: "en_US", extraArguments: ["-MomentsUITestSharedChapter", "journeyA", motion])
            defer { app.terminate() }
            let entryButton = element(app, "trips.slideshow")
            XCTAssertTrue(entryButton.waitForExistence(timeout: timeout), "Missing Play Slideshow button")
            entryButton.click()
            XCTAssertTrue(element(app, "slideshow.stage").waitForExistence(timeout: timeout), "Slideshow did not open")
            let window = slideshowWindow(in: app)
            element(window, "slideshow.playPause").click()
            let counters = window.descendants(matching: .any).matching(identifier: "slideshow.counter")
            for _ in 0..<5 where !shownText(counters.firstMatch).hasPrefix("1 /") { app.typeKey(.leftArrow, modifierFlags: []) }

            app.typeKey(.rightArrow, modifierFlags: [])
            app.typeKey(.rightArrow, modifierFlags: [])
            app.typeKey(.leftArrow, modifierFlags: [])
            Thread.sleep(forTimeInterval: 1.2)
            XCTAssertEqual(counters.count, 1, "A print stayed behind")
            XCTAssertTrue(shownText(counters.firstMatch).hasPrefix("2 /"), "Wrong print: \(shownText(counters.firstMatch))")
            XCTAssertTrue(window.frame.contains(counters.firstMatch.frame), "The print is off the stage")
        }
    }

    func testOwnMusicIsPickedRenamedAndRemoved() {
        let app = launchChapter(language: "en", locale: "en_US", extraArguments: ["-MomentsUITestSharedChapter", "journeyA", "-MomentsUITestSlideshowSongs"])
        let entry = element(app, "trips.slideshow")
        XCTAssertTrue(entry.waitForExistence(timeout: timeout))
        entry.click()
        let window = slideshowWindow(in: app)
        let music = element(window, "slideshow.music")
        XCTAssertTrue(music.waitForExistence(timeout: timeout))
        element(window, "slideshow.playPause").click()

        func choose(_ title: String, from button: XCUIElement) {
            button.click()
            let item: XCUIElement = app.menuItems.matching(NSPredicate(format: "title == %@", title)).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: timeout), "Missing menu item \(title)")
            capture(window, "own-music-menu-\(title)")
            item.click()
        }
        choose("Evening Breeze", from: music)
        choose("Manage My Music…", from: music)

        let titles = app.descendants(matching: .any).matching(identifier: "slideshow.songs.title")
        XCTAssertTrue(titles.firstMatch.waitForExistence(timeout: timeout), "The list of songs did not open")
        capture(window, "own-music-list")
        let menus = app.descendants(matching: .any).matching(identifier: "slideshow.songs.menu")
        choose("Rename", from: menus.firstMatch)
        let field = element(app, "slideshow.songs.field")
        XCTAssertTrue(field.waitForExistence(timeout: timeout), "Rename did not open the name field")
        field.typeKey("a", modifierFlags: .command)
        field.typeText("Our song")
        // Rename chosen again on the same song keeps what was typed.
        choose("Rename", from: menus.firstMatch)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(field.value as? String, "Our song", "Choosing Rename again lost the typed name")
        // Straight on to the next song: the first name is kept, the second field stays.
        choose("Rename", from: menus.element(boundBy: 1))
        XCTAssertTrue(app.buttons["Our song"].firstMatch.waitForExistence(timeout: timeout), "The first name was not kept")
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(field.exists, "The second rename ended by itself")
        field.typeText("x")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntilGone(field, timeout: timeout), "Esc did not end the rename")
        XCTAssertTrue(app.buttons["Afternoon by the Sea"].firstMatch.waitForExistence(timeout: timeout), "Esc did not drop the typed name")
        XCTAssertTrue(element(app, "slideshow.songs.done").exists, "Esc during a rename closed the list")
        choose("Rename", from: menus.firstMatch)
        XCTAssertTrue(field.waitForExistence(timeout: timeout))
        field.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Our song"].firstMatch.waitForExistence(timeout: timeout) || app.buttons["Our song"].firstMatch.exists)
        XCTAssertTrue(element(app, "slideshow.songs.done").exists, "Return closed the list")

        // The song being renamed can be removed too.
        choose("Rename", from: menus.firstMatch)
        XCTAssertTrue(field.waitForExistence(timeout: timeout))
        choose("Remove", from: menus.firstMatch)
        let remove = app.buttons.matching(NSPredicate(format: "label == %@ OR title == %@", "Remove", "Remove")).firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: timeout), "Removing did not ask first")
        capture(window, "own-music-remove")
        remove.click()
        XCTAssertTrue(waitUntilGone(titles.element(boundBy: 2), timeout: timeout), "The song was not removed")
        // Esc closes the list again once no name is being typed.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntilGone(element(app, "slideshow.songs.done"), timeout: timeout), "Esc did not close the list")
        XCTAssertTrue(window.exists, "Esc closed the slideshow with the list")
    }

    func testChapterSlideshowFitsSmallWindowInEnglishAndGerman() {
        for (language, locale) in [("en", "en_US"), ("de", "de_DE")] {
            let app = launchChapter(
                language: language,
                locale: locale,
                extraArguments: ["-MomentsUITestSmallWindow"]
            )
            let entryButton = element(app, "trips.slideshow")
            XCTAssertTrue(entryButton.waitForExistence(timeout: timeout), "Missing Play Slideshow button in \(language)")
            entryButton.click()

            let stage = element(app, "slideshow.stage")
            XCTAssertTrue(stage.waitForExistence(timeout: timeout), "Slideshow did not open in \(language)")
            let window = slideshowWindow(in: app)
            let windowFrame = window.frame

            let playPause = element(window, "slideshow.playPause")
            XCTAssertTrue(playPause.waitForExistence(timeout: timeout))
            playPause.click()

            let close = element(window, "slideshow.close")
            let header = element(window, "slideshow.header")
            let lightsOut = element(window, "slideshow.lightsOut")
            let controls = element(window, "slideshow.controls")
            XCTAssertTrue(close.exists && header.exists && lightsOut.exists && controls.exists, "Missing slideshow chrome in \(language)")

            XCTAssertTrue(windowFrame.contains(close.frame), "Close button spilled in \(language)")
            XCTAssertTrue(windowFrame.contains(lightsOut.frame), "Lights Off button spilled in \(language)")
            XCTAssertTrue(windowFrame.contains(controls.frame), "Controls spilled outside 900x600 window in \(language): \(controls.frame) vs \(windowFrame)")
            XCTAssertFalse(close.frame.intersects(header.frame), "Close overlaps header in \(language)")
            XCTAssertFalse(header.frame.intersects(lightsOut.frame), "Header overlaps Lights Off in \(language)")

            close.click()
            XCTAssertTrue(waitUntilGone(stage, timeout: 6))
            app.terminate()
        }
    }

    private func launchChapter(language: String, locale: String, extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ] + extraArguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        app.assertForeground()

        let trips = element(app, "sidebar.trips")
        XCTAssertTrue(trips.waitForExistence(timeout: timeout), "Missing sidebar.trips")
        trips.click()
        let card = element(app, "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: 25), "Missing journeyA chapter card")
        card.click()
        XCTAssertTrue(element(app, "trips.chapterCover").waitForExistence(timeout: timeout), "Chapter cover did not appear")
        return app
    }

    private func slideshowWindow(in app: XCUIApplication) -> XCUIElement {
        let byID = app.windows.matching(identifier: "slideshow.window").firstMatch
        return byID.exists ? byID : app.windows.firstMatch
    }

    private func element(_ root: XCUIElement, _ id: String) -> XCUIElement {
        root.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func shownText(_ element: XCUIElement) -> String {
        (element.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? element.label
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func capture(_ element: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
