import AVFoundation
import AVKit
import SwiftData
import SwiftUI
import XCTest
@testable import Moments

@MainActor
final class MacDetailCleanupD3Tests: XCTestCase {
    func testNewChapterPreviewTextResolvesPluralizedMainWindowCopy() {
        let en = Locale(identifier: "en")
        let zh = Locale(identifier: "zh-Hans")
        let de = Locale(identifier: "de")

        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 0, locale: en), "Will add 0 photos")
        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 1, locale: en), "Will add 1 photo")
        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 24, locale: en), "Will add 24 photos")

        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 0, locale: zh), "将添加 0 张照片")
        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 1, locale: zh), "将添加 1 张照片")
        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 24, locale: zh), "将添加 24 张照片")

        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 0, locale: de), "Fügt 0 Fotos hinzu")
        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 1, locale: de), "Fügt 1 Foto hinzu")
        XCTAssertEqual(ChapterNewSheet.joiningPreviewText(count: 24, locale: de), "Fügt 24 Fotos hinzu")

        for locale in [en, zh, de] {
            for count in [0, 1, 24] {
                let text = ChapterNewSheet.joiningPreviewText(count: count, locale: locale)
                XCTAssertFalse(text.localizedCaseInsensitiveContains("take out"), "Unexpected move-out wording: \(text)")
                XCTAssertFalse(text.contains("移出"), "Unexpected Chinese move-out wording: \(text)")
                XCTAssertFalse(text.localizedCaseInsensitiveContains("fallen weg"), "Unexpected German move-out wording: \(text)")
            }
        }
    }

    func testRecentlyDeletedSelectionAccessibilityValueIsLocalizedAcrossLocales() {
        let en = Locale(identifier: "en")
        let zh = Locale(identifier: "zh-Hans")
        let de = Locale(identifier: "de")

        XCTAssertEqual(RecentlyDeletedScreen.selectionAccessibilityValue(isSelected: true, locale: en), "Selected")
        XCTAssertEqual(RecentlyDeletedScreen.selectionAccessibilityValue(isSelected: false, locale: en), "Not selected")

        XCTAssertEqual(RecentlyDeletedScreen.selectionAccessibilityValue(isSelected: true, locale: zh), "已选择")
        XCTAssertEqual(RecentlyDeletedScreen.selectionAccessibilityValue(isSelected: false, locale: zh), "未选择")

        XCTAssertEqual(RecentlyDeletedScreen.selectionAccessibilityValue(isSelected: true, locale: de), "Ausgewählt")
        XCTAssertEqual(RecentlyDeletedScreen.selectionAccessibilityValue(isSelected: false, locale: de), "Nicht ausgewählt")
    }

    func testFilmSampleSheetUsesBorderlessAVPlayerView() throws {
        let queue = AVQueuePlayer()
        let trip = TimelineTrip(
            id: "d3-sample-trip",
            name: "Kyoto",
            days: [],
            startDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let sheet = FilmSampleSheet(
            trip: trip,
            title: "Kyoto",
            initialPlayer: queue,
            onChangeWords: {},
            onClose: {}
        )
        let host = NSHostingView(rootView: sheet)
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        host.layoutSubtreeIfNeeded()

        func findPlayerView(in view: NSView) -> AVPlayerView? {
            if let playerView = view as? AVPlayerView { return playerView }
            for subview in view.subviews {
                if let found = findPlayerView(in: subview) { return found }
            }
            return nil
        }

        let playerView = try XCTUnwrap(
            findPlayerView(in: host),
            "FilmSampleSheet should host an AppKit AVPlayerView via FilmBorderlessVideoView"
        )
        XCTAssertEqual(playerView.controlsStyle, AVPlayerViewControlsStyle.none)
        XCTAssertEqual(playerView.videoGravity, .resizeAspect)
        XCTAssertTrue(playerView.player === queue)
    }
}
