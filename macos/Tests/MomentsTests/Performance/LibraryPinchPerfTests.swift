import AppKit
import Foundation
import MomentsCore
import QuartzCore
import SwiftData
import SwiftUI
import XCTest
@testable import Moments

/// Headless profiling & regression tests for Mac Library grid pinch step
/// transitions, especially zooming in to the print tiers (5, 4, 3 columns).
/// Runs completely offscreen via `NSHostingView` with zero `NSWindow` and
/// synthetic in-memory data only.
@MainActor
final class LibraryPinchPerfTests: XCTestCase {
    private var savedColumns: Any?

    override func setUpWithError() throws {
        savedColumns = UserDefaults.standard.object(forKey: LibraryThumbnailSize.storageKey)
    }

    override func tearDownWithError() throws {
        if let savedColumns {
            UserDefaults.standard.set(savedColumns, forKey: LibraryThumbnailSize.storageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LibraryThumbnailSize.storageKey)
        }
    }

    func testMeasureLibraryGridColumnStepTransitions() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        // Seed 200 synthetic photos across 4 trips with places, dates, memories and comments.
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var places: [Place] = []
        for p in 0..<8 {
            let place = Place(
                id: "pinch-place-\(p)",
                name: "Harbour Spot \(p)",
                kind: .spot,
                latitude: 0.01 * Double(p),
                longitude: 0.01 * Double(p)
            )
            context.insert(place)
            places.append(place)
        }
        var trips: [Trip] = []
        for t in 0..<4 {
            let trip = Trip(id: "pinch-trip-\(t)", name: "Synthetic Trip \(t)")
            context.insert(trip)
            trips.append(trip)
        }
        for index in 0..<200 {
            let trip = trips[index / 50]
            let place = places[index % places.count]
            let item = MediaItem(
                id: "pinch-photo-\(index)",
                captureDate: baseDate.addingTimeInterval(Double(index) * 3600),
                kind: .photo,
                width: 1200,
                height: 900,
                source: .demo,
                title: "Photo \(index)",
                tripID: trip.id,
                trip: trip
            )
            item.place = place
            context.insert(item)
            trip.items.append(item)
            if index % 3 == 0 {
                let mem = Memory(
                    id: "pinch-mem-\(index)",
                    text: "Synthetic memory note \(index) written by the harbour in late afternoon light.",
                    author: .me,
                    authorAccountID: MomentsAccount.localID,
                    updatedBy: MomentsAccount.localID,
                    mediaItem: item
                )
                context.insert(mem)
                if index % 9 == 0 {
                    let comment = Comment(
                        id: "pinch-comment-\(index)",
                        memoryID: mem.id,
                        text: "Nice light there!",
                        authorAccountID: "partner-synthetic"
                    )
                    context.insert(comment)
                }
            }
        }
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let state = LibraryViewState()
        state.windowWidth = 1440
        state.gridColumns = 15
        UserDefaults.standard.set(15, forKey: LibraryThumbnailSize.storageKey)

        let selection = SelectionModel()
        let importController = ImportController()
        let noteService = PhotoNoteService()
        let peopleController = PeopleScanController()
        let photoStacks = PhotoStackModel()
        let photosImport = PageProbe.makePhotosImportController()
        let sharing = SharingController()

