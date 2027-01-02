import XCTest

/// End-to-end iPhone UI tests for S5a quick-send integration (`WritingPage`
/// `RecipientSendControl`, `RecipientPickerSheet`, `CircleManageSheet`, and
/// `PhoneRootView` 5-second `UndoSendBanner`), on by default via `DailyCirclesFlag`
/// with `-MomentsDailyCircles NO` kill-switch verification.
final class DailySendUITests: PhoneUITestCase {
    func testQuickSendRecipientPickerOnlyMeMorphAndUndoBanner() {
        launch(open: "photo/D0028")

        // Enter typing mode on an unwritten photo.
        if let prompt = find("writing.prompt", timeout: 8) {
            prompt.tap()
        }
        let editor = expect("writing.editor", "Typing editor did not appear on unwritten photo")
        editor.tap()
        editor.typeText("Fresh coffee downstairs")

        // Top-right combo control appears in typing mode (default Us + paper plane).
        let pill = expect("writing.recipient.pill", "Recipient avatar pill did not appear in typing mode")
        XCTAssertEqual(pill.label, "Us", "Default recipient pill should show Us")
        let initialSend = expect("writing.recipient.send", "Send paper-plane button did not appear")
        XCTAssertEqual(initialSend.label, "Send daily photo", "Default send button should be paper plane")

        // Open RecipientPickerSheet in .medium detent: primary CTA must be fully visible & hittable without scrolling.
        pill.tap()
        _ = expect("recipient.picker.sheet", "RecipientPickerSheet did not open")
        let mediumConfirm = expect("recipient.picker.confirm", "Primary Send CTA missing in .medium detent")
        XCTAssertTrue(mediumConfirm.isHittable, "RecipientPickerSheet CTA must be hittable in .medium detent")
        XCTAssertLessThanOrEqual(mediumConfirm.frame.maxY, app.frame.maxY, "RecipientPickerSheet CTA must not clip below .medium detent")
        _ = expect("recipient.picker.option.couple", "Default Us option missing in recipient picker")
        _ = expect("recipient.picker.action.systemShare", "External system share option missing")
        // Making a new circle is not offered for now (`NewCircleFlag`).
        XCTAssertNil(find("recipient.picker.newCircle", timeout: 1), "The New Circle tile must be hidden")
        XCTAssertNil(find("recipient.picker.action.createCircle", timeout: 1), "The New Circle row must be hidden")
        let onlyMe = expect("recipient.picker.action.onlyMe", "Save for Only Me option missing")
        // This photo is in a shared chapter: its words reach the other person, so the page must not say "Only me".
        XCTAssertTrue(onlyMe.label.contains("Keep with the photo"), "Picker row must not promise privacy; got: \(onlyMe.label)")
        onlyMe.tap()

        // Saving keeps the words with the photo without showing the daily undo banner.
        XCTAssertNil(find("daily.undo.banner", timeout: 1.5), "Only Me save must not trigger daily undo banner")

        // Re-enter typing and observe the morph (pill -> "Not in Daily", send circle -> checkmark "Keep with the photo").
        if let editAgain = find("writing.memory.own", timeout: 5) {
            editAgain.tap()
        } else if let prompt = find("writing.prompt", timeout: 3) {
            prompt.tap()
        }
        let pillAgain = expect("writing.recipient.pill", "Recipient pill did not reappear when editing")
        XCTAssertEqual(pillAgain.label, "Not in Daily", "Recipient pill must not promise privacy in a shared chapter")
        let sendCheckmark = expect("writing.recipient.send", "Save-for-only-me checkmark button did not appear")
        XCTAssertEqual(sendCheckmark.label, "Keep with the photo", "Send button must morph to checkmark when nothing is sent")
        pillAgain.tap()
        _ = expect("recipient.picker.sheet", "RecipientPickerSheet did not reopen")
        let coupleOption = expect("recipient.picker.option.couple", "Us option did not appear")
        coupleOption.tap()
        let confirm = expect("recipient.picker.confirm", "Confirm button did not appear")
        XCTAssertTrue(confirm.isHittable, "Send to Us CTA must stay hittable in .medium detent")
        confirm.tap()

        // Tapping "Send to Us" directly sends and shows the 5-second UndoSendBanner.
        let undoBanner = expect("daily.undo.banner", "5-second UndoSendBanner did not appear after tapping Send to Us")
        XCTAssertTrue(undoBanner.exists)
        let undoButton = expect("daily.undo.button", "Undo Send button missing on banner")
        undoButton.tap()

        // Tapping Undo dismisses the banner and restores the writing editor with the exact draft text.
        XCTAssertTrue(undoBanner.waitForNonExistence(timeout: 3), "UndoSendBanner must dismiss after tapping Undo Send")
        let restoredEditor = expect("writing.editor", "Undo Send did not restore the writing editor", timeout: 8)
        let restoredText = (restoredEditor.value as? String) ?? restoredEditor.label
        XCTAssertTrue(
            restoredText.contains("Fresh coffee downstairs"),
            "Undo Send must restore exact draft text into writing.editor; got: \(restoredText)"
        )
    }

