import XCTest

/// Targeted UI tests for CA1d-iOS-1 (iPhone blind-box masking, part 1):
/// verifies Chapter Read and Moments Calendar day drawer mask sealed partner
/// memories (and hide their comments) behind `-MomentsCoupleRituals YES` while
/// leaving unlocked both-wrote memories visible and keeping flag-off behavior
/// identical to main. Uses synthetic in-memory demo data only (`-MomentsUITestBlindBoxSeed`).
final class PhoneBlindBoxPart1UITests: PhoneUITestCase {
    private let sealedPartnerText = "Synthetic memory: one more photo."
    private let sealedCommentText = "Synthetic blind-box comment: hidden until both write."
    private let unlockedPartnerText = "Synthetic memory: I remember the light."
    private let placeholderText = "Already written — yours and theirs open together"

    func testChapterReadAndMomentsCalendarMaskSealedPartnerWhenFlagEnabled() {
        launch(
            open: "chapter/journeyC",
            more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed"]
        )

        expect("chapter.cover", "chapter cover did not appear")

        // Scroll through journeyC (6 synthetic photos): D0029 (both wrote) is unsealed,
        // D0032 (partner-only sealed) shows the approved placeholder and hides its text + comment.
        let scrollView: XCUIElement = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: timeout), "chapter scroll view did not appear")

        var sawUnlockedPartner = false
        var sawMaskedPlaceholder = false
        for _ in 0..<8 {
            if app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", unlockedPartnerText)).firstMatch.exists {
                sawUnlockedPartner = true
            }
            if let masked = find("chapter.memory.masked", timeout: 0.6) {
                sawMaskedPlaceholder = true
                XCTAssertTrue(
                    masked.label.contains(placeholderText),
                    "masked placeholder did not show approved copy: \(masked.label)"
                )
            }
            // Sealed partner text and its comment must never appear anywhere in Chapter Read.
            XCTAssertFalse(
                app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedPartnerText)).firstMatch.exists,
                "sealed partner memory leaked in Chapter Read"
            )
            XCTAssertFalse(
                app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedCommentText)).firstMatch.exists,
                "comment under sealed partner memory leaked in Chapter Read"
            )
            if sawUnlockedPartner && sawMaskedPlaceholder { break }
            scrollView.swipeUp()
            settle(0.3)
        }

        XCTAssertTrue(sawUnlockedPartner, "both-wrote partner memory on D0029 should remain unsealed in Chapter Read")
        XCTAssertTrue(sawMaskedPlaceholder, "sealed partner memory on D0032 did not show chapter.memory.masked")

        // Navigate back and open Moments -> Calendar mode: D0032 sits on the newest day
        // (default selected day in Calendar), so the day quick-look card must show the
        // masked placeholder instead of the secret partner text.
        expect("chapter.back", "chapter back button missing").tap()
        XCTAssertTrue(openTab("tab.moments"), "Moments tab is missing")
        let switcher = expect("moments.browseMode", "Grid | Calendar switch is missing")
        switcher.buttons.element(boundBy: 1).tap()

        _ = expect("moments.calendar.month.grid", "Month calendar grid did not appear")
        _ = expect("moments.calendar.dayCard", "Day quick-look card did not appear")

        let calendarMasked = expect(
            "moments.calendar.dayCard.memory.masked",
            "Moments Calendar day drawer did not mask sealed partner memory on default selected day"
        )
        XCTAssertTrue(
            calendarMasked.label.contains(placeholderText),
            "Calendar masked entry did not show approved placeholder copy: \(calendarMasked.label)"
        )
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedPartnerText)).firstMatch.exists,
            "sealed partner memory leaked in Moments Calendar day drawer"
        )
    }

    func testChapterReadShowsPlaintextWhenCoupleRitualsFlagDisabled() {
        launch(
            open: "chapter/journeyC",
            more: ["-MomentsCoupleRituals", "NO", "-MomentsUITestBlindBoxSeed"]
        )

        expect("chapter.cover", "chapter cover did not appear")
        let scrollView: XCUIElement = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: timeout), "chapter scroll view did not appear")

        var sawPlaintext = false
        for _ in 0..<8 {
            if app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sealedPartnerText)).firstMatch.exists {
                sawPlaintext = true
                break
            }
            scrollView.swipeUp()
            settle(0.3)
        }

        XCTAssertTrue(sawPlaintext, "flag OFF should show partner memory plaintext identically to main")
        XCTAssertNil(find("chapter.memory.masked", timeout: 1), "flag OFF must not show blind-box mask")
    }
}
