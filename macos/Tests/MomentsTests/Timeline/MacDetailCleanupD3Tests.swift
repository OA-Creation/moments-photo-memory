import AVFoundation
import AVKit
import SwiftUI
import XCTest
@testable import Moments

@MainActor
final class MacDetailCleanupD3Tests: XCTestCase {
    func testNewChapterPreviewTextDropsMoveOutWording() {
        let zero = ChapterNewSheet.joiningPreviewText(count: 0)
        let one = ChapterNewSheet.joiningPreviewText(count: 1)
        let many = ChapterNewSheet.joiningPreviewText(count: 24)

        for text in [zero, one, many] {
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.localizedCaseInsensitiveContains("take out"), "Unexpected move-out wording: \(text)")
            XCTAssertFalse(text.contains("移出"), "Unexpected Chinese move-out wording: \(text)")
            XCTAssertFalse(text.localizedCaseInsensitiveContains("fallen weg"), "Unexpected German move-out wording: \(text)")
        }
        XCTAssertTrue(many.contains("24"), "Expected photo count in preview text: \(many)")
        XCTAssertNotEqual(one, many)
    }

    func testRecentlyDeletedSelectionAccessibilityValueIsLocalized() {
        XCTAssertEqual(
            RecentlyDeletedScreen.selectionAccessibilityValue(isSelected: true),
            String(localized: "Selected")
        )
        XCTAssertEqual(
            RecentlyDeletedScreen.selectionAccessibilityValue(isSelected: false),
            String(localized: "Not selected")
        )
    }

    func testFilmSampleVideoUsesBorderlessAVPlayerView() throws {
        let queue = AVQueuePlayer()
        let representable = FilmBorderlessVideoView(player: queue)
        let host = NSHostingView(rootView: representable)
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        host.layoutSubtreeIfNeeded()

        func findPlayerView(in view: NSView) -> AVPlayerView? {
            if let playerView = view as? AVPlayerView { return playerView }
            for subview in view.subviews {
                if let found = findPlayerView(in: subview) { return found }
            }
            return nil
        }

        let playerView = try XCTUnwrap(findPlayerView(in: host), "FilmBorderlessVideoView should host an AppKit AVPlayerView")
        XCTAssertEqual(playerView.controlsStyle, AVPlayerViewControlsStyle.none)
        XCTAssertEqual(playerView.videoGravity, .resizeAspect)
        XCTAssertTrue(playerView.player === queue)
    }
}
