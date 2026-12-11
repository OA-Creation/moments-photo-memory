import CoreGraphics
import Foundation
import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Item 85 Wave 1 Package P5:
/// - `B-07` + `A-24`: iPhone filter sheet consolidation, top-right `Reset`
///   visibility rules, subpage clean chrome, and pinned bottom CTA rules;
/// - `A-19`: iPhone media-type filtering (`All` / `Photos` / `Videos`) and
///   `PhoneAIModelSheet` Option 3B instant-save sheet (no trailing `Done`);
/// - `A-23`: `WelcomePage` AX3/AX5 paper-plane 168pt → 84pt scaling and
///   tightened vertical spacing to keep `"Open Settings"` above the fold.
@MainActor
final class PhoneFilterAIWelcomeP5Tests: XCTestCase {
    // MARK: - B-07 & A-24: Shared filter sheet metrics

    func testFilterSheetShowsResetOnlyOnMainPaneWhenFilterIsActive() {
        XCTAssertFalse(PhoneFilterSheetMetrics.showsResetButton(isMainPane: true, hasActiveFilter: false))
        XCTAssertTrue(PhoneFilterSheetMetrics.showsResetButton(isMainPane: true, hasActiveFilter: true))
        XCTAssertFalse(PhoneFilterSheetMetrics.showsResetButton(isMainPane: false, hasActiveFilter: false))
        XCTAssertFalse(PhoneFilterSheetMetrics.showsResetButton(isMainPane: false, hasActiveFilter: true))
    }

    func testFilterSheetPinsApplyFooterOnlyOnMainPane() {
        XCTAssertTrue(PhoneFilterSheetMetrics.showsApplyFooter(isMainPane: true))
        XCTAssertFalse(PhoneFilterSheetMetrics.showsApplyFooter(isMainPane: false))
    }

    func testInlinePeopleLayoutFoldsOverFivePeopleWithMoreButton() {
        let four = PhoneFilterSheetMetrics.inlinePeopleVisibleCount(totalCount: 4)
        XCTAssertEqual(four.visibleCount, 4)
        XCTAssertFalse(four.hasMore)

        let five = PhoneFilterSheetMetrics.inlinePeopleVisibleCount(totalCount: 5)
        XCTAssertEqual(five.visibleCount, 5)
        XCTAssertFalse(five.hasMore)

        let six = PhoneFilterSheetMetrics.inlinePeopleVisibleCount(totalCount: 6)
        XCTAssertEqual(six.visibleCount, 4)
        XCTAssertTrue(six.hasMore)
    }

    // MARK: - A-19: iPhone media-type filter parity & AI sheet Option 3B

    func testChapterAndChapterReadFiltersSupportPhotosAndVideos() {
        let entries = [
            ChapterFilterEntry(
                id: "ch-1",
                photos: [
                    ChapterPhotoFilterFact(id: "still-1", isFavorite: true, personIDs: ["alex"], isVideo: false),
                    ChapterPhotoFilterFact(id: "video-1", isFavorite: true, personIDs: ["alex", "sam"], isVideo: true),
                    ChapterPhotoFilterFact(id: "video-2", isFavorite: false, personIDs: ["sam"], isVideo: true),
                ]
            ),
        ]

        var videosFilter = ChapterFilter(mediaType: .videos)
        XCTAssertEqual(videosFilter.activeCount, 1)
        XCTAssertTrue(videosFilter.isActive)
        let videosResult = videosFilter.evaluate(entries: entries)
        XCTAssertEqual(videosResult.matchingPhotoCount, 2)

        videosFilter.favoritesOnly = true
        videosFilter.personIDs = ["alex", "sam"]
        XCTAssertEqual(videosFilter.activeCount, 3)
        XCTAssertEqual(videosFilter.evaluate(entries: entries).matchingPhotoCount, 1)

        videosFilter.clear()
        XCTAssertEqual(videosFilter, .none)
        XCTAssertEqual(videosFilter.mediaType, .all)

        let photosOnly = ChapterFilter(mediaType: .photos)
        XCTAssertEqual(photosOnly.evaluate(entries: entries).matchingPhotoCount, 1)

        let readPhotos = [
            ChapterReadPhotoInput(id: "still-1", isFavorite: true, personIDs: ["alex"], isVideo: false),
            ChapterReadPhotoInput(id: "video-1", isFavorite: true, personIDs: ["alex", "sam"], isVideo: true),
        ]
        var readFilter = ChapterReadFilter(mediaType: .videos)
        XCTAssertEqual(readFilter.activeCount, 1)
        XCTAssertFalse(readFilter.isEmpty)
        XCTAssertEqual(readFilter.matchingIDs(in: readPhotos), ["video-1"])

        readFilter.mediaType = .photos
        XCTAssertEqual(readFilter.matchingIDs(in: readPhotos), ["still-1"])

        readFilter.clear()
        XCTAssertTrue(readFilter.isEmpty)
        XCTAssertEqual(readFilter.mediaType, .all)
    }

