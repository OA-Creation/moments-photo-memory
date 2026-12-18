import XCTest

/// End-to-end iPhone UI tests for S5a quick-send integration (`WritingPage`
/// `RecipientSendControl`, `RecipientPickerSheet`, `CircleManageSheet`, and
/// `PhoneRootView` 5-second `UndoSendBanner`) behind `-MomentsDailyCircles YES`.
final class DailySendUITests: PhoneUITestCase {
    func testQuickSendRecipientPickerOnlyMeMorphAndUndoBanner() {
        launch(open: "photo/D0028", more: ["-MomentsDailyCircles", "YES"])

        // Enter typing mode on an unwritten photo.
        if let prompt = find("writing.prompt", timeout: 8) {
            prompt.tap()
        }
        let editor = expect("writing.editor", "Typing editor did not appear on unwritten photo")
        editor.tap()
        editor.typeText("Fresh coffee downstairs")

        // Top-right combo control appears in typing mode.
        let pill = expect("writing.recipient.pill", "Recipient avatar pill did not appear in typing mode")
        _ = expect("writing.recipient.send", "Send paper-plane button did not appear")

        // Open RecipientPickerSheet, verify rows, pick Only Me -> morphs to checkmark and saves locally.
        pill.tap()
        _ = expect("recipient.picker.sheet", "RecipientPickerSheet did not open")
        _ = expect("recipient.picker.option.couple", "Default Us option missing in recipient picker")
        _ = expect("recipient.picker.action.systemShare", "External system share option missing")
        let onlyMe = expect("recipient.picker.action.onlyMe", "Save for Only Me option missing")
        onlyMe.tap()

        // Only Me saves privately without showing the daily undo banner.
        XCTAssertNil(find("daily.undo.banner", timeout: 1.5), "Only Me save must not trigger daily undo banner")

        // Re-enter typing, switch back to Us, and send -> 5-second UndoSendBanner appears.
        if let editAgain = find("writing.memory.own", timeout: 5) {
            editAgain.tap()
        } else if let prompt = find("writing.prompt", timeout: 3) {
            prompt.tap()
        }
        let pillAgain = expect("writing.recipient.pill", "Recipient pill did not reappear when editing")
        pillAgain.tap()
        _ = expect("recipient.picker.sheet", "RecipientPickerSheet did not reopen")
        let coupleOption = expect("recipient.picker.option.couple", "Us option did not appear")
        coupleOption.tap()
        let confirm = expect("recipient.picker.confirm", "Confirm button did not appear")
        confirm.tap()

        // Tapping "Send to Us" directly sends and shows the 5-second UndoSendBanner.
        let undoBanner = expect("daily.undo.banner", "5-second UndoSendBanner did not appear after tapping Send to Us")
        XCTAssertTrue(undoBanner.exists)
        let undoButton = expect("daily.undo.button", "Undo Send button missing on banner")
        undoButton.tap()

        // Tapping Undo cancels within the 5-second window and restores the writing editor.
        _ = expect("writing.editor", "Undo Send did not restore the writing editor", timeout: 8)
    }

    func testCreateNewCircleFromRecipientPickerAndMultiSelect() {
        launch(open: "photo/D0028", more: ["-MomentsDailyCircles", "YES"])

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
        _ = expect("daily.undo.banner", "Create Circle and Send did not trigger 5-second UndoSendBanner")
        expect("daily.undo.button", "Undo Send button missing after Create Circle and Send").tap()

        // After undoing back to typing mode, reopen picker and confirm the new circle appears and supports multi-select with Us.
        let pillAfter = expect("writing.recipient.pill", "Recipient pill did not reappear after undoing Create Circle and Send")
        pillAfter.tap()
        _ = expect("recipient.picker.sheet", "RecipientPickerSheet did not reopen")
        let newCircleOption = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Weekend Coffee")).firstMatch
        XCTAssertTrue(newCircleOption.waitForExistence(timeout: 5), "Created circle Weekend Coffee missing from picker")
        newCircleOption.tap()
        _ = expect("recipient.picker.count", "Multi-select count badge did not appear")
        expect("recipient.picker.close", "Close button missing").tap()
    }

    func testFlagOffKeepsExistingWritingTopBarUnchanged() {
        launch(open: "photo/D0028")
        if let prompt = find("writing.prompt", timeout: 8) {
            prompt.tap()
        }
        _ = expect("writing.editor", "Typing editor did not appear")
        _ = expect("writing.favorite", "Existing favorite heart button should remain when DailyCirclesFlag is off")
        XCTAssertNil(find("writing.recipient.pill", timeout: 1.0), "RecipientSendControl must stay hidden when flag is off")
    }
}
