import MomentsCore
import XCTest
@testable import MomentsPhone

/// Unit tests for Wave 1-D Part 3 (clean browse initial state vs explicit write
/// entry route, safe-area photo centering, and adaptive top-bar glass).
@MainActor
final class PhoneWritingWave1DP3Tests: XCTestCase {
    func testPhoneRoutePhotoDefaultsOpensForWritingToFalseAndDistinguishesExplicitWriteEntry() {
        let browseRoute: PhoneRoute = .photo("D0028", memoryID: nil)
        let writeRoute: PhoneRoute = .photo("D0028", memoryID: nil, opensForWriting: true)
        let explicitBrowseRoute: PhoneRoute = .photo("D0028", memoryID: nil, opensForWriting: false)

        XCTAssertEqual(browseRoute, explicitBrowseRoute)
        XCTAssertNotEqual(browseRoute, writeRoute)

        if case .photo(let photoID, let memoryID, let opensForWriting) = browseRoute {
            XCTAssertEqual(photoID, "D0028")
            XCTAssertNil(memoryID)
            XCTAssertFalse(opensForWriting)
        } else {
            XCTFail("Expected .photo route")
        }

        if case .photo(let photoID, let memoryID, let opensForWriting) = writeRoute {
            XCTAssertEqual(photoID, "D0028")
            XCTAssertNil(memoryID)
            XCTAssertTrue(opensForWriting)
        } else {
            XCTFail("Expected .photo route with opensForWriting == true")
        }
    }

    func testInitialModeAndAutoFocusMatchBrowseVsExplicitWriteRoutes() {
        let browseMode = WritingPageLayout.initialMode(
            openedMemoryID: nil,
            hasActiveDraft: false,
            hasOwnMemory: false,
            opensForWriting: false
        )
        XCTAssertEqual(browseMode, .reading)
        XCTAssertFalse(WritingPageLayout.shouldAutoFocusOnOpen(initialMode: browseMode, opensForWriting: false))

        let writeMode = WritingPageLayout.initialMode(
            openedMemoryID: nil,
            hasActiveDraft: false,
            hasOwnMemory: false,
            opensForWriting: true
        )
        XCTAssertEqual(writeMode, .typing)
        XCTAssertTrue(WritingPageLayout.shouldAutoFocusOnOpen(initialMode: writeMode, opensForWriting: true))
    }

    func testSafeAreaCenteringAndTopBarContrastOnPhoneViewport() {
        // iPhone 17 viewport: 402×874, safeTop 62, topBarBottomY 114, topClearance 122
        let squareOffset = WritingComposerMetrics.readingPhotoVerticalOffset(
            windowWidth: 402,
            windowHeight: 874,
            imageAspectRatio: 1.0,
            topClearance: 122,
            bottomOverlayHeight: 244
        )
        // Resting square bottom is 638; shifted bottom is 638 + squareOffset (577) <= card top (630)
        XCTAssertLessThan(squareOffset, -50)
        XCTAssertLessThanOrEqual(638 + squareOffset, 874 - 244)
        XCTAssertFalse(WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: 402,
            windowHeight: 874,
            imageAspectRatio: 1.0,
            photoOffsetY: squareOffset,
            topBarBottomY: 114
        ))

        // Tall 9:16 portrait extends behind the top bar -> switches top bar to .onPhoto contrast glass
        XCTAssertTrue(WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: 402,
            windowHeight: 874,
            imageAspectRatio: 9.0 / 16.0,
            photoOffsetY: 0,
            topBarBottomY: 114
        ))
    }

    func testLeadingEdgeBandAllowsInteractivePopWhileKeyboardIsOpenWithoutHijackingCenterContent() {
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: false,
            hasActiveTextInputFirstResponder: true,
            isInLeadingEdgeBand: true
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: false,
            hasActiveTextInputFirstResponder: true,
            isInLeadingEdgeBand: false
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: true,
            hasActiveTextInputFirstResponder: true,
            isInLeadingEdgeBand: true
        ))
    }
}