    func testPhoneAIModelSheetUsesInstantSaveWithoutTrailingDoneButton() {
        XCTAssertFalse(PhoneAIModelSheet.showsTrailingDoneButton)
        XCTAssertTrue(PhoneAIModelSheet.looksLikeAddress("https://api.example.com/v1"))
        XCTAssertTrue(PhoneAIModelSheet.looksLikeAddress("http://localhost:11434/v1"))
        XCTAssertFalse(PhoneAIModelSheet.looksLikeAddress("not-a-url"))
    }

    // MARK: - A-23: WelcomePage AX3/AX5 paper plane & vertical spacing

    func testWelcomeLayoutMetricsScalesPaperPlaneFrom168To84AtAccessibilitySizes() {
        XCTAssertEqual(WelcomeLayoutMetrics.paperPlaneSide(isAccessibilitySize: false), 168)
        XCTAssertEqual(WelcomeLayoutMetrics.paperPlaneSide(isAccessibilitySize: true), 84)

        XCTAssertEqual(WelcomeLayoutMetrics.sectionSpacing(isAccessibilitySize: false), 24)
        XCTAssertLessThan(
            WelcomeLayoutMetrics.sectionSpacing(isAccessibilitySize: true),
            WelcomeLayoutMetrics.sectionSpacing(isAccessibilitySize: false)
        )

        XCTAssertEqual(WelcomeLayoutMetrics.spacerMinLength(isAccessibilitySize: false), 24)
        XCTAssertLessThan(
            WelcomeLayoutMetrics.spacerMinLength(isAccessibilitySize: true),
            WelcomeLayoutMetrics.spacerMinLength(isAccessibilitySize: false)
        )

        XCTAssertEqual(WelcomeLayoutMetrics.heroSpacing(isAccessibilitySize: false), 12)
        XCTAssertLessThan(
            WelcomeLayoutMetrics.heroSpacing(isAccessibilitySize: true),
            WelcomeLayoutMetrics.heroSpacing(isAccessibilitySize: false)
        )

        XCTAssertEqual(WelcomeLayoutMetrics.planeBottomPadding(isAccessibilitySize: false), 8)
        XCTAssertLessThan(
            WelcomeLayoutMetrics.planeBottomPadding(isAccessibilitySize: true),
            WelcomeLayoutMetrics.planeBottomPadding(isAccessibilitySize: false)
        )
    }

    func testConsolidatedFilterSheetsAIModelSheetAndWelcomeConstructCleanly() {
        let people = (1...6).map { (index: Int) in
            PhonePeople.Entry(
                id: "p-\(index)",
                name: "Person \(index)",
                photoCount: index,
                relation: nil,
                avatarFileURL: nil
            )
        }
        let entries = [
            ChapterFilterEntry(
                id: "ch-1",
                photos: [
                    ChapterPhotoFilterFact(id: "a", isFavorite: true, personIDs: ["p-1"], isVideo: false),
                    ChapterPhotoFilterFact(id: "b", isFavorite: false, personIDs: ["p-2"], isVideo: true),
                ]
            ),
        ]
        let chaptersHost = UIHostingController(rootView: ChaptersFilterSheet(
            entries: entries,
            people: people,
            initialFilter: ChapterFilter(mediaType: .videos),
            onApply: { _ in },
            onCancel: {}
        ))
        XCTAssertNotNil(chaptersHost.view)

        let readHost = UIHostingController(rootView: ChapterReadFilterSheet(
            initialFilter: ChapterReadFilter(mediaType: .photos),
            photos: [ChapterReadPhotoInput(id: "a", isVideo: false)],
            people: people,
            dayOptions: [],
            placeOptions: [],
            onApply: { _ in }
        ))
        XCTAssertNotNil(readHost.view)

        let aiHost = UIHostingController(rootView: PhoneAIModelSheet())
        XCTAssertNotNil(aiHost.view)

        let welcomeHost = UIHostingController(rootView: WelcomePage())
        XCTAssertNotNil(welcomeHost.view)
    }
}
