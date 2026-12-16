import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Unit tests for Wave 1-E Part 3 (Products #5, #8, #9, #12, Tech #19 chapter
/// detail polish, and PR #637 non-blocking follow-ups). All data is synthetic.
@MainActor
final class Wave1EPart3Tests: XCTestCase {
    private var container: ModelContainer?

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    func testMarqueeLiveItemHitTestingIgnoresUnmountedAndStaleFrames() {
        let marquee = LibraryMarquee()
        marquee.report("p1", frame: CGRect(x: 10, y: 10, width: 120, height: 90))
        marquee.appeared("p1")
        marquee.report("p2", frame: CGRect(x: 150, y: 10, width: 120, height: 90))
        // p2 is not mounted (`appeared` not called), so it must not hit.
        XCTAssertEqual(marquee.liveItemID(at: CGPoint(x: 50, y: 40)), "p1")
        XCTAssertNil(marquee.liveItemID(at: CGPoint(x: 180, y: 40)))
        XCTAssertNil(marquee.liveItemID(at: CGPoint(x: 500, y: 500)))

        marquee.disappeared("p1")
        XCTAssertNil(marquee.liveItemID(at: CGPoint(x: 50, y: 40)))
    }

    func testPinchCanvasHidesIdleSelectCircleAndRendersVideoDurationPill() {
        let renderer = LibraryPinchTextRenderer()
        // #5: No hollow circle on unselected cells (print or compact) during pinch.
        XCTAssertNil(renderer.selectMarkImage(isSelected: false, isCompact: false, scale: 2))
        XCTAssertNil(renderer.selectMarkImage(isSelected: false, isCompact: true, scale: 2))
        XCTAssertNotNil(renderer.selectMarkImage(isSelected: true, isCompact: false, scale: 2))
        XCTAssertNotNil(renderer.selectMarkImage(isSelected: true, isCompact: true, scale: 2))

        // PR #637 #3: Video duration pill renders wider than fallback icon when duration is known.
        let withDuration = renderer.mediaKindBadge(kind: .video, duration: 24, scale: 2)
        let withoutDuration = renderer.mediaKindBadge(kind: .video, duration: nil, scale: 2)
        XCTAssertNotNil(withDuration)
        XCTAssertNotNil(withoutDuration)
        if let withDuration, let withoutDuration {
            XCTAssertGreaterThan(withDuration.size.width, withoutDuration.size.width)
        }
        XCTAssertNotNil(renderer.mediaKindBadge(kind: .live, duration: nil, scale: 2))
        XCTAssertNil(renderer.mediaKindBadge(kind: .photo, duration: nil, scale: 2))
    }

    func testChapterTogetherBadgeInitialTrimsAndUppercases() {
        XCTAssertEqual(ChapterTogetherBadge.initial(for: "  lina "), "L")
        XCTAssertEqual(ChapterTogetherBadge.initial(for: "小满"), "小")
        XCTAssertNil(ChapterTogetherBadge.initial(for: ""))
        XCTAssertNil(ChapterTogetherBadge.initial(for: "   \n\t "))
    }

    func testChapterReadingStreamAccessibilityLabelNeverFallsBackToUUID() {
        let titled = TripPlaceBlock.photoAccessibilityLabel(title: "Kyoto Sunset", kindRaw: MediaKind.photo.rawValue)
        XCTAssertEqual(titled, "Kyoto Sunset")

        let untitledPhoto = TripPlaceBlock.photoAccessibilityLabel(title: "", kindRaw: MediaKind.photo.rawValue)
        XCTAssertFalse(untitledPhoto.isEmpty)
        XCTAssertEqual(untitledPhoto, String(localized: "Photo"))

        let untitledVideo = TripPlaceBlock.photoAccessibilityLabel(title: "   ", kindRaw: MediaKind.video.rawValue)
        XCTAssertEqual(untitledVideo, String(localized: "Video"))
    }

    func testAuthorMemoryMediaIDsPrefersScalarMediaIDOverRelationship() throws {
        let context = try makeContext()
        let item = MediaItem(
            id: "rel-photo",
            captureDate: Date(timeIntervalSince1970: 1_700_000_000),
            kind: .photo
        )
        context.insert(item)

        let scalarOnly = Memory(text: "Own note", author: .me, mediaItem: nil)
        scalarOnly.mediaID = "scalar-photo"
        scalarOnly.authorAccountID = MomentsAccount.localID
        context.insert(scalarOnly)

        let relationOnly = Memory(text: "Partner note", author: .partner, mediaItem: item)
        relationOnly.mediaID = nil
        relationOnly.authorAccountID = "partner-account"
        context.insert(relationOnly)

        let blank = Memory(text: "   ", author: .me, mediaItem: item)
        blank.mediaID = "blank-photo"
        context.insert(blank)

        let split = LibraryRegroupEngine.authorMemoryMediaIDs(from: [scalarOnly, relationOnly, blank])
        XCTAssertEqual(split.own, ["scalar-photo"])
        XCTAssertEqual(split.partner, ["rel-photo"])
    }

    func testOpenViewerPreservesShowInfoRequestThroughDeletion() {
        let selection = SelectionModel()
        selection.openViewer("p1", in: ["p1", "p2"], showInfo: true)
        XCTAssertEqual(selection.viewerRequest?.itemID, "p1")
        XCTAssertEqual(selection.viewerRequest?.showInfo, true)

        let afterDelete = selection.viewerRequest?.without(["p1"])
        XCTAssertEqual(afterDelete?.itemID, "p2")
        XCTAssertEqual(afterDelete?.showInfo, true)
    }

    func testMainWindowStringsForPart3ResolveInAllThreeLanguages() {
        let keys = [
            "Deselect",
            "Expand Map",
            "Got a shared link from your partner? Open it to join. Libraries on the same Apple Account sync automatically.",
        ]
        for lang in ["en", "zh-Hans", "de"] {
            guard let path = Bundle.main.path(forResource: lang, ofType: "lproj"),
                  let bundle = Bundle(path: path) else {
                XCTFail("Missing \(lang).lproj bundle")
                continue
            }
            for key in keys {
                let value = bundle.localizedString(forKey: key, value: "__MISSING__", table: "MainWindow")
                XCTAssertNotEqual(value, "__MISSING__", "Missing \(lang) MainWindow translation for \(key)")
                XCTAssertFalse(value.isEmpty)
            }
        }
    }
}
