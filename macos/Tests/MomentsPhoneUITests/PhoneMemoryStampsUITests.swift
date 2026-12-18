import XCTest

/// Targeted iPhone UI tests for Batch 5 CA3 (`P-Couple-A`, `#20`):
/// - Five warm-paper heart stamps in WritingPage and ChapterRead (open tray,
///   apply, switch, remove, and partner's muted-plum badge on own memory).
/// - Frosted warm-paper blind-box veil on sealed partner memories (zero text
///   leak before saving, deferred autosave while typing, Save & Open Together
///   unsealing both with the sage "Opened together" badge).
/// - Opt-in default-OFF "Reveal together" toggle on brand-new own memories
///   only when sharing with a partner (hidden on existing own memories).
/// - Complete feature gating behind `-MomentsCoupleRituals YES`.
/// Uses synthetic in-memory demo data only (`-MomentsUITestBlindBoxSeed`,
/// `-MomentsUITestCoupleStamps`).
final class PhoneMemoryStampsUITests: PhoneUITestCase {
    private let sealedPartnerText = "Synthetic memory: one more photo."
    private let secretCopyMarker = "one more photo"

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

    func testStampsTrayApplySwitchRemoveAndChapterReadSurface() {
        launch(
            open: "photo/D0017",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed", "-MomentsUITestCoupleStamps"]
        )

        _ = expect("writing.panel.reading", "WritingPage reading card did not appear")

        // Partner's quiet plum stamp pill on my own memory must be visible.
        _ = expect("memory.stamps.applied.partner.demo-memory-D0017-me", "Partner stamp badge missing on own memory")

        // Open the 5-stamp tray under partner's memory.
        let trigger = expect("memory.stamps.trigger.demo-memory-D0017-partner", "Stamp trigger missing under partner memory")
        trigger.tap()

        _ = expect("memory.stamps.tray.demo-memory-D0017-partner", "5-stamp tray did not open")
        for kind in ["love", "laughed", "hug", "i_remember_too", "want_to_go_again"] {
            _ = expect("memory.stamps.option.demo-memory-D0017-partner.\(kind)", "Stamp option \(kind) missing")
        }
        captureShot("ca3-writing-stamps-tray-zh")

        // Apply "I remember too" stamp.
        expect("memory.stamps.option.demo-memory-D0017-partner.i_remember_too", "i_remember_too option missing").tap()
        let applied = expect("memory.stamps.applied.me.demo-memory-D0017-partner", "Applied stamp pill did not appear")
        captureShot("ca3-writing-stamps-applied-zh")

        // Reopen tray and tap active stamp again to remove it.
        applied.tap()
        expect("memory.stamps.option.demo-memory-D0017-partner.i_remember_too", "i_remember_too option missing on second open").tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: applied)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed, "Tapping active stamp again should remove it")

        // Verify ChapterRead surface: opened-together badge + partner stamp badge + stamp trigger + frosted veil.
        launch(
            open: "chapter/journeyC",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed", "-MomentsUITestCoupleStamps"]
        )
        _ = expect("chapter.cover", "Chapter cover did not appear")
        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: timeout))

        var sawOpenedBadge = false
        var sawPartnerStamp = false
        var sawMaskedVeil = false
        for _ in 0..<8 {
            if !sawOpenedBadge, let opened = find("memory.blindbox.opened.D0029", timeout: 0.6), opened.isHittable {
                sawOpenedBadge = true
                if find("memory.stamps.applied.partner.demo-memory-D0029-me", timeout: 0.6) != nil {
                    sawPartnerStamp = true
                }
                captureShot("ca3-chapter-read-stamps-zh")
            }
            if !sawMaskedVeil, let masked = find("chapter.memory.masked", timeout: 0.6), masked.isHittable {
                sawMaskedVeil = true
            }
            XCTAssertFalse(
                app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", secretCopyMarker)).firstMatch.exists,
                "Sealed partner text leaked in ChapterRead"
            )
            if sawOpenedBadge && sawPartnerStamp && sawMaskedVeil { break }
            scrollView.swipeUp()
            settle(0.3)
        }
        XCTAssertTrue(sawOpenedBadge, "Opened together badge missing on D0029 in ChapterRead")
        XCTAssertTrue(sawPartnerStamp, "Partner stamp badge missing on D0029 own memory in ChapterRead")
        XCTAssertTrue(sawMaskedVeil, "Frosted blind-box veil missing on D0032 in ChapterRead")
    }

    func testBlindBoxVeilStaysSealedWhileTypingAndOpensTogetherOnSave() {
        launch(
            open: "photo/D0032",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed", "-MomentsUITestCoupleStamps"]
        )

        _ = expect("writing.panel.reading", "WritingPage reading panel did not appear")
        let veil = expect("writing.memory.masked", "Frosted blind-box veil did not appear on sealed partner memory")
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", secretCopyMarker)).firstMatch.exists,
            "Sealed partner text must never leak before saving"
        )
        captureShot("ca3-writing-blindbox-veiled-zh")

        // Tap prompt, type answer, wait > 1.3s (past normal autosave) -> must stay sealed and offer Save & Open Together.
        expect("writing.prompt", "Answer prompt missing").tap()
        let editor = expect("writing.editor", "Memory editor did not focus")
        editor.tap()
        editor.typeText("海风很轻，我们一起记下这一刻。")
        let openButton = expect("memory.blindbox.openButton.D0032", "Save & Open Together button missing while answering blind box")
        settle(1.4)
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", secretCopyMarker)).firstMatch.exists,
            "Mid-typing pause must never prematurely unseal partner memory"
        )

        // Tap Save & Open Together -> reveals partner memory, hides veil, shows sage Opened together badge & stamps!
        openButton.tap()
        _ = expect("memory.blindbox.opened.D0032", "Opened together badge did not appear after saving")
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedPartnerText)).firstMatch.waitForExistence(timeout: timeout),
            "Partner memory text should reveal once both write"
        )
        XCTAssertFalse(veil.exists, "Blind-box veil should vanish once opened together")
        _ = expect("memory.stamps.trigger.demo-memory-D0032-partner", "Stamp trigger should appear once partner memory opens")
        captureShot("ca3-writing-blindbox-opened-zh")
    }

    func testRevealTogetherToggleDefaultsOffWorksOnNewOwnMemoryAndHiddenOnExisting() {
        launch(
            open: "photo/D0028",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "YES"]
        )

        // Review Fix #2: clean reading mode must NOT show the Reveal together toggle before entering writing mode.
        _ = expect("writing.panel.reading", "Reading panel missing on unwritten photo")
        XCTAssertNil(find("memory.blindbox.toggle.D0028", timeout: 1.0), "Clean reading mode must not show Reveal together toggle")

        expect("writing.prompt", "Write prompt missing on unwritten photo").tap()
        _ = expect("writing.editor", "Editor did not open")

        let toggle = expect("memory.blindbox.toggle.D0028", "Reveal together toggle missing on brand-new own memory")
        XCTAssertNil(find("memory.blindbox.hint.D0028", timeout: 0.6), "Reveal together toggle must default to OFF")

        toggle.tap()
        _ = expect("memory.blindbox.hint.D0028", "Turning on Reveal together should show guidance caption")
        captureShot("ca3-writing-reveal-toggle-zh")

        let editor = expect("writing.editor", "Editor missing after toggling")
        editor.tap()
        editor.typeText("偷偷写下的这一刻，等你也写完。")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22)).tap()

        _ = expect("writing.panel.reading", "Should settle to reading mode")
        _ = expect("memory.blindbox.waiting.D0028", "Waiting for partner label missing on sealed own memory")

        // Existing own memory (D0024) must NOT show the Reveal together toggle when editing.
        launch(
            open: "photo/D0024",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "YES"]
        )
        expect("writing.memory.own", "Own memory missing on D0024").tap()
        _ = expect("writing.editor", "Editor did not open on D0024")
        XCTAssertNil(find("memory.blindbox.toggle.D0024", timeout: 1.0), "Existing own memory must never show Reveal together toggle")
    }

    func testCoupleRitualsHiddenWhenFlagIsOff() {
        launch(
            open: "photo/D0017",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "NO", "-MomentsUITestBlindBoxSeed", "-MomentsUITestCoupleStamps"]
        )
        _ = expect("writing.panel.reading", "WritingPage reading panel missing")
        XCTAssertNil(find("memory.stamps.trigger.demo-memory-D0017-partner", timeout: 1.0), "Stamp trigger must stay hidden when flag is off")
        XCTAssertNil(find("memory.stamps.applied.partner.demo-memory-D0017-me", timeout: 0.6), "Partner stamp badge must stay hidden when flag is off")

        launch(
            open: "photo/D0028",
            language: "zh-Hans",
            more: ["-MomentsCoupleRituals", "NO"]
        )
        expect("writing.prompt", "Write prompt missing").tap()
        _ = expect("writing.editor", "Editor did not open")
        XCTAssertNil(find("memory.blindbox.toggle.D0028", timeout: 1.0), "Reveal together toggle must stay hidden when flag is off")
    }
}
