import XCTest

/// Targeted UI tests for CA1d-iOS-2 (iPhone blind-box masking, part 2):
/// verifies Recent ("On This Day" + "What's new") and WritingPage mask sealed
/// partner memories (and hide their comments and earlier versions) behind
/// `-MomentsCoupleRituals YES` while keeping flag-off behavior identical to
/// main. Uses synthetic in-memory demo data only (`-MomentsUITestBlindBoxSeed`).
final class PhoneBlindBoxPart2UITests: PhoneUITestCase {
    private let sealedPartnerText = "Synthetic memory: one more photo."
    private let sealedCommentText = "Synthetic blind-box comment: hidden until both write."
    private let placeholderText = "Already written — yours and theirs open together"

    func testRecentOnThisDayAndWritingPageMaskSealedPartnerWhenFlagEnabled() {
        // D0032 is captured on 2000-03-12 and is the only photo on that day with
        // a memory (a sealed partner memory under -MomentsUITestBlindBoxSeed).
        // Setting the On This Day reference date to 2026-03-12 surfaces D0032 on
        // Recent's On This Day card and opens WritingPage on tap.
        launch(
            more: [
                "-MomentsCoupleRituals", "YES",
                "-MomentsUITestBlindBoxSeed",
                "-MomentsPhoneOnThisDayDate", "2026-03-12",
            ]
        )

        let onThisDayCard = expect("recent.onThisDay.card", "Recent On This Day card did not appear")
        let onThisDayOpen = expect("recent.onThisDay.open", "Recent On This Day open button did not appear")
        let maskedLine = find("recent.onThisDay.memory.masked", timeout: 2)
        XCTAssertTrue(
            onThisDayOpen.label.contains(placeholderText)
                || onThisDayCard.label.contains(placeholderText)
                || (maskedLine?.label.contains(placeholderText) ?? false),
            "Recent On This Day card did not show approved placeholder: open=\(onThisDayOpen.label)"
        )
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedPartnerText)).firstMatch.exists,
            "sealed partner memory leaked on Recent tab"
        )
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedCommentText)).firstMatch.exists,
            "comment under sealed partner memory leaked on Recent tab"
        )

        // Open D0032 from Recent -> WritingPage must mask the partner memory
        // and withhold its comment and Earlier versions button.
        onThisDayOpen.tap()
        _ = expect("writing.panel.reading", "WritingPage reading panel did not appear")

        let writingMasked = expect(
            "writing.memory.masked",
            "WritingPage did not mask sealed partner memory"
        )
        XCTAssertTrue(
            writingMasked.label.contains(placeholderText),
            "WritingPage masked card did not show approved placeholder: \(writingMasked.label)"
        )
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedPartnerText)).firstMatch.exists,
            "sealed partner memory leaked on WritingPage"
        )
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedCommentText)).firstMatch.exists,
            "comment under sealed partner memory leaked on WritingPage"
        )
        XCTAssertNil(
            find("writing.earlierVersions.partner", timeout: 0.6),
            "Earlier versions button must not appear for a sealed partner memory"
        )
    }

    func testRecentOnThisDayAndWritingPageShowPlaintextWhenFlagDisabled() {
        launch(
            more: [
                "-MomentsCoupleRituals", "NO",
                "-MomentsUITestBlindBoxSeed",
                "-MomentsPhoneOnThisDayDate", "2026-03-12",
            ]
        )

        let onThisDayOpen = expect("recent.onThisDay.open", "Recent On This Day open button did not appear")
        XCTAssertTrue(
            onThisDayOpen.label.contains(sealedPartnerText)
                || app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedPartnerText)).firstMatch.waitForExistence(timeout: 2),
            "flag OFF should show partner memory plaintext on Recent On This Day: \(onThisDayOpen.label)"
        )
        XCTAssertNil(
            find("recent.onThisDay.memory.masked", timeout: 0.6),
            "flag OFF must not show blind-box mask on Recent On This Day"
        )

        onThisDayOpen.tap()
        _ = expect("writing.panel.reading", "WritingPage reading panel did not appear")
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedPartnerText)).firstMatch.waitForExistence(timeout: timeout),
            "flag OFF should show partner memory plaintext identically to main on WritingPage"
        )
        XCTAssertNil(
            find("writing.memory.masked", timeout: 1),
            "flag OFF must not show blind-box mask on WritingPage"
        )
    }
}
