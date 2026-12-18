import XCTest

/// End-to-end iPhone UI tests for V14-7b PR2 (`ChapterReadDayView` & `Recent` voice display):
/// - `ChapterReadDayView`: compact own terracotta & partner plum playback strips on `D0029`,
///   in-place play/pause, blind-box partner voice masking on `D0032`, and flag-off parity.
/// - `Recent`: partner voice activity row with plum `waveform` chip + duration + preview,
///   tap opens `WritingPage`, blind-box masking hides transcript & chip, and flag-off parity.
final class ChapterReadAndRecentVoiceUITests: PhoneUITestCase {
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

    func testChapterReadCompactVoicePlaybackBlindBoxMaskingAndFlagOff() {
        // 1. Flag OFF shows zero voice strips in ChapterRead.
        launch(open: "chapter/journeyC", language: "zh-Hans", more: ["-MomentsVoiceMemories", "NO"])
        _ = expect("chapter.cover", "Chapter cover did not appear")
        XCTAssertFalse(app.buttons["voice.strip.demo-voice-D0029-me.play"].exists, "Voice strip must stay hidden when flag is OFF")

        // 2. Flag ON + blind-box seed: D0029 shows compact own + partner strips playable inline;
        //    D0032 (sealed blind box) masks partner voice completely with zero transcript leak.
        launch(
            open: "chapter/journeyC",
            language: "zh-Hans",
            more: ["-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed", "-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed"]
        )
        _ = expect("chapter.cover", "Chapter cover did not appear with voice flag ON")
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: timeout))

        var sawOwnAndPartnerStrips = false
        var sawMaskedD0032 = false
        for _ in 0..<8 {
            if !sawOwnAndPartnerStrips,
               let ownPlay = find("voice.strip.demo-voice-D0029-me.play", timeout: 0.6), ownPlay.isHittable,
               let partnerPlay = find("voice.strip.demo-voice-D0029-partner.play", timeout: 0.6), partnerPlay.isHittable,
               partnerPlay.frame.maxY < app.windows.firstMatch.frame.height - 150 {
                XCTAssertFalse(
                    app.buttons["voice.strip.demo-voice-D0029-me.more"].exists,
                    "Compact own voice strip in ChapterReadDayView must not expose ··· menu (mockup S2)"
                )
                XCTAssertFalse(
                    app.buttons["voice.strip.demo-voice-D0029-partner.more"].exists,
                    "Compact partner voice strip in ChapterReadDayView must not expose ··· menu"
                )
                ownPlay.tap()
                settle(0.25)
                captureShot("v14-7b-chapter-read-voice-zh")
                ownPlay.tap()
                sawOwnAndPartnerStrips = true
            }
            if !sawMaskedD0032, let masked = find("chapter.memory.masked", timeout: 0.6), masked.isHittable {
                sawMaskedD0032 = true
            }
            XCTAssertFalse(app.buttons["voice.strip.demo-voice-D0032-partner.play"].exists, "Partner voice under sealed blind box must not appear in ChapterRead")
            XCTAssertFalse(
                app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Secret partner voice'")).firstMatch.exists,
                "Partner voice transcript must never leak in ChapterRead"
            )
            if sawOwnAndPartnerStrips && sawMaskedD0032 { break }
            scroll.swipeUp()
            settle(0.3)
        }
        XCTAssertTrue(sawOwnAndPartnerStrips, "Compact own and partner voice strips missing on D0029 in ChapterRead")
        XCTAssertTrue(sawMaskedD0032, "Blind-box veil missing on D0032 in ChapterRead")
    }

    func testRecentVoiceUpdateRowOpensPhotoMasksBlindBoxAndFlagOff() {
        // 1. Flag OFF shows zero voice chips in Recent.
        launch(scenario: "threeChapters", open: nil, language: "zh-Hans", more: ["-MomentsVoiceMemories", "NO"])
        if let recentTab = find("tab.recent", timeout: 5) { recentTab.tap() }
        _ = expect("recent.whatsNew.card", "Recent What's new card missing with flag OFF")
        XCTAssertFalse(app.descendants(matching: .any)["recent.update.voiceChip"].exists, "Voice chip must stay hidden in Recent when flag is OFF")

        // 2. Flag ON + blind-box seed: shows voice chip rows for unsealed partner voices, hides secret blind-box voice transcript,
        //    and tapping a voice update row opens WritingPage directly.
        launch(
            scenario: "threeChapters",
            open: nil,
            language: "zh-Hans",
            more: ["-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed", "-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed"]
        )
        if let recentTab = find("tab.recent", timeout: 5) { recentTab.tap() }
        _ = expect("recent.whatsNew.card", "Recent What's new card missing with voice flag ON")
        let chip = expect("recent.update.voiceChip", "Partner voice waveform chip missing in Recent")
        XCTAssertTrue(chip.exists)
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Secret partner voice'")).firstMatch.exists,
            "Sealed blind-box partner voice transcript must never leak in Recent"
        )
        captureShot("v14-7b-recent-voice-zh")

        // Tap the voice row -> navigates straight to WritingPage.
        chip.tap()
        _ = expect("writing.panel.reading", "Tapping Recent voice update row did not open WritingPage")
    }
}
