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
        editor.tap()
        editor.typeText(" Updated line.")
        expect("writing.done", "typing mode should show Done").tap()

        _ = expect("writing.panel.reading", "tapping Done should return to reading mode")
        let updatedOwn = expect("writing.memory.opened", "own memory should still be visible after editing")
        XCTAssertTrue(updatedOwn.label.contains("Updated line."), "own words must remain intact after Done, got: \(updatedOwn.label)")
    }

    func testUnwrittenPhotoInThirdChapterSettlesWithPlaceHeaderAndOwnWords() {
        launch(open: "photo/D0028")

        let editor = expect("writing.editor", "opening an unwritten photo should enter typing mode")
        _ = expect("writing.place", "place header should show in typing mode")
        editor.tap()
        editor.typeText("Synthetic sunset by the bridge.")
        expect("writing.done", "typing mode should show Done").tap()

        _ = expect("writing.panel.reading", "finishing should settle into reading mode")
        let own = expect("writing.memory.own", "finished own memory should appear in reading mode")
        XCTAssertTrue(own.label.contains("Synthetic sunset by the bridge."), "saved words should display verbatim, got: \(own.label)")
    }
}