    /// A daily send that did not go out is told where "Sent to" was, and goes
    /// out with one tap.
    func testAFailedSendIsToldAndSentAgain() {
        launch(open: "photo/D0028", more: ["-MomentsDailyFirstSendFails"])
        find("writing.prompt", timeout: 8)?.tap()
        let editor = expect("writing.editor", "Typing editor did not appear on unwritten photo")
        editor.tap()
        editor.typeText("Fresh coffee downstairs")
        expect("writing.recipient.send", "Send paper-plane button did not appear").tap()
        _ = expect("daily.undo.banner", "5-second UndoSendBanner did not appear")

        let notice = expect("daily.failed.notice", "Nothing says that the send did not go out", timeout: 15)
        XCTAssertTrue(app.staticTexts["Could not send this photo right now. Check iCloud and try again."].exists)
        XCTAssertTrue(app.staticTexts["“Fresh coffee downstairs”"].exists)
        expect("daily.failed.retry", "No way to send it again").tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 3))
        _ = expect("daily.undo.banner", "Sending again must run the five seconds again")
        XCTAssertNil(find("daily.failed.notice", timeout: 9), "The second try went out")
    }

    /// The line under an open photo says who can see it, a tap says why, and
    /// the explanation leads to the chapter that decides it.
    func testTheLineUnderAPhotoSaysWhoCanSeeItAndWhy() {
        launch(open: "photo/D0029")
        let line = expect("writing.audience", "No line about who can see a shared photo")
        XCTAssertEqual(line.label, "You can both see this")
        line.tap()
        expect("writing.audience.openChapter", "The explanation did not open").tap()
        XCTAssertTrue(line.waitForNonExistence(timeout: 5), "The chapter did not open")

        // The demo's own Daily posts do not say which photo they came from, so nothing is "only you".
        launch(open: "photo/D0001", more: ["-MomentsPhoneSharingDemo", "ownerPartialSharing"])
        _ = expect("writing.back", "The photo did not open")
        XCTAssertNil(find("writing.audience", timeout: 2), "A post that cannot be traced may be this photo")

        launch(open: "photo/D0001", more: ["-MomentsPhoneSharingDemo", "ownerPartialSharing", "-MomentsDailyCircles", "NO"])
        _ = expect("writing.back", "The photo did not open")
        XCTAssertNil(find("writing.audience", timeout: 2), "The page must not promise that only you can see a photo")

        launch(open: "photo/D0001", more: ["-MomentsPhoneSharingDemo", "ownerMixedChapters"])
        _ = expect("writing.back", "The photo did not open")
        XCTAssertNil(find("writing.audience", timeout: 2), "Unsure who sees it, so the page must say nothing")

        launch(open: "photo/D0001", more: ["-MomentsPhoneSharingDemo", "notSharedOwnChapters"])
        _ = expect("writing.back", "The photo did not open")
        XCTAssertNil(find("writing.audience", timeout: 2), "Without sharing the page stays as it was")
    }

    /// At the largest text size the explanation is taller than the screen: it
    /// stays inside it and scrolls down to its button.
    func testTheExplanationScrollsWhenTheLargestTextDoesNotFit() {
        let usual: CGFloat = openExplanation().height
        // UIKit ignores a name it does not know, so check that the text really grew.
        let largest: CGFloat = openExplanation(more: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]).height
        XCTAssertGreaterThan(largest, usual * 1.8, "The app did not take the largest text size")

        let open = expect("writing.audience.openChapter", "The explanation has no button")
        let screen: CGRect = app.windows.firstMatch.frame
        let popover: CGRect = app.popovers.firstMatch.frame
        let scroll: XCUIElement = app.scrollViews.containing(.button, identifier: "writing.audience.openChapter").firstMatch
        let sizes = "button \(open.frame), popover \(popover), screen \(screen)"
        XCTAssertTrue(scroll.waitForExistence(timeout: 5), "The explanation does not scroll: \(sizes)")
        XCTAssertTrue(screen.contains(scroll.frame), "The explanation is cut off: \(scroll.frame), \(sizes)")
        XCTAssertFalse(scroll.frame.contains(open.frame), "Everything fits, so this proves nothing: \(scroll.frame), \(sizes)")
        // `swipeUp` finds no visible part of a scroll view in a popover, so drag by coordinates.
        for _ in 0..<8 where !scroll.frame.contains(open.frame) {
            let area: CGRect = scroll.frame
            point(area.midX, area.minY + area.height * 0.8)
                .press(forDuration: 0.05, thenDragTo: point(area.midX, area.minY + area.height * 0.2))
        }
        XCTAssertTrue(scroll.frame.contains(open.frame), "The button cannot be scrolled into view: \(scroll.frame), \(open.frame)")
        point(open.frame.midX, open.frame.midY).tap()
        XCTAssertTrue(app.popovers.firstMatch.waitForNonExistence(timeout: 5), "The explanation did not close")
        XCTAssertTrue(app.descendants(matching: .any)["writing.audience"].waitForNonExistence(timeout: 5), "The chapter did not open")
    }

    private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
    }

    /// Opens the explanation of a shared photo; the frame of its first line.
    private func openExplanation(more: [String] = []) -> CGRect {
        launch(open: "photo/D0029", more: more)
        expect("writing.audience", "No line about who can see a shared photo").tap()
        let title: XCUIElement = app.popovers.staticTexts["You can both see this"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "The explanation did not open")
        return title.frame
    }

    /// Even in a chapter that is not shared: another device can have shared
    /// it a moment ago, so the page only says that nothing is sent to Daily.
    func testSavingOnAPrivateChapterPhotoDoesNotPromisePrivacy() {
        // D0001 comes with a memory of one's own, which leaves no prompt to tap.
        launch(open: "photo/D0002", more: ["-MomentsPhoneSharingDemo", "ownerPartialSharing"])
        expect("writing.prompt", "Photo without own words did not show its prompt").tap()
        expect("writing.recipient.pill", "Recipient pill did not appear").tap()
        let row = expect("recipient.picker.action.onlyMe", "Save row missing in the recipient picker")
        XCTAssertTrue(row.label.contains("Keep with the photo"), "The row must not promise privacy; got: \(row.label)")
        XCTAssertTrue(row.label.contains("Not sent to Daily"), "The row must say nothing is sent; got: \(row.label)")
    }

    /// The last chapter is not shared, but its photos are the other person's:
    /// words on them can still reach that person.
    func testSavingOnTheOtherPersonsPhotoNeverSaysOnlyMe() {
        // D0001 comes with a memory of one's own, which leaves no prompt to tap.
        launch(open: "photo/D0002", more: ["-MomentsPhoneSharingDemo", "ownerMixedChapters"])
        expect("writing.prompt", "Photo without own words did not show its prompt").tap()
        expect("writing.recipient.pill", "Recipient pill did not appear").tap()
        let row = expect("recipient.picker.action.onlyMe", "Save row missing in the recipient picker")
        XCTAssertTrue(row.label.contains("Keep with the photo"), "The other person's photo must not promise privacy; got: \(row.label)")
    }

    func testCreateNewCircleFromRecipientPickerAndMultiSelect() {
        launch(open: "photo/D0028", more: ["-MomentsDailyCircles", "YES", "-MomentsNewCircle", "YES"])

        if let prompt = find("writing.prompt", timeout: 8) {
            prompt.tap()
        }
        let pill = expect("writing.recipient.pill", "Recipient pill did not appear")
        pill.tap()
        _ = expect("recipient.picker.sheet", "RecipientPickerSheet did not open")

        let newCircle = expect("recipient.picker.newCircle", "New Circle tile did not appear")
        newCircle.tap()

        _ = expect("circle.manage.sheet", "CircleManageSheet did not open")
        _ = expect("circle.privacy.promise", "Privacy promise box missing from CircleManageSheet")

        let nameField = expect("circle.create.nameField", "Circle name field missing")
        nameField.tap()
        nameField.typeText("Weekend Coffee")

        let submit = expect("circle.create.submit", "Create circle submit button missing")
        XCTAssertTrue(submit.isEnabled, "Submit should enable once circle name is entered")
        submit.tap()

        // "Create Circle and Send" immediately sends to the new circle and shows the 5-second UndoSendBanner.
        let circleUndoBanner = expect("daily.undo.banner", "Create Circle and Send did not trigger 5-second UndoSendBanner")
        expect("daily.undo.button", "Undo Send button missing after Create Circle and Send").tap()
        XCTAssertTrue(circleUndoBanner.waitForNonExistence(timeout: 3), "UndoSendBanner must dismiss after tapping Undo Send")

        // After undoing back to typing mode, reopen picker and confirm the new circle appears and supports multi-select with Us.
        let pillAfter = expect("writing.recipient.pill", "Recipient pill did not reappear after undoing Create Circle and Send")
        pillAfter.tap()
        _ = expect("recipient.picker.sheet", "RecipientPickerSheet did not reopen")
        let newCircleOption = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Weekend Coffee")).firstMatch
        XCTAssertTrue(newCircleOption.waitForExistence(timeout: 5), "Created circle Weekend Coffee missing from picker")
        newCircleOption.tap()
        let countBadge = expect("recipient.picker.count", "Multi-select count badge did not appear")
        XCTAssertEqual(countBadge.label, "2 selected", "Multi-select count badge must show 2 selected after adding Weekend Coffee to Us")
        expect("recipient.picker.close", "Close button missing").tap()
    }

    func testFlagOffKeepsExistingWritingTopBarUnchanged() {
        launch(open: "photo/D0028", more: ["-MomentsDailyCircles", "NO"])
        if let prompt = find("writing.prompt", timeout: 8) {
            prompt.tap()
        }
        _ = expect("writing.editor", "Typing editor did not appear")
        _ = expect("writing.favorite", "Existing favorite heart button should remain when DailyCirclesFlag is off")
        XCTAssertNil(find("writing.recipient.pill", timeout: 1.0), "RecipientSendControl must stay hidden when flag is off")
    }
}
