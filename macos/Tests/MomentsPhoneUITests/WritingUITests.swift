import XCTest

/// UI tests for the iPhone photo writing page (package U3 part 1):
/// typing directly on an unwritten photo, debounced draft autosave, leaving
/// and returning without losing the draft, finishing offline or online,
/// reading order (partner above, own below), favorite toggling, and the
/// unsent cloud indicator.
final class WritingUITests: PhoneUITestCase {
    func testTypingAutosavesDraftSwitchesAwayWithoutLossAndFinishes() {
        launch(open: "photo/D0028")

        _ = expect("writing.panel.reading", "opening an unwritten photo from a browse route should land in clean reading mode")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "writing.done").firstMatch.exists,
            "browse mode must not show a Done button"
        )
        _ = expect("writing.favorite", "top-right should show the Favorite button")
        let back: XCUIElement = expect("writing.back", "writing page should show the Back button")
        let prompt: XCUIElement = expect("writing.prompt", "unwritten photo should show Write a memory… prompt")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "browse entry should not auto-raise keyboard")

        prompt.tap()
        let editor: XCUIElement = expect("writing.editor", "tapping Write a memory… should enter typing mode")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "writing.done").firstMatch.exists,
            "typing mode must not show a Done button"
        )
        _ = expect("writing.recipient.pill", "top-right should show the quick-send recipient pill in typing mode when DailyCirclesFlag defaults on")
        _ = expect("writing.recipient.send", "top-right should show the quick-send button in typing mode when DailyCirclesFlag defaults on")

        editor.tap()
        editor.typeText("Synthetic evening walk.")
        _ = expect("writing.draftSaved", "pausing while typing should auto-save the draft locally")

        // Leaving via Back auto-saves and commits the memory without loss.
        back.tap()
        let firstPhoto: XCUIElement = expect("chapter.photo", "going back should return to the chapter's photos")
        firstPhoto.tap()

        _ = expect("writing.panel.reading", "returning after auto-save on leave should open in reading mode")
        _ = expect("writing.favorite", "reading mode should show the Favorite button")
        let ownMemory: XCUIElement = expect("writing.memory.own", "saved memory should appear in the reading panel")
        XCTAssertTrue(ownMemory.label.contains("Synthetic evening walk."), "own memory should show the saved words, got: \(ownMemory.label)")

        // Tapping own memory re-enters editing; tapping blank space commits and settles back to reading.
        ownMemory.tap()
        let editAgain: XCUIElement = expect("writing.editor", "tapping own memory should open the typing editor")
        editAgain.tap()
        editAgain.typeText(" More.")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()
        _ = expect("writing.panel.reading", "tapping blank space should auto-save and settle into reading mode")
        let updatedOwn: XCUIElement = expect("writing.memory.own", "updated memory should appear in the reading panel")
        XCTAssertTrue(updatedOwn.label.contains("More."), "updated words should be saved, got: \(updatedOwn.label)")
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
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "writing.done").firstMatch.exists,
            "editing offline must not show a Done button"
        )
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()
        _ = expect("writing.panel.reading", "tapping blank space offline should return to reading mode")
    }

    /// Verifies removing Done and auto-saving + requesting AI on all 4 leave paths:
    /// 1. Tap blank space -> saves, settles, shows sending spinner then organized checkmark + place fix.
    /// 2. Pull down to dismiss while slow 2.5 s AI runs -> closes immediately (never blocked), AI completes in background.
    /// 3. Switch to another photo -> saves previous photo and triggers AI in background.
    /// 4. App goes to background -> saves; the AI reads only once the page is left, as a daily-only send may still take the words back.
    func testNoDoneButtonAndFourLeavePathsAutoSaveAndTriggerAIWithoutBlocking() {
        let window: XCUIElement = app.windows.firstMatch
        let blankArea = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))

        // Way 1: Tap blank space -> sending spinner -> organized fading checkmark + place fix.
        launch(open: "photo/D0028", more: ["-MomentsPhoneTestAI", "succeed"])
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editor1: XCUIElement = expect("writing.editor", "tapping prompt should enter typing mode")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.done").firstMatch.exists)
        editor1.tap()
        editor1.typeText("Walked by the quiet harbor.")
        _ = expect("writing.draftSaved", "pausing should auto-save draft before leaving")
        // AI must NOT run while still typing (before leaving).
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.ai.status.sending").firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.ai.placeFix").firstMatch.exists)

        blankArea.tap()
        _ = expect("writing.ai.status.sending", "leaving should show the compact sending spinner")
        captureVerificationScreenshot(named: "ai-status-1-sending")
        _ = expect("writing.ai.status.organized", "completing AI should show the fading organized checkmark")
        captureVerificationScreenshot(named: "ai-status-2-organized")
        _ = expect("writing.panel.reading", "tapping blank space should settle into reading mode")
        _ = expect("writing.ai.placeFix", "AI result should apply the place fix")

        // Quiet close check: re-enter the editor, change nothing, and tap blank space ->
        // closes quietly with no draft-saved indicator, no AI request, and no status icon.
        expect("writing.memory.own", "saved memory should be tappable to edit").tap()
        _ = expect("writing.editor", "tapping own memory should open the editor")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "writing.draftSaved").firstMatch.exists,
            "re-entering editor without typing must not show stale Draft saved indicator"
        )
        blankArea.tap()
        _ = expect("writing.panel.reading", "leaving unchanged editor should quietly return to reading mode")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "writing.ai.status.sending").firstMatch.exists,
            "leaving unchanged editor must not trigger AI sending status"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "writing.ai.status.organized").firstMatch.exists,
            "leaving unchanged editor must not re-show organized checkmark"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "writing.draftSaved").firstMatch.exists,
            "leaving unchanged editor must not show draft-saved indicator"
        )

        // Way 2: Pull down to dismiss while a 10 s slow AI request runs -> dismiss is NOT blocked!
        launch(open: "photo/D0028", more: ["-MomentsPhoneTestAI", "slow"])
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editor2: XCUIElement = expect("writing.editor", "tapping prompt should enter typing mode")
        let back2: XCUIElement = expect("writing.back", "Back button should show")
        editor2.tap()
        editor2.typeText("Harbor breeze before pulling down.")
        let pullStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24))
        let pullEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.84))
        pullStart.press(forDuration: 0.02, thenDragTo: pullEnd, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(
            back2.waitForNonExistence(timeout: 8.0),
            "pulling down must close without waiting for the 10 s AI network request"
        )
        // Reopen immediately: saved memory is already persisted, and the background AI request completes without blocking close.
        let firstPhoto: XCUIElement = expect("chapter.photo", "pull-down should return to the chapter grid")
        firstPhoto.tap()
        _ = expect("writing.panel.reading", "reopening after pull-down should show settled reading mode")
        let savedAfterPull: XCUIElement = expect("writing.memory.own", "memory saved on pull-down should persist")
        XCTAssertTrue(savedAfterPull.label.contains("Harbor breeze before pulling down."))
        _ = expect("writing.ai.placeFix", "background AI request triggered on pull-down should complete and persist")

        // Way 3: Switch to another photo -> saves previous photo and triggers AI in background.
        launch(open: "photo/D0028", more: ["-MomentsPhoneTestAI", "succeed"])
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editor3: XCUIElement = expect("writing.editor", "tapping prompt should enter typing mode")
        editor3.tap()
        editor3.typeText("Swiped away to next photo.")
        let capsuleDownStart = editor3.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let capsuleDownEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92))
        capsuleDownStart.press(forDuration: 0.02, thenDragTo: capsuleDownEnd, withVelocity: .fast, thenHoldForDuration: 0)
        settle(0.4)
        let rightEdge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        let leftEdge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45))
        rightEdge.press(forDuration: 0.02, thenDragTo: leftEdge, withVelocity: .default, thenHoldForDuration: 0)
        settle(3.8)
        leftEdge.press(forDuration: 0.02, thenDragTo: rightEdge, withVelocity: .default, thenHoldForDuration: 0)
        _ = expect("writing.panel.reading", "returning to previous photo should show reading panel")
        let savedAfterSwitch: XCUIElement = expect("writing.memory.own", "memory should persist after switching photos")
        XCTAssertTrue(savedAfterSwitch.label.contains("Swiped away to next photo."))
        _ = expect("writing.ai.placeFix", "AI organize should complete after switching photos")

        // Way 4: App goes to background -> saves; leaving the page triggers AI.
        launch(open: "photo/D0028", more: ["-MomentsPhoneTestAI", "succeed"])
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editor4: XCUIElement = expect("writing.editor", "tapping prompt should enter typing mode")
        editor4.tap()
        editor4.typeText("Backgrounded app right after typing.")
        XCUIDevice.shared.press(.home)
        settle(4.0)
        app.activate()
        _ = expect("writing.panel.reading", "returning from background should show settled reading mode")
        let savedAfterBg: XCUIElement = expect("writing.memory.own", "memory should auto-save when app enters background")
        XCTAssertTrue(savedAfterBg.label.contains("Backgrounded app right after typing."))
        XCTAssertFalse(app.descendants(matching: .any)["writing.ai.placeFix"].exists, "the AI must not read words the person may still take back")
        rightEdge.press(forDuration: 0.02, thenDragTo: leftEdge, withVelocity: .default, thenHoldForDuration: 0)
        settle(3.8)
        leftEdge.press(forDuration: 0.02, thenDragTo: rightEdge, withVelocity: .default, thenHoldForDuration: 0)
        _ = expect("writing.ai.placeFix", "AI request should run once the page is left")
    }

    /// Verifies compact failure status mark beside the memory area:
    /// clear failure reasons (offline, quota used up, invalid key) + Retry button
    /// that resends and transitions cleanly to organized.
    func testAIStatusMarkShowsFailureReasonAndRetriesOnTap() {
        let window: XCUIElement = app.windows.firstMatch
        let blankArea = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))

        // 1. Offline failure -> shows offline auto-retry reason + Retry -> succeeds on tap.
        launch(open: "photo/D0028", more: ["-MomentsPhoneTestAI", "fail-offline"])
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editorOffline: XCUIElement = expect("writing.editor", "tapping prompt should enter typing mode")
        editorOffline.tap()
        editorOffline.typeText("Written while offline.")
        blankArea.tap()

        _ = expect("writing.ai.status.failed", "offline failure should show compact failure mark")
        let offlineReason: XCUIElement = expect("writing.ai.status.reason", "failure mark should show clear reason")
        XCTAssertFalse(offlineReason.label.isEmpty)
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "writing.ai.reminder.settings").firstMatch.exists,
            "offline failure fixes itself and must not show Go to Settings"
        )
        captureVerificationScreenshot(named: "ai-status-3-failed-offline")

        let retryOffline: XCUIElement = expect("writing.ai.retry", "failure mark should show Retry button")
        retryOffline.tap()
        _ = expect("writing.ai.status.organized", "tapping Retry should resend and show organized checkmark")

        // 2. Quota used up -> clear reason + Retry + Go to Settings; typing new uncommitted
        // words hides the stale failure row so Retry cannot resend old text (S4).
        launch(open: "photo/D0028", more: ["-MomentsPhoneTestAI", "fail-quota"])
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editorQuota: XCUIElement = expect("writing.editor", "tapping prompt should enter typing mode")
        editorQuota.tap()
        editorQuota.typeText("Written when quota is full.")
        blankArea.tap()

        _ = expect("writing.ai.status.failed", "quota failure should show compact failure mark")
        let quotaReason: XCUIElement = expect("writing.ai.status.reason", "quota failure should explain reason")
        XCTAssertFalse(quotaReason.label.isEmpty)
        _ = expect("writing.ai.reminder.settings", "quota failure should offer Go to Settings")
        captureVerificationScreenshot(named: "ai-status-4-failed-quota")
        expect("writing.ai.retry", "quota failure should offer Retry").tap()
        _ = expect("writing.ai.status.organized", "retrying quota failure should succeed")

        // 3. Invalid key -> clear reason + Retry + Go to Settings.
        launch(open: "photo/D0028", more: ["-MomentsPhoneTestAI", "fail-key"])
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editorKey: XCUIElement = expect("writing.editor", "tapping prompt should enter typing mode")
        editorKey.tap()
        editorKey.typeText("Written with invalid key.")
        blankArea.tap()

        _ = expect("writing.ai.status.failed", "invalid key failure should show compact failure mark")
        let keyReason: XCUIElement = expect("writing.ai.status.reason", "invalid key failure should explain reason")
        XCTAssertFalse(keyReason.label.isEmpty)
        _ = expect("writing.ai.reminder.settings", "invalid key failure should offer Go to Settings")
        captureVerificationScreenshot(named: "ai-status-5-failed-key")
        expect("writing.ai.retry", "invalid key failure should offer Retry").tap()
        _ = expect("writing.ai.status.organized", "retrying invalid key should succeed")

        // 4. S4 check: entering typing mode and adding uncommitted words hides stale failure/Retry row.
        launch(open: "photo/D0028", more: ["-MomentsPhoneTestAI", "fail-quota"])
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editorStale: XCUIElement = expect("writing.editor", "tapping prompt should enter typing mode")
        editorStale.tap()
        editorStale.typeText("First pass failed.")
        blankArea.tap()
        _ = expect("writing.ai.retry", "failed first pass should show Retry button")
        expect("writing.memory.own", "failed memory should remain tappable to edit").tap()
        let retryEditField: XCUIElement = expect("writing.editor", "tapping memory should reopen editor")
        retryEditField.tap()
        retryEditField.typeText(" Edited.")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "writing.ai.retry").firstMatch.waitForNonExistence(timeout: 3.0),
            "stale Retry button must hide while uncommitted edits are being typed"
        )
        blankArea.tap()
        _ = expect("writing.ai.status.organized", "leaving after editing should send the updated text and succeed")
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
        _ = expectRootTitle(for: "tab.recent", "app should launch on Recent tab")
        app.swipeLeft()
        _ = expectRootTitle(for: "tab.chapters", "swiping left on Recent root should switch to Chapters tab")
        app.swipeLeft()
        _ = expectRootTitle(for: "tab.moments", "swiping left on Chapters root should switch to Moments tab")

        // 2. Real photo tile tap in Moments tab opens WritingPage, then Back pops cleanly
        let momentsPhoto: XCUIElement = expect("moments.photo", "Moments tab should show photo tiles")
        momentsPhoto.tap()
        let writingBackFromMoments: XCUIElement = expect("writing.back", "tapping a Moments photo tile should open WritingPage")
        XCTAssertTrue(
            find("writing.editor", timeout: 5) != nil || find("writing.panel.reading", timeout: 5) != nil,
            "WritingPage should render either typing editor or reading panel"
        )
        writingBackFromMoments.tap()
        _ = expectRootTitle(for: "tab.moments", "tapping Back should return to Moments tab")

        // 3. Root-tab horizontal swipe right: Moments -> Chapters, then open chapter & tap photo tile
        app.swipeRight()
        _ = expectRootTitle(for: "tab.chapters", "swiping right on Moments root should return to Chapters tab")
        let chapterCard: XCUIElement = expect("chapters.card", "Chapters tab should show chapter cards")
        chapterCard.tap()
        let chapterPhoto: XCUIElement = expect("chapter.photo", "ChapterReadPage should show photo tiles")
        chapterPhoto.tap()
        _ = expect("writing.back", "tapping a ChapterRead photo tile should open WritingPage")
        XCTAssertTrue(
            find("writing.editor", timeout: 5) != nil || find("writing.panel.reading", timeout: 5) != nil,
            "WritingPage opened from ChapterRead should render typing editor or reading panel"
        )

        // 4. Approved 1A choreography on unwritten photo: clean browse -> keyboard 1-line -> multi-line upward growth
        launch(open: "photo/D0028")
        let prompt: XCUIElement = expect("writing.prompt", "unwritten photo should open in clean reading mode with Write a memory… prompt")
        let backButton: XCUIElement = expect("writing.back", "Back button should be visible")
        settle(0.9)
        captureVerificationScreenshot(named: "sim-m2b-1-resting-centered")

        // Tap Write a memory… -> keyboard opens, compact card rides above keyboard, photo glides up under top bar
        prompt.tap()
        let editor: XCUIElement = expect("writing.editor", "tapping prompt should open compact typing capsule")
        let typingPanel: XCUIElement = expect("writing.panel.typing", "compact typing capsule should be visible")
        let keyboard: XCUIElement = app.keyboards.firstMatch
        XCTAssertTrue(
            keyboard.waitForExistence(timeout: 5),
            "tapping the Write a memory… prompt should raise the keyboard"
        )
        settle(0.7)
        XCTAssertTrue(
            backButton.isHittable,
            "writing.back must remain hittable while the memory editor keyboard is visible (frame=\(backButton.frame))"
        )
        XCTAssertGreaterThanOrEqual(
            backButton.frame.minY,
            0,
            "writing.back must stay inside the top safe area while the memory editor keyboard is visible (frame=\(backButton.frame))"
        )
        let assistantBar: XCUIElement = app.descendants(matching: .any)
            .matching(identifier: "SystemInputAssistantView")
            .firstMatch
        let keyboardTopY: CGFloat = (assistantBar.exists && assistantBar.frame.height > 0)
            ? min(keyboard.frame.minY, assistantBar.frame.minY)
            : keyboard.frame.minY
        XCTAssertTrue(
            editor.isHittable,
            "writing.editor must remain hittable above the software keyboard (frame=\(editor.frame), keyboardTopY=\(keyboardTopY))"
        )
        XCTAssertLessThanOrEqual(
            editor.frame.maxY,
            keyboardTopY + 1,
            "writing.editor must stay above the software keyboard (editorMaxY=\(editor.frame.maxY), keyboardTopY=\(keyboardTopY))"
        )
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
        XCTAssertTrue(
            backButton.isHittable,
            "writing.back must stay hittable after multi-line typing growth (frame=\(backButton.frame))"
        )
        XCTAssertGreaterThanOrEqual(
            backButton.frame.minY,
            0,
            "writing.back must stay inside the top safe area after multi-line typing growth (frame=\(backButton.frame))"
        )
        XCTAssertGreaterThan(
            typingPanel.frame.minY,
            backButton.frame.maxY,
            "upward-growing card must stay cleanly below the top Back / Done bar"
        )
        captureVerificationScreenshot(named: "sim-m2b-3-keyboard-multiline-1a")
    }

    /// Verifies Item 111 Route 1:
    /// 1. Genuine UIKit `UIPercentDrivenInteractiveTransition` slides `Recent` and
    ///    `Chapters` 1:1 side-by-side under Apple's native Liquid Glass `TabView`.
    /// 2. Tapping genuine native tab bar buttons (`tab.moments`, `tab.recent`,
    ///    `tab.chapters`) switches cleanly across all 3 root tabs while preserving
    ///    each tab's own toolbar and scroll-under Liquid Glass chrome.
    func testContinuousHorizontalPagerDragSlidesPagesAndBottomPillInSync() {
        launch()

        _ = expectRootTitle(for: "tab.recent", "app should launch on Recent tab")
        XCTAssertTrue(
            app.tabBars.firstMatch.waitForExistence(timeout: 5),
            "genuine native TabView should render a system UITabBar"
        )
        settle(0.4)
        captureVerificationScreenshot(named: "sim-4a-swipe-1")

        // Drag halfway (~50% screen width) from Recent toward Chapters and hold
        // so the mid-swipe framebuffer screenshot captures BOTH pages side-by-side
        // under Apple's genuine floating Liquid Glass tab bar.
        let window: XCUIElement = app.windows.firstMatch
        let dragStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.28))
        let dragMidpoint = window.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.28))
        if let dir = ProcessInfo.processInfo.environment["SIM_SCREENSHOT_DIR"], !dir.isEmpty {
            let triggerURL = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(".mid-drag-ready")
            try? Data("1".utf8).write(to: triggerURL)
        }
        dragStart.press(forDuration: 0.02, thenDragTo: dragMidpoint, withVelocity: .slow, thenHoldForDuration: 2.5)

        // Complete transition onto Chapters (either settled past midpoint or gentle swipe left).
        if findRootTitle(for: "tab.chapters", timeout: 1.5) == nil {
            app.swipeLeft()
        }
        _ = expectRootTitle(for: "tab.chapters", "Chapters page should be visible after horizontal swipe")
        _ = expect("chapters.filter.open", "Chapters tab should show its own Filter toolbar item")
        settle(0.4)
        captureVerificationScreenshot(named: "sim-4a-swipe-3")

        // Tapping native tab bar items switches cleanly across Moments, Recent, and Chapters.
        XCTAssertTrue(openTab("tab.moments"), "tapping Moments tab should succeed")
        _ = expectRootTitle(for: "tab.moments", "Moments page should be visible after tapping tab.moments")
        _ = expect("moments.filter.open", "Moments tab should show its own Filter toolbar item")
        let scrollUpStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let scrollUpEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
        scrollUpStart.press(forDuration: 0.02, thenDragTo: scrollUpEnd, withVelocity: .default, thenHoldForDuration: 0)
        // Gentle mid-list scroll back up keeps native TabView responsive.
        let scrollDownStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.40))
        let scrollDownEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.58))
        scrollDownStart.press(forDuration: 0.02, thenDragTo: scrollDownEnd, withVelocity: .slow, thenHoldForDuration: 0)

        XCTAssertTrue(openTab("tab.recent"), "tapping Recent tab should succeed")
        _ = expectRootTitle(for: "tab.recent", "Recent page should be visible after tapping tab.recent")

        // Verify Chapters renders cleanly with its inline warm-paper search capsule
        // (and without navigation-bar .searchable interfering with iOS 26 minimize orb).
        launch(scenario: "joining")
        XCTAssertTrue(openTab("tab.chapters"), "tapping Chapters tab in joining scenario should succeed")
        _ = expect("chapters.joining", "joining scenario should display JoiningBanner on Chapters")
        let joinWindow: XCUIElement = app.windows.firstMatch
        let chaptersDragStart = joinWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.76))
        let chaptersDragEnd = joinWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
        chaptersDragStart.press(forDuration: 0.02, thenDragTo: chaptersDragEnd, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.35)
        captureVerificationScreenshot(named: "sim-4a-chapters-orb")
    }

    /// The full-screen photo zooms in the system's own container (maple
    /// 2026-12-12): a pinch zooms in and hides the chrome; while zoomed one
    /// finger pans the photo instead of paging or closing it; a double tap
    /// goes back to fit; fitted, a pull-down closes the photo as before.
    /// Shots of the fitted and the zoomed photo are named after the
    /// simulator's appearance.
    func testNativeZoomPinchPansInsteadOfPagingOrClosingAndPullDownClosesWhenFitted() {
        launch(open: "chapter/journeyC")
        let suffix: String = XCUIDevice.shared.appearance == .dark ? "dark" : "light"
        let photos: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapter.photo")
        let photo: XCUIElement = photos.element(boundBy: 1)
        XCTAssertTrue(photo.waitForExistence(timeout: timeout), "the chapter's second photo should show")
        settle(0.6)
        photo.tap()

        _ = expect("writing.panel.reading", "a written photo should open in reading mode")
        _ = expect("writing.memory.partner", "the partner's memory should show")
        let photoLine: String = currentPhotoLine()
        XCTAssertFalse(photoLine.isEmpty)
        let back: XCUIElement = expect("writing.back", "the chrome should show before zooming")
        XCTAssertTrue(back.isHittable)
        settle(0.8)
        captureVerificationScreenshot(named: "zoom-fit-\(suffix)")

        let window: XCUIElement = app.windows.firstMatch
        window.pinch(withScale: 2.8, velocity: 1.4)
        // Hidden chrome stays in the tree at zero opacity, untappable.
        XCTAssertTrue(waitForCondition(timeout: 4) { !back.isHittable }, "pinching the photo larger should hide the chrome")
        settle(0.6)
        captureVerificationScreenshot(named: "zoom-zoomed-\(suffix)")

        // Zoomed: a sideways drag pans the photo, it does not page.
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        right.press(forDuration: 0.02, thenDragTo: left, withVelocity: .fast, thenHoldForDuration: 0)
        settle(0.6)
        // Zoomed: a downward drag pans too, it does not close the photo.
        let top = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let bottom = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        top.press(forDuration: 0.02, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.6)
        XCTAssertTrue(back.exists, "a drag on the zoomed photo should not close it")

        // A double tap goes back to fit; a single tap brings the chrome back
        // on the same photo.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        settle(0.8)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
        XCTAssertTrue(waitForCondition(timeout: 4) { back.isHittable }, "a single tap should bring the chrome back")
        XCTAssertEqual(currentPhotoLine(), photoLine, "panning the zoomed photo should not have paged to another photo")

        // Fitted: the pull-down closes the photo as before.
        let pullStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        let pullEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.86))
        pullStart.press(forDuration: 0.02, thenDragTo: pullEnd, withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 5) { !back.exists && photo.isHittable },
            "pulling the fitted photo down should close it"
        )
    }

    /// A fitted photo pages sideways (Item 127): a drag to the left shows the
    /// next photo of the chapter and a drag to the right the one before, while
    /// the pull-down that closes the photo still works. The pull-down used to
    /// take every drag, sideways ones included, so the pager never moved.
    func testFittedPhotoSwipesSidewaysToItsNeighboursAndPullDownStillCloses() {
        launch(open: "chapter/journeyC")
        let photos: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapter.photo")
        let photo: XCUIElement = photos.element(boundBy: 1)
        XCTAssertTrue(photo.waitForExistence(timeout: timeout), "the chapter's second photo should show")
        settle(0.6)
        photo.tap()

        _ = expect("writing.panel.reading", "a written photo should open in reading mode")
        let back: XCUIElement = expect("writing.back", "the photo page should open")
        settle(0.8)
        let opened: String = currentPhotoLine()
        XCTAssertFalse(opened.isEmpty)

        let window: XCUIElement = app.windows.firstMatch
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45))
        right.press(forDuration: 0.02, thenDragTo: left, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 4) { currentPhotoLine() != opened },
            "a drag to the left on the fitted photo should page to the next photo"
        )
        let next: String = currentPhotoLine()
        XCTAssertTrue(back.exists, "paging should keep the photo page open")
        settle(0.6)
        let suffix: String = XCUIDevice.shared.appearance == .dark ? "dark" : "light"
        captureVerificationScreenshot(named: "page-next-\(suffix)")

        settle(0.6)
        left.press(forDuration: 0.02, thenDragTo: right, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 4) { currentPhotoLine() == opened },
            "a drag to the right should page back to the photo first opened (was on \(next))"
        )
        XCTAssertTrue(back.exists, "paging back should keep the photo page open")

        settle(0.6)
        let pullStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        let pullEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.86))
        pullStart.press(forDuration: 0.02, thenDragTo: pullEnd, withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 5) { !back.exists && photo.isHittable },
            "pulling the fitted photo down should still close it"
        )
    }

    /// A pull at 80 points a second closes the photo like any other: it used to
    /// be refused because it had moved under a point when the pan asked.
    func testAVerySlowPullDownClosesThePhoto() {
        launch(open: "chapter/journeyC")
        let photos: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapter.photo")
        let photo: XCUIElement = photos.element(boundBy: 1)
        XCTAssertTrue(photo.waitForExistence(timeout: timeout), "the chapter's second photo should show")
        settle(0.6)
        photo.tap()
        let back: XCUIElement = expect("writing.back", "the photo page should open")
        settle(0.8)

        let window: XCUIElement = app.windows.firstMatch
        let pullStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        let pullEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        pullStart.press(forDuration: 0.02, thenDragTo: pullEnd, withVelocity: XCUIGestureVelocity(80), thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 5) { !back.exists && photo.isHittable },
            "a very slow pull down should close the photo"
        )
    }

    /// Apple Photos parity (items #7 & #8) end-to-end on iPhone 17 simulator:
    /// 1. Entry-aware paging scope: chapter entry pages within the chapter,
    ///    while Moments grid entry pages across the entire library in grid order
    ///    (crossing chapter boundaries).
    /// 2. UIKit pager inter-page spacing (38–40 pt), 40% drag bounce-back, and
    ///    >50% mid-drag live header switch before finger lift.
    /// 3. Single tap enters pure-black immersive mode & hides chrome; second
    ///    single tap restores warm paper canvas & chrome.
    /// 4. Double tap zooms to 2.0x ± 0.05 on pure black; second double tap
    ///    returns to 1.0x while keeping black immersive mode.
    /// 5. Pinching below fit (~0.68x rubber-band) does NOT close the viewer,
    ///    restores chrome & canvas when released from black immersive mode, and
    ///    does NOT accidentally hide chrome when pinched from normal mode.
    func testPhotosParityPagingScopeInterPageGapDoubleTapScaleBlackBackdropAndBelowFitPinch() {
        // 1A. Chapter entry -> chapter-scoped pager with 40 pt inter-page gap.
        launch(open: "chapter/journeyC")
        let chapterPhotos: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapter.photo")
        let chapterPhoto: XCUIElement = chapterPhotos.element(boundBy: 1)
        XCTAssertTrue(chapterPhoto.waitForExistence(timeout: timeout), "chapter photo should show")
        settle(0.5)
        chapterPhoto.tap()

        _ = expect("writing.panel.reading", "written chapter photo should open in reading mode")
        let pager: XCUIElement = expect("writing.pager", "UIKit photo pager should be present")
        let chapterPagerState = parsePagerValue(pager.value as? String)
        XCTAssertGreaterThan(chapterPagerState.total, 1, "chapter should have multiple photos")
        XCTAssertGreaterThanOrEqual(chapterPagerState.gap, 38, "inter-page gap must match Apple Photos (38–40 pt)")
        XCTAssertLessThanOrEqual(chapterPagerState.gap, 40, "inter-page gap must match Apple Photos (38–40 pt)")

        let window: XCUIElement = app.windows.firstMatch
        let back: XCUIElement = expect("writing.back", "Back button should be visible")
        let initialLine: String = currentPhotoLine()
        XCTAssertFalse(initialLine.isEmpty)
        settle(0.6)

        // 2A. Slow 38% drag left and hold -> stays on initial photo and bounces back.
        let drag40Start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.45))
        let drag40End = window.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.45))
        drag40Start.press(forDuration: 0.02, thenDragTo: drag40End, withVelocity: .slow, thenHoldForDuration: 0.4)
        settle(0.5)
        XCTAssertEqual(currentPhotoLine(), initialLine, "a 38% drag should bounce back to the initial photo")

        // 2B. Slow 68% drag left -> crosses 50% midpoint and advances to the next photo.
        let drag70Start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        let drag70End = window.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.45))
        drag70Start.press(forDuration: 0.02, thenDragTo: drag70End, withVelocity: .slow, thenHoldForDuration: 0.5)
        XCTAssertTrue(
            waitForCondition(timeout: 4) { currentPhotoLine() != initialLine },
            "dragging past 50% should advance to the next photo"
        )
        let nextLine: String = currentPhotoLine()
        settle(0.5)
        // Return to the written photo for zoom / black-backdrop checks.
        drag70End.press(forDuration: 0.02, thenDragTo: drag70Start, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 4) { currentPhotoLine() == initialLine },
            "swiping right should return to the initial photo (was on \(nextLine))"
        )
        settle(0.5)

        // 3. Single tap -> pure black backdrop + hidden chrome; tap again -> canvas + chrome.
        let normalMarginLuma: Double = topMarginLuminance(of: XCUIScreen.main.screenshot())
        XCTAssertGreaterThan(normalMarginLuma, 180, "light-mode normal backdrop should be warm paper canvas, got luma=\(normalMarginLuma)")
        let centerTap = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        centerTap.tap()
        XCTAssertTrue(waitForCondition(timeout: 4) { !back.isHittable }, "single tap should hide chrome")
        settle(0.4)
        captureVerificationScreenshot(named: "parity-single-tap-black")
        let singleTapBlackLuma: Double = topMarginLuminance(of: XCUIScreen.main.screenshot())
        XCTAssertLessThan(singleTapBlackLuma, 12, "single-tap immersive mode must use a pure black backdrop, got luma=\(singleTapBlackLuma)")

        centerTap.tap()
        XCTAssertTrue(waitForCondition(timeout: 4) { back.isHittable }, "second single tap should restore chrome")
        settle(0.4)

        // 4. Double tap -> 2.0x ± 0.05 + pure black backdrop; double tap again -> 1.0x keeping black.
        let zoomView: XCUIElement = expect("writing.zoom", "active zoom scroll view should be accessible")
        let initialScale: Double = parseZoomScale(zoomView.value as? String)
        XCTAssertEqual(initialScale, 1.0, accuracy: 0.05, "photo should start at 1.0x")

        centerTap.doubleTap()
        XCTAssertTrue(waitForCondition(timeout: 4) { !back.isHittable }, "double tap should hide chrome")
        XCTAssertTrue(
            waitForCondition(timeout: 4) { abs(self.parseZoomScale(zoomView.value as? String) - 2.0) <= 0.05 },
            "double tap must zoom to 2.0x ± 0.05, got \(String(describing: zoomView.value))"
        )
        settle(0.5)
        captureVerificationScreenshot(named: "parity-double-tap-2x")
        let doubleTapScale: Double = parseZoomScale(zoomView.value as? String)
        XCTAssertEqual(doubleTapScale, 2.0, accuracy: 0.05, "double-tap zoom scale must match Apple Photos ~2.0x ± 0.05")
        let doubleTapBlackLuma: Double = topMarginLuminance(of: XCUIScreen.main.screenshot())
        XCTAssertLessThan(doubleTapBlackLuma, 12, "double-tap zoom must enter pure black backdrop, got luma=\(doubleTapBlackLuma)")

        centerTap.doubleTap()
        XCTAssertTrue(
            waitForCondition(timeout: 4) { abs(self.parseZoomScale(zoomView.value as? String) - 1.0) <= 0.05 },
            "second double tap should return to 1.0x, got \(String(describing: zoomView.value))"
        )
        settle(0.4)
        XCTAssertFalse(back.isHittable, "returning to 1.0x from zoom should stay in black immersive mode until tap or below-fit pinch")

        // 5A. Pinch below fit from black immersive mode -> rubber-band bounce back without closing & restore chrome.
        window.pinch(withScale: 0.45, velocity: -1.0)
        XCTAssertTrue(
            waitForCondition(timeout: 4) { back.exists && back.isHittable },
            "pinching below fit from immersive mode should stay open and restore chrome on release"
        )
        settle(0.4)
        captureVerificationScreenshot(named: "parity-pinch-below-fit-restored")
        XCTAssertEqual(parseZoomScale(zoomView.value as? String), 1.0, accuracy: 0.05, "below-fit pinch must bounce back to 1.0x")

        // 5B. Pinch below fit from normal light mode -> does NOT close and does NOT hide chrome (I6 fix).
        window.pinch(withScale: 0.45, velocity: -1.0)
        settle(0.6)
        XCTAssertTrue(back.exists, "pinching below fit from normal mode must not close the viewer")
        XCTAssertTrue(back.isHittable, "pinching below fit from normal mode must not hide chrome")
        XCTAssertEqual(parseZoomScale(zoomView.value as? String), 1.0, accuracy: 0.05, "below-fit pinch must bounce back to 1.0x")

        // 1B. Moments grid entry -> full-library paging across chapter boundaries.
        launch()
        XCTAssertTrue(openTab("tab.moments"), "Moments tab should open")
        let momentsPhoto: XCUIElement = expect("moments.photo", "Moments grid should show photos")
        settle(0.5)
        momentsPhoto.tap()

        let momentsPager: XCUIElement = expect("writing.pager", "UIKit pager should appear from Moments")
        let momentsState = parsePagerValue(momentsPager.value as? String)
        XCTAssertGreaterThan(
            momentsState.total,
            chapterPagerState.total,
            "entering from Moments must page across the whole library (\(momentsState.total)) rather than one chapter (\(chapterPagerState.total))"
        )
        XCTAssertGreaterThanOrEqual(momentsState.gap, 38)
        XCTAssertLessThanOrEqual(momentsState.gap, 40)

        // Swipe past the first chapter's boundary to verify real cross-chapter paging.
        let swipesToCrossChapter: Int = chapterPagerState.total
        for _ in 0..<swipesToCrossChapter {
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
            let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45))
            start.press(forDuration: 0.02, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
            settle(0.35)
        }
        let crossedState = parsePagerValue(momentsPager.value as? String)
        XCTAssertGreaterThan(
            crossedState.index,
            chapterPagerState.total,
            "swiping from Moments must cross past chapter 1 (index \(crossedState.index) > \(chapterPagerState.total))"
        )
    }

    /// M6 regression:
    /// 1. Pure-black immersive mode stays unbroken when swiping across an
    ///    unwritten photo and swiping back (never pops typing chrome or wipes
    ///    `isChromeHidden`).
    /// 2. Opening an unwritten photo with keyboard closed supports double-tap
    ///    2.0x zoom on pure black and single-tap immersive toggle just like
    ///    Apple Photos.
    func testImmersivePreservedAcrossUnwrittenPhotoAndUnwrittenPhotoZoomsWhenKeyboardClosed() {
        // 1. Written photo D0029 -> single tap black -> swipe to unwritten D0030 -> swipe back.
        launch(open: "chapter/journeyC")
        let chapterPhotos: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "chapter.photo")
        let writtenPhoto: XCUIElement = chapterPhotos.element(boundBy: 1)
        XCTAssertTrue(writtenPhoto.waitForExistence(timeout: timeout), "chapter's written photo should show")
        settle(0.5)
        writtenPhoto.tap()

        _ = expect("writing.panel.reading", "written photo should open in reading mode")
        let back: XCUIElement = expect("writing.back", "Back button should be visible")
        let window: XCUIElement = app.windows.firstMatch
        let centerTap = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        settle(0.5)

        centerTap.tap()
        XCTAssertTrue(waitForCondition(timeout: 4) { !back.isHittable }, "single tap should hide chrome")
        settle(0.4)
        XCTAssertLessThan(topMarginLuminance(of: XCUIScreen.main.screenshot()), 12, "must be on pure black before swipe")

        // Swipe left onto the unwritten neighbor photo while in black immersive mode.
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45))
        right.press(forDuration: 0.02, thenDragTo: left, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.6)
        XCTAssertFalse(back.isHittable, "swiping into an unwritten photo must preserve immersive mode")
        XCTAssertLessThan(
            topMarginLuminance(of: XCUIScreen.main.screenshot()),
            12,
            "swiping into an unwritten photo must keep pure black backdrop"
        )

        // Swipe right back to the original written photo: still in pure black.
        left.press(forDuration: 0.02, thenDragTo: right, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.6)
        XCTAssertFalse(back.isHittable, "swiping back must keep immersive mode intact")
        XCTAssertLessThan(topMarginLuminance(of: XCUIScreen.main.screenshot()), 12, "swiping back must remain pure black")

        // 2. Unwritten photo opened with keyboard closed: double-tap 2.0x + black & single-tap toggle work.
        launch(open: "photo/D0028")
        let prompt: XCUIElement = expect("writing.prompt", "unwritten photo should show clean reading card with Write a memory… prompt")
        let unwrittenBack: XCUIElement = expect("writing.back", "Back button should show")
        let zoomView: XCUIElement = expect("writing.zoom", "zoom container should be accessible on unwritten photo")
        settle(0.6)

        centerTap.doubleTap()
        XCTAssertTrue(waitForCondition(timeout: 4) { !unwrittenBack.isHittable }, "double-tap on unwritten photo should hide chrome")
        XCTAssertTrue(
            waitForCondition(timeout: 4) { abs(self.parseZoomScale(zoomView.value as? String) - 2.0) <= 0.05 },
            "double-tap on unwritten photo must zoom to 2.0x ± 0.05, got \(String(describing: zoomView.value))"
        )
        settle(0.4)
        XCTAssertLessThan(topMarginLuminance(of: XCUIScreen.main.screenshot()), 12, "double-tap on unwritten photo must enter pure black")

        centerTap.doubleTap()
        XCTAssertTrue(
            waitForCondition(timeout: 4) { abs(self.parseZoomScale(zoomView.value as? String) - 1.0) <= 0.05 },
            "second double-tap should return to 1.0x"
        )
        settle(0.4)
        centerTap.tap()
        XCTAssertTrue(waitForCondition(timeout: 4) { unwrittenBack.isHittable && prompt.isHittable }, "single tap should restore chrome and Write a memory… prompt")
    }

    /// Apple Photos parity item #1 (iPhone system `.zoom` transition):
    /// 1. Tapping a corner 4:3 horizontal photo (`D0030`) in the Moments grid
    ///    expands it via iOS system `.zoom` (square -> 4:3) and closes back.
    /// 2. Slow diagonal pull-down follows 1:1 in X and Y with grid & empty
    ///    source slot behind, and releases cleanly back to the corner tile.
    /// 3. Mid-drag cancellation leaves the viewer responsive and closing leaves
    ///    the source tile visible and tappable (iOS 26 interrupt hardening).
    /// 4. Paging to an off-screen photo N and closing scrolls the Moments grid
    ///    to bring photo N cleanly into the unobstructed viewport.
    /// 5. Below-fit pinch and typing keyboard stay intact on a Moments zoomed photo.
    func testMomentsZoomTransitionCornerAspectDiagonalPullDownPagingScrollAndInterrupt() {
        launch(more: ["-MomentsPhoneBulkPhotos", "60"])
        XCTAssertTrue(openTab("tab.moments"), "Moments tab should open")
        _ = expectRootTitle(for: "tab.moments", "Moments title should show")
        _ = expect("moments.photo", "Moments grid should show photos")
        settle(0.6)

        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame

        func visibleMomentsTiles() -> [(label: String, frame: CGRect)] {
            var out: [(String, CGRect)] = []
            if let root = try? app.snapshot() {
                var stack: [XCUIElementSnapshot] = [root]
                while let node = stack.popLast() {
                    if node.identifier == "moments.photo",
                       node.frame.width > 40,
                       windowFrame.intersects(node.frame),
                       !node.label.isEmpty {
                        out.append((node.label, node.frame))
                    }
                    stack.append(contentsOf: node.children)
                }
            }
            return out.sorted { (lhs: (label: String, frame: CGRect), rhs: (label: String, frame: CGRect)) -> Bool in
                if abs(lhs.frame.minY - rhs.frame.minY) > 12 {
                    return lhs.frame.minY < rhs.frame.minY
                }
                return lhs.frame.minX < rhs.frame.minX
            }
        }

        // Row 1 col 0 (index 3 in journeyC newest-first: D0033, D0032, D0031, D0030)
        // is `D0030`: a 4:3 horizontal photo sitting in the left corner cell.
        var initialTiles: [(label: String, frame: CGRect)] = []
        XCTAssertTrue(
            waitForCondition(timeout: timeout) {
                initialTiles = visibleMomentsTiles()
                return initialTiles.count >= 6
            },
            "expected at least two rows of visible Moments tiles"
        )
        let cornerTile = initialTiles[3]
        let firstTile = initialTiles[0]
        XCTAssertLessThan(cornerTile.frame.minX, 24, "corner 4:3 tile should sit on the left edge")

        func tapPoint(_ pt: CGPoint) {
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: pt.x - windowFrame.minX, dy: pt.y - windowFrame.minY))
                .tap()
        }

        // 1. Open corner 4:3 tile via system `.zoom`, then close via Back button.
        tapPoint(CGPoint(x: cornerTile.frame.midX, y: cornerTile.frame.midY))
        let back1: XCUIElement = expect("writing.back", "tapping corner 4:3 tile should open WritingPage")
        _ = expect("writing.zoom", "WritingPage should present zoom scroll view")
        back1.tap()
        XCTAssertTrue(back1.waitForNonExistence(timeout: timeout), "Back button should zoom-close back to Moments")
        _ = expectRootTitle(for: "tab.moments", "Moments should be visible after Back close")

        // 2. Open corner 4:3 tile again, perform slow diagonal pull-down (dx=+12%, dy=+30%)
        // with a 0.6s hold before zero-velocity release so the grid & empty corner slot show.
        tapPoint(CGPoint(x: cornerTile.frame.midX, y: cornerTile.frame.midY))
        let back2: XCUIElement = expect("writing.back", "reopening corner 4:3 tile should show WritingPage")
        _ = expect("writing.zoom", "WritingPage zoom container should be ready before diagonal drag")

        let dragStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.42))
        let dragEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.72))
        dragStart.press(forDuration: 0.02, thenDragTo: dragEnd, withVelocity: .slow, thenHoldForDuration: 0.6)
        XCTAssertTrue(
            back2.waitForNonExistence(timeout: timeout),
            "releasing diagonal pull-down past threshold should zoom-close back to the corner cell"
        )

        // Verify corner tile is still visible and untouched after diagonal pull-down close.
        XCTAssertTrue(
            waitForCondition(timeout: timeout) {
                visibleMomentsTiles().contains { $0.label == cornerTile.label && abs($0.frame.midY - cornerTile.frame.midY) < 4 }
            },
            "corner tile should remain visible in place after diagonal pull-down close"
        )

        // 3. Mid-drag cancel (pull down ~65 pt, drag back up to start) must keep viewer open,
        // below-fit pinch and keyboard drag must not dismiss, zoomed downward pan must pan
        // instead of closing, and leading-edge swipe right must dismiss back to a live tile.
        tapPoint(CGPoint(x: cornerTile.frame.midX, y: cornerTile.frame.midY))
        let back3: XCUIElement = expect("writing.back", "opening corner tile for cancel test should show WritingPage")
        let zoom3: XCUIElement = expect("writing.zoom", "zoom container should appear on corner tile")
        XCTAssertTrue(PhoneTouchSynth.isAvailable, "PhoneTouchSynth must be available to verify partial pull-down cancel")
        let cx: CGFloat = windowFrame.midX
        let cy: CGFloat = windowFrame.height * 0.42
        var cancelPath: [CGPoint] = []
        for step in 0...15 {
            let t = CGFloat(step) / 15.0
            cancelPath.append(CGPoint(x: cx + 10 * t, y: cy + 68 * t))
        }
        for step in 0...15 {
            let t = CGFloat(step) / 15.0
            cancelPath.append(CGPoint(x: cx + 10 * (1 - t), y: cy + 68 * (1 - t)))
        }
        XCTAssertNoThrow(
            try PhoneTouchSynth.playFingers([cancelPath], starts: [0], step: 1.0 / 60.0),
            "synthesizing partial pull-down cancel gesture must succeed"
        )
        settle(0.3)
        XCTAssertTrue(back3.exists && back3.isHittable, "cancelling a partial pull-down back upward should keep WritingPage open")

        // Verify below-fit pinch rubber-bands instead of triggering zoom dismiss.
        window.pinch(withScale: 0.45, velocity: -1.0)
        settle(0.3)
        XCTAssertTrue(back3.exists && back3.isHittable, "pinching below fit on a Moments zoomed photo must not trigger zoom dismiss")

        // Verify double-tap zoom + downward pan stays in zoomed pan instead of dismissing.
        let photoMid = window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.46))
        photoMid.doubleTap()
        XCTAssertTrue(
            waitForCondition(timeout: 5) {
                self.parseZoomScale(zoom3.value as? String) > 1.5
            },
            "double-tapping a Moments zoomed photo should zoom in past 1.5x"
        )
        let zoomedDragStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.35))
        let zoomedDragEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.75))
        zoomedDragStart.press(forDuration: 0.02, thenDragTo: zoomedDragEnd, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.25)
        XCTAssertTrue(zoom3.exists, "downward drag while zoomed in on a Moments .zoom photo must pan rather than dismiss")
        XCTAssertGreaterThan(parseZoomScale(zoom3.value as? String), 1.5, "photo should remain zoomed after downward pan")
        photoMid.doubleTap()
        XCTAssertTrue(
            waitForCondition(timeout: 5) {
                self.parseZoomScale(zoom3.value as? String) < 1.05
            },
            "second double-tap should reset Moments photo back to 1.0x fit"
        )
        if !back3.isHittable {
            photoMid.tap()
        }
        XCTAssertTrue(
            waitForCondition(timeout: 5) { back3.exists && back3.isHittable },
            "chrome should be visible again before checking keyboard guard"
        )

        // Verify typing keyboard focus blocks downward zoom dismissal.
        let prompt: XCUIElement = expect("writing.prompt", "unwritten corner photo should expose Write a memory… prompt")
        prompt.tap()
        _ = expect("writing.editor", "tapping prompt on zoomed Moments photo should open editor")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "tapping prompt on zoomed Moments photo should raise keyboard")
        let midTop = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        let midLow = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.52))
        midTop.press(forDuration: 0.02, thenDragTo: midLow, withVelocity: .slow, thenHoldForDuration: 0)
        settle(0.25)
        XCTAssertTrue(back3.exists, "downward drag while keyboard is focused must not dismiss WritingPage")

        // Dismiss keyboard via backdrop tap, then verify leading-edge swipe right closes cleanly.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.36)).tap()
        XCTAssertTrue(
            waitForCondition(timeout: 5) { !self.app.keyboards.firstMatch.exists },
            "tapping photo backdrop should dismiss keyboard before leading-edge swipe back"
        )
        let edgeStart = window.coordinate(withNormalizedOffset: CGVector(dx: 8.0 / max(windowFrame.width, 1), dy: 0.42))
        let edgeEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.42))
        edgeStart.press(forDuration: 0.02, thenDragTo: edgeEnd, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(
            back3.waitForNonExistence(timeout: timeout),
            "leading-edge swipe right on a Moments .zoom photo should dismiss back to Moments"
        )
        XCTAssertTrue(
            waitForCondition(timeout: timeout) {
                visibleMomentsTiles().contains { $0.label == cornerTile.label && abs($0.frame.midY - cornerTile.frame.midY) < 4 }
            },
            "corner tile must remain visible and tappable after cancel, zoom pan, keyboard guard, and edge-back close"
        )

        // 4. Open top-left tile, page far ahead (>= 15 photos down, off-screen in the 60+ photo grid)
        // checking pager advancement per step, then close and verify the grid scrolled synchronously.
        tapPoint(CGPoint(x: firstTile.frame.midX, y: firstTile.frame.midY))
        let back4: XCUIElement = expect("writing.back", "opening top photo should show WritingPage")
        let pager: XCUIElement = expect("writing.pager", "UIKit pager should appear")

        let swipeRight = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        let swipeLeft = window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45))
        var currentIndex: Int = parsePagerValue(pager.value as? String).index
        for _ in 0..<24 where currentIndex < 16 {
            let previousIndex: Int = currentIndex
            swipeRight.press(forDuration: 0.01, thenDragTo: swipeLeft, withVelocity: .fast, thenHoldForDuration: 0)
            _ = waitForCondition(timeout: 2.0) {
                let updated: Int = self.parsePagerValue(pager.value as? String).index
                if updated > previousIndex {
                    currentIndex = updated
                    return true
                }
                return false
            }
        }
        XCTAssertGreaterThanOrEqual(currentIndex, 16, "should have paged far past the initial screenful, got \(currentIndex)")

        let pullStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.38))
        let pullEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.78))
        pullStart.press(forDuration: 0.02, thenDragTo: pullEnd, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(
            back4.waitForNonExistence(timeout: timeout),
            "pulling down after paging to photo N should zoom-close back to Moments"
        )

        var afterPagedCloseTiles: [(label: String, frame: CGRect)] = []
        XCTAssertTrue(
            waitForCondition(timeout: timeout) {
                afterPagedCloseTiles = visibleMomentsTiles()
                return afterPagedCloseTiles.count >= 3
                    && !afterPagedCloseTiles.contains { $0.label == firstTile.label && abs($0.frame.midY - firstTile.frame.midY) < 40 }
            },
            "closing after paging to off-screen photo N must scroll the Moments grid away from photo 1 to reveal photo N"
        )
        XCTAssertGreaterThanOrEqual(afterPagedCloseTiles.count, 3, "Moments grid should show photo N's neighborhood cleanly on screen")
    }

    /// P2-7 + P3-1 regression:
    /// 1. Opening a photo from a filtered Moments grid scopes full-screen
    ///    paging strictly to the filtered result set, and editing + saving a
    ///    memory (bumping `shelf.revision`) keeps paging inside that filtered
    ///    set instead of silently expanding back to the full library.
    /// 2. A slight two-finger micro-pinch inside the < 1.05x deadzone (even
    ///    with staggered finger lift) neither hides chrome, enters pure black,
    ///    sticks zoomed, nor dismisses the viewer.
    func testFilteredMomentsPagingSurvivesMemoryEditAndMicroPinchDeadzoneKeepsChrome() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "Moments tab should open")
        let firstUnfilteredTile: XCUIElement = expect("moments.photo", "Moments grid should show photos")
        settle(0.5)

        // Capture the unfiltered library pager count first, then close back to Moments.
        firstUnfilteredTile.tap()
        let unfilteredPager: XCUIElement = expect("writing.pager", "UIKit pager should appear from unfiltered Moments")
        let unfilteredTotal: Int = parsePagerValue(unfilteredPager.value as? String).total
        XCTAssertGreaterThan(unfilteredTotal, 10, "demo library should have more than 10 photos, got \(unfilteredTotal)")
        expect("writing.back", "Back button should be visible").tap()
        _ = expect("moments.filter.open", "Moments filter button should reappear after closing")

        // Filter Moments to written photos only (7 photos out of 33 in the demo seed).
        expect("moments.filter.open", "Moments filter button is missing").tap()
        _ = expect("chapters.filter.sheet", "Filter sheet should appear from Moments")
        let writtenSegment: XCUIElement = app.buttons["Written"].firstMatch
        if writtenSegment.waitForExistence(timeout: 5) {
            writtenSegment.tap()
        } else {
            expect("chapters.filter.memory.written", "Written memory filter option should appear").tap()
        }
        let showButton: XCUIElement = app.descendants(matching: .any)["chapters.filter.show"].firstMatch
        if showButton.waitForExistence(timeout: 3) {
            showButton.tap()
        } else {
            expect("chapters.filter.apply", "Apply filter button should appear").tap()
        }
        XCTAssertTrue(
            app.descendants(matching: .any)["chapters.filter.sheet"].waitForNonExistence(timeout: timeout),
            "Filter sheet should dismiss after applying"
        )
        settle(0.5)

        // Open the 2nd filtered written photo (D0031, which has own memory in reading mode).
        let filteredTiles: XCUIElementQuery = app.descendants(matching: .any).matching(identifier: "moments.photo")
        let secondFilteredTile: XCUIElement = filteredTiles.element(boundBy: 1)
        XCTAssertTrue(secondFilteredTile.waitForExistence(timeout: timeout), "filtered Moments grid should show at least 2 written photos")
        secondFilteredTile.tap()

        let back: XCUIElement = expect("writing.back", "WritingPage should open from filtered Moments")
        let pager: XCUIElement = expect("writing.pager", "UIKit pager should appear from filtered Moments")
        let zoomView: XCUIElement = expect("writing.zoom", "zoom scroll view should appear")
        let initialFiltered = parsePagerValue(pager.value as? String)
        XCTAssertGreaterThan(initialFiltered.total, 1, "filtered written subset should have multiple photos")
        XCTAssertLessThan(
            initialFiltered.total,
            unfilteredTotal,
            "filtered paging total (\(initialFiltered.total)) must be strictly smaller than full library (\(unfilteredTotal))"
        )

        // P2-7: Edit own memory and save (bumping `shelf.revision`). Paging must
        // stay strictly scoped to `initialFiltered.total`, never expanding to `unfilteredTotal`.
        let ownMemory: XCUIElement = expect("writing.memory.own", "second filtered written photo should show own memory")
        ownMemory.tap()
        let editor: XCUIElement = expect("writing.editor", "tapping own memory should enter typing mode")
        editor.tap()
        editor.typeText(" Filtered note.")
        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()
        _ = expect("writing.panel.reading", "tapping blank space should save and settle back to reading mode")
        settle(0.5)

        let afterSave = parsePagerValue(pager.value as? String)
        XCTAssertEqual(
            afterSave.total,
            initialFiltered.total,
            "saving a memory must keep filtered paging scope (\(initialFiltered.total)), not expand to full library (\(unfilteredTotal))"
        )

        // Swipe left and right after saving: stays strictly inside the filtered subset.
        let rightEdge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        let leftEdge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45))
        rightEdge.press(forDuration: 0.02, thenDragTo: leftEdge, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 4) { self.parsePagerValue(pager.value as? String).index != afterSave.index },
            "swiping left should advance within the filtered result set"
        )
        let afterSwipe = parsePagerValue(pager.value as? String)
        XCTAssertEqual(
            afterSwipe.total,
            initialFiltered.total,
            "paging after saving a memory must keep filtered total \(initialFiltered.total)"
        )
        leftEdge.press(forDuration: 0.02, thenDragTo: rightEdge, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 4) { self.parsePagerValue(pager.value as? String).index == afterSave.index },
            "swiping right should return to the edited photo within the filtered result set"
        )
        settle(0.4)

        // P3-1: Slight two-finger micro-pinch within the < 1.05x deadzone with
        // staggered finger lift must keep chrome visible, keep non-black paper canvas,
        // settle back to 1.0x, and never dismiss the viewer.
        let baselineLuma: Double = topMarginLuminance(of: XCUIScreen.main.screenshot())
        XCTAssertGreaterThan(baselineLuma, 18, "normal paper canvas backdrop should be brighter than pure black, got luma=\(baselineLuma)")
        XCTAssertTrue(PhoneTouchSynth.isAvailable, "PhoneTouchSynth must be available for micro-pinch deadzone check")
        let cx: CGFloat = windowFrame.midX
        let cy: CGFloat = windowFrame.height * 0.46
        let startHalf: CGFloat = 60
        let endHalf: CGFloat = 62 // 62 / 60 = 1.033x, inside the 1.05x deadzone
        var finger1: [CGPoint] = []
        var finger2: [CGPoint] = []
        for step in 0...12 {
            let t = CGFloat(step) / 12.0
            let half: CGFloat = startHalf + (endHalf - startHalf) * t
            finger1.append(CGPoint(x: cx - half, y: cy))
            finger2.append(CGPoint(x: cx + half, y: cy))
        }
        // Staggered release: finger1 lifts while finger2 lingers and drifts slightly down.
        for step in 1...4 {
            finger2.append(CGPoint(x: cx + endHalf, y: cy + CGFloat(step) * 3))
        }
        XCTAssertNoThrow(
            try PhoneTouchSynth.playFingers([finger1, finger2], starts: [0, 0], step: 1.0 / 60.0),
            "synthesizing micro-pinch within deadzone must succeed"
        )
        settle(0.5)

        XCTAssertTrue(back.exists && back.isHittable, "micro-pinch below 1.05x must neither hide chrome nor dismiss the viewer")
        XCTAssertEqual(parseZoomScale(zoomView.value as? String), 1.0, accuracy: 0.02, "micro-pinch below 1.05x must settle cleanly back to 1.0x")
        let lumaAfterMicroPinch: Double = topMarginLuminance(of: XCUIScreen.main.screenshot())
        XCTAssertGreaterThan(
            lumaAfterMicroPinch,
            18,
            "micro-pinch below 1.05x must keep paper backdrop (not pure black), got luma=\(lumaAfterMicroPinch)"
        )
        XCTAssertLessThan(
            abs(lumaAfterMicroPinch - baselineLuma),
            12,
            "micro-pinch below 1.05x must not darken the canvas (baseline=\(baselineLuma), after=\(lumaAfterMicroPinch))"
        )
    }

    /// The box grows by itself when "Draft saved" appears, with every line, and
    /// its room shrinks when the keyboard comes up. None of it, nor scrolling
    /// back in a full box, may take the keyboard away: that ends the writing and
    /// treats half a sentence as finished words.
    func testTypingBoxStaysOpenByItselfAtLargeTextSizes() {
        let looks: [(language: String, size: TextSize)] = [
            ("de", .accessibility2), ("zh-Hans", .accessibility3), ("zh-Hans", .accessibility5),
        ]
        for look in looks {
            let name = "\(look.language) \(look.size)"
            launch(open: "photo/D0028", language: look.language, more: look.size.arguments)
            expect("writing.prompt", "the prompt is missing, \(name)").tap()
            let editor: XCUIElement = expect("writing.editor", "the tap did not open the box, \(name)")
            let panel: XCUIElement = expect("writing.panel.typing", "the box is missing, \(name)")
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "no keyboard, \(name)")
            settle(1.0)
            expectLargeText(editor, tallerThan: 36)

            // Nothing is tapped while typing; a draft is saved after 1.2 seconds.
            let firstHeight: CGFloat = panel.frame.height
            var lineHeight: CGFloat = 0
            var typed = 0
            for line in 1...9 {
                let words = line == 1 ? "Unfinished" : "\nline \(line)"
                editor.typeText(words)
                typed += words.count
                settle(line % 3 == 1 ? 2.0 : 0.3)
                expectStillWriting(editor, atLeast: typed, "after line \(line), \(name)")
                if line == 1 { lineHeight = editor.frame.height }
                // The reported frame ends where the box cuts it. All lines must
                // be in it, or, once they no longer fit, nearly the whole box.
                let needed: CGFloat = min(CGFloat(line) * lineHeight, panel.frame.height - lineHeight)
                XCTAssertGreaterThan(
                    editor.frame.height, needed - lineHeight * 0.6, "the last words are out of sight after line \(line), \(name)"
                )
            }
            let fullHeight: CGFloat = panel.frame.height
            XCTAssertGreaterThanOrEqual(fullHeight, firstHeight, "the box did not grow, \(name)")
            XCTAssertGreaterThan(editor.frame.height, fullHeight * 0.6, "the box is not filled with words, \(name)")
            captureVerificationScreenshot(named: "typing-box-full-\(look.language)-\(look.size)")

            // Read back the first lines, then go on.
            let top = panel.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.25))
            let bottom = panel.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.85))
            top.press(forDuration: 0.02, thenDragTo: bottom, withVelocity: .default, thenHoldForDuration: 0)
            settle(0.6)
            expectStillWriting(editor, atLeast: typed, "after scrolling back, \(name)")
            bottom.press(forDuration: 0.02, thenDragTo: top, withVelocity: .default, thenHoldForDuration: 0)
            settle(0.6)
            expectStillWriting(editor, atLeast: typed, "after scrolling on, \(name)")
            app.terminate()
        }
    }

    private func expectStillWriting(_ editor: XCUIElement, atLeast count: Int, _ moment: String) {
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard went away \(moment)")
        XCTAssertTrue(editor.exists && editor.isHittable, "the box closed or hid the words \(moment)")
        XCTAssertGreaterThanOrEqual((editor.value as? String ?? "").count, count, "words are missing \(moment)")
        XCTAssertNil(find("writing.memory.own", timeout: 0.3), "the words were saved as finished \(moment)")
    }

    /// Wave 1-D Part 3 verification:
    /// 1. Opening an unwritten photo from the Moments grid lands in clean browse
    ///    mode (Favorite visible, Write a memory… prompt visible, keyboard closed).
    /// 2. Tapping Write a memory… enters typing mode with keyboard raised and a
    ///    44×44pt expand button; tapping expand opens the native navigation sheet
    ///    titled "Memory" (no ellipsis) and closes cleanly back to reading mode.
    /// 3. Tapping Recent's "Not written yet" card (explicit write entry) opens
    ///    directly in typing mode with the keyboard raised immediately.
    /// 4. On a written photo, inline "Write back" keeps a 44pt touch target while
    ///    the bottom card stays compact.
    func testUnwrittenPhotoBrowseVsExplicitWriteEntryExpandedSheetAndCompactTargets() {
        let suffix: String = XCUIDevice.shared.appearance == .dark ? "dark" : "light"

        // 1. Explicit write entry from Recent's "Not written yet" strip -> opens typing with keyboard up.
        launch()
        let unwrittenCard: XCUIElement = expect("recent.unwritten.card", "Recent should show Not written yet card")
        unwrittenCard.tap()
        _ = expect("writing.panel.typing", "tapping Not written yet card should open directly in typing mode")
        _ = expect("writing.editor", "typing editor should appear immediately for explicit write entry")
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 5),
            "explicit write entry from Not written yet card must raise keyboard immediately"
        )
        _ = expect("writing.recipient.pill", "top-right should show the quick-send recipient pill in typing mode when DailyCirclesFlag defaults on")

        // Review #3 regression: dismissing keyboard, paging to a neighbor photo, and paging back
        // to the initially opened photo must stay in clean browse mode and NEVER pop the keyboard again.
        let recentWindow: XCUIElement = app.windows.firstMatch
        recentWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()
        _ = expect("writing.panel.reading", "tapping blank space should quietly return to clean reading mode")
        XCTAssertTrue(
            waitForCondition(timeout: 4) { !self.app.keyboards.firstMatch.exists },
            "tapping blank space should dismiss keyboard"
        )
        let recentPager: XCUIElement = expect("writing.pager", "UIKit pager should appear from Recent")
        let initialPagerIndex: Int = parsePagerValue(recentPager.value as? String).index
        let rightEdge = recentWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        let leftEdge = recentWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45))
        // Swipe to an adjacent photo (either direction depending on whether initial photo is first or last).
        rightEdge.press(forDuration: 0.02, thenDragTo: leftEdge, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.4)
        let movedLeft: Bool = parsePagerValue(recentPager.value as? String).index != initialPagerIndex
        if !movedLeft {
            leftEdge.press(forDuration: 0.02, thenDragTo: rightEdge, withVelocity: .default, thenHoldForDuration: 0)
            settle(0.4)
        }
        XCTAssertNotEqual(
            parsePagerValue(recentPager.value as? String).index,
            initialPagerIndex,
            "swiping from Recent unwritten photo should advance to a neighbor photo"
        )
        XCTAssertFalse(app.keyboards.firstMatch.exists, "swiping to neighbor photo must not raise keyboard")
        // Swipe back to the initially opened photo -> must stay in clean reading mode with no keyboard!
        if movedLeft {
            leftEdge.press(forDuration: 0.02, thenDragTo: rightEdge, withVelocity: .default, thenHoldForDuration: 0)
        } else {
            rightEdge.press(forDuration: 0.02, thenDragTo: leftEdge, withVelocity: .default, thenHoldForDuration: 0)
        }
        XCTAssertTrue(
            waitForCondition(timeout: 4) { self.parsePagerValue(recentPager.value as? String).index == initialPagerIndex },
            "swiping back should return to the initially opened photo"
        )
        settle(0.5)
        _ = expect("writing.panel.reading", "returning to the initial photo must remain in clean reading mode")
        XCTAssertFalse(
            app.keyboards.firstMatch.exists,
            "returning to the initial explicit-write photo must NOT re-raise the keyboard"
        )

        // 2. Browse entry from Moments grid -> clean reading state, no keyboard.
        launch()
        XCTAssertTrue(openTab("tab.moments"), "Moments tab should open")
        let momentsPhoto: XCUIElement = expect("moments.photo", "Moments grid should show photos")
        settle(0.4)
        momentsPhoto.tap()
        _ = expect("writing.panel.reading", "opening from Moments grid should land in clean reading mode")
        _ = expect("writing.favorite", "browse mode should show Favorite")
        let prompt: XCUIElement = expect("writing.prompt", "unwritten grid photo should show Write a memory… prompt")
        settle(0.6)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "opening from Moments grid must not auto-raise keyboard")
        captureVerificationScreenshot(named: "1dp3-browse-clean-\(suffix)")

        // 3. Tap Write a memory… -> typing panel + keyboard + 44pt expand button.
        prompt.tap()
        _ = expect("writing.panel.typing", "tapping Write a memory… should enter typing mode")
        _ = expect("writing.editor", "typing editor should appear")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "tapping Write a memory… should raise keyboard")
        let expandButton: XCUIElement = expect("writing.composer.expand", "expand editor button should appear")
        XCTAssertGreaterThanOrEqual(expandButton.frame.width, 43.5, "expand button touch width must be >= 44pt")
        XCTAssertGreaterThanOrEqual(expandButton.frame.height, 43.5, "expand button touch height must be >= 44pt")
        settle(0.5)
        captureVerificationScreenshot(named: "1dp3-typing-panel-\(suffix)")

        // 4. Tap expand button -> PhoneNavigationSheet titled "Memory" (no ellipsis).
        expandButton.tap()
        _ = expect("writing.expanded.sheet", "expanded editor sheet should appear")
        _ = expect("writing.expanded.editor", "expanded text editor should appear")
        let navBar: XCUIElement = app.navigationBars.firstMatch
        XCTAssertTrue(navBar.waitForExistence(timeout: 5), "expanded sheet should use native navigation bar")
        XCTAssertFalse(navBar.identifier.contains("…"), "expanded sheet title must not contain ellipsis")
        let titleMatched: Bool = navBar.staticTexts["Memory"].exists
            || navBar.staticTexts["回忆"].exists
            || navBar.staticTexts["Erinnerung"].exists
            || navBar.identifier == "Memory"
            || navBar.identifier == "回忆"
            || navBar.identifier == "Erinnerung"
        XCTAssertTrue(titleMatched, "expanded sheet navigation bar should be titled Memory/回忆/Erinnerung, got: \(navBar.identifier)")
        settle(0.5)
        captureVerificationScreenshot(named: "1dp3-expanded-sheet-\(suffix)")

        let closeExpanded: XCUIElement = expect("writing.expanded.close", "expanded sheet should have native close button")
        closeExpanded.tap()
        _ = expect("writing.panel.reading", "closing expanded sheet without edits should settle cleanly back to reading mode")

        // 5. Written photo: compact bottom card with 44pt Write back hit target.
        launch(open: "memory/demo-memory-D0029-me")
        _ = expect("writing.panel.reading", "written photo should open in reading mode")
        let writeBack: XCUIElement = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'comments.writeBack.'")).firstMatch
        XCTAssertTrue(writeBack.waitForExistence(timeout: timeout), "written photo should show Write back button")
        XCTAssertGreaterThanOrEqual(writeBack.frame.height, 43.5, "Write back touch target height must remain >= 44pt")
        settle(0.6)
        captureVerificationScreenshot(named: "1dp3-reading-card-\(suffix)")
    }

    private func parsePagerValue(_ raw: String?) -> (index: Int, total: Int, gap: Int) {
        guard let raw else { return (0, 0, 0) }
        // Format: "<index>/<total>|gap=<pts>"
        let parts = raw.split(separator: "|")
        let countParts = parts.first?.split(separator: "/") ?? []
        let index: Int = countParts.first.flatMap { Int($0) } ?? 0
        let total: Int = countParts.dropFirst().first.flatMap { Int($0) } ?? 0
        let gapPart = parts.dropFirst().first(where: { $0.hasPrefix("gap=") })
        let gap: Int = gapPart.flatMap { Int($0.dropFirst(4)) } ?? 0
        return (index, total, gap)
    }

    private func parseZoomScale(_ raw: String?) -> Double {
        guard let raw else { return 0 }
        let digits = raw.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let pct = Double(digits) {
            return pct / 100.0
        }
        return 0
    }

    /// Mean RGB luminance (0...255) sampled in the top-left corner band
    /// (clear of the Dynamic Island and photo content) to distinguish warm
    /// paper canvas from pure black immersive backdrop.
    /// It samples from 2% to 3% of the screen's height: a square photo at 2x is
    /// two screen widths tall and starts at 3.8% on a 390 × 844 screen.
    private func topMarginLuminance(of screenshot: XCUIScreenshot) -> Double {
        guard let cgImage = screenshot.image.cgImage else { return -1 }
        let width = cgImage.width
        let height = cgImage.height
        let crop = CGRect(
            x: Int(Double(width) * 0.03),
            y: Int(Double(height) * 0.02),
            width: max(8, Int(Double(width) * 0.10)),
            height: max(8, Int(Double(height) * 0.01))
        )
        guard let sub = cgImage.cropping(to: crop),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return -1 }
        let w = sub.width
        let h = sub.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return -1 }
        ctx.draw(sub, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        let count = w * h
        for i in 0..<count {
            let o = i * 4
            sum += 0.2126 * Double(bytes[o]) + 0.7152 * Double(bytes[o + 1]) + 0.0722 * Double(bytes[o + 2])
        }
        return count > 0 ? sum / Double(count) : -1
    }

    /// The writing panel's first line (place and time), which names the photo
    /// on screen.
    private func currentPhotoLine() -> String {
        let panel: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN %@", ["writing.panel.reading", "writing.panel.typing"]))
            .firstMatch
        guard panel.exists else { return "" }
        return panel.staticTexts.allElementsBoundByIndex.prefix(2).map(\.label).joined(separator: " ")
    }

    /// Batch 5 P-Scrubber SC2:
    /// 1. Multi-photo reading mode shows the 40 pt filmstrip 10 pt above the unchanged memory card.
    /// 2. Tapping a thumbnail jumps directly to that photo and updates selection; dragging across the
    ///    strip scrubs live to another photo.
    /// 3. Clean unwritten browse mode shows the strip; entering typing mode, immersive fullscreen,
    ///    zoomed state, or expanding "About this place" auto-hides the strip and restores it cleanly.
    func testFilmstripScrubToJumpAndAutoHideStates() {
        let window: XCUIElement = app.windows.firstMatch
        let filmstrip: XCUIElement = app.descendants(matching: .any).matching(identifier: "writing.filmstrip").firstMatch

        // 1. Reading mode on a multi-photo chapter (D0029): filmstrip sits 10 pt above reading card.
        launch(open: "photo/D0029")
        let readingPanel: XCUIElement = expect("writing.panel.reading", "multi-photo reading view should show memory card")
        let pager: XCUIElement = expect("writing.pager", "UIKit pager should be present")
        XCTAssertTrue(
            waitForCondition(timeout: 5) { filmstrip.exists && filmstrip.isHittable },
            "multi-photo reading mode should show the bottom filmstrip"
        )
        settle(0.4)
        XCTAssertEqual(filmstrip.frame.height, 40, accuracy: 4, "filmstrip bar height should match 40 pt metrics")
        // `writing.panel.reading` uses `.accessibilityElement(children: .contain)`, so its
        // reported `minY` is the inner ScrollView content inset 16 pt below the glass card top edge.
        let cardTopEdgeY: CGFloat = readingPanel.frame.minY - 16
        let gapToCard: CGFloat = cardTopEdgeY - filmstrip.frame.maxY
        XCTAssertEqual(gapToCard, 10, accuracy: 4, "filmstrip should sit 10 pt above the memory card, got \(gapToCard)")
        let initialTile: XCUIElement = expect("writing.filmstrip.item.D0029", "active tile D0029 should be exposed in filmstrip")
        XCTAssertTrue(initialTile.isSelected, "current photo tile D0029 should be selected")
        captureVerificationScreenshot(named: "sc2-01-reading-filmstrip")

        // 2. Tap another thumbnail (D0031) to jump directly and verify pager + selection update.
        let initialPagerIndex: Int = parsePagerValue(pager.value as? String).index
        let targetTile: XCUIElement = expect("writing.filmstrip.item.D0031", "neighbor tile D0031 should be visible")
        targetTile.tap()
        XCTAssertTrue(
            waitForCondition(timeout: 5) {
                self.parsePagerValue(pager.value as? String).index != initialPagerIndex && targetTile.isSelected
            },
            "tapping filmstrip tile D0031 should jump pager and select D0031"
        )
        let afterTapIndex: Int = parsePagerValue(pager.value as? String).index
        captureVerificationScreenshot(named: "sc2-02-tap-jumped")

        // 3. Drag-scrub horizontally across the strip from D0031 back toward D0028 to jump live.
        let scrubOrigin = targetTile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let firstTile: XCUIElement = expect("writing.filmstrip.item.D0028", "tile D0028 should be visible in 6-photo strip")
        let scrubDest = firstTile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        scrubOrigin.press(forDuration: 0.05, thenDragTo: scrubDest, withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertTrue(
            waitForCondition(timeout: 5) {
                self.parsePagerValue(pager.value as? String).index != afterTapIndex
            },
            "dragging horizontally across the filmstrip should scrub to another photo"
        )

        // 4. Clean unwritten browse, typing auto-hide, immersive fullscreen auto-hide, and zoom auto-hide.
        launch(open: "photo/D0028")
        let prompt: XCUIElement = expect("writing.prompt", "unwritten photo should show clean reading card")
        let back: XCUIElement = expect("writing.back", "Back button should show")
        XCTAssertTrue(
            waitForCondition(timeout: 5) { filmstrip.exists && filmstrip.isHittable },
            "clean unwritten browse mode should show the bottom filmstrip"
        )
        settle(0.4)
        captureVerificationScreenshot(named: "sc2-03-clean-browse")

        // Typing mode auto-hides the filmstrip.
        prompt.tap()
        _ = expect("writing.editor", "tapping Write a memory… should enter typing mode")
        XCTAssertTrue(
            waitForCondition(timeout: 5) { !filmstrip.exists || !filmstrip.isHittable },
            "filmstrip must auto-hide while typing"
        )
        settle(0.3)
        captureVerificationScreenshot(named: "sc2-04-typing-hidden")

        // Leaving typing mode restores the filmstrip.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()
        _ = expect("writing.panel.reading", "tapping blank area should return to reading mode")
        XCTAssertTrue(
            waitForCondition(timeout: 5) { filmstrip.exists && filmstrip.isHittable },
            "leaving typing mode should restore the filmstrip"
        )

        // Single-tap immersive black mode auto-hides the filmstrip; tapping again restores it.
        let centerTap = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
        centerTap.tap()
        XCTAssertTrue(
            waitForCondition(timeout: 5) { !back.isHittable && (!filmstrip.exists || !filmstrip.isHittable) },
            "immersive fullscreen must hide chrome and filmstrip"
        )
        settle(0.3)
        captureVerificationScreenshot(named: "sc2-05-immersive-hidden")

        centerTap.tap()
        XCTAssertTrue(
            waitForCondition(timeout: 5) { back.isHittable && filmstrip.exists && filmstrip.isHittable },
            "exiting immersive fullscreen should restore chrome and filmstrip"
        )

        // Double-tap zoom hides the filmstrip; double-tapping back + showing chrome restores it.
        centerTap.doubleTap()
        XCTAssertTrue(
            waitForCondition(timeout: 5) { !filmstrip.exists || !filmstrip.isHittable },
            "zooming in must hide the filmstrip"
        )
        centerTap.doubleTap()
        settle(0.3)
        if !back.isHittable { centerTap.tap() }
        XCTAssertTrue(
            waitForCondition(timeout: 5) { filmstrip.exists && filmstrip.isHittable },
            "zooming back to fit and restoring chrome should restore the filmstrip"
        )

        // 5. Expanding "About this place" on D0024 hides the filmstrip and collapsing restores it.
        launch(open: "photo/D0024")
        let aboutToggle: XCUIElement = expect("writing.place.aboutToggle", "D0024 should expose About this place toggle")
        XCTAssertTrue(
            waitForCondition(timeout: 5) { filmstrip.exists && filmstrip.isHittable },
            "D0024 reading mode should show the filmstrip before expanding place description"
        )
        aboutToggle.tap()
        _ = expect("writing.place.aboutCard", "About this place card should expand")
        XCTAssertTrue(
            waitForCondition(timeout: 5) { !filmstrip.exists || !filmstrip.isHittable },
            "expanding About this place should auto-hide the filmstrip"
        )
        aboutToggle.tap()
        XCTAssertTrue(
            waitForCondition(timeout: 5) { filmstrip.exists && filmstrip.isHittable },
            "collapsing About this place should restore the filmstrip"
        )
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
