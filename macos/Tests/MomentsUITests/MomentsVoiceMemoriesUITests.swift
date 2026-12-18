import XCTest

/// Focused Mac UI tests for V14-6a (#30) Voice Memories (run in Tart VM only):
/// - Flag off (`-MomentsVoiceMemories NO`) hides all voice entry points (byte-identical UI).
/// - Flag on (`-MomentsVoiceMemories YES`) with synthetic fake backend:
///   grid waveform badge, partner plum strip, own terracotta strip, play/pause/speed,
///   start/cancel/save inline recorder bar, inline transcript editing without overwriting
///   handwritten Memory, and `···` menu + `.confirmationDialog` delete.
/// - 900×600 small window layout (zero horizontal overflow) and Reduce Motion.
final class MomentsVoiceMemoriesUITests: XCTestCase {
    private let timeout: TimeInterval = 14

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp(
        voiceEnabled: Bool = true,
        language: String = "zh-Hans",
        extraArguments: [String] = []
    ) -> XCUIApplication {
        let locale = language == "zh-Hans" ? "zh_CN" : language
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-MomentsVoiceMemories", voiceEnabled ? "YES" : "NO",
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
        let el = app.descendants(matching: .any).matching(identifier: id).firstMatch
        _ = el.waitForExistence(timeout: timeout ?? self.timeout)
        return el
    }

    private func scrollInfoPanelDown(_ app: XCUIApplication, deltaY: CGFloat = -240) {
        let infoScroll = app.scrollViews.allElementsBoundByIndex.max { $0.frame.minX < $1.frame.minX }
        infoScroll?.scroll(byDeltaX: 0, deltaY: deltaY)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
    }

