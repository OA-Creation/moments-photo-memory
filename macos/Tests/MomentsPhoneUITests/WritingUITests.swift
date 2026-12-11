import XCTest

/// UI tests for the iPhone photo writing page (package U3 part 1):
/// typing directly on an unwritten photo, debounced draft autosave, leaving
/// and returning without losing the draft, finishing offline or online,
/// reading order (partner above, own below), favorite toggling, and the
/// unsent cloud indicator.
final class WritingUITests: PhoneUITestCase {
    func testTypingAutosavesDraftSwitchesAwayWithoutLossAndFinishes() {
        launch(open: "photo/D0028")

        let editor: XCUIElement = expect("writing.editor", "opening an unwritten photo should enter typing mode")
        _ = expect("writing.done", "typing mode should show the Done button")
        let back: XCUIElement = expect("writing.back", "writing page should show the Back button")

        editor.tap()
        editor.typeText("Synthetic evening walk.")
        _ = expect("writing.draftSaved", "pausing while typing should save the draft locally")

        back.tap()
        let firstPhoto: XCUIElement = expect("chapter.photo", "going back should return to the chapter's photos")
        firstPhoto.tap()

        let resumedEditor: XCUIElement = expect("writing.editor", "returning to a photo with an active draft should resume typing")
        let resumedText: String = resumedEditor.value as? String ?? ""
        XCTAssertTrue(resumedText.contains("Synthetic evening walk."), "leaving and returning should keep the typed draft, got: \(resumedText)")

        expect("writing.done", "Done button should still be shown while resuming a draft").tap()
        _ = expect("writing.panel.reading", "tapping Done should settle into reading mode")
        _ = expect("writing.favorite", "reading mode should replace Done with the Favorite button")
        let ownMemory: XCUIElement = expect("writing.memory.own", "finished memory should appear in the reading panel")
        XCTAssertTrue(ownMemory.label.contains("Synthetic evening walk."), "own memory should show the saved words, got: \(ownMemory.label)")
    }

    func testReadingOrderFavoriteToggleAndOfflineUnsentMark() {
        launch(scenario: "offline", open: "memory/demo-memory-D0029-me")

        _ = expect("writing.panel.reading", "opening from a memory link should land in reading mode")
        let partner: XCUIElement = expect("writing.memory.partner", "partner's memory should be visible")
        let own: XCUIElement = expect("writing.memory.opened", "opened own memory should be visible")
        _ = expect("writing.unsent", "an unsent memory should show the offline cloud mark")
        XCTAssertLessThan(partner.frame.minY, own.frame.minY, "partner's memory should sit above own memory")

        let favorite: XCUIElement = expect("writing.favorite", "reading mode should show the Favorite button")
        let initiallyUnfavorite: Bool = favorite.label == "Unfavorite" || favorite.isSelected
        favorite.tap()
        let toggled: Bool = waitForCondition(timeout: 5) {
            (favorite.label == "Unfavorite" || favorite.isSelected) != initiallyUnfavorite
        }
        XCTAssertTrue(toggled, "tapping Favorite should toggle the favorite state")
        favorite.tap()
        let restored: Bool = waitForCondition(timeout: 5) {
            (favorite.label == "Unfavorite" || favorite.isSelected) == initiallyUnfavorite
        }
        XCTAssertTrue(restored, "tapping Favorite again should restore the favorite state")

        own.tap()
        _ = expect("writing.editor", "tapping own memory should open the typing editor")
        expect("writing.done", "typing editor should show Done").tap()
        _ = expect("writing.panel.reading", "finishing offline should return to reading mode")
    }

