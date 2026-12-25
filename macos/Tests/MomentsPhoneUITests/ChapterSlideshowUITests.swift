import XCTest

/// UI tests for Batch 5 SL3 (iPhone portrait chapter slideshow + cover glass entry, #27).
final class ChapterSlideshowUITests: PhoneUITestCase {
    func testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese() {
        let shotDir = ProcessInfo.processInfo.environment["SL3_SHOT_DIR"]
        let previousAppearance = XCUIDevice.shared.appearance
        defer { XCUIDevice.shared.appearance = previousAppearance }
        XCUIDevice.shared.appearance = .light

        launch(open: "chapter/journeyB", language: "zh-Hans")

        _ = expect("chapter.cover", "the chapter cover did not appear")
        let entryButton = expect("chapter.slideshow", "the top-right cover Slideshow glass button did not appear")
        XCTAssertTrue(
            entryButton.label.contains("放映"),
            "Slideshow cover button should use Chinese label '放映', got: \(entryButton.label)"
        )
        settle(0.6)
        saveShot(name: "sl3-cover-entry-zh-light.png", dir: shotDir)

        entryButton.tap()

        // Pause before looking at anything else: the controls hide after 3 seconds
        // without a touch, and each element looked up first takes about one of them.
        let playPause = expect("slideshow.playPause", "play/pause button did not appear")
        playPause.tap()
        settle(0.25)

        _ = expect("slideshow.root", "tapping Slideshow did not open the portrait slideshow")
        _ = expect("slideshow.header", "slideshow top header did not appear")
        let stage = expect("slideshow.stage", "slideshow photo stage did not appear")
        _ = expect("slideshow.controls", "slideshow bottom glass controls did not appear")
        let musicButton = expect("slideshow.music", "music menu button did not appear")
        _ = expect("slideshow.airplay", "AirPlay route picker button did not appear")
        _ = expect("slideshow.scope", "scope pill did not appear")

        // Advance to a slide that has a written memory caption so the playing screenshot shows the caption card.
        for _ in 0..<10 {
            if find("slideshow.captions", timeout: 0.35) != nil { break }
            stage.swipeLeft()
            settle(0.25)
        }
        _ = expect("slideshow.captions", "no memory caption card appeared on any slide in journeyB")
        settle(0.4)
        saveShot(name: "sl3-playing-zh-light.png", dir: shotDir)

        // Verify music menu opens and mute updates cleanly without any error UI.
        musicButton.tap()
        let muteItem = app.buttons["静音（仅看画面）"].firstMatch
        XCTAssertTrue(muteItem.waitForExistence(timeout: timeout), "Mute menu item did not appear in Chinese")
        muteItem.tap()
        settle(0.3)

        // Resume and tap stage to enter immersive mode.
        playPause.tap()
        settle(0.25)
        stage.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        let hint = expect("slideshow.immersiveHint", "tapping stage did not hide controls and show immersive hint")
        XCTAssertTrue(hint.label.contains("AirPlay"), "Immersive hint should mention AirPlay: \(hint.label)")
        settle(0.4)
        saveShot(name: "sl3-immersive-zh-light.png", dir: shotDir)

        // Tap the accessible immersive hint button itself to restore controls, pause, then swipe left to end page.
        hint.tap()
        expect("slideshow.playPause", "play/pause missing after restoring controls").tap()
        _ = expect("slideshow.controls", "tapping immersive hint did not bring controls back")
        settle(0.2)

        for _ in 0..<25 {
            if find("slideshow.end", timeout: 0.35) != nil { break }
            stage.swipeLeft()
            settle(0.25)
        }

        _ = expect("slideshow.end", "swiping past the final slide did not show the end page")
        _ = expect("slideshow.end.back", "Back to Chapter button missing on end page")
        let replayButton = expect("slideshow.end.replay", "Play Again button missing on end page")
        settle(0.5)
        saveShot(name: "sl3-end-zh-light.png", dir: shotDir)

        // Replay returns to slide 1, then pause and close back to the chapter cover.
        replayButton.tap()
        expect("slideshow.playPause", "play/pause did not appear after replay").tap()
        _ = expect("slideshow.stage", "tapping Play Again did not restart playback")
        expect("slideshow.close", "Close button did not appear").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "slideshow.root").firstMatch.waitForNonExistence(timeout: timeout),
            "tapping Close did not dismiss the slideshow"
        )
        _ = expect("chapter.cover", "chapter cover did not return after closing slideshow")
    }

    func testOwnMusicIsPickedRenamedAndRemoved() {
        launch(open: "chapter/journeyB", language: "en", more: ["-MomentsUITestSlideshowSongs"])
        expect("chapter.slideshow", "the Slideshow button did not appear").tap()
        expect("slideshow.playPause", "play/pause button did not appear").tap()
        let music = expect("slideshow.music", "music menu button did not appear")

        func choose(_ title: String, from button: XCUIElement) {
            button.tap()
            let item = app.buttons[title].firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: timeout), "Missing menu item \(title)")
            item.tap()
            settle(0.4)
        }
        choose("Evening Breeze", from: music)
        XCTAssertEqual(music.value as? String, "Evening Breeze")
        choose("Manage My Music…", from: music)

        let titles = app.buttons.matching(identifier: "slideshow.songs.title")
        XCTAssertTrue(titles.firstMatch.waitForExistence(timeout: timeout), "The list of songs did not open")
        XCTAssertEqual(titles.count, 3)
        let menus = app.buttons.matching(identifier: "slideshow.songs.menu")
        choose("Rename", from: menus.firstMatch)
        let field = expect("slideshow.songs.field", "Rename did not open the name field")
        field.typeText(" 2")
        // Rename chosen again on the same song keeps what was typed.
        choose("Rename", from: menus.firstMatch)
        settle(0.5)
        XCTAssertEqual(field.value as? String, "Evening Breeze 2", "Choosing Rename again lost the typed name")
        // Straight on to the next song: the first name is kept, the second field stays.
        choose("Rename", from: menus.element(boundBy: 1))
        XCTAssertTrue(app.buttons["Evening Breeze 2"].firstMatch.waitForExistence(timeout: timeout), "The first name was not kept")
        settle(0.5)
        expect("slideshow.songs.field", "the second rename ended by itself").typeText(" 3\n")
        XCTAssertTrue(titles.element(boundBy: 2).waitForExistence(timeout: timeout), "Return did not end the rename")

        // The song being renamed can be removed too.
        choose("Rename", from: menus.firstMatch)
        expect("slideshow.songs.field", "Rename did not open the name field")
        choose("Remove", from: menus.firstMatch)
        XCTAssertTrue(app.staticTexts["Only the copy in Moments is removed. Your own file stays."].waitForExistence(timeout: timeout), "Removing did not ask first")
        XCTAssertTrue(app.alerts.buttons["Cancel"].exists, "The question has no Cancel button")
        app.alerts.buttons["Remove"].tap()
        XCTAssertTrue(titles.element(boundBy: 2).waitForNonExistence(timeout: timeout), "The song was not removed")
        XCTAssertFalse(field.exists, "The name field stayed after its song was removed")
        expect("slideshow.songs.done", "no Done button").tap()
        XCTAssertTrue(music.waitForExistence(timeout: timeout))
    }

    /// Prints are drawn off a pile: quick swipes both ways end on the right one.
    func testQuickSwipesBothWaysEndOnTheRightPrint() {
        for reduceMotion in [false, true] {
            launch(open: "chapter/journeyB", more: reduceMotion ? ["-MomentsUITestReduceMotion"] : [])
            expect("chapter.slideshow", "the Slideshow button did not appear").tap()
            expect("slideshow.playPause", "play/pause button did not appear").tap()
            let stage = expect("slideshow.stage", "the photo stage did not appear")
            stage.swipeLeft(velocity: .fast)
            stage.swipeLeft(velocity: .fast)
            stage.swipeRight(velocity: .fast)
            settle(1.2)
            let counters = app.descendants(matching: .any).matching(identifier: "slideshow.counter")
            XCTAssertEqual(counters.count, 1, "A print stayed behind")
            let text = counters.firstMatch.label
            XCTAssertTrue(text.hasPrefix("2 /"), "Wrong print: \(text)")
            XCTAssertTrue(app.windows.firstMatch.frame.contains(counters.firstMatch.frame), "The print is off the stage")
            app.terminate()
        }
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
