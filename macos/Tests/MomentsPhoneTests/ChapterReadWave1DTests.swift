import CoreGraphics
import Foundation
import XCTest
@testable import MomentsPhone

/// Unit tests for Wave 1-D Part 1 (ChapterRead top bar centering and VoiceOver
/// photo/video labeling).
@MainActor
final class ChapterReadWave1DTests: XCTestCase {
    // MARK: - VoiceOver photo/video accessibility label (iOS-5.4)

    func testPhotoAccessibilityLabelFallsBackToLocalizedPhotoInsteadOfUUID() {
        let label = ChapterReadAccessibility.photoLabel(
            placeName: nil,
            title: "",
            date: nil,
            isVideo: false,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(label, String(localized: "Photo"))
        XCTAssertFalse(label.isEmpty)
    }

    func testVideoAccessibilityLabelFallsBackToLocalizedVideoInsteadOfUUID() {
        let label = ChapterReadAccessibility.photoLabel(
            placeName: nil,
            title: "",
            date: nil,
            isVideo: true,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(label, String(localized: "Video"))
        XCTAssertFalse(label.isEmpty)
    }

    func testPhotoAccessibilityLabelPrefersPlaceOverTitleAndIncludesDate() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let locale = Locale(identifier: "en_US")
        let label = ChapterReadAccessibility.photoLabel(
            placeName: "Kyoto",
            title: "IMG_1234",
            date: date,
            isVideo: false,
            locale: locale
        )
        XCTAssertTrue(label.hasPrefix("Kyoto, "))
        XCTAssertFalse(label.contains("IMG_1234"))
    }

    func testPhotoAccessibilityLabelUsesTitleWhenPlaceIsEmpty() {
        let label = ChapterReadAccessibility.photoLabel(
            placeName: "",
            title: "Morning coffee",
            date: nil,
            isVideo: false,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(label, "Morning coffee")
    }

    func testPhotoAccessibilityLabelTrimsWhitespaceBeforeFallback() {
        let photoLabel = ChapterReadAccessibility.photoLabel(
            placeName: "   \n ",
            title: "\t  ",
            date: nil,
            isVideo: false,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(photoLabel, String(localized: "Photo"))

        let videoLabel = ChapterReadAccessibility.photoLabel(
            placeName: "  ",
            title: " \n ",
            date: nil,
            isVideo: true,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(videoLabel, String(localized: "Video"))
    }

    // MARK: - Unified comment composer presentation (iOS-5.3)

    func testMemoryCommentsPresentationAllowsCancelOnlyForOnDemandComposersAndKeepsOpenPhotoReachable() {
        XCTAssertTrue(MemoryCommentsPresentation.showsCancelButton(alwaysShowsComposer: false))
        XCTAssertFalse(MemoryCommentsPresentation.showsCancelButton(alwaysShowsComposer: true))

        XCTAssertTrue(MemoryCommentsPresentation.showsOpenPhotoLink(hasOpenPhotoRoute: true, hasThreads: true))
        XCTAssertFalse(MemoryCommentsPresentation.showsOpenPhotoLink(hasOpenPhotoRoute: true, hasThreads: false))
        XCTAssertFalse(MemoryCommentsPresentation.showsOpenPhotoLink(hasOpenPhotoRoute: false, hasThreads: true))
    }

    // MARK: - Collapsed ChapterReadTopBar centering (iOS-5.1)

    func testCollapsedTitleUsesSymmetricPaddingWhenTrailingGroupIsWiderThanBackButton() {
        // Typical 393pt iPhone width minus 32pt horizontal inset = 361pt inner width:
        // leading Back (44pt), trailing Filter + More (44 + 8 + 44 = 96pt).
        let placement = ChapterReadTopBarLayout.collapsedTitlePlacement(
            containerWidth: 361,
            leadingWidth: 44,
            trailingWidth: 96,
            activeFilterCount: 0
        )
        XCTAssertTrue(placement.isCentered)
        XCTAssertEqual(placement.leadingPadding, placement.trailingPadding, accuracy: 0.5)
        XCTAssertEqual(placement.leadingPadding, 104, accuracy: 0.5)
    }

    func testCollapsedTitleFallsBackToLeadingAlignedClearanceWhenFilterBadgeIsActive() {
        let placement = ChapterReadTopBarLayout.collapsedTitlePlacement(
            containerWidth: 361,
            leadingWidth: 44,
            trailingWidth: 152,
            activeFilterCount: 1
        )
        XCTAssertFalse(placement.isCentered)
        XCTAssertEqual(placement.leadingPadding, 52, accuracy: 0.5)
        XCTAssertEqual(placement.trailingPadding, 160, accuracy: 0.5)
    }

    func testCollapsedTitleAvoidsCrushingOnNarrowWidth() {
        // Symmetric inset would leave 280 - 2 * 104 = 72pt (< 100pt minimum).
        let placement = ChapterReadTopBarLayout.collapsedTitlePlacement(
            containerWidth: 280,
            leadingWidth: 44,
            trailingWidth: 96,
            activeFilterCount: 0
        )
        XCTAssertFalse(placement.isCentered)
        XCTAssertEqual(placement.leadingPadding, 52, accuracy: 0.5)
        XCTAssertEqual(placement.trailingPadding, 104, accuracy: 0.5)
    }
}
