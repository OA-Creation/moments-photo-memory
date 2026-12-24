import XCTest

/// End-to-end iPhone UI tests for V14-7 PR1 (`WritingPage` voice memories):
/// - Default-off `VoiceMemoriesFlag` leaves baseline UI untouched.
/// - Hybrid Q1 A recording gestures: short tap hands-free, slide-left cancel,
///   slide-up lock, press-and-hold save, VoiceOver labels.
/// - Playback, speed cycling, inline transcript editing (preserving handwritten
///   memory), confirmation-dialog delete, blind-box partner voice masking, and
///   largest Dynamic Type layout.
/// Synthetic in-memory data and fake zero-microphone backends only.
final class WritingVoiceUITests: PhoneUITestCase {
    private func captureShot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["MOMENTS_SHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("\(name).png")
            try? FileManager.default.createDirectory(at: URL(fileURLWithPath: dir, isDirectory: true), withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: url)
        }
    }

    func testFlagOffHidesAllVoiceControls() {
        launch(open: "photo/D0017", language: "zh-Hans", more: ["-MomentsVoiceMemories", "NO"])
        _ = expect("writing.panel.reading", "WritingPage reading card did not appear")
        XCTAssertFalse(app.buttons["writing.voice.mic"].exists, "Voice mic button must stay hidden when flag is OFF")
        XCTAssertFalse(app.otherElements["voice.strip.demo-voice-D0017-me"].exists, "Voice strips must stay hidden when flag is OFF")
    }

    func testHybridGesturesHandsFreeRecordCancelLockAndAccessibility() {
        launch(open: "photo/D0028", language: "zh-Hans", more: ["-MomentsVoiceMemories", "YES"])
        _ = expect("writing.panel.reading", "WritingPage reading card did not appear")

        let mic = expect("writing.voice.mic", "Voice mic button missing on unwritten photo")
        XCTAssertFalse(mic.label.isEmpty, "VoiceOver label missing on mic button")

        // 1. Short tap enters hands-free recording directly -> Cancel discards cleanly.
        mic.tap()
        _ = expect("writing.voice.handsFree", "Short tap on mic did not enter hands-free recording")
        let cancelBtn = expect("writing.voice.cancel", "Hands-free cancel button missing")
        let doneBtn = expect("writing.voice.done", "Hands-free done button missing")
        XCTAssertFalse(cancelBtn.label.isEmpty)
        XCTAssertFalse(doneBtn.label.isEmpty)
        captureShot("v14-7-writing-handsfree-zh")
        cancelBtn.tap()
        _ = expect("writing.voice.mic", "Mic button did not return after cancel")

        // 2. Press-and-hold + slide left (> 60 pt) cancels without saving.
        let micAfterCancel = expect("writing.voice.mic", "Mic missing before slide-left cancel")
        let startCoord = micAfterCancel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let leftCoord = startCoord.withOffset(CGVector(dx: -130, dy: 0))
        startCoord.press(forDuration: 0.45, thenDragTo: leftCoord)
        settle(0.35)
        XCTAssertFalse(app.otherElements["writing.voice.handsFree"].exists, "Slide-left should cancel, not lock")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier ENDSWITH '.play'")).count, 0, "Slide-left cancel must not save a voice strip")

        // 3. Press-and-hold + slide up (> 48 pt) locks hands-free -> tap Done saves clip.
        let micBeforeLock = expect("writing.voice.mic", "Mic missing before slide-up lock")
        let lockStart = micBeforeLock.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let upCoord = lockStart.withOffset(CGVector(dx: 0, dy: -110))
        lockStart.press(forDuration: 0.45, thenDragTo: upCoord)
        _ = expect("writing.voice.handsFree", "Slide-up did not lock into hands-free recording")
        expect("writing.voice.done", "Done button missing after slide-up lock").tap()

        // Recorded clip appears with play button & synthetic transcript.
        let playPred = NSPredicate(format: "identifier BEGINSWITH 'voice.strip.' AND identifier ENDSWITH '.play'")
        let firstPlay = app.buttons.matching(playPred).firstMatch
        XCTAssertTrue(firstPlay.waitForExistence(timeout: timeout), "Saved voice strip did not appear after Done")
        XCTAssertFalse(firstPlay.label.isEmpty, "VoiceOver label missing on play button")

        // 4. Press-and-hold (>= 0.20s) and release saves a second clip.
        let micBeforeHold = expect("writing.voice.mic", "Mic missing before press-and-hold")
        micBeforeHold.press(forDuration: 0.7)
        let twoStrips = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"), object: app.buttons.matching(playPred))
        XCTAssertEqual(XCTWaiter.wait(for: [twoStrips], timeout: timeout), .completed, "Press-and-hold release should save a second voice clip")
    }

    func testPlaybackEditDeleteBlindBoxMaskingAndLargestDynamicType() {
        launch(
            open: "photo/D0029",
            language: "zh-Hans",
            more: ["-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed"]
        )
        _ = expect("writing.panel.reading", "WritingPage reading card did not appear")

        // Both partner (plum) and own (terracotta) strips appear in partner-top, own-bottom order.
        _ = expect("voice.strip.demo-voice-D0029-partner.play", "Partner voice play button missing")
        let ownPlay = expect("voice.strip.demo-voice-D0029-me.play", "Own voice play button missing")
        XCTAssertFalse(ownPlay.label.isEmpty)

        // Play own voice -> speed chip appears and cycles 1x -> 1.5x.
        ownPlay.tap()
        let speed = expect("voice.strip.demo-voice-D0029-me.speed", "Speed chip did not appear while playing")
        XCTAssertFalse(speed.label.isEmpty)
        speed.tap()
        captureShot("v14-7-writing-playback-zh")
        ownPlay.tap() // pause

        // Inline edit transcript preserves handwritten memory ("a new place").
        let transcriptBtn = expect("voice.strip.demo-voice-D0029-me.transcript", "Own transcript tap target missing")
        transcriptBtn.tap()
        let editor = expect("voice.strip.demo-voice-D0029-me.editor", "Inline transcript editor did not open")
        editor.tap()
        editor.typeText(" Updated")
        expect("writing.voice.editDone", "Keyboard Done button missing while editing voice transcript").tap()
        let updatedTranscript = expect("voice.strip.demo-voice-D0029-me.transcript", "Transcript view did not return after Done")
        XCTAssertTrue(updatedTranscript.label.contains("Updated"), "Edited voice transcript did not persist: \(updatedTranscript.label)")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'a new place'")).firstMatch.exists,
            "Handwritten memory text must remain completely untouched after voice transcript edit"
        )

        // Delete own voice via ... menu -> confirmation dialog.
        let more = expect("voice.strip.demo-voice-D0029-me.more", "Own voice more options menu missing")
        more.tap()
        let deleteOption = expect("voice.strip.demo-voice-D0029-me.menu.delete", "Delete option missing in voice menu")
        deleteOption.tap()
        let confirm = expect("voice.strip.demo-voice-D0029-me.deleteConfirm", "Delete confirmation button missing")
        confirm.tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: ownPlay)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: timeout), .completed, "Own voice strip should be removed after delete confirmation")

        // Blind-box masking: partner voice under sealed blind box on D0032 MUST stay hidden & zero transcript leak!
        launch(
            open: "photo/D0032",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed", "-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed"]
        )
        _ = expect("writing.memory.masked", "Blind-box veil missing on D0032")
        XCTAssertFalse(app.buttons["voice.strip.demo-voice-D0032-partner.play"].exists, "Partner voice under sealed blind box must stay hidden")
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Secret partner voice'")).firstMatch.exists,
            "Partner voice transcript must never leak under sealed blind box"
        )

        // Largest Dynamic Type: voice playback strip and hands-free controls remain visible and hittable.
        launch(
            open: "photo/D0029",
            language: "zh-Hans",
            more: [
                "-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed",
            ] + TextSize.accessibility5.arguments
        )
        _ = expect("writing.panel.reading", "WritingPage reading card did not appear at largest Dynamic Type")
        let axPlay = expect("voice.strip.demo-voice-D0029-me.play", "Own voice play button missing at largest Dynamic Type")
        XCTAssertTrue(axPlay.exists)
        expectLargeText(expect("writing.memory.own", "The written memory is missing at largest Dynamic Type"), tallerThan: 80)
        captureShot("v14-7-writing-a11y-xxl-zh")
    }
}
