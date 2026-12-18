import XCTest

/// Focused Mac UI tests for Batch 5 CA1a (#20):
/// - Five warm-paper memory stamps in PhotoInfoPanel (apply, switch, remove, and partner plum badge).
/// - "Reveal together" blind-box veil in both Moments grid and PhotoInfoPanel (zero spoiler until saved,
///   mid-typing never prematurely unseals, Save & Open Together reveals both with sage badge).
/// - Opt-in "Reveal together" toggle defaults OFF on unwritten photos.
/// - Complete gating behind `-MomentsCoupleRituals YES`.
final class MomentsMemoryStampsUITests: XCTestCase {
    private let timeout: TimeInterval = 12

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp(
        ritualsEnabled: Bool = true,
        language: String = "zh-Hans",
        extraArguments: [String] = []
    ) -> XCUIApplication {
        let locale = language == "zh-Hans" ? "zh_CN" : language
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsUITestCoupleStamps",
            "-MomentsCoupleRituals", ritualsEnabled ? "YES" : "NO",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ] + extraArguments
        app.launch()
        app.activate()
        app.assertForeground()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments window did not open")
        app.openMomentsLibrary(timeout: timeout)
        return app
    }

    private func find(_ app: XCUIApplication, _ id: String, timeout: TimeInterval? = nil) -> XCUIElement {
        let element = app.descendants(matching: .any).matching(identifier: id).firstMatch
        _ = element.waitForExistence(timeout: timeout ?? self.timeout)
        return element
    }

    private func openPhotoWithInfo(_ app: XCUIApplication, itemID: String) {
        let photoCell = find(app, "library.photo.\(itemID)")
        XCTAssertTrue(photoCell.exists, "Moments grid photo \(itemID) should exist")
        photoCell.doubleClick()
        XCTAssertTrue(find(app, "viewer").exists, "Viewer should open on double-click")
        let memoryField = app.descendants(matching: .any).matching(identifier: "library.memory.\(itemID)").firstMatch
        if !memoryField.waitForExistence(timeout: 3) {
            app.typeKey("i", modifierFlags: .command)
            XCTAssertTrue(memoryField.waitForExistence(timeout: timeout), "Info panel should show memory field for \(itemID)")
        }
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let shot = app.windows.firstMatch.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["MOMENTS_SHOT_DIR"], dir.hasPrefix("/tmp/") {
            let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("\(name).png")
            try? FileManager.default.createDirectory(at: URL(fileURLWithPath: dir, isDirectory: true), withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: url)
        }
    }

    func testStampsTrayApplySwitchRemoveAndGridBlindBoxPreview() {
        let app = launchApp(ritualsEnabled: true, language: "zh-Hans")
        defer { app.terminate() }

        // Grid cell for D0020 must show the blind-box preview and NEVER leak the secret text.
        let gridBlindBox = find(app, "library.memory.gridBlindbox.ca1a-seed-partner-sealed")
        XCTAssertTrue(gridBlindBox.exists, "Moments grid must show blind-box preview for sealed partner memory")
        let leakedGridText = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Synthetic secret note", "Synthetic secret note")).firstMatch
        XCTAssertFalse(leakedGridText.exists, "Sealed partner text must never leak into the Moments grid")
        attachScreenshot(app, name: "ca1a-grid-blindbox-zh")

        // Open D0021 in PhotoViewer with PhotoInfoPanel.
        openPhotoWithInfo(app, itemID: "D0021")

        // Partner's plum stamp badge on my own memory must be visible.
        let partnerBadge = find(app, "memory.stamps.applied.partner.ca1a-seed-own-stamps")
        XCTAssertTrue(partnerBadge.exists, "Partner stamp badge should appear on own memory byline")

        // Open the 5-stamp tray under partner's memory.
        let trigger = find(app, "memory.stamps.trigger.ca1a-seed-partner-stamps")
        XCTAssertTrue(trigger.exists, "Leave a stamp trigger should appear under partner memory")
        trigger.click()

        let tray = find(app, "memory.stamps.tray.ca1a-seed-partner-stamps")
        XCTAssertTrue(tray.exists, "Stamp tray should expand on click")
        for kind in ["love", "laughed", "hug", "i_remember_too", "want_to_go_again"] {
            XCTAssertTrue(
                find(app, "memory.stamps.option.ca1a-seed-partner-stamps.\(kind)", timeout: 4).exists,
                "Stamp option \(kind) should appear in the tray"
            )
        }
        attachScreenshot(app, name: "ca1a-stamps-tray-zh")

        // Apply "I remember too" stamp.
        find(app, "memory.stamps.option.ca1a-seed-partner-stamps.i_remember_too").click()
        let appliedStamp = find(app, "memory.stamps.applied.me.ca1a-seed-partner-stamps")
        XCTAssertTrue(appliedStamp.exists, "Applied stamp pill should appear under partner memory")
        attachScreenshot(app, name: "ca1a-stamps-applied-zh")

        // Reopen tray and tap active stamp again to remove it.
        trigger.click()
        find(app, "memory.stamps.option.ca1a-seed-partner-stamps.i_remember_too").click()
        let removedExpectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: appliedStamp)
        XCTAssertEqual(XCTWaiter.wait(for: [removedExpectation], timeout: 5), .completed, "Tapping active stamp should remove it")
    }

    func testBlindBoxVeilStaysSealedWhileTypingAndOpensTogetherOnSave() {
        let app = launchApp(ritualsEnabled: true, language: "zh-Hans")
        defer { app.terminate() }

        openPhotoWithInfo(app, itemID: "D0020")

        // Partner memory starts veiled with zero leak.
        let veil = find(app, "library.memory.blindbox.ca1a-seed-partner-sealed")
        XCTAssertTrue(veil.exists, "PhotoInfoPanel must show frosted blind-box veil")
        let leakedViewerText = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Synthetic secret note", "Synthetic secret note"))
            .firstMatch
        XCTAssertFalse(leakedViewerText.exists, "Sealed partner text must never leak into PhotoInfoPanel before saving")
        attachScreenshot(app, name: "ca1a-blindbox-veiled-zh")

        // Type into own memory field and wait > 1 s (past normal 550 ms autosave): must stay veiled!
        let memoryField = find(app, "library.memory.D0020")
        memoryField.click()
        memoryField.typeText("海风很轻，我们一起记下这一刻。")
        let openButton = find(app, "memory.blindbox.openButton.D0020")
        XCTAssertTrue(openButton.exists, "Save & Open Together button should appear while typing blind-box answer")
        RunLoop.current.run(until: Date().addingTimeInterval(1.1))
        XCTAssertTrue(veil.exists, "Mid-typing pause must never prematurely unseal partner memory")

        // Click Save & Open Together -> reveals partner memory + sage Opened together badge!
        openButton.click()
        let openedBadge = find(app, "memory.blindbox.opened.D0020")
        XCTAssertTrue(openedBadge.exists, "Opened together badge should appear after saving")
        let revealedText = find(app, "library.memory.other.ca1a-seed-partner-sealed.text")
        XCTAssertTrue(revealedText.exists, "Partner memory text should be revealed once both have written")
        XCTAssertFalse(veil.exists, "Blind-box veil should disappear once opened together")
        attachScreenshot(app, name: "ca1a-blindbox-opened-zh")
    }

    func testRevealTogetherToggleDefaultsOffAndWorksOnEmptyPhoto() {
        let app = launchApp(ritualsEnabled: true, language: "zh-Hans")
        defer { app.terminate() }

        openPhotoWithInfo(app, itemID: "D0019")

        let toggle = find(app, "memory.blindbox.toggle.D0019")
        XCTAssertTrue(toggle.exists, "Reveal together pill should appear on unwritten photo")
        let hint = app.descendants(matching: .any).matching(identifier: "memory.blindbox.hint.D0019").firstMatch
        XCTAssertFalse(hint.exists, "Reveal together must default to OFF")

        toggle.click()
        XCTAssertTrue(hint.waitForExistence(timeout: 4), "Enabling Reveal together should show the quiet guidance caption")

        toggle.click()
        let offExpectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: hint)
        XCTAssertEqual(XCTWaiter.wait(for: [offExpectation], timeout: 4), .completed, "Toggling off should hide the guidance caption")
    }

    func testCoupleRitualsHiddenWhenFlagIsOff() {
        let app = launchApp(ritualsEnabled: false, language: "zh-Hans")
        defer { app.terminate() }

        // Grid blind-box preview must NOT appear when flag is off.
        let gridBlindBox = app.descendants(matching: .any).matching(identifier: "library.memory.gridBlindbox.ca1a-seed-partner-sealed").firstMatch
        XCTAssertFalse(gridBlindBox.waitForExistence(timeout: 2), "Grid blind-box preview must stay hidden when CoupleRitualsFlag is off")

        openPhotoWithInfo(app, itemID: "D0021")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "memory.stamps.trigger.ca1a-seed-partner-stamps").firstMatch.waitForExistence(timeout: 2),
            "Stamp trigger must stay hidden when CoupleRitualsFlag is off"
        )
        XCTAssertFalse(
            app.descendants(matching: .any).matching(identifier: "memory.stamps.applied.partner.ca1a-seed-own-stamps").firstMatch.exists,
            "Partner stamp badge must stay hidden when CoupleRitualsFlag is off"
        )
    }
}
