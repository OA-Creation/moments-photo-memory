import XCTest

/// UI tests for the iPhone Recent tab:
/// - Stage 1 (mock-up A2): "What's new", "Not written yet", opening a photo
///   from either section, and empty/unshared states on synthetic data.
/// - Stage 2 (mock-ups A1, B4, C4, C5): collapsed people filter, day-grouped collage with
///   `+3` overflow and chapter chip navigation, "Write about this day…", and
///   the `.limited` / `.denied` Photos permission states.
final class RecentUITests: PhoneUITestCase {
    func testRecentHeldSharePhotosCanBeDiscardedAfterConfirmation() {
        let previousAppearance = XCUIDevice.shared.appearance
        defer { XCUIDevice.shared.appearance = previousAppearance }
        XCUIDevice.shared.appearance = .light
        launch(language: "zh-Hans", more: ["-MomentsPhoneHeldShareInboxUITest"])
        expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        _ = expect("recent.heldShare.banner", "the held share photos banner did not appear")
        expect("recent.heldShare.import", "the import action did not appear")
        let discardAction = expect("recent.heldShare.discard", "the discard action did not appear")
        let bannerShot = XCTAttachment(screenshot: app.screenshot())
        bannerShot.name = "recent-held-share-banner"
        bannerShot.lifetime = .keepAlways
        add(bannerShot)
        XCUIDevice.shared.appearance = .dark
        settle(0.3)
        let darkBannerShot = XCTAttachment(screenshot: app.screenshot())
        darkBannerShot.name = "recent-held-share-banner-dark"
        darkBannerShot.lifetime = .keepAlways
        add(darkBannerShot)
        XCUIDevice.shared.appearance = .light
        settle(0.3)
        discardAction.tap()

        let confirmation = app.sheets.buttons["丢弃"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: timeout), "discard should require the native confirmation dialog")
        let confirmationShot = XCTAttachment(screenshot: app.screenshot())
        confirmationShot.name = "recent-held-share-discard-confirmation"
        confirmationShot.lifetime = .keepAlways
        add(confirmationShot)
        confirmation.tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.heldShare.banner").firstMatch.waitForNonExistence(timeout: timeout),
            "the banner should disappear after the held inbox batch is discarded"
        )
    }

    func testRecentShowsWhatsNewAndUnwrittenAndOpensPhoto() {
        launch()
        expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        _ = expect(
            "recent.daily.card",
            "Recent daily preview card should appear by default when DailyCirclesFlag is on"
        )
        expect("recent.whatsNew.card", "the What's new card did not appear")
        expect("recent.unwritten.heading", "the Not written yet heading did not appear")

        let firstUpdate: XCUIElement = expect("recent.update", "no update row appeared in What's new")
        firstUpdate.tap()
        expect("writing.memory.opened", "tapping an update row did not open its memory on the photo page")

        let backButton: XCUIElement = expect("writing.back", "back button missing on the photo page")
        backButton.tap()

        let unwrittenCard: XCUIElement = expect("recent.unwritten.card", "no unwritten chapter card appeared")
        unwrittenCard.tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.whatsNew.card").firstMatch
                .waitForNonExistence(timeout: timeout),
            "tapping an unwritten card did not navigate away from Recent to the writing page"
        )
        _ = expect("writing.back", "back button missing after opening an unwritten photo")
    }

    /// Explicit regression guard for PR #644: verifies both WritingPage keyboard
    /// paths (auto-focused comment reply from a Recent update and manually
    /// focused memory editor on an unwritten photo) keep `writing.back` inside
    /// the top safe area and hittable, keep the focused input above the full
    /// software keyboard, and allow tapping Back while the keyboard is up.
    func testWritingKeyboardsKeepBackButtonReachableAndInputsAboveKeyboard() {
        launch()
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")

        // 1. Comment reply auto-focus path (`focusedCommentTarget != nil`).
        let firstUpdate: XCUIElement = expect("recent.update", "no update row appeared in What's new")
        firstUpdate.tap()
        _ = expect("writing.memory.opened", "tapping an update row did not open its memory on the photo page")

        let replyKeyboard: XCUIElement = app.keyboards.firstMatch
        XCTAssertTrue(
            replyKeyboard.waitForExistence(timeout: 5),
            "opening a partner update from Recent should raise the software keyboard for the reply composer"
        )
        settle(0.4)

        let replyBackButton: XCUIElement = expect("writing.back", "back button missing while comment reply keyboard is up")
        XCTAssertTrue(
            replyBackButton.isHittable,
            "writing.back must remain hittable while the comment reply keyboard is visible (frame=\(replyBackButton.frame))"
        )
        XCTAssertGreaterThanOrEqual(
            replyBackButton.frame.minY,
            0,
            "writing.back must stay inside the top safe area while the comment reply keyboard is visible (frame=\(replyBackButton.frame))"
        )

        let composerField: XCUIElement = expect("comments.composer.field", "comment reply field missing on notification arrival")
        let replyKeyboardTopY: CGFloat = softwareKeyboardTopY(for: replyKeyboard)
        XCTAssertTrue(
            composerField.isHittable,
            "comments.composer.field must remain hittable above the software keyboard (frame=\(composerField.frame), keyboardTopY=\(replyKeyboardTopY))"
        )
        XCTAssertLessThanOrEqual(
            composerField.frame.maxY,
            replyKeyboardTopY + 1,
            "comments.composer.field must stay above the software keyboard (composerMaxY=\(composerField.frame.maxY), keyboardTopY=\(replyKeyboardTopY))"
        )

        replyBackButton.tap()
        _ = expect("recent.whatsNew.card", "tapping writing.back while the comment reply keyboard is up did not return to Recent")

        // 2. Memory writing editor focus path (`isEditorFocused == true`).
        let unwrittenCard: XCUIElement = expect("recent.unwritten.card", "no unwritten chapter card appeared after returning to Recent")
        unwrittenCard.tap()

        let memoryEditor: XCUIElement = expect("writing.editor", "opening an unwritten photo from Recent should show the memory editor")
        memoryEditor.tap()

        let editorKeyboard: XCUIElement = app.keyboards.firstMatch
        XCTAssertTrue(
            editorKeyboard.waitForExistence(timeout: 5),
            "tapping writing.editor should raise the software keyboard"
        )
        settle(0.4)

        let editorBackButton: XCUIElement = expect("writing.back", "back button missing while memory editor keyboard is up")
        XCTAssertTrue(
            editorBackButton.isHittable,
            "writing.back must remain hittable while the memory editor keyboard is visible (frame=\(editorBackButton.frame))"
        )
        XCTAssertGreaterThanOrEqual(
            editorBackButton.frame.minY,
            0,
            "writing.back must stay inside the top safe area while the memory editor keyboard is visible (frame=\(editorBackButton.frame))"
        )

        let editorKeyboardTopY: CGFloat = softwareKeyboardTopY(for: editorKeyboard)
        XCTAssertTrue(
            memoryEditor.isHittable,
            "writing.editor must remain hittable above the software keyboard (frame=\(memoryEditor.frame), keyboardTopY=\(editorKeyboardTopY))"
        )
        XCTAssertLessThanOrEqual(
            memoryEditor.frame.maxY,
            editorKeyboardTopY + 1,
            "writing.editor must stay above the software keyboard (editorMaxY=\(memoryEditor.frame.maxY), keyboardTopY=\(editorKeyboardTopY))"
        )

        editorBackButton.tap()
        _ = expect("recent.unwritten.card", "tapping writing.back while the memory editor keyboard is up did not return to Recent")
    }

    func testRecentEmptyAndNotSharedStates() {
        launch(scenario: "empty")
        expect("recent.empty", "empty library did not show the Recent empty state")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.whatsNew.card").firstMatch.exists,
            "empty library should not show What's new"
        )

        app.terminate()
        launch(scenario: "notShared")
        expect("chapters.noShared", "unshared phone did not show the no-shared-chapters view on Recent")
    }

    func testRecentStage2ShowsCollapsedPeopleFilterDayCollageOverflowAndOpensChapter() {
        launch(scenario: "threeChapters", more: ["-MomentsPhonePhotosAccess", "authorized"])
        expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.people.strip").firstMatch.exists,
            "Recent people should be collapsed by default"
        )
        let filterButton: XCUIElement = expect("recent.people.filter.open", "people filter button did not appear")
        XCTAssertEqual(filterButton.label, "Filter", "unfiltered Recent should show the plain Filter label")
        filterButton.tap()
        _ = expect("recent.people.filter.sheet", "people filter sheet did not open")
        expect("recent.people.strip", "people strip did not appear inside the filter sheet")
        expect("recent.people.all", "trailing 'N people / All' tile did not appear in the people strip")
        expect("recent.people.filter.close", "filter sheet close button did not appear").tap()
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.photos.limited").firstMatch.exists,
            "limited Photos banner must not appear when access is authorized"
        )

        scrollToElement("recent.day.overflow")
        expect("recent.day.overflow", "expected +N overflow badge on a day with more than 3 photos")

        scrollToElement("recent.day.chapterChip")
        let chapterChip: XCUIElement = expect("recent.day.chapterChip", "expected chapter glass chip on a day belonging to a chapter")
        chapterChip.tap()
        XCTAssertTrue(
            app.navigationBars[rootTitle(for: "tab.recent")].firstMatch
                .waitForNonExistence(timeout: timeout),
            "tapping the chapter glass chip did not navigate to the chapter page"
        )
    }

    func testRecentPeopleFilterPanelSelectionAndClearing() {
        launch(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "authorized"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.people.strip").firstMatch.exists,
            "people row should be hidden until Filter is opened"
        )

        let filterButton: XCUIElement = expect("recent.people.filter.open", "people filter button did not appear")
        XCTAssertEqual(filterButton.label, "Filter", "Recent should show Filter with no active person")
        XCTAssertEqual(
            app.descendants(matching: .any).matching(identifier: "recent.day.heading").count,
            2,
            "synthetic photos should show two day groups before filtering"
        )

        filterButton.tap()
        _ = expect("recent.people.filter.sheet", "people filter panel did not open")
        let robin: XCUIElement = expect("recent.people.avatar.synth-person-3", "synthetic Robin avatar missing from the filter panel")
        XCTAssertGreaterThan(
            app.buttons["recent.people.filter.close"].firstMatch.frame.minY,
            app.windows.firstMatch.frame.midY,
            "the people panel should be a short sheet that fits the row, not a full-height one"
        )
        attachScreen("recent-people-filter-panel")
        robin.tap()

        let activeFilter: XCUIElement = expect("recent.people.filter.open", "Filter button disappeared after selecting Robin")
        XCTAssertEqual(activeFilter.label, "Filter (1)", "one selected person should be reflected in the toolbar")
        XCTAssertEqual(activeFilter.value as? String, "Robin", "VoiceOver should hear who is selected")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.people.filter.sheet").firstMatch
                .waitForNonExistence(timeout: timeout),
            "choosing a person should close the filter panel"
        )
        let filteredHeadings = app.descendants(matching: .any).matching(identifier: "recent.day.heading")
        XCTAssertEqual(filteredHeadings.count, 1, "Robin's synthetic photos should narrow Recent to one day")
        XCTAssertTrue(filteredHeadings.firstMatch.label.contains("3 photos"), "the filtered day should show only Robin's three photos")

        // Selecting the same person again clears the filter.
        activeFilter.tap()
        _ = expect("recent.people.filter.sheet", "filter panel did not reopen for clearing")
        expect("recent.people.avatar.synth-person-3", "selected Robin avatar missing from the filter panel").tap()
        let clearedFilter: XCUIElement = expect("recent.people.filter.open", "Filter button disappeared after clearing Robin")
        XCTAssertEqual(clearedFilter.label, "Filter", "reselecting the same person should clear the active filter")
        XCTAssertEqual(
            app.descendants(matching: .any).matching(identifier: "recent.day.heading").count,
            2,
            "reselecting the same person should restore both day groups"
        )

        // The selected All tile also clears an active filter and closes the panel.
        clearedFilter.tap()
        _ = expect("recent.people.filter.sheet", "filter panel did not open for the All clear action")
        expect("recent.people.avatar.synth-person-3", "Robin avatar missing before the All clear action").tap()
        expect("recent.people.filter.open", "Filter button disappeared after selecting Robin again").tap()
        _ = expect("recent.people.filter.sheet", "filter panel did not reopen for the All clear action")
        expect("recent.people.all", "All tile missing in the filter panel").tap()
        let allClearedFilter: XCUIElement = expect("recent.people.filter.open", "Filter button disappeared after selecting All")
        XCTAssertEqual(allClearedFilter.label, "Filter", "All should clear the active person filter")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.people.filter.sheet").firstMatch
                .waitForNonExistence(timeout: timeout),
            "selecting All while a person is active should close the panel"
        )
    }

    func testRecentPeopleFilterButtonIsHiddenWithoutPeople() {
        launch(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "authorized", "-MomentsPhoneNoRecentPeople"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        _ = expect("recent.days.list", "day-grouped photos did not appear in stage 2")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.people.filter.open").firstMatch.exists,
            "Recent should not offer a people filter when there are no visible people"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.people.filter.sheet").firstMatch.exists,
            "Recent should not show an empty people filter panel"
        )
    }

    func testRecentStage2WriteDaySavesMemory() {
        launch(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "authorized", "-MomentsPhoneNoRecentPeople"])
        expect("recent.days.list", "day-grouped photos did not appear in stage 2")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.people.strip").firstMatch.exists,
            "people strip should hide cleanly when there are no people"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.people.filter.open").firstMatch.exists,
            "people filter button should stay hidden when there are no people"
        )

        let writeButton: XCUIElement = expect("recent.day.writeButton", "Write about this day button did not appear")
        writeButton.tap()

        _ = expect("recent.writeDay.photos", "day photos preview strip did not stay visible in Write Day sheet")
        let editor: XCUIElement = expect("recent.writeDay.editor", "Write Day text editor did not appear")
        editor.tap()
        editor.typeText("Synthetic sunny harbor walk.")

        let done: XCUIElement = expect("recent.writeDay.done", "Done button missing in Write Day sheet")
        done.tap()

        let saved: XCUIElement = expect("recent.day.savedMemory", "saved single-day memory did not appear below the day card")
        XCTAssertTrue(
            saved.label.contains("Synthetic sunny harbor walk."),
            "saved day memory should show the written words, got: \(saved.label)"
        )
    }

    func testRecentStage2WriteDayCloseAsksWhenUnsavedAndDismissesWhenUnchanged() {
        launch(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "authorized", "-MomentsPhoneNoRecentPeople"])
        expect("recent.days.list", "day-grouped photos did not appear in stage 2")

        // 1. Unchanged sheet closes immediately without asking.
        expect("recent.day.writeButton", "Write about this day button did not appear").tap()
        _ = expect("recent.writeDay.editor", "Write Day text editor did not appear")
        expect("recent.writeDay.close", "Close button missing in Write Day sheet").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.writeDay.editor").firstMatch
                .waitForNonExistence(timeout: timeout),
            "closing an unchanged Write Day sheet should dismiss immediately"
        )

        // 2. Typing unsaved text and tapping Close asks a light native question.
        expect("recent.day.writeButton", "Write about this day button did not reappear").tap()
        let editor: XCUIElement = expect("recent.writeDay.editor", "Write Day text editor did not reappear")
        editor.tap()
        editor.typeText("Sunset walk by the pier.")
        expect("recent.writeDay.close", "Close button missing in Write Day sheet").tap()

        let saveChoice: XCUIElement = expect("recent.writeDay.confirmSave", "closing with unsaved text should offer Save Draft")
        XCTAssertTrue(saveChoice.exists)
        _ = expect("recent.writeDay.confirmDiscard", "closing with unsaved text should offer Discard")

        // Dismiss the light question (tapping Keep Writing when shown or outside
        // the floating Liquid Glass confirmation popover) to return to the draft.
        let keepWriting: XCUIElement = app.buttons["Keep Writing"].firstMatch
        if keepWriting.exists {
            keepWriting.tap()
        } else {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        }
        _ = expect("recent.writeDay.editor", "dismissing the question should return to the editor")

        // 3. Choosing Discard closes without saving the unsaved text.
        expect("recent.writeDay.close", "Close button missing in Write Day sheet").tap()
        let discard: XCUIElement = expect("recent.writeDay.confirmDiscard", "Discard choice missing from close confirmation")
        discard.tap()

        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.writeDay.editor").firstMatch
                .waitForNonExistence(timeout: timeout),
            "tapping Discard should dismiss the Write Day sheet"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.day.savedMemory").firstMatch.exists,
            "discarded draft must not appear as a saved day memory"
        )
    }

    func testRecentStage2WriteDayHidesJournalSuggestionsWhenUnavailable() {
        XCUIDevice.shared.appearance = .light
        launch(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "authorized", "-MomentsPhoneNoRecentPeople"])
        expect("recent.days.list", "day-grouped photos did not appear in stage 2")

        expect("recent.day.writeButton", "Write about this day button did not appear").tap()
        _ = expect("recent.writeDay.editor", "Write Day text editor did not appear")

        // On simulator / unavailable environments, the Journaling Suggestions entry
        // must be completely hidden so there is never a dead button or crash.
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.writeDay.journalSuggestions").firstMatch.exists,
            "Journaling Suggestions entry must stay hidden when unavailable on simulator"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.writeDay.journalHint").firstMatch.exists,
            "Journaling Suggestions hint must not appear when unavailable"
        )
        attachScreen("p24-hidden-unavailable-light")

        expect("recent.writeDay.close", "Close button missing in Write Day sheet").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.writeDay.editor").firstMatch
                .waitForNonExistence(timeout: timeout),
            "closing unchanged Write Day sheet should dismiss cleanly"
        )
    }

    func testRecentStage2WriteDayJournalSuggestionPreviewPrefillsWithoutAutoSaving() {
        XCUIDevice.shared.appearance = .light
        defer { XCUIDevice.shared.appearance = .light }

        launch(
            scenario: "empty",
            more: [
                "-MomentsPhonePhotosAccess", "authorized",
                "-MomentsPhoneNoRecentPeople",
                "-MomentsPhonePreviewJournalSuggestions"
            ]
        )
        expect("recent.days.list", "day-grouped photos did not appear in stage 2")

        expect("recent.day.writeButton", "Write about this day button did not appear").tap()
        let editor: XCUIElement = expect("recent.writeDay.editor", "Write Day text editor did not appear")
        let entry: XCUIElement = expect(
            "recent.writeDay.journalSuggestions",
            "Journaling Suggestions preview entry did not appear"
        )
        attachScreen("p24-entry-visible-light")
        entry.tap()

        _ = expect("recent.writeDay.journalHint", "applied suggestion hint did not appear after picking a suggestion")
        attachScreen("p24-prefilled-draft-light")
        XCUIDevice.shared.appearance = .dark
        attachScreen("p24-prefilled-draft-dark")
        XCUIDevice.shared.appearance = .light

        let editorText: String = (editor.value as? String) ?? ""
        XCTAssertTrue(
            editorText.contains("Afternoon walk by the harbor"),
            "picking a suggestion should prefill the editable editor, got: \(editorText)"
        )

        // Closing after prefill must ask before discarding and never auto-save.
        expect("recent.writeDay.close", "Close button missing in Write Day sheet").tap()
        let discard: XCUIElement = expect("recent.writeDay.confirmDiscard", "Discard choice missing after suggestion prefill")
        discard.tap()

        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.writeDay.editor").firstMatch
                .waitForNonExistence(timeout: timeout),
            "tapping Discard should dismiss the Write Day sheet"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.day.savedMemory").firstMatch.exists,
            "discarded suggestion prefill must never auto-save as a day memory"
        )
    }

    private func attachScreen(_ name: String) {
        settle(0.4)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shotsDir = ProcessInfo.processInfo.environment["IT1_SHOTS_DIR"], !shotsDir.isEmpty {
            let directory = URL(fileURLWithPath: shotsDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? XCUIScreen.main.screenshot().pngRepresentation.write(
                to: directory.appendingPathComponent("\(name).png")
            )
        }
    }

    func testRecentStage2PhotosLimitedBannerShowsActionsAndSelectedPhotos() {
        launch(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "limited", "-MomentsPhoneLimitedCount", "4"])
        expect("recent.photos.limited", "limited Photos notice did not appear")
        expect("recent.photos.limited.allowAll", "Allow All Photos button missing from limited notice")
        expect("recent.photos.limited.chooseMore", "Choose More button missing from limited notice")
        expect("recent.days.list", "chosen photos should still render grouped by day under the limited notice")
    }

    func testRecentStage2PhotosDeniedShowsGuidanceWhileKeepingWhatsNew() {
        launch(scenario: "threeChapters", more: ["-MomentsPhonePhotosAccess", "denied"])
        expect("recent.whatsNew.card", "What's new should stay visible when local Photos access is denied")
        scrollToElement("recent.photos.denied")
        expect("recent.photos.denied", "denied Photos guidance card did not appear")
        expect("recent.photos.denied.openSettings", "Allow in Settings button missing from denied guidance")
    }

    func testRecentStage2PhotosSoftPromptAppearsBeforeRequestAndLoadsOnTap() {
        launch(scenario: "threeChapters", more: ["-MomentsPhonePhotosAccess", "notDetermined"])
        expect("recent.whatsNew.card", "What's new should stay visible before Photos access is requested")
        scrollToElement("recent.photos.softPrompt")
        expect("recent.photos.softPrompt", "soft-prompt Photos card did not appear when authorization is notDetermined")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.days.list").firstMatch.exists,
            "local photos must not load before the user taps the soft-prompt button"
        )

        let allowButton: XCUIElement = expect("recent.photos.softPrompt.allow", "View My Recent Photos button missing from soft-prompt card")
        allowButton.tap()

        expect("recent.days.list", "tapping the soft-prompt button should request access and load day-grouped photos")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.photos.softPrompt").firstMatch
                .waitForNonExistence(timeout: timeout),
            "soft-prompt card should disappear once Photos access is granted"
        )
    }

    func testWritingPopBackToRecentHasZeroPostPopJump() {
        launch()
        let title: XCUIElement = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        // Tap a What's new update row (already visible inside the initial viewport above the fold even
        // with the daily preview card shown by default) so XCUITest does not auto-scroll Recent and
        // collapse the large title before pushing WritingPage.
        let updateRow: XCUIElement = expect("recent.update", "no update row appeared in What's new")
        settle(0.6)

        let beforeTitleMinY: CGFloat = title.frame.minY
        let beforeCardMinY: CGFloat = updateRow.frame.minY

        // 1. Push WritingPage from Recent and pop back via interactive left-edge swipe.
        updateRow.tap()
        let writingBackSwipe: XCUIElement = expect("writing.back", "tapping Recent update did not open WritingPage")
        settle(0.5)

        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame
        let edgeStart = window.coordinate(withNormalizedOffset: CGVector(dx: 8.0 / max(windowFrame.width, 1), dy: 0.35))
        let edgeEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.35))
        edgeStart.press(forDuration: 0.02, thenDragTo: edgeEnd, withVelocity: .default, thenHoldForDuration: 0)

        XCTAssertTrue(
            writingBackSwipe.waitForNonExistence(timeout: timeout),
            "left-edge swipe did not dismiss WritingPage back to Recent"
        )
        let returnedTitleSwipe: XCUIElement = expectRootTitle(for: "tab.recent", "Recent title did not reappear after swipe pop")
        let returnedCardSwipe: XCUIElement = expect("recent.update", "Recent update row did not reappear after swipe pop")
        let swipeImmediateTitleMinY: CGFloat = returnedTitleSwipe.frame.minY
        let swipeImmediateCardMinY: CGFloat = returnedCardSwipe.frame.minY

        settle(0.25)
        let swipe250TitleMinY: CGFloat = returnedTitleSwipe.frame.minY
        let swipe250CardMinY: CGFloat = returnedCardSwipe.frame.minY

        settle(0.35)
        let swipeSettledTitleMinY: CGFloat = returnedTitleSwipe.frame.minY
        let swipeSettledCardMinY: CGFloat = returnedCardSwipe.frame.minY

        XCTAssertEqual(
            beforeTitleMinY, swipeImmediateTitleMinY, accuracy: 0.5,
            "Recent title minY shifted immediately after swipe pop (before=\(beforeTitleMinY), immediate=\(swipeImmediateTitleMinY))"
        )
        XCTAssertEqual(
            swipeImmediateTitleMinY, swipe250TitleMinY, accuracy: 0.5,
            "Recent title minY jumped at +250ms after swipe pop (immediate=\(swipeImmediateTitleMinY), +250ms=\(swipe250TitleMinY))"
        )
        XCTAssertEqual(
            swipeImmediateTitleMinY, swipeSettledTitleMinY, accuracy: 0.5,
            "Recent title minY jumped at +600ms after swipe pop (immediate=\(swipeImmediateTitleMinY), settled=\(swipeSettledTitleMinY))"
        )
        XCTAssertEqual(
            beforeCardMinY, swipeImmediateCardMinY, accuracy: 0.5,
            "Recent card minY shifted immediately after swipe pop (before=\(beforeCardMinY), immediate=\(swipeImmediateCardMinY))"
        )
        XCTAssertEqual(
            swipeImmediateCardMinY, swipe250CardMinY, accuracy: 0.5,
            "Recent card minY jumped at +250ms after swipe pop"
        )
        XCTAssertEqual(
            swipeImmediateCardMinY, swipeSettledCardMinY, accuracy: 0.5,
            "Recent card minY jumped at +600ms after swipe pop"
        )

        // 2. Push WritingPage again and pop back via Back button tap.
        returnedCardSwipe.tap()
        let writingBackTap: XCUIElement = expect("writing.back", "tapping Recent card a second time did not open WritingPage")
        settle(0.5)
        writingBackTap.tap()

        XCTAssertTrue(
            writingBackTap.waitForNonExistence(timeout: timeout),
            "tapping Back did not dismiss WritingPage back to Recent"
        )
        let returnedTitleTap: XCUIElement = expectRootTitle(for: "tab.recent", "Recent title did not reappear after Back tap")
        let tapImmediateTitleMinY: CGFloat = returnedTitleTap.frame.minY
        settle(0.25)
        let tap250TitleMinY: CGFloat = returnedTitleTap.frame.minY
        settle(0.35)
        let tapSettledTitleMinY: CGFloat = returnedTitleTap.frame.minY

        XCTAssertEqual(
            beforeTitleMinY, tapImmediateTitleMinY, accuracy: 0.5,
            "Recent title minY shifted immediately after Back tap (before=\(beforeTitleMinY), immediate=\(tapImmediateTitleMinY))"
        )
        XCTAssertEqual(
            tapImmediateTitleMinY, tap250TitleMinY, accuracy: 0.5,
            "Recent title minY jumped at +250ms after Back tap"
        )
        XCTAssertEqual(
            tapImmediateTitleMinY, tapSettledTitleMinY, accuracy: 0.5,
            "Recent title minY jumped at +600ms after Back tap"
        )
    }

    /// Product #19 (S5a-1): tapping a local phone photo on Recent opens the
    /// full-screen `WritingPage` (retiring the half-screen `RecentLocalPhotoSheet`),
    /// supports left/right paging across recent photos, and persists written memories.
    func testRecentStage2TappingLocalPhotoOpensFullScreenWritingPageWithPagingAndSavesDraft() {
        launch(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "authorized", "-MomentsPhoneNoRecentPeople"])
        expect("recent.days.list", "day-grouped photos did not appear in stage 2")

        let leadPhoto: XCUIElement = expect("recent.day.photo.lead", "lead photo tile missing from Recent day collage")
        leadPhoto.tap()

        _ = expect("writing.back", "tapping a local Recent photo should open full-screen WritingPage")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.localPhoto.editor").firstMatch.exists,
            "retired half-screen RecentLocalPhotoSheet must not appear"
        )

        let pager: XCUIElement = expect("writing.pager", "full-screen horizontal pager missing for local Recent photos")
        let initialPageValue: String = (pager.value as? String) ?? ""
        XCTAssertTrue(
            initialPageValue.hasPrefix("1/"),
            "expected local Recent deck to start on page 1, got: \(initialPageValue)"
        )

        // Write a memory on photo 1 via the unified full-screen composer.
        let prompt: XCUIElement = expect("writing.prompt", "Write a memory prompt missing on unwritten local photo")
        prompt.tap()
        let editor: XCUIElement = expect("writing.editor", "floating composer editor did not open for local photo")
        editor.typeText("Fresh warm croissant by the river.")

        // Tap photo backdrop above the card to dismiss keyboard and settle into reading mode.
        let window: XCUIElement = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()

        let savedMemory: XCUIElement = expect("writing.memory.own", "written local photo memory did not settle into reading card")
        XCTAssertTrue(
            savedMemory.label.contains("Fresh warm croissant by the river."),
            "expected saved local memory text, got: \(savedMemory.label)"
        )

        // Swipe left to page 2, then swipe right back to page 1 and confirm persistence.
        let swipeStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.42))
        let swipeEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.42))
        swipeStart.press(forDuration: 0.02, thenDragTo: swipeEnd, withVelocity: .fast, thenHoldForDuration: 0)
        settle(0.4)

        let secondPageValue: String = (pager.value as? String) ?? ""
        XCTAssertTrue(
            secondPageValue.hasPrefix("2/"),
            "swiping left should advance to page 2 of local Recent photos, got: \(secondPageValue)"
        )
        _ = expect("writing.prompt", "unwritten second local photo should show Write a memory prompt")

        swipeEnd.press(forDuration: 0.02, thenDragTo: swipeStart, withVelocity: .fast, thenHoldForDuration: 0)
        settle(0.4)

        let returnedMemory: XCUIElement = expect("writing.memory.own", "paging back to photo 1 should preserve its saved memory")
        XCTAssertTrue(
            returnedMemory.label.contains("Fresh warm croissant by the river."),
            "expected preserved memory text after paging back, got: \(returnedMemory.label)"
        )

        expect("writing.back", "back button missing after paging local photos").tap()
        _ = expect("recent.days.list", "tapping Back should return cleanly to Recent")
    }

    func testRecentOnThisDayCardOpensPhotoAndDismissesForToday() {
        launch(scenario: "threeChapters", more: ["-MomentsPhoneOnThisDayDate", "2026-02-03"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")

        _ = expect("recent.onThisDay.card", "On This Day Today card did not appear on Recent")
        let openButton: XCUIElement = expect("recent.onThisDay.open", "On This Day open target missing")
        openButton.tap()
        let backButton: XCUIElement = expect("writing.back", "tapping On This Day card did not open the photo page")
        backButton.tap()

        _ = expect("recent.onThisDay.card", "On This Day card should remain visible after returning from the photo")
        let dismissButton: XCUIElement = expect("recent.onThisDay.dismiss", "On This Day dismiss button missing")
        dismissButton.tap()

        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "recent.onThisDay.card").firstMatch
                .waitForNonExistence(timeout: timeout),
            "tapping × on On This Day card did not hide it for today"
        )
        _ = expect("recent.whatsNew.card", "What's new should remain visible after dismissing On This Day")
    }

    /// Product #32 (IT2) preserved inside the unified full-screen `WritingPage`
    /// flow (S5a-1, #19): shows the quiet not-imported footnote in both reading
    /// and typing modes for local-only Recent photos and closes cleanly via Back.
    func testRecentLocalPhotoSheetShowsNotImportedFootnote() {
        launch(scenario: "empty", more: ["-MomentsPhonePhotosAccess", "authorized", "-MomentsPhoneNoRecentPeople"])
        _ = expect("recent.days.list", "day-grouped photos did not appear in stage 2")

        let leadPhoto: XCUIElement = expect("recent.day.photo.lead", "lead local photo tile missing")
        leadPhoto.tap()

        _ = expect("writing.back", "tapping a local photo did not open full-screen WritingPage")
        _ = expect("recent.localPhoto.notImportedHint", "not-imported footnote did not appear on full-screen local photo")

        expect("writing.prompt", "Write a memory prompt missing on local photo").tap()
        _ = expect("writing.editor", "floating composer editor did not appear for local photo")
        _ = expect("recent.localPhoto.notImportedHint", "not-imported footnote should stay visible while writing on local photo")

        expect("writing.back", "Back button missing on full-screen local photo").tap()
        _ = expect("recent.days.list", "tapping Back should return cleanly to Recent")
    }

    func testRecentPeopleAllTileSwitchesToMomentsAndOpensPeopleFilterSubpage() {
        launch(scenario: "threeChapters", more: ["-MomentsPhonePhotosAccess", "authorized"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")

        expect("recent.people.filter.open", "people filter button did not appear").tap()
        _ = expect("recent.people.filter.sheet", "people filter sheet did not open")
        let allPeopleTile: XCUIElement = expect("recent.people.all", "trailing 'N people / All' tile did not appear")
        allPeopleTile.tap()

        _ = expect("chapters.filter.people.subpage", "tapping 'N people / All' did not open Moments filter sheet on its People subpage")
        let doneButton: XCUIElement = expect("chapters.filter.people.done", "Done button missing on People filter subpage")
        doneButton.tap()

        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "chapters.filter.people.subpage").firstMatch
                .waitForNonExistence(timeout: timeout),
            "tapping Done on People filter subpage did not dismiss the filter sheet"
        )
        _ = expectRootTitle(for: "tab.moments", "Moments heading should be visible after dismissing the People filter subpage")
    }

    func testRecentPeopleAvatarHidesBindMenuWhenDailyCirclesFlagIsOff() {
        launch(scenario: "threeChapters", more: ["-MomentsDailyCircles", "NO", "-MomentsPhoneUITestPersonBindings"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.daily.card").firstMatch.exists,
            "Recent daily preview card must stay hidden when DailyCirclesFlag is off"
        )
        expect("recent.people.filter.open", "people filter button did not appear").tap()
        _ = expect("recent.people.filter.sheet", "people filter sheet did not open")
        _ = expect("recent.people.strip", "people strip did not appear inside the filter sheet")

        // Robin is a real seeded bindable Person (`relation: .mother`) in `PhonePeople.people`,
        // so reverting RecentPage's DailyCirclesFlag gate exposes the bind context menu and fails this test.
        let robinAvatar: XCUIElement = expect("recent.people.avatar.demo-person-robin", "seeded bindable Robin avatar missing")
        robinAvatar.press(forDuration: 1.2)
        XCTAssertFalse(
            app.buttons["Us two"].firstMatch.waitForExistence(timeout: 1.0),
            "bind context menu must stay hidden while DailyCirclesFlag is off"
        )
        XCTAssertFalse(
            app.buttons["Manage people bindings…"].firstMatch.exists,
            "manage people bindings action must stay hidden while DailyCirclesFlag is off"
        )
    }

    func testRecentPeopleAvatarLongPressBindsAndUnbinds() {
        launch(scenario: "threeChapters", more: ["-MomentsDailyCircles", "YES", "-MomentsPhoneUITestPersonBindings"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        expect("recent.people.filter.open", "people filter button did not appear").tap()
        _ = expect("recent.people.filter.sheet", "people filter sheet did not open")
        _ = expect("recent.people.strip", "people strip did not appear inside the filter sheet")

        // 1. Long-press unbound person (Robin) -> bind to Family circle.
        let robinAvatar: XCUIElement = expect("recent.people.avatar.demo-person-robin", "Robin avatar missing")
        robinAvatar.press(forDuration: 1.2)
        let familyButton: XCUIElement = app.buttons["Family"].firstMatch
        XCTAssertTrue(familyButton.waitForExistence(timeout: timeout), "Family circle bind action missing in context menu")
        familyButton.tap()
        let boundPredicate = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS 'Family'"),
            object: robinAvatar
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [boundPredicate], timeout: timeout),
            .completed,
            "binding Robin to Family did not update avatar accessibility value (got: \(String(describing: robinAvatar.value)))"
        )

        // 2. Long-press Robin again -> unbind.
        robinAvatar.press(forDuration: 1.2)
        let unbindButton: XCUIElement = app.buttons["Unbind"].firstMatch
        XCTAssertTrue(unbindButton.waitForExistence(timeout: timeout), "Unbind action missing for bound avatar")
        unbindButton.tap()
        let unboundPredicate = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "NOT (value CONTAINS 'Family')"),
            object: robinAvatar
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [unboundPredicate], timeout: timeout),
            .completed,
            "unbinding Robin did not clear bound state"
        )

        // 3. Long-press Me (Taylor) -> bind menu must NOT appear.
        let meAvatar: XCUIElement = expect("recent.people.avatar.demo-person-me", "Me avatar missing")
        meAvatar.press(forDuration: 1.2)
        XCTAssertFalse(
            app.buttons["Us two"].firstMatch.waitForExistence(timeout: 1.0),
            "Me avatar must never show a bind-to-recipient context menu"
        )

        // 4. Long-press Alex (partner) -> Manage people bindings opens Settings › Who photos auto-send to.
        // The Me avatar has no binding menu, so its long press also selects it
        // and closes the panel. Reopen the panel before testing Alex's menu.
        expect("recent.people.filter.open", "filter button disappeared after long-pressing Me").tap()
        _ = expect("recent.people.filter.sheet", "filter panel did not reopen for Alex's binding menu")
        let alexAvatar: XCUIElement = expect("recent.people.avatar.demo-person-alex", "Alex avatar missing")
        alexAvatar.press(forDuration: 1.2)
        let manageButton: XCUIElement = app.buttons["Manage people bindings…"].firstMatch
        XCTAssertTrue(manageButton.waitForExistence(timeout: timeout), "Manage people bindings action missing in context menu")
        manageButton.tap()
        _ = expect("settings.personBindings.page", "Manage people bindings did not open Settings person bindings page")
    }

    /// Verifies S5b Daily preview card on Recent (unread dot + "All ›"), pushing
    /// `DailyFeedPage`, circle filtering, `TranslatedTextBlock`, like toggling,
    /// and sending an inline reply.
    func testRecentDailyPreviewOpensFeedFiltersAndInteracts() {
        launch(more: ["-MomentsDailyCircles", "YES", "-MomentsDailyFeedDemo", "YES", "-MomentsPhoneUITestTranslation"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        _ = expect("recent.daily.card", "the Recent top daily preview card did not appear")
        _ = expect("recent.daily.row.demo-daily-partner-1", "partner daily preview row missing")
        let allButton: XCUIElement = expect("recent.daily.all", "All button missing on Recent daily preview card")
        allButton.tap()

        _ = expect("daily.feed.list", "DailyFeedPage list did not open after tapping All")
        _ = expect("daily.card.demo-daily-partner-1", "partner daily card missing in feed")
        _ = expect("daily.remark.demo-daily-partner-1.toggle", "TranslatedTextBlock toggle missing on German partner daily card")

        // Unvisited Good Friends circle keeps its unread badge on DailyFeedPage appear
        // until the user selects or scrolls to it.
        let friendChip: XCUIElement = expect("daily.filter.circle.demo-circle-friends", "Good Friends filter chip missing")
        XCTAssertEqual(
            friendChip.value as? String, "1",
            "opening DailyFeedPage must preserve the unread indicator on an unvisited circle chip"
        )
        friendChip.tap()
        _ = expect("daily.card.demo-daily-friend-1", "friend daily card missing under Good Friends filter")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "daily.card.demo-daily-partner-1").firstMatch
                .waitForNonExistence(timeout: timeout),
            "partner couple card should be filtered out under Good Friends circle"
        )

        // Switching back to All confirms Good Friends unread badge is now cleared, then return to Good Friends.
        expect("daily.filter.all", "All filter chip missing").tap()
        XCTAssertEqual(
            friendChip.value as? String ?? "", "",
            "visiting Good Friends circle should clear its unread badge"
        )
        friendChip.tap()
        _ = expect("daily.card.demo-daily-friend-1", "friend daily card missing after returning to Good Friends filter")

        // Toggle like on friend card and send an inline reply.
        let likeButton: XCUIElement = expect("daily.card.like.demo-daily-friend-1", "like button missing on friend card")
        likeButton.tap()
        XCTAssertEqual(likeButton.value as? String, "1", "tapping like should increment like count to 1")

        let replyButton: XCUIElement = expect("daily.card.replyButton.demo-daily-friend-1", "reply button missing")
        replyButton.tap()
        let replyField: XCUIElement = expect("daily.reply.field.demo-daily-friend-1", "inline reply field did not appear")
        replyField.tap()
        replyField.typeText("So cute!")
        let sendButton: XCUIElement = expect("daily.reply.send.demo-daily-friend-1", "inline reply Send button missing")
        sendButton.tap()
        XCTAssertTrue(
            app.staticTexts["So cute!"].waitForExistence(timeout: timeout),
            "sent reply text did not appear on the daily card"
        )
    }

    /// Words typed in Daily but not sent are back after leaving the page.
    func testAnUnsentDailyReplyIsStillThereAfterLeavingThePage() {
        launch(more: ["-MomentsDailyCircles", "YES", "-MomentsDailyFeedDemo", "YES"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        expect("recent.daily.all", "All button missing on Recent daily preview card").tap()
        expect("daily.card.replyButton.demo-daily-partner-1", "reply button missing").tap()
        let field: XCUIElement = expect("daily.reply.field.demo-daily-partner-1", "inline reply field did not appear")
        field.tap()
        field.typeText("Synthetic half a rep")

        app.navigationBars.buttons.firstMatch.tap()
        expect("recent.daily.all", "Back did not return to Recent").tap()
        expect("daily.card.replyButton.demo-daily-partner-1", "reply button missing after coming back").tap()
        let again: XCUIElement = expect("daily.reply.field.demo-daily-partner-1", "inline reply field did not appear again")
        XCTAssertEqual(again.value as? String, "Synthetic half a rep", "the unsent reply was lost on leaving the page")
    }

    /// Verifies S4-2b / S5b one-tap "+ Keep in Chapter" on an own daily moment:
    /// opens `DailyPromoteSheet` with date-suggested chapter, submits, transitions
    /// the card pill to sage-green "Kept in …", and jumps to the chapter on tap.
    func testRecentDailyPromoteOwnMomentIntoChapter() {
        launch(more: ["-MomentsDailyCircles", "YES", "-MomentsDailyFeedDemo", "YES"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        let allButton: XCUIElement = expect("recent.daily.all", "All button missing on Recent daily preview card")
        allButton.tap()

        _ = expect("daily.feed.list", "DailyFeedPage list did not open")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "daily.card.promote.demo-daily-partner-1").firstMatch.exists,
            "partner daily moment must not show + Keep in Chapter"
        )
        let coupleChip: XCUIElement = expect("daily.filter.couple", "Us filter chip missing")
        coupleChip.tap()

        scrollToElement("daily.card.promote.demo-daily-own-1")
        let promoteButton: XCUIElement = expect("daily.card.promote.demo-daily-own-1", "+ Keep in Chapter button missing on own daily moment")
        promoteButton.tap()

        _ = expect("daily.promote.sheet", "DailyPromoteSheet did not open")
        _ = expect("daily.promote.chapter.journeyB", "date-suggested chapter journeyB missing in promote sheet")
        let submitButton: XCUIElement = expect("daily.promote.submit", "Keep in Chapter submit CTA missing")
        submitButton.tap()

        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "daily.promote.sheet").firstMatch
                .waitForNonExistence(timeout: timeout),
            "DailyPromoteSheet did not dismiss after promoting"
        )
        let promotedPill: XCUIElement = expect("daily.card.promoted.demo-daily-own-1", "promoted chapter pill did not replace + Keep in Chapter")
        promotedPill.tap()
        _ = expect("chapter.back", "tapping promoted chapter pill did not open the chapter")
    }

    /// Verifies S5b daily notification deep link (`-MomentsPhoneOpen daily/<id>`)
    /// routes straight into `DailyFeedPage` with the target card visible.
    func testDailyNotificationDeepLinkOpensDailyFeed() {
        launch(
            open: "daily/demo-daily-partner-1",
            more: ["-MomentsDailyCircles", "YES", "-MomentsDailyFeedDemo", "YES"]
        )
        _ = expect("daily.feed.list", "daily deep link did not open DailyFeedPage")
        _ = expect("daily.card.demo-daily-partner-1", "target daily card missing after deep link launch")
    }

    /// Verifies CA2 couple rituals stay completely hidden when `CoupleRitualsFlag` is off.
    func testCoupleRitualsHiddenWhenFlagOff() {
        launch(scenario: "threeChapters", language: "zh-Hans", more: ["-MomentsCoupleRituals", "NO"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.daysTogether").firstMatch.exists,
            "Days-together capsule must stay hidden when CoupleRitualsFlag is off"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.todayCapsule").firstMatch.exists,
            "Due time capsule Today card must stay hidden when CoupleRitualsFlag is off"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.capsules").firstMatch.exists,
            "Time Capsules section must stay hidden when CoupleRitualsFlag is off"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "recent.more").firstMatch.exists,
            "The ⋯ menu leading to Time Capsules must stay hidden when CoupleRitualsFlag is off"
        )
    }

    /// The capsule list behind ⋯ from empty: seal a letter, keep its body hidden, retract and delete it.
    func testTimeCapsuleListFromEmptySealsAndDeletes() {
        launch(scenario: "empty", language: "zh-Hans", more: ["-MomentsCoupleRituals", "YES"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        _ = expect("recent.empty", "Recent with no chapters must show its empty state while rituals are on")

        openTimeCapsuleList()
        expect("recent.capsules.emptyCompose", "empty capsule list is missing its compose row").tap()
        let body = "一年以后再看的悄悄话"
        let textField = expect("capsule.seal.text", "letter body field missing")
        textField.tap()
        textField.typeText(body)
        expect("capsule.seal.confirm", "Seal button missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "capsule.seal.sheet").firstMatch
                .waitForNonExistence(timeout: timeout),
            "seal sheet did not dismiss after sealing"
        )
        _ = expect("capsules.list.sheet", "sealing from the list must return to the list")

        let retract = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "recent.capsule.retract.")).firstMatch
        XCTAssertTrue(retract.waitForExistence(timeout: timeout), "the new letter is not listed as sealed with a retract button")
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", body)).firstMatch.exists,
            "sealed letter body must never show in the list"
        )

        retract.tap()
        _ = expect("capsule.seal.sheet", "retract sheet did not open on top of the list")
        scrollToElement("capsule.seal.delete")
        expect("capsule.seal.delete", "Delete button missing when retracting").tap()
        _ = expect("recent.capsules.emptyCompose", "deleting the only letter must bring back the empty row")

        expect("capsules.list.close", "list close button missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "capsules.list.sheet").firstMatch
                .waitForNonExistence(timeout: timeout),
            "Time Capsules list did not dismiss"
        )
        _ = expect("recent.empty", "Recent must return to its empty state")
    }

    /// Notifications refused in iOS earlier: turning the reminder on goes
    /// back to off, says why, and offers the way to Settings.
    func testReminderSwitchSaysWhyWhenNotificationsAreRefused() {
        launch(
            scenario: "threeChapters",
            language: "zh-Hans",
            more: [
                "-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed",
                "-MomentsPhoneUITestNotificationsRefused",
            ]
        )
        expect("recent.daysTogether", "days-together capsule missing").tap()
        let toggle = expect("milestones.reminder.toggle", "Quiet reminder switch missing")
        XCTAssertNil(find("milestones.reminder.refused", timeout: 1), "nothing was asked for yet")
        attachShot("reminder-before-zh.png")

        // The element may be wider than the switch it draws.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -20, dy: 0)).tap()

        let reason = expect("milestones.reminder.refused", "the switch went back without saying why")
        XCTAssertTrue(
            reason.label.contains("Moments 的通知没有打开。") || app.staticTexts["Moments 的通知没有打开。"].exists,
            "unexpected words: \(reason.label)"
        )
        XCTAssertEqual(toggle.value as? String, "0", "the switch must not look on when no reminder can come")
        let settings = expect("milestones.reminder.openSettings", "no way to Settings")
        XCTAssertTrue(settings.isHittable, "the way to Settings must be in reach")
        settle(0.4)
        attachShot("reminder-refused-zh.png")
    }

    /// German at the largest text size needs three lines for "In
    /// Einstellungen erlauben"; the button used to stop at two and cut it.
    func testReminderSettingsButtonShowsAllItsWordsInTheLargestText() {
        launch(
            scenario: "threeChapters",
            language: "de",
            more: [
                "-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed",
                "-MomentsPhoneUITestNotificationsRefused",
            ] + TextSize.accessibility5.arguments
        )
        expect("recent.daysTogether", "days-together capsule missing").tap()
        let toggle = expect("milestones.reminder.toggle", "Quiet reminder switch missing")
        for _ in 0..<4 where !toggle.isHittable { app.swipeUp() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -20, dy: 0)).tap()

        let settings = expect("milestones.reminder.openSettings", "no way to Settings")
        for _ in 0..<4 where !settings.isHittable { app.swipeUp() }
        app.swipeUp()
        XCTAssertTrue(settings.isHittable, "the way to Settings must be in reach")
        XCTAssertEqual(settings.label, "In Einstellungen erlauben")
        settle(0.4)
        attachShot("reminder-refused-de-accessibility5.png")
        // A line is about 58 points here: two lines stay near 130, three pass 180.
        expectLargeText(settings, tallerThan: 160)
    }

    /// Verifies CA2 end-to-end on iPhone Recent in light `zh-Hans`:
    /// - Days-together one-line capsule directly below the Recent large title
    /// - Single-slot due Time Capsule Today card + warm-paper open/read letter + per-person opened state
    /// - Important Days sheet (reminder switch OFF by default) + add new milestone
    /// - Sealed Time Capsule body stays hidden + 24-hour author retract & re-seal sheet
    func testCoupleRitualsDaysCapsuleImportantDatesAndTimeCapsuleFlows() {
        launch(
            scenario: "threeChapters",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed"]
        )
        let title = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        let daysCapsule = expect("recent.daysTogether", "days-together capsule missing under Recent title")
        XCTAssertGreaterThan(
            daysCapsule.frame.minY,
            title.frame.minY,
            "days-together capsule must sit directly beneath the Recent large title"
        )
        let todayCapsule = expect("recent.todayCapsule", "seeded due time capsule Today card missing")
        XCTAssertFalse(
            app.staticTexts["到期前不准偷看的秘密正文。"].exists,
            "sealed time capsule body must never leak on Recent"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "recent.capsules")).firstMatch.exists,
            "Recent itself must not show the time capsule area"
        )
        settle(0.4)
        attachShot("ca2-recent-zh.png")

        // 1. Open Important Days sheet, verify reminder switch defaults OFF, and add a new date.
        daysCapsule.tap()
        _ = expect("milestones.sheet", "Important Days sheet did not open")
        _ = expect("milestones.hero", "Important Days hero card missing")
        let reminderToggle = expect("milestones.reminder.toggle", "Quiet reminder switch missing")
        XCTAssertEqual(reminderToggle.value as? String ?? "0", "0", "Milestone reminders must default OFF")

        expect("milestones.add.toggle", "Add Day button missing").tap()
        let titleField = expect("milestones.add.title", "Day title field missing")
        titleField.tap()
        titleField.typeText("第一次看雪")
        expect("milestones.add.save", "Add save button missing").tap()
        XCTAssertTrue(
            app.staticTexts["第一次看雪"].waitForExistence(timeout: timeout),
            "newly added milestone did not appear in Days we remember"
        )
        settle(0.4)
        attachShot("ca2-important-days-zh.png")

        expect("milestones.done", "Important Days close button missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "milestones.sheet").firstMatch
                .waitForNonExistence(timeout: timeout),
            "Important Days sheet did not dismiss"
        )

        // 2. Open due Time Capsule, read warm-paper letter, confirm it leaves the Today slot.
        expect("recent.todayCapsule.open", "Open button missing on due capsule Today card").tap()
        _ = expect("capsule.read.sheet", "Time Capsule read sheet did not open")
        _ = expect("capsule.read.body", "Time Capsule letter body missing")
        settle(0.4)
        attachShot("ca2-capsule-read-zh.png")

        expect("capsule.read.done", "Time Capsule read close button missing").tap()
        XCTAssertTrue(
            todayCapsule.waitForNonExistence(timeout: timeout),
            "opened capsule must leave the due Today slot"
        )

        // 3. Open Time Capsules from ⋯, verify sealed body hidden, and retract & edit within 24 h.
        openTimeCapsuleList()
        scrollToElement("recent.capsule.retract.seed-sealed")
        let retractButton = expect("recent.capsule.retract.seed-sealed", "24h Retract & edit button missing for author's sealed capsule")
        XCTAssertFalse(
            app.staticTexts["到期前不准偷看的秘密正文。"].exists,
            "sealed time capsule body must stay hidden in Time Capsules list"
        )
        retractButton.tap()
        _ = expect("capsule.seal.sheet", "Time Capsule seal/retract sheet did not open")
        _ = expect("capsule.seal.delete", "Delete button missing when retracting a sealed capsule")
        settle(0.4)
        attachShot("ca2-capsule-seal-zh.png")

        expect("capsule.seal.confirm", "Seal Again button missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "capsule.seal.sheet").firstMatch
                .waitForNonExistence(timeout: timeout),
            "Time Capsule seal/retract sheet did not dismiss after Seal Again"
        )

        // 4. Reread the opened letter from the list; closing it returns to the list.
        expect("recent.capsule.read.seed-due", "opened capsule must stay readable in the list").tap()
        _ = expect("capsule.read.body", "reread letter body missing")
        expect("capsule.read.done", "Time Capsule read close button missing").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "capsule.read.sheet").firstMatch
                .waitForNonExistence(timeout: timeout),
            "read sheet did not dismiss"
        )
        _ = expect("capsules.list.sheet", "closing a reread letter must return to the list")
        _ = expect("recent.capsule.read.seed-due", "list row missing after closing the letter")
    }

    /// "About a chapter": none at first, chosen with one tap, kept when the
    /// letter is retracted, taken back; an opened letter leads to its chapter.
    func testALetterCanBeAboutAChapterAndOpensItWhenRead() {
        launch(scenario: "threeChapters", language: "zh-Hans", more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestCoupleRitualsSeed"])
        _ = expectRootTitle(for: "tab.recent", "the Recent heading did not appear")
        openTimeCapsuleList()
        let retract = "recent.capsule.retract.seed-sealed"
        scrollToElement(retract)
        expect(retract, "retract button missing").tap()
        let row = expect("capsule.seal.chapter", "the chapter row is missing on the writing page")
        XCTAssertTrue(row.label.contains("关于哪个篇章") && row.label.contains("不选"), "no chapter may be chosen at first: \(row.label)")

        row.tap()
        let option = expect("capsule.chapter.option.journeyB", "the shared chapter is not listed")
        XCTAssertTrue(expect("capsule.chapter.none", "the choice for no chapter is missing").isSelected)
        XCTAssertTrue(app.staticTexts["这里只列结伴的篇章，对方拆开时也能翻到。"].exists)
        option.tap()
        let chosen = expect("capsule.seal.chapter", "choosing a chapter must return to the letter")
        XCTAssertFalse(chosen.label.contains("不选"), "the chosen chapter is not shown: \(chosen.label)")
        expect("capsule.seal.confirm", "Seal Again button missing").tap()

        _ = expect("capsules.list.sheet", "sealing must return to the list")
        scrollToElement(retract)
        expect(retract, "retract button missing after sealing again").tap()
        let kept = expect("capsule.seal.chapter", "the chapter row is missing when retracting")
        XCTAssertFalse(kept.label.contains("不选"), "retracting lost the chapter: \(kept.label)")
        kept.tap()
        expect("capsule.chapter.none", "the choice for no chapter is missing").tap()
        XCTAssertTrue(expect("capsule.seal.chapter", "the chapter row is missing").label.contains("不选"), "the chapter was not taken back")
        expect("capsule.seal.close", "close button missing").tap()

        expect("recent.capsule.open.seed-due", "the due letter is missing in the list").tap()
        expect("capsule.read.openChapter", "the opened letter does not show its chapter").tap()
        _ = expect("chapter.cover.title", "the letter did not open its chapter")
    }

    private func openTimeCapsuleList() {
        expect("recent.more", "⋯ menu missing on Recent").tap()
        expect("recent.more.capsules", "Time Capsules menu item missing").tap()
        _ = expect("capsules.list.sheet", "Time Capsules list did not open")
    }

    private func attachShot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func scrollToElement(_ identifier: String, maxSwipes: Int = 6) {
        let target: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        for _ in 0..<maxSwipes {
            if target.exists && target.isHittable { return }
            app.swipeUp()
        }
    }

    private func softwareKeyboardTopY(for keyboard: XCUIElement) -> CGFloat {
        let assistantBar: XCUIElement = app.descendants(matching: .any)
            .matching(identifier: "SystemInputAssistantView")
            .firstMatch
        if assistantBar.exists, assistantBar.frame.height > 0 {
            return min(keyboard.frame.minY, assistantBar.frame.minY)
        }
        return keyboard.frame.minY
    }
}