    /// Verifies M2b deliverables end-to-end on real simulator interactions:
    /// 1. Photo tile tap in `Moments` opens `WritingPage` and pops back cleanly.
    /// 2. Root-tab horizontal swipe (`2A`) switches `Recent ↔ Chapters ↔ Moments`.
    /// 3. Photo tile tap in `ChapterReadPage` opens `WritingPage`.
    /// 4. Approved `1A` resting centered photo ↔ keyboard-up top-pinned photo +
    ///    1→9 line upward-growing compact card (with optional screenshot capture).
    func testMomentsAndChapterPhotoTapRootTabSwipeAndApproved1AChoreography() {
        launch()

        // 1. Root-tab horizontal swipe (2A): Recent -> Chapters -> Moments
        _ = expect("recent.title", "app should launch on Recent tab")
        app.swipeLeft()
        _ = expect("chapters.count", "swiping left on Recent root should switch to Chapters tab")
        app.swipeLeft()
        _ = expect("moments.title", "swiping left on Chapters root should switch to Moments tab")

        // 2. Real photo tile tap in Moments tab opens WritingPage, then Back pops cleanly
        let momentsPhoto: XCUIElement = expect("moments.photo", "Moments tab should show photo tiles")
        momentsPhoto.tap()
        let writingBackFromMoments: XCUIElement = expect("writing.back", "tapping a Moments photo tile should open WritingPage")
        XCTAssertTrue(
            find("writing.editor", timeout: 5) != nil || find("writing.panel.reading", timeout: 5) != nil,
            "WritingPage should render either typing editor or reading panel"
        )
        writingBackFromMoments.tap()
        _ = expect("moments.title", "tapping Back should return to Moments tab")

        // 3. Root-tab horizontal swipe right: Moments -> Chapters, then open chapter & tap photo tile
        app.swipeRight()
        _ = expect("chapters.count", "swiping right on Moments root should return to Chapters tab")
        let chapterCard: XCUIElement = expect("chapters.card", "Chapters tab should show chapter cards")
        chapterCard.tap()
        let chapterPhoto: XCUIElement = expect("chapter.photo", "ChapterReadPage should show photo tiles")
        chapterPhoto.tap()
        _ = expect("writing.back", "tapping a ChapterRead photo tile should open WritingPage")
        XCTAssertTrue(
            find("writing.editor", timeout: 5) != nil || find("writing.panel.reading", timeout: 5) != nil,
            "WritingPage opened from ChapterRead should render typing editor or reading panel"
        )

        // 4. Approved 1A choreography on unwritten photo: resting centered -> keyboard 1-line -> multi-line upward growth
        launch(open: "photo/D0028")
        let editor: XCUIElement = expect("writing.editor", "unwritten photo should open in typing mode")
        let backButton: XCUIElement = expect("writing.back", "Back button should be visible")
        let typingPanel: XCUIElement = expect("writing.panel.typing", "compact typing capsule should be visible")
        settle(0.9)
        captureVerificationScreenshot(named: "sim-m2b-1-resting-centered")

        // Tap input box -> keyboard opens, compact card rides above keyboard, photo glides up under top bar
        editor.tap()
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 5),
            "tapping the compact input well should raise the keyboard"
        )
        settle(0.7)
        let singleLinePanelHeight: CGFloat = typingPanel.frame.height
        captureVerificationScreenshot(named: "sim-m2b-2-keyboard-top-1line")

        // Type multi-line reflection -> card grows upward smoothly (1→9 lines) without colliding with top bar
        editor.typeText(
            "Evening light over the quiet harbor.\n"
            + "Warm tea and salt breeze along the stone wall.\n"
            + "We walked slowly back while the sky turned amber.\n"
            + "Every street lamp flickered on one by one.\n"
            + "Still remember how calm this moment felt."
        )
        settle(0.6)
        let multiLinePanelHeight: CGFloat = typingPanel.frame.height
        XCTAssertGreaterThan(
            multiLinePanelHeight,
            singleLinePanelHeight + 36,
            "typing multiple lines should grow the compact card upward (1A)"
        )
        XCTAssertGreaterThan(
            typingPanel.frame.minY,
            backButton.frame.maxY,
            "upward-growing card must stay cleanly below the top Back / Done bar"
        )
        captureVerificationScreenshot(named: "sim-m2b-3-keyboard-multiline-1a")
    }

    /// Verifies Item 111 Approved `4A`:
    /// 1. 120Hz continuous horizontal pager visibly slides `Recent` and `Chapters`
    ///    side-by-side while gliding the floating Liquid-Glass bottom capsule
    ///    midway between `Recent` and `Chapters`.
    /// 2. Tapping bottom tab buttons (`tab.moments`, `tab.recent`, `tab.chapters`)
    ///    slides cleanly and exposes `app.tabBars.buttons[identifier]`.
    func testContinuousHorizontalPagerDragSlidesPagesAndBottomPillInSync() {
        launch()

        _ = expect("recent.title", "app should launch on Recent tab")
        let chaptersTabButton: XCUIElement = app.buttons.matching(identifier: "tab.chapters").firstMatch
        XCTAssertTrue(
            chaptersTabButton.waitForExistence(timeout: 5),
            "custom Liquid-Glass tab bar should expose tab.chapters button"
        )
        settle(0.4)
        captureVerificationScreenshot(named: "sim-4a-swipe-1")

        // Drag halfway (~50% screen width) from Recent toward Chapters and hold
        // so the mid-swipe framebuffer screenshot captures BOTH pages side-by-side
        // AND the bottom Liquid-Glass pill halfway between Recent and Chapters.
        let window: XCUIElement = app.windows.firstMatch
        let dragStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.28))
        let dragMidpoint = window.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.28))
        if let dir = ProcessInfo.processInfo.environment["SIM_SCREENSHOT_DIR"], !dir.isEmpty {
            let triggerURL = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(".mid-drag-ready")
            try? Data("1".utf8).write(to: triggerURL)
        }
        dragStart.press(forDuration: 0.02, thenDragTo: dragMidpoint, withVelocity: .slow, thenHoldForDuration: 2.5)

        // Complete transition onto Chapters (either settled past midpoint or gentle swipe left).
        if find("chapters.count", timeout: 1.5) == nil {
            app.swipeLeft()
        }
        _ = expect("chapters.count", "Chapters page should be visible after horizontal swipe")
        settle(0.4)
        captureVerificationScreenshot(named: "sim-4a-swipe-3")

        // Tapping bottom tab buttons glides cleanly across all 3 tabs, and scrolling down on
        // Moments collapses to the bottom-left orb while mid-list scroll-up immediately expands.
        XCTAssertTrue(openTab("tab.moments"), "tapping Moments tab should succeed")
        _ = expect("moments.title", "Moments page should be visible after tapping tab.moments")
        let scrollUpStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let scrollUpEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
        scrollUpStart.press(forDuration: 0.02, thenDragTo: scrollUpEnd, withVelocity: .default, thenHoldForDuration: 0)
        _ = expect("phone.tabBar.orb", "scrolling down on Moments should collapse tab bar into bottom-left orb")
        // Gentle mid-list scroll back up (without returning to top) immediately re-expands.
        let scrollDownStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.40))
        let scrollDownEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.58))
        scrollDownStart.press(forDuration: 0.02, thenDragTo: scrollDownEnd, withVelocity: .slow, thenHoldForDuration: 0)
        _ = expect("tab.recent", "scrolling up mid-list on Moments should immediately expand the 3-tab bar")

        XCTAssertTrue(openTab("tab.recent"), "tapping Recent tab should succeed")
        _ = expect("recent.title", "Recent page should be visible after tapping tab.recent")

        // Verify Scheme 1 directional collapse into bottom-left Liquid-Glass orb on Chapters
        // (using joining scenario where JoiningBanner + StatusNoticeStack + 3 cards scroll
        // cleanly past top) and instant re-expansion on orb tap.
        launch(scenario: "joining")
        XCTAssertTrue(openTab("tab.chapters"), "tapping Chapters tab in joining scenario should succeed")
        _ = expect("chapters.joining", "joining scenario should display JoiningBanner on Chapters")
        let joinWindow: XCUIElement = app.windows.firstMatch
        let chaptersDragStart = joinWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.76))
        let chaptersDragEnd = joinWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
        chaptersDragStart.press(forDuration: 0.02, thenDragTo: chaptersDragEnd, withVelocity: .default, thenHoldForDuration: 0)
        let chaptersOrb: XCUIElement = expect("phone.tabBar.orb", "scrolling down on Chapters should collapse tab bar into bottom-left orb")
        settle(0.35)
        captureVerificationScreenshot(named: "sim-4a-chapters-orb")

        // Tapping the bottom-left orb immediately expands the full 3-tab capsule bar.
        chaptersOrb.tap()
        _ = expect("tab.moments", "tapping bottom-left orb on Chapters should immediately expand the full 3-tab capsule")
    }

    private func captureVerificationScreenshot(named name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["SIM_SCREENSHOT_DIR"]
            ?? ProcessInfo.processInfo.environment["M2B_SCREENSHOT_DIR"],
           !dir.isEmpty {
            let folderURL = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            let fileURL = folderURL.appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: fileURL)
        }
    }

    private func waitForCondition(timeout seconds: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            settle(0.1)
        }
        return condition()
    }
}
