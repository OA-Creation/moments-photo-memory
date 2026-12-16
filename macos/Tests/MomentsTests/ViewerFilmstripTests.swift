import AppKit
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class ViewerFilmstripTests: XCTestCase {
    func testFilmstripVirtualizes4000PhotosAndOnlyLoadsVisibleThumbnails() {
        let count = 4_000
        let ids = (0..<count).map { String(format: "photo-%04d", $0) }
        var resolvedIDs: [String] = []
        var selectedIDs: [String] = []

        let container = FilmstripContainerView(frame: NSRect(x: 0, y: 0, width: 960, height: 56))
        container.layoutSubtreeIfNeeded()
        container.configure(
            itemIDs: ids,
            orderGeneration: 1,
            currentID: ids[0],
            activeAspectRatio: 4.0 / 3.0,
            reduceMotion: true,
            resolveItem: { id in
                resolvedIDs.append(id)
                return nil
            },
            onSelect: { selectedIDs.append($0) }
        )
        container.layoutSubtreeIfNeeded()

        let doc = container.documentView
        XCTAssertEqual(doc.itemIDs.count, count)
        XCTAssertEqual(doc.activeIndex, 0)
        XCTAssertGreaterThan(doc.materializedTileCount, 20)
        XCTAssertLessThanOrEqual(doc.materializedTileCount, 60, "Expected only visible tiles + overscan for 4,000 photos")
        XCTAssertLessThanOrEqual(resolvedIDs.count, 60, "Expected resolveItem only for visible tiles, not all 4,000")

        // Jump to middle (2,000) and end (3,999): materialized count stays bounded and recycles offscreen tiles.
        container.configure(
            itemIDs: ids,
            orderGeneration: 1,
            currentID: ids[2_000],
            activeAspectRatio: 0.75,
            reduceMotion: true,
            resolveItem: { _ in nil },
            onSelect: { selectedIDs.append($0) }
        )
        XCTAssertEqual(doc.activeIndex, 2_000)
        XCTAssertLessThanOrEqual(doc.materializedTileCount, 60)
        XCTAssertEqual(doc.accessibilitySummary, "2001/4000")
        XCTAssertTrue(doc.orderedVisibleTiles.contains { $0.accessibilityIdentifier() == "viewer.filmstrip.item.photo-2000" })
        XCTAssertFalse(doc.orderedVisibleTiles.contains { $0.accessibilityIdentifier() == "viewer.filmstrip.item.photo-0000" })

        container.configure(
            itemIDs: ids,
            orderGeneration: 1,
            currentID: ids[3_999],
            activeAspectRatio: 1.5,
            reduceMotion: true,
            resolveItem: { _ in nil },
            onSelect: { selectedIDs.append($0) }
        )
        XCTAssertEqual(doc.activeIndex, 3_999)
        XCTAssertLessThanOrEqual(doc.materializedTileCount, 60)
        XCTAssertEqual(doc.accessibilitySummary, "4000/4000")
        XCTAssertTrue(doc.orderedVisibleTiles.contains { $0.accessibilityIdentifier() == "viewer.filmstrip.item.photo-3999" })
    }

    func testFilmstripClickAndDragScrubbingSelectsExpectedItems() {
        let ids = (0..<20).map { "p-\($0)" }
        var selected: [String] = []

        let container = FilmstripContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 56))
        container.layoutSubtreeIfNeeded()
        container.configure(
            itemIDs: ids,
            orderGeneration: 1,
            currentID: ids[0],
            activeAspectRatio: 4.0 / 3.0,
            reduceMotion: true,
            resolveItem: { _ in nil },
            onSelect: { selected.append($0) }
        )
        container.layoutSubtreeIfNeeded()

        let doc = container.documentView
        let targetFrame = doc.layoutModel.frame(at: 5, viewportWidth: 800)
        doc.selectAtContentX(targetFrame.midX)
        XCTAssertEqual(doc.activeIndex, 5)
        XCTAssertEqual(selected.last, "p-5")

        // Scrub across items 6, 7, 8
        for idx in 6...8 {
            let frame = doc.layoutModel.frame(at: idx, viewportWidth: 800)
            doc.selectAtContentX(frame.midX)
            XCTAssertEqual(doc.activeIndex, idx)
        }
        XCTAssertEqual(selected, ["p-5", "p-6", "p-7", "p-8"])
    }

    func testEdgeAutoScrollTimerInvalidatesOnWindowRemovalAndDeinit() {
        let ids = (0..<100).map { "p-\($0)" }

        // 1. Removing the document view from its window stops the 60 Hz auto-scroll timer.
        let container = FilmstripContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 56))
        container.layoutSubtreeIfNeeded()
        container.configure(
            itemIDs: ids,
            orderGeneration: 1,
            currentID: ids[50],
            activeAspectRatio: 4.0 / 3.0,
            reduceMotion: true,
            resolveItem: { _ in nil },
            onSelect: { _ in }
        )
        container.layoutSubtreeIfNeeded()

        let doc = container.documentView
        doc.startEdgeAutoScrollForTests(pointerXInViewport: 10, viewportWidth: 800)
        weak var windowRemovedTimer = doc.activeAutoScrollTimerForTests
        XCTAssertNotNil(windowRemovedTimer, "Expected edge auto-scroll timer to start near viewport edge")
        XCTAssertTrue(windowRemovedTimer?.isValid == true)

        doc.viewWillMove(toWindow: nil)
        XCTAssertNil(doc.activeAutoScrollTimerForTests)
        XCTAssertFalse(windowRemovedTimer?.isValid == true, "Edge auto-scroll timer must invalidate when leaving window")

        // 2. Deallocating the filmstrip while edge auto-scrolling invalidates the timer instead of leaking.
        weak var deinitTimer: Timer?
        autoreleasepool {
            let transient = FilmstripContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 56))
            transient.layoutSubtreeIfNeeded()
            transient.configure(
                itemIDs: ids,
                orderGeneration: 1,
                currentID: ids[50],
                activeAspectRatio: 4.0 / 3.0,
                reduceMotion: true,
                resolveItem: { _ in nil },
                onSelect: { _ in }
            )
            transient.layoutSubtreeIfNeeded()
            transient.documentView.startEdgeAutoScrollForTests(pointerXInViewport: 10, viewportWidth: 800)
            deinitTimer = transient.documentView.activeAutoScrollTimerForTests
            XCTAssertTrue(deinitTimer?.isValid == true)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(deinitTimer?.isValid == true, "Edge auto-scroll timer leaked after FilmstripDocumentView deallocated")
    }
}
