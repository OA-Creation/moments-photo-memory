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
            GridMemoryLine(item: item, state: state, ownMemory: item.ownMemory, isOrganizing: false)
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

    func testPinchPrintCardHeightMatchesNormalCardAcrossAllFooterVariants() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let baseDate = Date(timeIntervalSince1970: 1_700_100_000)

        let originalPlace = Place(id: "hp-place-orig", name: "Old Harbour", kind: .spot, latitude: 0.01, longitude: 0.02)
        let normalPlace = Place(id: "hp-place-norm", name: "Cedar Cove", kind: .spot, latitude: 0.03, longitude: 0.04)
        context.insert(originalPlace)
        context.insert(normalPlace)

        let placeNote = PlaceNote(id: "hp-placenote", placeName: "West Pier", text: "Windy lookout above the boats.")
        context.insert(placeNote)

        // 1. No memory (place + date)
        let noMemoryItem = MediaItem(
            id: "hp-no-memory",
            captureDate: baseDate,
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "No Memory"
        )
        noMemoryItem.place = normalPlace
        context.insert(noMemoryItem)

        // 1b. No memory, no place, no date
        let bareItem = MediaItem(
            id: "hp-bare",
            captureDate: nil,
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "Bare"
        )
        context.insert(bareItem)

        // 2. Own memory (multi-line + revision + replies)
        let ownMemoryItem = MediaItem(
            id: "hp-own-memory",
            captureDate: baseDate.addingTimeInterval(3600),
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "Own Memory"
        )
        ownMemoryItem.place = normalPlace
        context.insert(ownMemoryItem)
        let ownMem = Memory(
            id: "hp-mem-own",
            text: "Walked along the sea wall after sunset while the ferries crossed the bay with warm cabin lights glowing.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: ownMemoryItem
        )
        context.insert(ownMem)
        let ownRev = MemoryRevision(
            id: "hp-rev-own",
            memoryID: ownMem.id,
            text: "Earlier draft of the evening walk.",
            baseRevision: 1,
            memory: ownMem
        )
        context.insert(ownRev)
        ownMem.revisions.append(ownRev)
        let ownComment = Comment(
            id: "hp-c-own-1",
            memoryID: ownMem.id,
            text: "Love the light here.",
            authorAccountID: "partner-synthetic"
        )
        context.insert(ownComment)

        // 3a. Partner memory only (no own memory)
        let partnerOnlyItem = MediaItem(
            id: "hp-partner-only",
            captureDate: baseDate.addingTimeInterval(7200),
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "Partner Only"
        )
        partnerOnlyItem.place = normalPlace
        context.insert(partnerOnlyItem)
        let partnerMemSolo = Memory(
            id: "hp-mem-partner-solo",
            text: "Remember how cold the breeze was when we waited for the last boat back?",
            author: .partner,
            authorAccountID: "partner-synthetic",
            updatedBy: "partner-synthetic",
            mediaItem: partnerOnlyItem
        )
        context.insert(partnerMemSolo)
        let partnerCommentSolo = Comment(
            id: "hp-c-partner-1",
            memoryID: partnerMemSolo.id,
            text: "Yes, we bought hot tea right after!",
            authorAccountID: MomentsAccount.localID
        )
        context.insert(partnerCommentSolo)

        // 3b. Partner memory + own memory + revisions + replies
        let bothMemoriesItem = MediaItem(
            id: "hp-both-memories",
            captureDate: baseDate.addingTimeInterval(10_800),
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "Both Memories"
        )
        bothMemoriesItem.place = normalPlace
        context.insert(bothMemoriesItem)
        let partnerMemBoth = Memory(
            id: "hp-mem-partner-both",
            text: "The sky turned violet over the hills right before rain started falling on the promenade.",
            author: .partner,
            authorAccountID: "partner-synthetic",
            updatedBy: "partner-synthetic",
            mediaItem: bothMemoriesItem
        )
        context.insert(partnerMemBoth)
        let ownMemBoth = Memory(
            id: "hp-mem-own-both",
            text: "We hid under the awning of the bakery and split a warm loaf.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: bothMemoriesItem
        )
        context.insert(ownMemBoth)
        let bothCommentPartner = Comment(
            id: "hp-c-both-p",
            memoryID: partnerMemBoth.id,
            text: "Best rainstorm of the trip.",
            authorAccountID: MomentsAccount.localID
        )
        let bothCommentOwn = Comment(
            id: "hp-c-both-o",
            memoryID: ownMemBoth.id,
            text: "Still remember the cinnamon smell.",
            authorAccountID: "partner-synthetic"
        )
        context.insert(bothCommentPartner)
        context.insert(bothCommentOwn)

        // 4a. Manual place correction badge
        let manualCorrectionItem = MediaItem(
            id: "hp-manual-correction",
            captureDate: baseDate.addingTimeInterval(14_400),
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "Manual Correction"
        )
        manualCorrectionItem.place = originalPlace
        context.insert(manualCorrectionItem)
        let manualOverride = PlaceOverride(
            id: "hp-override-manual",
            mediaID: manualCorrectionItem.id,
            nameOverride: "East Pier",
            mediaItem: manualCorrectionItem
        )
        context.insert(manualOverride)
        manualCorrectionItem.placeOverrides.append(manualOverride)

        // 4b. AI place correction badge + place note + partner & own memory
        let aiCorrectionItem = MediaItem(
            id: "hp-ai-correction",
            captureDate: baseDate.addingTimeInterval(18_000),
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "AI Correction"
        )
        aiCorrectionItem.place = originalPlace
        context.insert(aiCorrectionItem)
        let aiOverride = PlaceOverride(
            id: "hp-override-ai",
            mediaID: aiCorrectionItem.id,
            nameOverride: "West Pier",
            mediaItem: aiCorrectionItem
        )
        context.insert(aiOverride)
        aiCorrectionItem.placeOverrides.append(aiOverride)
        let aiNote = PhotoNote(
            id: "hp-ai-note",
            mediaID: aiCorrectionItem.id,
            authorAccountID: MomentsAccount.localID,
            text: "Actually taken at West Pier.",
            createdAt: baseDate.addingTimeInterval(18_100),
            status: .done
        )
        var undoRecord = PhotoNoteUndoRecord()
        undoRecord.overrides = [
            PhotoNoteUndoRecord.OverrideChange(
                mediaID: aiCorrectionItem.id,
                previousName: nil,
                created: true,
                writtenName: "West Pier"
            )
        ]
        aiNote.undoRecord = undoRecord
        context.insert(aiNote)
        let aiPartnerMem = Memory(
            id: "hp-mem-ai-partner",
            text: "The lighthouse blinked twice just as you pressed the shutter.",
            author: .partner,
            authorAccountID: "partner-synthetic",
            updatedBy: "partner-synthetic",
            mediaItem: aiCorrectionItem
        )
        context.insert(aiPartnerMem)

        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let noteService = PhotoNoteService()
        noteService.loadPlaceFixes(context: context)
        let selection = SelectionModel()
        let photoStacks = PhotoStackModel()
        let state = LibraryViewState()
        state.commentCounts = LibraryCommentCounts(comments: [
            ownComment, partnerCommentSolo, bothCommentPartner, bothCommentOwn
        ])
        let placeNotesByKey = LibraryKeyedRows<PlaceNote>.indexedByKey([placeNote])

        let cases: [(label: String, item: MediaItem, hasAIPlaceFix: Bool)] = [
            ("no-memory", noMemoryItem, false),
            ("bare-no-place-date", bareItem, false),
            ("own-memory-rev-replies", ownMemoryItem, false),
            ("partner-memory-only", partnerOnlyItem, false),
            ("partner-and-own-memories", bothMemoriesItem, false),
            ("manual-correction-badge", manualCorrectionItem, false),
            ("ai-correction-badge-and-partner", aiCorrectionItem, true)
        ]

        func measureHeight(item: MediaItem, width: CGFloat, isPinching: Bool, hasAIPlaceFix: Bool) -> CGFloat {
            let cell = LibraryPhotoCell(
                item: item,
                state: state,
                placeNotesByKey: placeNotesByKey,
                isCompact: false,
                thumbnailCompact: isPinching,
                isPinching: isPinching,
                hasAIPlaceFix: hasAIPlaceFix
            )
            .frame(width: width)
            .environment(selection)
            .environment(photoStacks)
            .environment(noteService)
            .environment(store)
            .modelContainer(container)

            let host = NSHostingView(rootView: cell)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 1200)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        XCTAssertEqual(manualCorrectionItem.placeOverrideName, "East Pier")
        XCTAssertNotNil(noteService.placeFix(for: aiCorrectionItem))

        let renderer = LibraryPinchTextRenderer()
        renderer.warmUp(scale: 2)
        let allItems = cases.map(\.item)
        let canvasSnapshot = LibraryPinchSnapshot(
            sections: [LibrarySection(id: "sec-hp", title: "Parity", itemIDs: allItems.map(\.id), startDate: baseDate, endDate: baseDate, videoCount: 0)],
            itemByID: Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) }),
            stackCounts: [:],
            sectionDayKeys: [:],
            sectionMemories: [:],
            showsPeopleStrip: false
        )
        let aiFixIDs = Set(cases.filter(\.hasAIPlaceFix).map(\.item.id))

        for width in [CGFloat(220), CGFloat(380)] {
            let canvasContext = LibraryPinchCanvasContext(
                snapshot: canvasSnapshot,
                placeNotesByKey: placeNotesByKey,
                commentCounts: state.commentCounts?.countsByMemoryID ?? [:],
                memoryDrafts: state.memoryDrafts,
                selectedIDs: [],
                aiPlaceFixIDs: aiFixIDs,
                floatingMemoryItemID: nil,
                floatingMemoryLayoutText: nil,
                peopleEntries: [],
                topContentHeight: 0,
                backingScale: 2,
                gridWidth: Double(width),
                renderer: renderer
            )
            let photoMatHeight = (width - 10) / 1.33 + 10
            var normalHeights: [String: CGFloat] = [:]
            for entry in cases {
                let normalHeight = measureHeight(
                    item: entry.item,
                    width: width,
                    isPinching: false,
                    hasAIPlaceFix: entry.hasAIPlaceFix
                )
                let pinchHeight = measureHeight(
                    item: entry.item,
                    width: width,
                    isPinching: true,
                    hasAIPlaceFix: entry.hasAIPlaceFix
                )
                normalHeights[entry.label] = normalHeight
                let diff = abs(pinchHeight - normalHeight)
                XCTAssertGreaterThan(normalHeight, 100, "Unexpected zero/collapsed card height for \(entry.label)")
                XCTAssertLessThanOrEqual(
                    diff,
                    0.5,
                    "Card height mismatch for \(entry.label) at width \(width): normal=\(normalHeight) pt, pinching=\(pinchHeight) pt (diff=\(diff) pt)"
                )
                let canvasFooter = renderer.measureFooterHeight(
                    item: entry.item,
                    width: Double(width),
                    context: canvasContext
                )
                let canvasCardHeight = Double(photoMatHeight) + 10 + canvasFooter
                XCTAssertLessThanOrEqual(
                    abs(canvasCardHeight - Double(normalHeight)),
                    6.0,
                    "CALayer canvas footer height drifted for \(entry.label) at width \(width): canvas=\(canvasCardHeight) pt, SwiftUI=\(normalHeight) pt"
                )
                XCTAssertNotNil(
                    renderer.renderFooter(item: entry.item, width: Double(width), height: canvasFooter, context: canvasContext),
                    "CALayer canvas failed to render footer bitmap for \(entry.label)"
                )
            }
            renderer.clearSessionCaches()
            // Confirm distinct footer variants genuinely change card height so the parity check cannot pass vacuously.
            XCTAssertGreaterThan(normalHeights["no-memory"]!, normalHeights["bare-no-place-date"]! + 10)
            XCTAssertGreaterThan(normalHeights["own-memory-rev-replies"]!, normalHeights["no-memory"]! + 10)
            XCTAssertGreaterThan(normalHeights["partner-memory-only"]!, normalHeights["no-memory"]! + 20)
            XCTAssertGreaterThan(normalHeights["partner-and-own-memories"]!, normalHeights["no-memory"]! + 30)
        }
    }

    /// Profiles the pure-CALayer pinch canvas and staged single-commit hydration
    /// on 2,100 synthetic photos headlessly, printing each phase's exact ms and
    /// asserting bounded tile count and footer height parity.
    func testPinchCanvasAndStagedHydrationProfileOn2100Photos() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let place = Place(id: "p-0", name: "Harbour Spot", kind: .spot, latitude: 0.01, longitude: 0.01)
        context.insert(place)
        for index in 0..<2_100 {
            let item = MediaItem(
                id: "large-photo-\(index)",
                captureDate: baseDate.addingTimeInterval(Double(index) * 7200),
                kind: .photo,
                width: 1200,
                height: 900,
                source: .demo,
                title: "Photo \(index)"
            )
            item.place = place
            context.insert(item)
            if index % 4 == 0 {
                let mem = Memory(
                    id: "large-mem-\(index)",
                    text: "Evening walk along the pier with warm lantern light \(index).",
                    author: .me,
                    authorAccountID: MomentsAccount.localID,
                    updatedBy: MomentsAccount.localID,
                    mediaItem: item
                )
                context.insert(mem)
            }
        }
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let state = LibraryViewState()
        state.windowWidth = 1440
        state.gridColumns = 4
        UserDefaults.standard.set(4, forKey: LibraryThumbnailSize.storageKey)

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
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            if state.pinchSnapshot != nil { break }
        }
        let snapshot = try XCTUnwrap(state.pinchSnapshot, "LibraryView did not publish pinchSnapshot")
        XCTAssertGreaterThanOrEqual(snapshot.itemByID.count, 2_100)

        // 1. Measure CALayer canvas build & crossfade timings across tiers.
        let canvas = LibraryPinchCanvasView(frame: NSRect(x: 0, y: 0, width: 1250, height: 900))
        canvas.renderer.warmUp(scale: 2)
        let gridWidth = Double(1250 - 2 * PaperMetrics.screenInset)
        let midSec = snapshot.sections.count / 2
        let midItem = snapshot.sections[midSec].itemIDs.count / 2
        let anchor = LibraryPinchAnchor(section: midSec, item: midItem, fraction: CGPoint(x: 0.5, y: 0.5))
        let pointer = CGPoint(x: 625, y: 450)

        let tCtx = CACurrentMediaTime()
        let ctx = LibraryPinchCanvasContext(
            snapshot: snapshot,
            placeNotesByKey: state.placeNotesByKey,
            commentCounts: state.commentCounts?.countsByMemoryID ?? [:],
            memoryDrafts: state.memoryDrafts,
            selectedIDs: selection.selectedItemIDs,
            aiPlaceFixIDs: [],
            floatingMemoryItemID: nil,
            floatingMemoryLayoutText: nil,
            peopleEntries: state.peopleEntries,
            topContentHeight: 0,
            backingScale: 2,
            gridWidth: gridWidth,
            renderer: canvas.renderer
        )
        let ctxMs = (CACurrentMediaTime() - tCtx) * 1000

        func buildLayout(_ cols: Int) -> LibraryPinchWindowLayout {
            let tileW = LibraryPinchZoom.photoWidth(columns: cols, gridWidth: gridWidth)
            return LibraryPinchWindowLayout.build(
                sections: ctx.sectionSpecs,
                anchor: anchor,
                columns: cols,
                gridWidth: gridWidth,
                maxUpDistance: 1125,
                maxDownDistance: 1125,
                maxTiles: 520,
                footerHeight: { sec, idx in
                    guard cols <= 5, let item = ctx.item(section: sec, index: idx) else { return 0 }
                    return canvas.renderer.measureFooterHeight(item: item, width: tileW, context: ctx)
                }
            )
        }

        let tBegin = CACurrentMediaTime()
        let layout4 = buildLayout(4)
        canvas.begin(layout: layout4, scale: 1.0, pointer: pointer, context: ctx)
        let begin4Ms = (CACurrentMediaTime() - tBegin) * 1000

        let tCross12 = CACurrentMediaTime()
        let layout12 = buildLayout(12)
        canvas.crossfade(to: layout12, activeScale: 1.05, outgoingScale: 0.35, pointer: pointer, context: ctx)
        let cross12Ms = (CACurrentMediaTime() - tCross12) * 1000

        let tCross5 = CACurrentMediaTime()
        let layout5 = buildLayout(5)
        canvas.crossfade(to: layout5, activeScale: 1.05, outgoingScale: 2.2, pointer: pointer, context: ctx)
        let cross5Ms = (CACurrentMediaTime() - tCross5) * 1000

        let tUpdate = CACurrentMediaTime()
        canvas.update(activeScale: 1.12, outgoingScale: 2.3, pointer: pointer, outgoingOpacity: 0.5, context: ctx)
        let updateMs = (CACurrentMediaTime() - tUpdate) * 1000

        print(String(format: "CANVAS-PROF ctx=%.2fms begin4=%.2fms(tiles=%d) cross12=%.2fms(tiles=%d) cross5=%.2fms(tiles=%d) update=%.3fms",
                     ctxMs, begin4Ms, layout4.tiles.count, cross12Ms, layout12.tiles.count, cross5Ms, layout5.tiles.count, updateMs))

        // Bounded tile count regardless of 2,100+ photos.
        XCTAssertLessThanOrEqual(layout12.tiles.count, 520)
        XCTAssertLessThanOrEqual(layout5.tiles.count, 520)
        canvas.end()
        XCTAssertEqual(canvas.activeTileCount, 0)
        XCTAssertEqual(canvas.outgoingTileCount, 0)

        // 2. Measure contiguous 2-cell 32-gate teardown -> empty recolumn -> hydration on 2,100 photos.
        let topAnchor = LibraryPinchAnchor(section: 0, item: 0, fraction: CGPoint(x: 0.5, y: 0.5))
        func buildTopLayout(_ cols: Int) -> LibraryPinchWindowLayout {
            let tileW = LibraryPinchZoom.photoWidth(columns: cols, gridWidth: gridWidth)
            return LibraryPinchWindowLayout.build(
                sections: ctx.sectionSpecs,
                anchor: topAnchor,
                columns: cols,
                gridWidth: gridWidth,
                maxUpDistance: 1125,
                maxDownDistance: 1125,
                maxTiles: 520,
                footerHeight: { sec, idx in
                    guard cols <= 5, let item = ctx.item(section: sec, index: idx) else { return 0 }
                    return canvas.renderer.measureFooterHeight(item: item, width: tileW, context: ctx)
                }
            )
        }
        let topLayout4 = buildTopLayout(4)
        let topLayout12 = buildTopLayout(12)

        func runGatedCommit(from oldLayout: LibraryPinchWindowLayout, to target: Int, targetLayout: LibraryPinchWindowLayout, label: String) {
            var oldHeights: [String: CGFloat] = [:]
            for tile in oldLayout.tiles {
                let id = snapshot.sections[tile.section].itemIDs[tile.item]
                oldHeights[id] = CGFloat(max(tile.rowHeight, oldLayout.thumbnailHeight))
            }
            let oldDefault = CGFloat(oldLayout.columns <= 5 ? oldLayout.thumbnailHeight + 56 : oldLayout.thumbnailHeight)
            state.setPinchPlaceholderHeights(oldHeights, defaultHeight: oldDefault)

            var heights: [String: CGFloat] = [:]
            for tile in targetLayout.tiles {
                let id = snapshot.sections[tile.section].itemIDs[tile.item]
                heights[id] = CGFloat(max(tile.rowHeight, targetLayout.thumbnailHeight))
            }

            var maxDehydrateMs: Double = 0
            var worstDehydrateGate = -1
            var dehydrateTicks = 0
            while true {
                let t = CACurrentMediaTime()
                let flipped = state.dehydrateNextMountedCells(maxCells: 1)
                guard flipped > 0 else { break }
                dehydrateTicks += 1
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
                host.layoutSubtreeIfNeeded()
                let ms = (CACurrentMediaTime() - t) * 1000
                if ms > maxDehydrateMs {
                    maxDehydrateMs = ms
                    worstDehydrateGate = dehydrateTicks - 1
                }
            }
            state.setAllPinchGates(hydrated: false)
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()

            let tNoop = CACurrentMediaTime()
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            let noopMs = (CACurrentMediaTime() - tNoop) * 1000

            let tRecolumn = CACurrentMediaTime()
            state.setPinchPlaceholderHeights(
                heights,
                defaultHeight: CGFloat(target <= 5 ? targetLayout.thumbnailHeight + 56 : targetLayout.thumbnailHeight)
            )
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                state.gridColumns = target
            }
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            let tRecolumnL1 = (CACurrentMediaTime() - tRecolumn) * 1000
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            host.layoutSubtreeIfNeeded()
            let recolumnMs = (CACurrentMediaTime() - tRecolumn) * 1000

            let tPersist = CACurrentMediaTime()
            state.chosenGridColumns = target
            CFPreferencesSetAppValue(
                LibraryThumbnailSize.storageKey as CFString,
                target as CFNumber,
                kCFPreferencesCurrentApplication
            )
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            host.layoutSubtreeIfNeeded()
            let persistMs = (CACurrentMediaTime() - tPersist) * 1000

            let targetPriorityIDs = targetLayout.tiles.map { tile in
                snapshot.sections[tile.section].itemIDs[tile.item]
            }

            var maxHydrateMs: Double = 0
            var worstHydrateGate = -1
            var hydrateTicks = 0
            while true {
                let t = CACurrentMediaTime()
                let flipped = state.hydrateNextMountedPlaceholders(maxCells: 1, priorityOrder: targetPriorityIDs)
                guard flipped > 0 else { break }
                hydrateTicks += 1
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
                host.layoutSubtreeIfNeeded()
                let ms = (CACurrentMediaTime() - t) * 1000
                if ms > maxHydrateMs {
                    maxHydrateMs = ms
                    worstHydrateGate = hydrateTicks - 1
                }
            }
            let tRest = CACurrentMediaTime()
            state.setAllPinchGates(hydrated: true)
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            let restMs = (CACurrentMediaTime() - tRest) * 1000
            if restMs > maxHydrateMs { maxHydrateMs = restMs }

            state.clearPinchPlaceholderHeights()
            XCTAssertFalse(state.hasDehydratedPinchGates)
            print(String(format: "GATED-PROF [%@] noop=%.2fms dehydrate=%.1fms(%d ticks,g%d) recolumn=%.1fms(l1=%.1f) persist=%.1fms hydrate=%.1fms(%d ticks,g%d)",
                         label, noopMs, maxDehydrateMs, dehydrateTicks, worstDehydrateGate, recolumnMs, tRecolumnL1, persistMs, maxHydrateMs, hydrateTicks, worstHydrateGate))
        }

        runGatedCommit(from: topLayout4, to: 12, targetLayout: topLayout12, label: "4->12")
        runGatedCommit(from: topLayout12, to: 4, targetLayout: topLayout4, label: "12->4")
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
