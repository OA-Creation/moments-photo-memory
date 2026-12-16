import XCTest

/// UI tests for the iPhone writing page part 2 (AI organizing & earlier
/// versions shell): verifies editing an existing memory leaves words untouched
/// and settles cleanly with no stray AI badge when no model is configured, and
/// writing on an unwritten photo (`D0028`) settles into reading mode with its
/// place header intact.
final class WritingAIUITests: PhoneUITestCase {
    func testEditingExistingMemoryKeepsWordsIntactAndHidesIdleAIBadge() {
        launch(open: "memory/demo-memory-D0017-me")

        _ = expect("writing.panel.reading", "opening from a memory link should land in reading mode")
        _ = expect("writing.place", "place header should be visible")
        _ = expect("writing.date", "date header should be visible")
        let own = expect("writing.memory.opened", "opened own memory should be visible")
        _ = expect("writing.memory.partner", "partner memory should be visible")

        // With no AI model configured in the demo scenario, neither organizing
        // pill nor place-fix badge should appear.
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.ai.organizing").firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.ai.placeFix").firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.ai.reminder").firstMatch.exists)

        own.tap()
        let editor = expect("writing.editor", "tapping own memory should open the typing editor")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.done").firstMatch.exists, "Done button must not exist")
        editor.tap()
        editor.typeText(" Updated line.")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()

        _ = expect("writing.panel.reading", "tapping blank space should auto-save and return to reading mode")
        let updatedOwn = expect("writing.memory.opened", "own memory should still be visible after editing")
        XCTAssertTrue(updatedOwn.label.contains("Updated line."), "own words must remain intact after leaving, got: \(updatedOwn.label)")
    }

    func testUnwrittenPhotoInThirdChapterSettlesWithPlaceHeaderAndOwnWords() {
        launch(open: "photo/D0028")

        _ = expect("writing.panel.reading", "opening an unwritten photo from a browse route should land in clean reading mode")
        _ = expect("writing.place", "place header should show in reading mode")
        expect("writing.prompt", "unwritten photo should show Write a memory… prompt").tap()
        let editor = expect("writing.editor", "tapping prompt should enter typing mode")
        _ = expect("writing.place", "place header should show in typing mode")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.done").firstMatch.exists, "Done button must not exist")
        editor.tap()
        editor.typeText("Synthetic sunset by the bridge.")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()

        _ = expect("writing.panel.reading", "leaving input should settle into reading mode")
        let own = expect("writing.memory.own", "saved own memory should appear in reading mode")
        XCTAssertTrue(own.label.contains("Synthetic sunset by the bridge."), "saved words should display verbatim, got: \(own.label)")
    }

    func testAISettledBadgeAboutThisPlaceAndUndoOnSeededPhoto() {
        launch(open: "photo/D0024")

        _ = expect("writing.panel.reading", "D0024 should open in reading mode")
        let place = expect("writing.place", "AI-corrected place name should be shown")
        XCTAssertTrue(place.label.contains("Demo riverside"), "expected AI place override, got: \(place.label)")
        _ = expect("writing.ai.placeFix", "AI place fix badge should be shown")
        let own = expect("writing.memory.own", "own memory should be shown untouched")
        XCTAssertTrue(own.label.contains("Synthetic memory: the last evening."))

        // "About this place" starts collapsed and expands on tapping the quote button.
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.place.aboutCard").firstMatch.exists)
        expect("writing.place.aboutToggle", "quote toggle should appear beside place").tap()
        _ = expect("writing.place.aboutCard", "tapping quote button should expand About this place")
        let aboutUndo = expect("writing.place.aboutUndo", "About this place should offer Undo")

        // Undo reverts the AI place fix & description while leaving own words untouched.
        aboutUndo.tap()
        let reverted = waitForCondition(timeout: 5) {
            !self.app.descendants(matching: .any).matching(identifier: "writing.ai.placeFix").firstMatch.exists
        }
        XCTAssertTrue(reverted, "tapping Undo should remove the AI place fix badge")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "writing.place.aboutCard").firstMatch.exists)
        let ownAfterUndo = expect("writing.memory.own", "own memory must remain untouched after Undo")
        XCTAssertTrue(ownAfterUndo.label.contains("Synthetic memory: the last evening."))
    }

    func testEarlierVersionsSheetOpensReadOnlyAndClosesOnSeededMemory() {
        launch(open: "photo/D0003")

        _ = expect("writing.panel.reading", "D0003 should open in reading mode")
        let earlierButton = expect("writing.earlierVersions.own", "Earlier versions button should appear beside own author name")
        earlierButton.tap()

        _ = expect("writing.earlierVersions.sheet", "Earlier versions sheet should open")
        _ = expect("writing.earlierVersions.current", "Current version card should show")
        _ = expect("writing.earlierVersions.item.demo-revision-D0003-me-1", "Conflict revision card should show")
        _ = expect("writing.earlierVersions.note", "Footer explanation note should show")

        expect("writing.earlierVersions.close", "Close button should dismiss the sheet").tap()
        let closed = waitForCondition(timeout: 5) {
            !self.app.descendants(matching: .any).matching(identifier: "writing.earlierVersions.sheet").firstMatch.exists
        }
        XCTAssertTrue(closed, "tapping Close should dismiss Earlier versions sheet")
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