        let root = ZStack {
            LibraryRowsWatcher(state: state)
            LibraryView(state: state)
        }
            .environment(selection)
            .environment(importController)
            .environment(noteService)
            .environment(peopleController)
            .environment(photoStacks)
            .environment(store)
            .environment(photosImport)
            .environment(sharing)
            .modelContainer(container)

        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: 1250, height: 900)
        host.layoutSubtreeIfNeeded()

        // Let initial regroup task settle.
        for _ in 0..<20 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
        }

        func step(to columns: Int, label: String) -> (layoutMs: Double, subviews: Int, trackingAreas: Int) {
            let start = CACurrentMediaTime()
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                UserDefaults.standard.set(columns, forKey: LibraryThumbnailSize.storageKey)
                state.gridColumns = columns
            }
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            // Drain one turn of main run loop to capture deferred SwiftUI updates/layout.
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            host.layoutSubtreeIfNeeded()
            let elapsedMs = (CACurrentMediaTime() - start) * 1_000
            let (subviews, tracking) = Self.countViewsAndTracking(in: host)
            print(String(format: "PINCH-BENCH [%@] -> %d cols: %.1f ms (subviews=%d, trackingAreas=%d)", label, columns, elapsedMs, subviews, tracking))
            return (elapsedMs, subviews, tracking)
        }

        // Pass 1 (cold): zoom in 15 -> 12 -> 10 -> 8 -> 6 -> 5 -> 4 -> 3
        let zoomIn = [12, 10, 8, 6, 5, 4, 3]
        for cols in zoomIn {
            _ = step(to: cols, label: "cold-in")
        }
        // Let background thumbnail tasks settle briefly
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        host.layoutSubtreeIfNeeded()

        // Zoom out: 3 -> 4 -> 5 -> 6 -> 8 -> 10 -> 12 -> 15
        for cols in [4, 5, 6, 8, 10, 12, 15] {
            _ = step(to: cols, label: "out")
        }

        // Pass 2 (warm, non-pinch): zoom in again 15 -> 12 -> 10 -> 8 -> 6 -> 5 -> 4 -> 3
        for cols in zoomIn {
            _ = step(to: cols, label: "warm-in")
        }

        // Pass 3 (active pinch, matching real LibraryPinch lifecycle): zoom out to 15,
        // then step 12->10->8->6->5->4->3 with state.isPinching = true and
        // pinchFrozenCompactThumbnails = true, then measure settle-restore at 3 cols.
        for cols in [4, 5, 6, 8, 10, 12, 15] {
            _ = step(to: cols, label: "out2")
        }
        state.pinchFrozenCompactThumbnails = true
        state.isPinching = true
        var pinchStep5Subviews = 0
        for cols in zoomIn {
            let result = step(to: cols, label: "pinch-in")
            if cols == 5 { pinchStep5Subviews = result.subviews }
        }
        let restoreStart = CACurrentMediaTime()
        state.pinchFrozenCompactThumbnails = nil
        state.isPinching = false
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        host.layoutSubtreeIfNeeded()
        let restoreMs = (CACurrentMediaTime() - restoreStart) * 1000
        print(String(format: "PINCH-BENCH [pinch-settle-restore] at 3 cols: %.1f ms", restoreMs))

        // Active pinch 6->5 should not allocate extra AppKit subviews on the crossfade frame.
        XCTAssertLessThanOrEqual(pinchStep5Subviews, 12)

        // Component isolation: measure 40 print-cell subtrees in isolation.
        let sampleItems = Array(store.regularItems.prefix(40))
        func benchComponent(_ name: String, @ViewBuilder content: @escaping (MediaItem) -> some View) {
            let start = CACurrentMediaTime()
            let view = VStack(alignment: .leading, spacing: 4) {
                ForEach(sampleItems, id: \.id) { item in
                    content(item).frame(width: 220)
                }
            }
            .environment(selection)
            .environment(noteService)
            .environment(store)
            .modelContainer(container)
            let h = NSHostingView(rootView: view)
            h.frame = NSRect(x: 0, y: 0, width: 240, height: 4000)
            h.layoutSubtreeIfNeeded()
            let ms = (CACurrentMediaTime() - start) * 1000
            print(String(format: "PINCH-COMP %-28s: %.1f ms (40 cells)", (name as NSString).utf8String!, ms))
        }
        benchComponent("PhotoPlaceLine") { item in
            PhotoPlaceLine(item: item, state: state, placeNotesByKey: state.placeNotesByKey, onPlaceClick: { _ in })
        }
        benchComponent("PhotoMemories(grid)") { item in
            PhotoMemories(item: item, state: state, isLarge: false, isOrganizing: false, hasNotOrganizedReminder: false)
        }
        benchComponent("GridMemoryLine") { item in
            GridMemoryLine(item: item, state: state, storedText: item.ownMemory?.text, isOrganizing: false)
        }
        benchComponent("PlainText2Lines(baseline)") { item in
            VStack(alignment: .leading, spacing: 2) {
                Text(item.namedPlace ?? "").font(.caption).lineLimit(1)
                Text(item.ownMemory?.text ?? "Write a memory…").font(.system(.body, design: .serif)).lineLimit(2)
            }
        }
        benchComponent("PrintShadowRect") { _ in
            Rectangle().fill(
                Paper.printPaper
                    .shadow(.drop(color: Paper.shadow.opacity(0.08), radius: 1, y: 1))
                    .shadow(.drop(color: Paper.shadow.opacity(0.10), radius: 8, y: 5))
            ).frame(height: 165)
        }

        XCTAssertEqual(state.gridColumns, 3)
        XCTAssertFalse(state.isPinching)
        XCTAssertNil(state.pinchFrozenCompactThumbnails)
    }

    func testThumbnailCachePrewarmPopulatesPrintSizeAndHonorsCancellation() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "LibraryPinchPrewarmTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ThumbnailCache(directory: dir, photos: nil)
        let sources = (0..<6).map { ThumbnailSource(id: "prewarm-item-\($0)") }

        for source in sources {
            XCTAssertNil(cache.cachedImage(for: source.id, width: 560, height: 420))
        }

        let task = cache.prewarm(sources, width: 560, height: 420)
        await task.value

        for source in sources {
            XCTAssertNotNil(cache.cachedImage(for: source.id, width: 560, height: 420), "Prewarm did not populate 560×420 for \(source.id)")
            XCTAssertNotNil(cache.bestCachedImage(for: source.id), "bestCachedImage missed prewarmed print bitmap for \(source.id)")
        }

        // Cancelled prewarm exits promptly without populating untouched items.
        let extra = (100..<120).map { ThumbnailSource(id: "prewarm-cancelled-\($0)") }
        let cancelled = cache.prewarm(extra, width: 560, height: 420)
        cancelled.cancel()
        await cancelled.value
        let populatedAfterCancel = extra.filter { cache.cachedImage(for: $0.id, width: 560, height: 420) != nil }.count
        XCTAssertLessThan(populatedAfterCancel, extra.count, "Cancelled prewarm should stop before decoding the full batch")
    }

    func testLibraryCommentCountsAndPlaceNotesIndexing() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let c1 = Comment(id: "c1", memoryID: "m1", text: "First", authorAccountID: "partner")
        let c2 = Comment(id: "c2", memoryID: "m1", text: "Second", authorAccountID: MomentsAccount.localID)
        let c3 = Comment(id: "c3", memoryID: "m2", text: "Solo", authorAccountID: "partner")
        context.insert(c1)
        context.insert(c2)
        context.insert(c3)
        let noteNonEmpty = PlaceNote(id: "pn1", placeName: "Harbour", text: "Windy pier")
        let noteEmpty = PlaceNote(id: "pn2", placeName: "Harbour", text: "")
        context.insert(noteNonEmpty)
        context.insert(noteEmpty)
        try context.save()

        let counts = LibraryCommentCounts(comments: [c1, c2, c3])
        XCTAssertEqual(counts.countsByMemoryID["m1"], 2)
        XCTAssertEqual(counts.countsByMemoryID["m2"], 1)
        XCTAssertNil(counts.countsByMemoryID["m3"])

        let indexed = LibraryKeyedRows<PlaceNote>.indexedByKey([noteNonEmpty, noteEmpty])
        XCTAssertEqual(indexed[PlaceNote.key(for: "Harbour")]?.map(\.id), ["pn1"])
    }

    private static func countViewsAndTracking(in view: NSView) -> (subviews: Int, tracking: Int) {
        var views = 1
        var tracking = view.trackingAreas.count
        for sub in view.subviews {
            let child = countViewsAndTracking(in: sub)
            views += child.subviews
            tracking += child.tracking
        }
        return (views, tracking)
    }
}