    private func openPhotoWithInfo(_ app: XCUIApplication, itemID: String) {
        let cell = find(app, "library.photo.\(itemID)")
        XCTAssertTrue(cell.exists, "Moments grid photo \(itemID) should exist")
        cell.doubleClick()
        XCTAssertTrue(find(app, "viewer").exists, "Viewer should open on double-click")
        let memoryField = app.descendants(matching: .any).matching(identifier: "library.memory.\(itemID)").firstMatch
        if !memoryField.waitForExistence(timeout: 3) {
            app.typeKey("i", modifierFlags: .command)
            XCTAssertTrue(memoryField.waitForExistence(timeout: timeout), "Info panel should show memory field for \(itemID)")
        }
        scrollInfoPanelDown(app)
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = app.windows.firstMatch.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["MOMENTS_SHOT_DIR"], dir.hasPrefix("/tmp/") {
            let folder = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: folder.appendingPathComponent("\(name).png"))
        }
    }

    func testFlagOffHidesAllVoiceUI() {
        let app = launchApp(voiceEnabled: false, language: "zh-Hans", extraArguments: ["-MomentsUITestVoiceSeed"])
        defer { app.terminate() }

        XCTAssertFalse(find(app, "library.voice.badge.D0021", timeout: 2).exists, "Grid voice badge must not appear when flag is off")
        openPhotoWithInfo(app, itemID: "D0021")
        XCTAssertFalse(find(app, "voice.mic.D0021", timeout: 2).exists, "Mic button must not appear when flag is off")
        XCTAssertFalse(find(app, "voice.strip.v14-seed-own", timeout: 2).exists, "Own voice strip must not appear when flag is off")
        XCTAssertFalse(find(app, "voice.strip.v14-seed-partner", timeout: 2).exists, "Partner voice strip must not appear when flag is off")
    }

    func testRecordCancelSavePlayEditAndDeleteFlow() {
        let app = launchApp(voiceEnabled: true, language: "zh-Hans", extraArguments: ["-MomentsUITestVoiceSeed"])
        defer { app.terminate() }

        // 1. Grid card shows subtle waveform badge for photo with seeded voice memories.
        let gridBadge = find(app, "library.voice.badge.D0021")
        XCTAssertTrue(gridBadge.exists, "Grid card should display waveform badge when photo has voice memories")

        // 2. Open D0021 viewer + info panel: partner plum strip, own terracotta strip, count, mic button.
        openPhotoWithInfo(app, itemID: "D0021")
        let partnerStrip = find(app, "voice.strip.v14-seed-partner")
        let ownStrip = find(app, "voice.strip.v14-seed-own")
        let micButton = find(app, "voice.mic.D0021")
        XCTAssertTrue(partnerStrip.exists, "Partner plum voice strip should appear")
        XCTAssertTrue(ownStrip.exists, "Own terracotta voice strip should appear")
        XCTAssertTrue(micButton.exists, "Mic entry button should appear inside MemoryEditor")

        // 3. Play partner strip -> speed chip appears and cycles 1× -> 1.5× -> pause.
        let partnerPlay = find(app, "voice.strip.v14-seed-partner.play")
        partnerPlay.click()
        let partnerSpeed = find(app, "voice.strip.v14-seed-partner.speed")
        XCTAssertTrue(partnerSpeed.exists, "Speed chip should appear while partner voice is playing")
        partnerSpeed.click()
        capture(app, "v14-6a-01-info-panel-strips-zh")
        partnerPlay.click()

        // 4. Start inline recorder -> capture -> cancel (handle > 5 s confirmation dialog if elapsed > 5 s) -> bar closes without adding a clip.
        micButton.click()
        let recorderBar = find(app, "voice.recorder.bar")
        XCTAssertTrue(recorderBar.exists, "Inline recorder bar should appear on mic click")
        XCTAssertTrue(find(app, "voice.recorder.timer").exists, "Monospaced timer should appear in recorder bar")
        capture(app, "v14-6a-02-recorder-bar-zh")
        find(app, "voice.recorder.cancel").click()
        let discardConfirm = app.descendants(matching: .button).matching(NSPredicate(format: "identifier == 'voice.recorder.discardConfirm' OR title == '放弃录音'")).firstMatch
        if discardConfirm.waitForExistence(timeout: 2) {
            discardConfirm.click()
        }
        let barGone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: recorderBar)
        XCTAssertEqual(XCTWaiter.wait(for: [barGone], timeout: 5), .completed, "Cancel should dismiss recorder bar")

        // 5. Start recording again -> click Done -> saved clip appears (count becomes 2 / 3) & handwritten memory intact.
        micButton.click()
        XCTAssertTrue(recorderBar.waitForExistence(timeout: 5))
        find(app, "voice.recorder.done").click()
        let countLabel = find(app, "voice.own.count.D0021")
        let twoClips = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS '2' OR label CONTAINS '2'"), object: countLabel)
        XCTAssertEqual(XCTWaiter.wait(for: [twoClips], timeout: 8), .completed, "Saving recording should increment own voice count to 2")

        let memoryField = find(app, "library.memory.D0021")
        let originalHandwritten = (memoryField.value as? String) ?? ""

        // 6. Edit own seeded transcript in place -> handwritten Memory stays untouched.
        scrollInfoPanelDown(app, deltaY: -200)
        let ownTranscript = find(app, "voice.strip.v14-seed-own.transcript")
        XCTAssertTrue(ownTranscript.exists, "Own transcript should be clickable for inline edit")
        ownTranscript.click()
        let editor = find(app, "voice.strip.v14-seed-own.editor")
        XCTAssertTrue(editor.exists, "Inline transcript editor should appear on click")
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText("Edited bridge transcript")
        editor.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        if !ownTranscript.waitForExistence(timeout: 3) {
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        }
        XCTAssertTrue(ownTranscript.waitForExistence(timeout: 6), "Transcript view should return after submit")
        XCTAssertEqual((memoryField.value as? String) ?? "", originalHandwritten, "Editing voice transcript must never overwrite handwritten memory")

        // 7. Delete seeded own voice via ··· menu + confirmationDialog -> strip disappears, handwritten memory stays.
        scrollInfoPanelDown(app, deltaY: -200)
        find(app, "voice.strip.v14-seed-own.more").click()
        let deleteMenuItem = app.menuItems.matching(NSPredicate(format: "identifier == 'voice.strip.v14-seed-own.menu.delete' OR title == '删除语音回忆' OR title == 'Delete voice memory'")).firstMatch
        XCTAssertTrue(deleteMenuItem.waitForExistence(timeout: 5), "Delete menu item should appear in more menu")
        deleteMenuItem.click()
        let confirmButton: XCUIElement = {
            let inSheet = app.sheets.buttons["删除语音回忆"]
            if inSheet.waitForExistence(timeout: 4) { return inSheet }
            let inDialog = app.dialogs.buttons["删除语音回忆"]
            if inDialog.waitForExistence(timeout: 3) { return inDialog }
            return app.descendants(matching: .button).matching(NSPredicate(format: "identifier == 'voice.strip.v14-seed-own.deleteConfirm' OR title == '删除语音回忆'")).firstMatch
        }()
        XCTAssertTrue(confirmButton.waitForExistence(timeout: 4), "Delete confirmation dialog should appear")
        capture(app, "v14-6a-03-delete-confirm-zh")
        confirmButton.click()
        let stripRemoved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: ownStrip)
        XCTAssertEqual(XCTWaiter.wait(for: [stripRemoved], timeout: 6), .completed, "Confirmed delete should remove own voice strip")
        XCTAssertEqual((memoryField.value as? String) ?? "", originalHandwritten, "Deleting voice memory must preserve handwritten memory")
    }

    func testSmallWindow900x600AndReduceMotion() {
        let app = launchApp(
            voiceEnabled: true,
            language: "zh-Hans",
            extraArguments: ["-MomentsUITestVoiceSeed", "-MomentsUITestStartSmall", "-MomentsUITestReduceMotion"]
        )
        defer { app.terminate() }

        let windowFrame = app.windows.firstMatch.frame
        XCTAssertLessThanOrEqual(windowFrame.width, 920, "Window should start at 900×600 small size: \(windowFrame)")

        let badge = find(app, "library.voice.badge.D0021")
        XCTAssertTrue(badge.exists, "Grid waveform badge should appear in 900×600 small window")
        XCTAssertGreaterThanOrEqual(badge.frame.minX, windowFrame.minX - 1, "Grid waveform badge overflowed left of 900×600 window: \(badge.frame) vs \(windowFrame)")
        XCTAssertLessThanOrEqual(badge.frame.maxX, windowFrame.maxX + 1, "Grid waveform badge overflowed right of 900×600 window: \(badge.frame) vs \(windowFrame)")

        openPhotoWithInfo(app, itemID: "D0021")
        let partnerStrip = find(app, "voice.strip.v14-seed-partner")
        let ownStrip = find(app, "voice.strip.v14-seed-own")
        let ownMore = find(app, "voice.strip.v14-seed-own.more")
        let micButton = find(app, "voice.mic.D0021")
        XCTAssertTrue(partnerStrip.exists && ownStrip.exists && ownMore.exists && micButton.exists)
        XCTAssertLessThanOrEqual(partnerStrip.frame.maxX, windowFrame.maxX + 1, "Partner strip overflowed 900×600 window")
        XCTAssertLessThanOrEqual(ownStrip.frame.maxX, windowFrame.maxX + 1, "Own strip overflowed 900×600 window")
        XCTAssertLessThanOrEqual(ownMore.frame.maxX, windowFrame.maxX + 1, "Own strip more menu overflowed 900×600 window")

        micButton.click()
        let recorderBar = find(app, "voice.recorder.bar")
        XCTAssertTrue(recorderBar.exists, "Recorder bar should appear under Reduce Motion in 900×600 window")
        XCTAssertLessThanOrEqual(recorderBar.frame.maxX, windowFrame.maxX + 1, "Recorder bar overflowed 900×600 window")
        capture(app, "v14-6a-04-small-900x600-reduce-motion-zh")
        find(app, "voice.recorder.cancel").click()
    }
}
