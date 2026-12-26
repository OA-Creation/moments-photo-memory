import XCTest

/// UI tests for the iPhone chapter reading page (package U2, mock-ups A4, A4b, N3).
/// Each test keeps to one launch on the synthetic three-chapter library.
final class ChapterReadUITests: PhoneUITestCase {
    func testChapterReadCoverDaysScrollAndOpensPhoto() {
        launch(open: "chapter/journeyB")

        expect("chapter.cover", "the chapter cover did not appear")
        expect("chapter.cover.title", "the cover title did not appear")
        expect("chapter.cover.subtitle", "the cover date and count subtitle did not appear")
        expect("chapter.cover.shared", "the shared badge did not appear on the cover")
        expect("chapter.day", "no day section appeared under the cover")
        expect("chapter.photo", "no photo appeared in the chapter")

        let scrollView: XCUIElement = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: timeout), "the chapter scroll view did not appear")
        for _ in 0..<5 {
            scrollView.swipeUp()
            settle(0.3)
            if find("chapter.bar.title", timeout: 1) != nil && find("chapter.comment", timeout: 1) != nil {
                break
            }
        }

        expect("chapter.bar.title", "scrolling past the cover did not collapse the title into the top bar")
        expect("chapter.writeDay", "scrolling past the cover did not show the bottom write-about-day bar")
        expect("chapter.memory", "inline photo memories did not appear while reading")
        expect("chapter.comment", "indented replies under a memory did not appear")

        let replyButton: XCUIElement = expect("chapter.comment.reply", "the Reply button under a comment thread did not appear")
        replyButton.tap()
        expect("writing.memory.opened", "tapping Reply did not open the photo page at that memory")
    }

    func testInlineCommentComposerCanBeCancelledAndKeepsOpenPhotoReachable() {
        launch(open: "chapter/journeyB")

        let scrollView: XCUIElement = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: timeout), "the chapter scroll view did not appear")
        for _ in 0..<6 {
            if let writeBack = find("comments.writeBack.demo-memory-D0017-me", timeout: 1),
               writeBack.isHittable,
               let openPhoto = find("chapter.comment.reply", timeout: 1),
               openPhoto.isHittable {
                break
            }
            scrollView.swipeUp()
            settle(0.3)
        }

        let writeBack: XCUIElement = expect(
            "comments.writeBack.demo-memory-D0017-me",
            "Write back button did not appear under the commented memory"
        )
        let openPhoto: XCUIElement = expect(
            "chapter.comment.reply",
            "Open photo button did not appear under the commented memory"
        )
        let minimumTouchTarget: CGFloat = 43.9
        XCTAssertGreaterThanOrEqual(writeBack.frame.width, minimumTouchTarget, "Write back touch target width must be at least 44pt")
        XCTAssertGreaterThanOrEqual(writeBack.frame.height, minimumTouchTarget, "Write back touch target height must be at least 44pt")
        XCTAssertGreaterThanOrEqual(openPhoto.frame.width, minimumTouchTarget, "Open photo touch target width must be at least 44pt")
        XCTAssertGreaterThanOrEqual(openPhoto.frame.height, minimumTouchTarget, "Open photo touch target height must be at least 44pt")

        writeBack.tap()

        let field: XCUIElement = expect("comments.composer.field", "tapping Write back did not open the inline composer")
        let cancel: XCUIElement = expect("comments.composer.cancel", "the inline composer must offer a close/cancel button")
        XCTAssertGreaterThanOrEqual(cancel.frame.width, minimumTouchTarget, "Cancel button touch target width must be at least 44pt")
        XCTAssertGreaterThanOrEqual(cancel.frame.height, minimumTouchTarget, "Cancel button touch target height must be at least 44pt")

        let openPhotoWhileComposing: XCUIElement = expect(
            "chapter.comment.reply",
            "opening the top-level composer must keep Open photo reachable"
        )
        XCTAssertTrue(openPhotoWhileComposing.exists, "Open photo disappeared while the top-level composer was open")

        cancel.tap()

        XCTAssertTrue(
            field.waitForNonExistence(timeout: timeout),
            "tapping Close did not collapse the inline composer"
        )
        _ = expect(
            "comments.writeBack.demo-memory-D0017-me",
            "Write back did not reappear after cancelling the inline composer"
        )
        let openPhotoAfterCancel: XCUIElement = expect(
            "chapter.comment.reply",
            "Open photo did not remain reachable after cancelling the inline composer"
        )
        openPhotoAfterCancel.tap()
        expect("writing.memory.opened", "tapping Open photo after cancelling did not open the photo page at that memory")
    }

    func testChapterReadFilterSheetFiltersPhotos() {
        launch(open: "chapter/journeyB")

        let filterButton: XCUIElement = expect("chapter.filter", "the Filter button did not appear on the cover")
        filterButton.tap()

        expect("chapter.filterSheet", "tapping Filter did not open the filter sheet")
        let writtenOption: XCUIElement = app.buttons["Written"].firstMatch
        XCTAssertTrue(writtenOption.waitForExistence(timeout: timeout), "the Written memory filter option did not appear")
        writtenOption.tap()

        expect("chapter.filter.apply", "the apply button in the filter sheet did not appear").tap()

        let updatedFilter: XCUIElement = expect("chapter.filter", "the Filter button disappeared after applying")
        XCTAssertTrue(
            updatedFilter.label.contains("1"),
            "the Filter button label did not show the active filter count: \(updatedFilter.label)"
        )
        expect("chapter.memory", "filtering to Written memories did not surface the written photo")

        let photos: [XCUIElement] = app.descendants(matching: .any).matching(identifier: "chapter.photo").allElementsBoundByIndex
        let tappablePhoto: XCUIElement = photos.first(where: { $0.exists && $0.isHittable }) ?? expect("chapter.photo", "no written photo appeared")
        tappablePhoto.tap()
        expect("writing.memory", "tapping a photo did not open the photo page")
    }

    /// With the largest text the bar at the top used to be wider than the
    /// screen: Back and More were pushed out, and the page was cut off with them.
    func testTopBarStaysOnTheScreenWithTheLargestText() {
        let samples = "-MomentsPhoneUITestChapterRouteSamples"
        launch(open: "chapter/journeyB", language: "zh-Hans", more: [samples])
        let usualHeight: CGFloat = expect("chapter.route.selectedSummary", "The route card shows no selected stop").frame.height
        launch(open: "chapter/journeyB", language: "zh-Hans", more: [
            samples, "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        // UIKit ignores a name it does not know, so check that the text really grew.
        let height: CGFloat = expect("chapter.route.selectedSummary", "The route card shows no selected stop with the largest text").frame.height
        XCTAssertGreaterThan(height, usualHeight * 1.8, "The app did not take the largest text size")
        checkTopBarIsOnTheScreen("on the cover")

        filterToNotWrittenYet()
        checkTopBarIsOnTheScreen("on the cover with a filter on")

        let writeDay: XCUIElement = app.descendants(matching: .any)["chapter.writeDay"].firstMatch
        for _ in 0..<12 where !writeDay.exists {
            app.swipeUp(velocity: .slow)
            settle(0.6)
        }
        XCTAssertTrue(writeDay.exists, "The bar at the top did not collapse")
        checkTopBarIsOnTheScreen("below the cover with a filter on")
        let screen: CGRect = app.windows.firstMatch.frame
        XCTAssertTrue(writeDay.frame.minX >= screen.minX && writeDay.frame.maxX <= screen.maxX, "The bar at the bottom is cut off: \(writeDay.frame)")
    }

    /// Turns on "Not written yet" with the largest text. The sheet opens half
    /// high, where its button covers most of the list, so pull it up first as
    /// a person would, and tap the row only once nothing covers it.
    private func filterToNotWrittenYet() {
        expect("chapter.filter", "the Filter button did not appear on the cover").tap()
        expect("chapter.filterSheet", "tapping Filter did not open the filter sheet")
        let window: XCUIElement = app.windows.firstMatch
        let screen: CGRect = window.frame
        let close: XCUIElement = expect("chapter.filter.close", "The filter sheet has no Close button")
        let apply: XCUIElement = expect("chapter.filter.apply", "the apply button in the filter sheet did not appear")
        settle(0.6)
        point(x: screen.midX, y: close.frame.midY, in: window)
            .press(forDuration: 0.05, thenDragTo: point(x: screen.midX, y: screen.minY + 40, in: window))
        settle(0.8)
        XCTAssertLessThan(close.frame.midY, screen.minY + screen.height * 0.25, "The filter sheet could not be pulled up")

        let option: XCUIElement = app.descendants(matching: .any)["chapter.filter.memory.notWrittenYet"].firstMatch
        func isUncovered() -> Bool {
            option.exists && option.frame.minY >= close.frame.maxY && option.frame.maxY <= apply.frame.minY
        }
        for _ in 0..<8 where !isUncovered() {
            let from: CGFloat = apply.frame.minY - 30
            point(x: screen.midX, y: from, in: window)
                .press(forDuration: 0.05, thenDragTo: point(x: screen.midX, y: from - 120, in: window), withVelocity: .slow, thenHoldForDuration: 0.2)
            settle(0.4)
        }
        XCTAssertTrue(isUncovered(), "Could not reach the filter for photos not written about yet (option=\(option.exists ? option.frame : .zero), apply=\(apply.frame))")
        option.tap()
        settle(0.4)
        XCTAssertTrue(option.isSelected, "Tapping the row did not choose photos not written about yet")
        apply.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapter.filterSheet"].waitForNonExistence(timeout: timeout),
            "The filter sheet did not close"
        )
        XCTAssertTrue(expect("chapter.filter", "the Filter button disappeared").label.contains("1"), "The filter is not on")
    }

    private func checkTopBarIsOnTheScreen(_ place: String) {
        settle(0.6)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "top-bar-largest-text \(place)"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let screen: CGRect = app.windows.firstMatch.frame
        for id in ["chapter.back", "chapter.slideshow", "chapter.filter", "chapter.more"] {
            let frame: CGRect = expect(id, "\(id) is missing \(place)").frame
            XCTAssertTrue(frame.minX >= screen.minX && frame.maxX <= screen.maxX, "\(id) is not wholly on the screen \(place): \(frame)")
        }
    }

    func testChapterReadFilterSheetSupportsPartnerWroteAndBothWrote() {
        launch(open: "chapter/journeyA")

        let filterButton: XCUIElement = expect("chapter.filter", "the Filter button did not appear on the cover")
        filterButton.tap()

        expect("chapter.filterSheet", "tapping Filter did not open the filter sheet")

        let partnerOption: XCUIElement = expect(
            "chapter.filter.memory.partnerWrote",
            "the Partner wrote a few words option did not appear in the grouped filter list"
        )
        let bothOption: XCUIElement = expect(
            "chapter.filter.memory.bothWrote",
            "the Both wrote option did not appear in the grouped filter list"
        )
        XCTAssertTrue(app.buttons["Partner wrote a few words"].firstMatch.exists, "Partner wrote a few words label missing")
        XCTAssertTrue(app.buttons["Both wrote"].firstMatch.exists, "Both wrote label missing")

        partnerOption.tap()
        let resetButton: XCUIElement = expect("chapter.filter.reset", "Reset did not appear after choosing Partner wrote a few words")
        XCTAssertTrue(resetButton.isHittable)

        let applyPartner: XCUIElement = expect("chapter.filter.apply", "the apply button did not appear")
        XCTAssertTrue(
            applyPartner.label.contains("1"),
            "Partner wrote a few words in journeyA should match 1 photo, got: \(applyPartner.label)"
        )
        applyPartner.tap()

        let activeFilter: XCUIElement = expect("chapter.filter", "the Filter button disappeared after applying partner filter")
        XCTAssertTrue(activeFilter.label.contains("1"), "Filter badge did not show 1 active filter: \(activeFilter.label)")
        expect("chapter.memory", "filtering to Partner wrote a few words did not show the partner memory photo")

        activeFilter.tap()
        expect("chapter.filterSheet", "reopening the filter sheet failed")
        expect("chapter.filter.memory.bothWrote", "Both wrote row missing on reopen").tap()

        let applyBoth: XCUIElement = expect("chapter.filter.apply", "the apply button did not appear for Both wrote")
        XCTAssertTrue(
            applyBoth.label.contains("1"),
            "Both wrote in journeyA should match 1 photo, got: \(applyBoth.label)"
        )
        applyBoth.tap()

        expect("chapter.memory", "filtering to Both wrote did not show the dual-memory photo")

        expect("chapter.filter", "the Filter button disappeared after applying Both wrote").tap()
        expect("chapter.filterSheet", "reopening the filter sheet for reset failed")
        expect("chapter.filter.reset", "Reset button did not appear when Both wrote was active").tap()
        XCTAssertTrue(
            app.buttons["chapter.filter.reset"].firstMatch.waitForNonExistence(timeout: timeout),
            "Reset button stayed visible after clearing the filter"
        )
        expect("chapter.filter.apply", "apply button missing after reset").tap()
        expect("chapter.photo", "chapter photos did not return after resetting filters")
    }

    /// A long press on a chapter photo opens its menu with the photo lifted
    /// above it (maple 2026-12-12) instead of opening the photo page; the
    /// favorite item flips, and a plain tap still opens the photo page.
    func testLongPressOnChapterPhotoShowsMenuAndTapStillOpensPhoto() {
        launch(open: "chapter/journeyB")
        let photo: XCUIElement = expect("chapter.photo", "no photo appeared in the chapter")

        photo.press(forDuration: 1.2)
        let favorite: XCUIElement = app.buttons["Favorite"].firstMatch
        XCTAssertTrue(favorite.waitForExistence(timeout: timeout), "a long press on a photo did not open its menu")
        XCTAssertTrue(
            app.buttons["Set as cover"].exists || app.buttons["Current cover"].exists,
            "the photo menu lost its cover items"
        )
        XCTAssertNil(find("writing.back", timeout: 0.5), "a long press on a photo opened the photo page")
        favorite.tap()
        XCTAssertTrue(favorite.waitForNonExistence(timeout: timeout), "the photo menu did not close after Favorite")

        photo.press(forDuration: 1.2)
        let unfavorite: XCUIElement = app.buttons["Unfavorite"].firstMatch
        XCTAssertTrue(unfavorite.waitForExistence(timeout: timeout), "Favorite from the menu did not mark the photo")
        unfavorite.tap()
        XCTAssertTrue(unfavorite.waitForNonExistence(timeout: timeout), "the photo menu did not close after Unfavorite")

        settle(0.4)
        photo.tap()
        expect("writing.back", "a plain tap on a photo no longer opens the photo page")
    }

    func testLeftEdgeSwipeBackOverPhotoPopsChapterWithoutOpeningPhoto() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")

        let firstCard: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        firstCard.tap()

        expect("chapter.cover", "tapping a chapter card did not open the chapter reading page")
        let photo: XCUIElement = expect("chapter.photo", "no photo appeared in the chapter")

        // Swipe right from the left edge directly across the photo's vertical band.
        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame
        let photoFrame: CGRect = photo.frame
        let normalizedY: CGFloat = min(0.82, max(0.25, (photoFrame.midY - windowFrame.minY) / max(windowFrame.height, 1)))
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 8.0 / max(windowFrame.width, 1), dy: normalizedY))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: normalizedY))
        start.press(forDuration: 0.02, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0)

        expect("chapters.card", "left-edge swipe right across a photo did not pop back to Chapters")
        XCTAssertNil(find("writing.back", timeout: 1), "left-edge back-swipe accidentally opened the photo viewer")
        XCTAssertNil(find("writing.editor", timeout: 0.5), "left-edge back-swipe accidentally opened the photo editor")

        // Verify swiping from the left edge on the root Chapters page never freezes navigation.
        let rootStart = window.coordinate(withNormalizedOffset: CGVector(dx: 8.0 / max(windowFrame.width, 1), dy: 0.18))
        let rootEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.18))
        rootStart.press(forDuration: 0.02, thenDragTo: rootEnd, withVelocity: .default, thenHoldForDuration: 0)
        settle(0.3)
        expect("chapters.card", "Chapters card disappeared after root left-edge swipe").tap()
        expect("chapter.cover", "navigation froze after swiping on root Chapters page")
    }

    /// A swipe to the left from a chapter photo is not a tap (maple
    /// 2026-12-12): it leaves the page as it is and opens nothing, while a
    /// tap still opens the photo.
    func testSwipeLeftFromAChapterPhotoNeverOpensIt() {
        launch(open: "chapter/journeyB")
        expect("chapter.photo", "no photo appeared in the chapter")
        settle(0.6)
        let window: XCUIElement = app.windows.firstMatch
        for (speed, velocity) in [("fast", XCUIGestureVelocity.fast), ("slow", .slow)] {
            let photo: XCUIElement = middlePhoto(identifier: "chapter.photo")
            let frame: CGRect = photo.frame
            point(x: frame.midX, y: frame.midY, in: window)
                .press(forDuration: 0.05, thenDragTo: point(x: frame.midX - min(frame.width * 0.4, 70), y: frame.midY + 4, in: window), withVelocity: velocity, thenHoldForDuration: 0)
            XCTAssertNil(find("writing.back", timeout: 1.5), "a \(speed) swipe to the left from a chapter photo opened it")
            expect("chapter.photo", "a swipe to the left left the chapter page")
        }
        middlePhoto(identifier: "chapter.photo").tap()
        expect("writing.back", "a plain tap on a chapter photo no longer opens it")
    }

    func testLeftEdgeSwipeBackWorksOnStandardPushAndWritingPage() {
        launch()
        XCTAssertTrue(openTab("tab.moments"), "the tab bar has no Moments tab")

        let chapterHeader: XCUIElement = expect("moments.section.header", "Moments did not show a chapter section header")
        chapterHeader.tap()

        expect("chapter.cover", "tapping a Moments chapter header did not open ChapterReadPage")
        let photo: XCUIElement = expect("chapter.photo", "no photo appeared in ChapterReadPage")
        photo.tap()

        expect("writing.back", "tapping a photo did not open WritingPage")
        settle(0.4)

        // Left-edge swipe right on WritingPage should pop back to ChapterReadPage.
        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame
        let midStart = window.coordinate(withNormalizedOffset: CGVector(dx: 8.0 / max(windowFrame.width, 1), dy: 0.32))
        let midEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.32))
        midStart.press(forDuration: 0.02, thenDragTo: midEnd, withVelocity: .default, thenHoldForDuration: 0)

        let returnedPhoto: XCUIElement = expect("chapter.photo", "left-edge swipe on WritingPage did not pop back to ChapterReadPage")
        settle(0.4)

        // Left-edge swipe right over the photo on standard-pushed ChapterReadPage should pop back to Moments.
        let photoY: CGFloat = min(0.82, max(0.25, (returnedPhoto.frame.midY - windowFrame.minY) / max(windowFrame.height, 1)))
        let photoStart = window.coordinate(withNormalizedOffset: CGVector(dx: 8.0 / max(windowFrame.width, 1), dy: photoY))
        let photoEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: photoY))
        photoStart.press(forDuration: 0.02, thenDragTo: photoEnd, withVelocity: .default, thenHoldForDuration: 0)

        expectRootTitle(for: "tab.moments", "left-edge swipe over a photo did not pop back to Moments")
        XCTAssertNil(find("writing.back", timeout: 1), "left-edge swipe over a photo accidentally opened WritingPage")
    }

    func testWritingPopBackToChapterReadHasZeroPostPopJump() {
        launch()
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")

        let firstCard: XCUIElement = expect("chapters.card", "Chapters did not show any chapter card")
        firstCard.tap()

        let cover: XCUIElement = expect("chapter.cover", "tapping a chapter card did not open ChapterReadPage")
        let day: XCUIElement = expect("chapter.day", "no day section appeared in ChapterReadPage")
        let photo: XCUIElement = expect("chapter.photo", "no photo appeared in ChapterReadPage")
        // Wait for initial chapter entrance animation to finish completely.
        settle(0.8)

        let beforePhotoMinY: CGFloat = photo.frame.minY
        let beforePhotoHeight: CGFloat = photo.frame.height
        let beforeDayMinY: CGFloat = day.frame.minY
        let beforeCoverHeight: CGFloat = cover.frame.height
        XCTAssertGreaterThan(beforeCoverHeight, 100, "chapter cover height must be valid before push")
        XCTAssertGreaterThan(beforePhotoHeight, 40, "chapter photo height must be valid before push")

        // 1. Push WritingPage and pop back via interactive left-edge swipe.
        photo.tap()
        let writingBack: XCUIElement = expect("writing.back", "tapping chapter photo did not open WritingPage")
        settle(0.5)

        let window: XCUIElement = app.windows.firstMatch
        let windowFrame: CGRect = window.frame
        let edgeStart = window.coordinate(withNormalizedOffset: CGVector(dx: 8.0 / max(windowFrame.width, 1), dy: 0.35))
        let edgeEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.35))
        edgeStart.press(forDuration: 0.02, thenDragTo: edgeEnd, withVelocity: .default, thenHoldForDuration: 0)

        XCTAssertTrue(
            writingBack.waitForNonExistence(timeout: timeout),
            "left-edge swipe did not dismiss WritingPage"
        )
        let returnedPhotoSwipe: XCUIElement = expect("chapter.photo", "chapter photo did not reappear after swipe pop")
        let swipeImmediateMinY: CGFloat = returnedPhotoSwipe.frame.minY
        let swipeImmediateDayMinY: CGFloat = day.frame.minY

        settle(0.25)
        let swipe250MinY: CGFloat = returnedPhotoSwipe.frame.minY

        settle(0.35)
        let swipeSettledMinY: CGFloat = returnedPhotoSwipe.frame.minY
        let swipeSettledDayMinY: CGFloat = day.frame.minY
        let swipeSettledCoverHeight: CGFloat = cover.frame.height

        XCTAssertEqual(
            beforePhotoMinY, swipeImmediateMinY, accuracy: 0.5,
            "ChapterRead photo minY shifted immediately after swipe pop (before=\(beforePhotoMinY), immediate=\(swipeImmediateMinY))"
        )
        XCTAssertEqual(
            swipeImmediateMinY, swipe250MinY, accuracy: 0.5,
            "ChapterRead photo minY jumped at +250ms after swipe pop (immediate=\(swipeImmediateMinY), +250ms=\(swipe250MinY))"
        )
        XCTAssertEqual(
            swipeImmediateMinY, swipeSettledMinY, accuracy: 0.5,
            "ChapterRead photo minY jumped at +600ms after swipe pop (immediate=\(swipeImmediateMinY), settled=\(swipeSettledMinY))"
        )
        XCTAssertEqual(
            beforeDayMinY, swipeImmediateDayMinY, accuracy: 0.5,
            "ChapterRead day minY shifted immediately after swipe pop"
        )
        XCTAssertEqual(
            swipeImmediateDayMinY, swipeSettledDayMinY, accuracy: 0.5,
            "ChapterRead day minY jumped after swipe pop settled"
        )
        XCTAssertEqual(
            beforeCoverHeight, swipeSettledCoverHeight, accuracy: 0.5,
            "ChapterRead cover height changed after swipe pop (before=\(beforeCoverHeight), after=\(swipeSettledCoverHeight))"
        )

        // 2. Push WritingPage again and pop back via Back button tap.
        returnedPhotoSwipe.tap()
        let writingBackTap: XCUIElement = expect("writing.back", "tapping chapter photo a second time did not open WritingPage")
        settle(0.5)
        writingBackTap.tap()

        XCTAssertTrue(
            writingBackTap.waitForNonExistence(timeout: timeout),
            "tapping Back did not dismiss WritingPage"
        )
        let returnedPhotoTap: XCUIElement = expect("chapter.photo", "chapter photo did not reappear after Back tap")
        let tapImmediateMinY: CGFloat = returnedPhotoTap.frame.minY

        settle(0.25)
        let tap250MinY: CGFloat = returnedPhotoTap.frame.minY

        settle(0.35)
        let tapSettledMinY: CGFloat = returnedPhotoTap.frame.minY
        let tapSettledCoverHeight: CGFloat = cover.frame.height

        XCTAssertEqual(
            beforePhotoMinY, tapImmediateMinY, accuracy: 0.5,
            "ChapterRead photo minY shifted immediately after Back tap (before=\(beforePhotoMinY), immediate=\(tapImmediateMinY))"
        )
        XCTAssertEqual(
            tapImmediateMinY, tap250MinY, accuracy: 0.5,
            "ChapterRead photo minY jumped at +250ms after Back tap (immediate=\(tapImmediateMinY), +250ms=\(tap250MinY))"
        )
        XCTAssertEqual(
            tapImmediateMinY, tapSettledMinY, accuracy: 0.5,
            "ChapterRead photo minY jumped at +600ms after Back tap (immediate=\(tapImmediateMinY), settled=\(tapSettledMinY))"
        )
        XCTAssertEqual(
            beforeCoverHeight, tapSettledCoverHeight, accuracy: 0.5,
            "ChapterRead cover height changed after Back tap (before=\(beforeCoverHeight), after=\(tapSettledCoverHeight))"
        )
    }

    func testChapterRouteCardVisibleSwitchesStopAndExpandsLargeMap() {
        let captureAppearance = ProcessInfo.processInfo.environment["M4_APPEARANCE"]
        let shouldCapture = ProcessInfo.processInfo.environment["M4_CAPTURE_SHOTS"] == "1"
        if let captureAppearance {
            XCUIDevice.shared.appearance = captureAppearance == "dark" ? .dark : .light
        }
        defer {
            if captureAppearance != nil { XCUIDevice.shared.appearance = .light }
        }
        func attachShot(_ name: String) {
            guard shouldCapture else { return }
            settle(0.8)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let suffix = captureAppearance == "dark" ? "dark" : "light"

        launch(open: "chapter/journeyB", language: "zh-Hans", more: ["-MomentsPhoneUITestChapterRouteSamples"])

        let routeCard: XCUIElement = expect("chapter.route.card", "the compact route card did not appear below the chapter cover")
        XCTAssertGreaterThanOrEqual(routeCard.frame.height, 122, "Compact route card height should be >= 122 pt, got \(routeCard.frame.height)")
        XCTAssertLessThanOrEqual(routeCard.frame.height, 148, "Compact route card height should be <= 148 pt, got \(routeCard.frame.height)")

        let summary: XCUIElement = expect("chapter.route.selectedSummary", "selected stop summary missing on route card")
        XCTAssertTrue(summary.label.contains("京都"), "Default selected stop should be 京都: \(summary.label)")
        XCTAssertTrue(summary.label.contains("1–2"), "Default selected stop should show day range 1–2: \(summary.label)")
        attachShot("m4-route-card-\(suffix)")

        let stop2: XCUIElement = expect("chapter.route.stop.2", "second route stop marker missing on compact card")
        stop2.tap()
        settle(0.3)
        XCTAssertTrue(summary.label.contains("宇治"), "Tapping stop 2 should switch summary to 宇治: \(summary.label)")

        let expandButton: XCUIElement = expect("chapter.route.expand", "Expand Map button missing on route card")
        expandButton.tap()

        expect("chapter.route.map", "tapping Expand Map did not open the large route map")
        let headline: XCUIElement = expect("chapter.route.map.headline", "route headline missing on expanded map")
        XCTAssertTrue(headline.label.contains("京都") && headline.label.contains("大阪"), "Unexpected route headline: \(headline.label)")
        attachShot("m4-route-map-\(suffix)")

        let chip3: XCUIElement = expect("chapter.route.map.chip.3", "stop 3 chip missing on expanded map")
        chip3.tap()
        settle(0.8)
        let detail: XCUIElement = expect("chapter.route.map.selectedDetail", "selected stop detail missing on expanded map")
        XCTAssertTrue(detail.label.contains("大阪"), "Tapping stop 3 chip should update detail to 大阪: \(detail.label)")

        // Focusing Osaka (span 0.14°) moves Kyoto (~0.32° away) off-screen; tapping fitAll must bring both back on-screen.
        let windowFrame: CGRect = app.windows.firstMatch.frame
        let pin1: XCUIElement = app.descendants(matching: .any)["chapter.route.map.pin.1"].firstMatch
        let pin3: XCUIElement = app.descendants(matching: .any)["chapter.route.map.pin.3"].firstMatch
        XCTAssertTrue(
            !pin1.exists || !windowFrame.intersects(pin1.frame),
            "Focusing Osaka should move Kyoto pin off-screen before testing fitAll (pin1=\(pin1.frame), window=\(windowFrame))"
        )

        expect("chapter.route.map.fitAll", "All (fitAll) button missing on expanded route map").tap()
        settle(0.9)
        XCTAssertTrue(pin1.waitForExistence(timeout: timeout), "Tapping fitAll did not bring Kyoto pin back")
        XCTAssertTrue(pin3.waitForExistence(timeout: timeout), "Tapping fitAll lost Osaka pin")
        XCTAssertTrue(windowFrame.intersects(pin1.frame), "Tapping fitAll did not frame Kyoto pin on-screen (pin1=\(pin1.frame))")
        XCTAssertTrue(windowFrame.intersects(pin3.frame), "Tapping fitAll did not frame Osaka pin on-screen (pin3=\(pin3.frame))")

        expect("chapter.route.map.close", "Close button missing on expanded route map").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapter.route.map"].waitForNonExistence(timeout: timeout),
            "Expanded route map did not dismiss cleanly"
        )
        expect("chapter.route.card", "compact route card did not remain visible after closing large map")

        // Re-open, select stop 2 (宇治 -> Day 3 / 2月3日), tap Jump to day, and verify day header sits cleanly below the collapsed top bar.
        expect("chapter.route.expand", "Expand Map button missing before jumpToDay test").tap()
        expect("chapter.route.map", "re-opening large route map failed")
        expect("chapter.route.map.chip.2", "stop 2 chip missing on expanded map").tap()
        settle(0.4)
        expect("chapter.route.map.jumpToDay", "Jump to day button missing on expanded map").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapter.route.map"].waitForNonExistence(timeout: timeout),
            "Tapping Jump to day did not dismiss the large route map"
        )
        settle(0.8)

        let topBarTitle: XCUIElement = expect("chapter.bar.title", "Jumping to Day 3 should collapse the chapter top bar")
        let targetDayHeader: XCUIElement = app.descendants(matching: .any)
            .matching(identifier: "chapter.day")
            .staticTexts
            .matching(NSPredicate(format: "label BEGINSWITH %@", "2月3日"))
            .firstMatch
        XCTAssertTrue(targetDayHeader.waitForExistence(timeout: timeout), "Jumping to Day 3 did not bring 2月3日 day header into view")
        let topBarBottom: CGFloat = collapsedTopBarBottom()
        XCTAssertTrue(topBarTitle.exists)
        XCTAssertGreaterThanOrEqual(
            targetDayHeader.frame.minY,
            topBarBottom,
            "Jumped day header must sit below the collapsed top bar (dayMinY=\(targetDayHeader.frame.minY), topBarBottom=\(topBarBottom))"
        )
        XCTAssertLessThan(
            targetDayHeader.frame.minY,
            windowFrame.height * 0.7,
            "Jumped day header should sit in the upper viewport (dayMinY=\(targetDayHeader.frame.minY))"
        )
        attachShot("m4-route-jump-\(suffix)")

        // Back at the top, the same day again: it was laid out before and may
        // have been put away since.
        let cardStop2: XCUIElement = app.descendants(matching: .any)["chapter.route.stop.2"].firstMatch
        // Under the floating bar at the top a stop still counts as hittable,
        // but the tap goes to the bar.
        func isStop2Clear() -> Bool { cardStop2.exists && cardStop2.isHittable && cardStop2.frame.minY >= topBarBottom }
        for _ in 0..<12 where !isStop2Clear() {
            app.swipeDown(velocity: .fast)
            settle(0.3)
        }
        XCTAssertTrue(isStop2Clear(), "Could not scroll the route card back out from under the top bar (stop 2: \(cardStop2.frame), topBarBottom=\(topBarBottom))")
        settle(0.8)
        // Stop 2 is still selected from before, so one tap goes to its day;
        // a second one would hide a first that did nothing.
        XCTAssertTrue(summary.label.contains("宇治"), "Stop 2 should still be selected on the card: \(summary.label)")
        cardStop2.tap()
        settle(1.8)
        XCTAssertTrue(targetDayHeader.waitForExistence(timeout: timeout), "The second jump did not bring the day into view")
        let secondMinY: CGFloat = targetDayHeader.frame.minY
        XCTAssertGreaterThanOrEqual(secondMinY, topBarBottom, "The second jump went past the day header (dayMinY=\(secondMinY))")
        XCTAssertLessThan(secondMinY, windowFrame.height * 0.7, "The second jump stopped short of the day (dayMinY=\(secondMinY))")
    }

    /// With the largest text the bar at the bottom takes twice the room, which
    /// used to pull the day's heading up under the bar at the top.
    func testRouteJumpKeepsTheDayHeadingClearOfTheTopBarWithTheLargestText() {
        checkRouteJumpWithTheLargestText(filtering: false)
    }

    /// A filter puts its count on the bar at the top as text, so the bar is taller.
    func testRouteJumpKeepsTheDayHeadingClearOfATallerTopBarWithAFilterOn() {
        checkRouteJumpWithTheLargestText(filtering: true)
    }

    private func checkRouteJumpWithTheLargestText(filtering: Bool) {
        let samples = "-MomentsPhoneUITestChapterRouteSamples"
        launch(open: "chapter/journeyB", language: "zh-Hans", more: [samples])
        let usualHeight: CGFloat = expect("chapter.route.selectedSummary", "The route card shows no selected stop").frame.height
        launch(open: "chapter/journeyB", language: "zh-Hans", more: [
            samples, "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let summary: XCUIElement = expect("chapter.route.selectedSummary", "The route card shows no selected stop with the largest text")
        // UIKit ignores a name it does not know, so check that the text really grew.
        XCTAssertGreaterThan(summary.frame.height, usualHeight * 1.8, "The app did not take the largest text size")
        if filtering {
            filterToNotWrittenYet()
        }
        // Going by the words on the card and by the large map: the numbers on
        // the small map can lie under "Expand map" with text this large.
        let start: XCUIElement = filtering ? summary : app.descendants(matching: .any)["chapter.route.expand"].firstMatch
        for _ in 0..<8 where !(start.exists && start.isHittable) {
            app.swipeUp(velocity: .slow)
            settle(0.4)
        }
        XCTAssertTrue(start.isHittable, "Could not bring the route card into view")
        let day: String
        if filtering {
            // The first stop's day has photos not written about, so the filter
            // keeps it; 3 February has none.
            day = "2月1日"
            XCTAssertTrue(summary.label.contains("京都"), "Another stop is selected: \(summary.label)")
            XCTAssertGreaterThan(summary.frame.minY, collapsedTopBarBottom() + 60, "The day is already at the top, so a jump proves nothing")
            summary.tap()
        } else {
            // A day not laid out yet: the bar at the bottom is in before the
            // page stops, which is what used to pull the heading up.
            day = "2月3日"
            start.tap()
            expect("chapter.route.map.chip.2", "The large map does not show the second stop").tap()
            settle(0.4)
            expect("chapter.route.map.jumpToDay", "The large map has no button that goes to the day").tap()
            XCTAssertTrue(
                app.descendants(matching: .any)["chapter.route.map"].waitForNonExistence(timeout: timeout),
                "The large map did not close"
            )
        }
        settle(2)

        // With the filter's text this large the bar has no room left for the
        // title, so only the plain bar shows it.
        if !filtering { expect("chapter.bar.title", "The jump should collapse the top bar") }
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screen.name = filtering ? "route-jump-largest-text-filter" : "route-jump-largest-text"
        screen.lifetime = .keepAlways
        add(screen)
        let heading: XCUIElement = app.descendants(matching: .any)
            .matching(identifier: "chapter.day")
            .staticTexts
            .matching(NSPredicate(format: "label BEGINSWITH %@", day))
            .firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: timeout), "The jump did not bring \(day) into view")
        let topBarBottom: CGFloat = collapsedTopBarBottom()
        XCTAssertGreaterThanOrEqual(heading.frame.minY, topBarBottom, "The top bar covers the day heading (dayMinY=\(heading.frame.minY), topBarBottom=\(topBarBottom))")
        XCTAssertLessThan(heading.frame.minY, topBarBottom + 60, "The jump stopped short of the day (dayMinY=\(heading.frame.minY))")
    }

    /// The bar reaches 10 pt below its tallest button.
    private func collapsedTopBarBottom() -> CGFloat {
        let buttons: [CGFloat] = ["chapter.back", "chapter.filter"].map { (id: String) -> CGFloat in
            app.descendants(matching: .any)[id].firstMatch.frame.maxY
        }
        return (buttons.max() ?? 0) + 10
    }

    /// PS-6: Partner reading a received shared chapter sees her private alias on the cover,
    /// "Rename for me…" in the ⋯ menu (no real Rename / Use automatic cover), and no "Set as cover" on photo long-press.
    func testPartnerChapterReadMenuShowsRenameForMeAndHidesRealRenameAndCover() {
        launch(
            open: "chapter/journeyB",
            more: [
                "-MomentsPhoneUITestPartnerAlias",
                "-moments.people.partnerName", "Lin",
                "-MomentsPhoneUITestPartnerAliasSeed", "journeyB", "Autumn Walk",
            ]
        )
        let coverTitle = expect("chapter.cover.title", "Cover title missing for partner chapter")
        XCTAssertEqual(coverTitle.label, "Autumn Walk")

        let moreButton = expect("chapter.more", "More button missing on ChapterReadPage")
        moreButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let renameForMe = expect("chapter.more.renameForMe", "Partner ⋯ menu must show Rename for me…")
        XCTAssertFalse(app.buttons["Rename"].firstMatch.exists, "Partner ⋯ menu must hide Rename")
        XCTAssertFalse(app.buttons["Use automatic cover"].firstMatch.exists, "Partner ⋯ menu must hide Use automatic cover")
        // Tap lower band of Row 0 so the iOS 27 Liquid Glass menu top-cap does not swallow XCTest's hit point.
        renameForMe.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88)).tap()
        expect("chapter.alias.sheet", "Rename for me sheet did not open from ChapterReadPage ⋯ menu")
        let greyLine = expect("chapter.alias.greyLine", "Grey line missing in alias sheet")
        XCTAssertTrue(greyLine.label.contains("Named by Lin:"), "Unexpected grey line: \(greyLine.label)")
        expect("chapter.alias.restore", "Restore original name button missing for seeded alias").tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["chapter.alias.sheet"].waitForNonExistence(timeout: timeout),
            "Alias sheet did not dismiss after Restore"
        )
        settle(0.4)
        let restoredCoverTitle = app.staticTexts["chapter.cover.title.text"].firstMatch.exists
            ? app.staticTexts["chapter.cover.title.text"].firstMatch
            : expect("chapter.cover.title", "Cover title missing after restore")
        XCTAssertEqual(restoredCoverTitle.label, "journeyB")

        let scrollView = app.scrollViews.firstMatch
        var photo = expect("chapter.photo", "Photo missing in partner chapter")
        if !photo.isHittable, scrollView.exists {
            scrollView.swipeUp()
            settle(0.4)
            photo = expect("chapter.photo", "Photo missing after scroll")
        }
        photo.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Favorite"].firstMatch.waitForExistence(timeout: timeout), "Photo long-press menu did not open")
        XCTAssertFalse(app.buttons["Set as cover"].firstMatch.exists, "Partner must not see Set as cover on a received shared chapter")
    }
}
