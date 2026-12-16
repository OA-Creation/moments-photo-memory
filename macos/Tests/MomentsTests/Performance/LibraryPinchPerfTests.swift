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

        // Pass 3 (zoom out to 15 and back to 3): confirm steady subview counts.
        for cols in [4, 5, 6, 8, 10, 12, 15] {
            _ = step(to: cols, label: "out2")
        }
        for cols in zoomIn {
            _ = step(to: cols, label: "zoom-in-3")
        }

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

    func testPinchPrintCardHeightMatchesNormalCardAcrossAllFooterVariants() async throws {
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

        // 8. 12-character CJK memory that wraps to 2 lines on narrow 5-col cards (148 pt).
        let cjk12Item = MediaItem(
            id: "hp-cjk12",
            captureDate: baseDate.addingTimeInterval(700),
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "CJK12"
        )
        cjk12Item.place = normalPlace
        context.insert(cjk12Item)
        let cjk12Mem = Memory(
            id: "mem-cjk12",
            text: "今天下午去河边看日落真美",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: cjk12Item
        )
        context.insert(cjk12Mem)

        // 9. Own memory with an active AINotOrganizedLine reminder.
        let aiReminderItem = MediaItem(
            id: "hp-ai-reminder",
            captureDate: baseDate.addingTimeInterval(800),
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "AIReminder"
        )
        aiReminderItem.place = normalPlace
        context.insert(aiReminderItem)
        let aiReminderMem = Memory(
            id: "mem-ai-reminder",
            text: "Caught the last train home.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: aiReminderItem
        )
        context.insert(aiReminderMem)

        let reminderFailure = AIFailure.http(status: 401)
        struct TestFailingOrganizer: NoteOrganizing {
            let label = "test-failing"
            let staysOnDevice = true
            let failure: AIFailure
            func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
                throw failure
            }
        }
        let reminderDefaults = UserDefaults(suiteName: "LibraryPinchPerfTests.ai.\(UUID().uuidString)")!
        let savedAIEnabled = AISettings.store.object(forKey: AISettings.enabledKey)
        AISettings.store.set(true, forKey: AISettings.enabledKey)
        defer {
            if let savedAIEnabled {
                AISettings.store.set(savedAIEnabled, forKey: AISettings.enabledKey)
            } else {
                AISettings.store.removeObject(forKey: AISettings.enabledKey)
            }
        }
        let reminderNoteService = PhotoNoteService(
            makeOrganizers: { [TestFailingOrganizer(failure: reminderFailure)] },
            defaults: reminderDefaults
        )
        try context.save()
        reminderNoteService.loadPlaceFixes(context: context)
        let failedNote = try XCTUnwrap(reminderNoteService.organize("Caught the last train home.", for: aiReminderItem, context: context))
        for _ in 0..<80 where reminderNoteService.isRunning(failedNote) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(reminderNoteService.reminder(for: aiReminderItem))

        let cases: [(label: String, item: MediaItem, hasAIPlaceFix: Bool, hasReminder: Bool)] = [
            ("no-memory", noMemoryItem, false, false),
            ("bare-no-place-date", bareItem, false, false),
            ("own-memory-rev-replies", ownMemoryItem, false, false),
            ("partner-memory-only", partnerOnlyItem, false, false),
            ("partner-and-own-memories", bothMemoriesItem, false, false),
            ("manual-correction-badge", manualCorrectionItem, false, false),
            ("ai-correction-badge-and-partner", aiCorrectionItem, true, false),
            ("cjk-12-narrow", cjk12Item, false, false),
            ("ai-not-organized-reminder", aiReminderItem, false, true)
        ]

        func measureHeight(item: MediaItem, width: CGFloat, hasAIPlaceFix: Bool, hasReminder: Bool) -> CGFloat {
            let cell = LibraryPhotoCell(
                item: item,
                state: state,
                placeNotesByKey: placeNotesByKey,
                isCompact: false,
                hasNotOrganizedReminder: hasReminder,
                hasAIPlaceFix: hasAIPlaceFix
            )
            .frame(width: width)
            .environment(selection)
            .environment(photoStacks)
            .environment(reminderNoteService)
            .environment(store)
            .modelContainer(container)

            let host = NSHostingView(rootView: cell)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 1200)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        XCTAssertEqual(manualCorrectionItem.placeOverrideName, "East Pier")
        XCTAssertNotNil(reminderNoteService.placeFix(for: aiCorrectionItem))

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
        let reminders: [String: LibraryPinchAIReminder] = [
            aiReminderItem.id: LibraryPinchAIReminder(
                fixesItself: reminderFailure.fixesItself,
                shortReason: reminderFailure.shortReason
            )
        ]

        for width in [CGFloat(148), CGFloat(220), CGFloat(380)] {
            let canvasContext = LibraryPinchCanvasContext(
                snapshot: canvasSnapshot,
                placeNotesByKey: placeNotesByKey,
                commentCounts: state.commentCounts?.countsByMemoryID ?? [:],
                memoryDrafts: state.memoryDrafts,
                selectedIDs: [],
                aiPlaceFixIDs: aiFixIDs,
                notOrganizedReminders: reminders,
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
                    hasAIPlaceFix: entry.hasAIPlaceFix,
                    hasReminder: entry.hasReminder
                )
                normalHeights[entry.label] = normalHeight
                XCTAssertGreaterThan(normalHeight, 100, "Unexpected zero/collapsed card height for \(entry.label)")
                let canvasFooter = renderer.measureFooterHeight(
                    item: entry.item,
                    width: Double(width),
                    context: canvasContext
                )
                let canvasCardHeight = Double(photoMatHeight) + 10 + canvasFooter
                let delta = abs(canvasCardHeight - Double(normalHeight))
                print(String(format: "PARITY w=%3.0f %-32s swiftUI=%.2f canvas=%.2f delta=%.2f",
                             width, (entry.label as NSString).utf8String!, normalHeight, canvasCardHeight, delta))
                XCTAssertLessThanOrEqual(
                    delta,
                    1.5,
                    "CALayer canvas footer height drifted for \(entry.label) at width \(width): canvas=\(canvasCardHeight) pt, SwiftUI=\(normalHeight) pt (delta=\(delta) pt)"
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
            XCTAssertGreaterThan(normalHeights["ai-not-organized-reminder"]!, normalHeights["no-memory"]! + 10)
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
        XCTAssertEqual(canvas.pooledTileCount, 0, "end() must release idle pooled CALayer tiles")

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
            UserDefaults.standard.set(target, forKey: LibraryThumbnailSize.storageKey)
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

    /// Verifies M1: only `LibraryPinchCanvasView`'s backing root layer flips
    /// geometry, so print footers sit strictly BELOW photos and compact grids
    /// sit at the TOP of the viewport — AND verifies that print shadows cast
    /// downward below the white mat in macOS Core Animation.
    func testCanvasCoordinateOrientationAndShadowDirection() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let place = Place(id: "orient-p", name: "Harbour", kind: .spot, latitude: 0.01, longitude: 0.01)
        context.insert(place)
        let item = MediaItem(
            id: "orient-item-0",
            captureDate: baseDate,
            kind: .photo,
            width: 1200,
            height: 900,
            source: .demo,
            title: "Orient"
        )
        item.place = place
        context.insert(item)
        let mem = Memory(
            id: "orient-mem",
            text: "First line and second line wrapped cleanly underneath the white print mat.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: item
        )
        context.insert(mem)
        try context.save()

        let canvas = LibraryPinchCanvasView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        canvas.renderer.warmUp(scale: 2)
        let gridWidth = Double(900 - 2 * PaperMetrics.screenInset)
        let snapshot = LibraryPinchSnapshot(
            sections: [LibrarySection(id: "sec-0", title: "Trip", itemIDs: [item.id], startDate: baseDate, endDate: baseDate, videoCount: 0)],
            itemByID: [item.id: item],
            stackCounts: [:],
            sectionDayKeys: [:],
            sectionMemories: [:],
            showsPeopleStrip: false
        )
        let ctx = LibraryPinchCanvasContext(
            snapshot: snapshot,
            placeNotesByKey: [:],
            commentCounts: [:],
            memoryDrafts: [:],
            selectedIDs: [],
            aiPlaceFixIDs: [],
            floatingMemoryItemID: nil,
            floatingMemoryLayoutText: nil,
            peopleEntries: [],
            topContentHeight: 0,
            backingScale: 2,
            gridWidth: gridWidth,
            renderer: canvas.renderer
        )
        let tileW = LibraryPinchZoom.photoWidth(columns: 4, gridWidth: gridWidth)
        let anchor = LibraryPinchAnchor(section: 0, item: 0, fraction: CGPoint(x: 0.5, y: 0.5))
        let layout4 = LibraryPinchWindowLayout.build(
            sections: ctx.sectionSpecs,
            anchor: anchor,
            columns: 4,
            gridWidth: gridWidth,
            maxUpDistance: 600,
            maxDownDistance: 600,
            headerHeight: { ctx.headerHeight(for: $0, renderer: canvas.renderer) },
            footerHeight: { _, _ in canvas.renderer.measureFooterHeight(item: item, width: tileW, context: ctx) }
        )
        let pointer = CGPoint(x: 130, y: 150)
        canvas.layoutSubtreeIfNeeded()
        canvas.begin(layout: layout4, scale: 1.0, pointer: pointer, context: ctx)
        canvas.layoutSubtreeIfNeeded()
        let root = try XCTUnwrap(canvas.layer)
        root.frame = canvas.bounds
        XCTAssertTrue(root.isGeometryFlipped, "Root backing layer must flip once to top-down view space")

        // Recursively verify NO descendant layer toggles `isGeometryFlipped = true` again.
        func assertNoFlippedDescendants(_ layer: CALayer, depth: Int) {
            for sub in layer.sublayers ?? [] {
                XCTAssertFalse(sub.isGeometryFlipped, "Descendant layer at depth \(depth) must not double-flip geometry")
                assertNoFlippedDescendants(sub, depth: depth + 1)
            }
        }
        assertNoFlippedDescendants(root, depth: 1)

        // Render `root` into a CGContext flipped to top-down view coordinates
        // so pixel row `y` corresponds directly to top-down view point `y`.
        let w = 900
        let h = 600
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let cgCtx = try XCTUnwrap(CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        cgCtx.translateBy(x: 0, y: CGFloat(h))
        cgCtx.scaleBy(x: 1, y: -1)
        root.render(in: cgCtx)
        let img = try XCTUnwrap(cgCtx.makeImage())
        let data = try XCTUnwrap(img.dataProvider?.data)
        let ptr = CFDataGetBytePtr(data)!
        let bpr = img.bytesPerRow

        let origin = layout4.layerOrigin(scale: 1.0, pointer: pointer, viewportWidth: 900)
        let tile = try XCTUnwrap(layout4.tiles.first)
        let matTopY = Int((origin.y + tile.thumbnailFrame.minY).rounded())
        let matBottomY = Int((origin.y + tile.thumbnailFrame.maxY).rounded())
        let footerTopY = Int((origin.y + tile.footerFrame.minY).rounded())
        let footerBottomY = Int((origin.y + tile.footerFrame.maxY).rounded())
        let sampleX = Int((origin.x + tile.thumbnailFrame.midX).rounded())
        func luma(x: Int, y: Int) -> Double {
            let cy = min(max(y, 0), h - 1)
            let cx = min(max(x, 0), w - 1)
            let off = cy * bpr + cx * 4
            return 0.299 * Double(ptr[off]) + 0.587 * Double(ptr[off + 1]) + 0.114 * Double(ptr[off + 2])
        }
        let canvasBgLuma = luma(x: 850, y: 550)
        let matCenterLuma = luma(x: sampleX, y: (matTopY + matBottomY) / 2)
        let matBorderLuma = luma(x: Int((origin.x + tile.thumbnailFrame.minX + 2).rounded()), y: matTopY + 2)
        // Live macOS WindowServer GPU compositing respects `root.isGeometryFlipped = true`,
        // casting positive `shadowOffset.height` (+1 pt crisp, +5 pt ambient) downward to
        // match SwiftUI's `Paper.printShadow` (CPU `CALayer.render(in:)` into a -1-scaled
        // CGContext does not flip shadow offsets, so verify the live layer shadow metrics).
        var positiveShadowOffsets: [CGFloat] = []
        func collectShadowOffsets(_ layer: CALayer) {
            if !layer.isHidden && layer.shadowOpacity > 0 {
                positiveShadowOffsets.append(layer.shadowOffset.height)
            }
            for sub in layer.sublayers ?? [] { collectShadowOffsets(sub) }
        }
        collectShadowOffsets(root)
        XCTAssertTrue(positiveShadowOffsets.contains(where: { abs($0 - 1.0) < 0.01 }),
                      "Expected crisp downward print shadowOffset.height == 1, got \(positiveShadowOffsets)")
        XCTAssertTrue(positiveShadowOffsets.contains(where: { abs($0 - 5.0) < 0.01 }),
                      "Expected ambient downward print shadowOffset.height == 5, got \(positiveShadowOffsets)")
        var darkPixelsInFooter = 0
        for y in footerTopY..<min(600, footerBottomY) {
            for x in Int(origin.x + tile.thumbnailFrame.minX)..<Int(origin.x + tile.thumbnailFrame.maxX) {
                if luma(x: x, y: y) < canvasBgLuma - 25 { darkPixelsInFooter += 1 }
            }
        }
        print(String(format: "ORIENT-CHECK matY=%d..%d footerY=%d..%d bg=%.1f matBorder=%.1f matMid=%.1f darkFooter=%d",
                     matTopY, matBottomY, footerTopY, footerBottomY, canvasBgLuma, matBorderLuma, matCenterLuma, darkPixelsInFooter))
        XCTAssertGreaterThan(matBorderLuma, canvasBgLuma + 5, "White print mat must appear at top-down matTopY")
        XCTAssertGreaterThan(darkPixelsInFooter, 20, "Footer text must render below the print mat")

        // Verify compact (6-col) tiles also anchor near the top of the viewport,
        // never flipped down to the bottom of the window.
        let layout6 = LibraryPinchWindowLayout.build(
            sections: ctx.sectionSpecs,
            anchor: anchor,
            columns: 6,
            gridWidth: gridWidth,
            maxUpDistance: 600,
            maxDownDistance: 600,
            headerHeight: { ctx.headerHeight(for: $0, renderer: canvas.renderer) }
        )
        let compactPointer = CGPoint(x: 100, y: 120)
        canvas.begin(layout: layout6, scale: 1.0, pointer: compactPointer, context: ctx)
        let compactOrigin = layout6.layerOrigin(scale: 1.0, pointer: compactPointer, viewportWidth: 900)
        let compactTile = try XCTUnwrap(layout6.tiles.first)
        let compactCenterY = Int((compactOrigin.y + compactTile.thumbnailFrame.midY).rounded())
        let compactCenterX = Int((compactOrigin.x + compactTile.thumbnailFrame.midX).rounded())
        cgCtx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        root.render(in: cgCtx)
        let img6 = try XCTUnwrap(cgCtx.makeImage())
        let data6 = try XCTUnwrap(img6.dataProvider?.data)
        let ptr6 = CFDataGetBytePtr(data6)!
        let bpr6 = img6.bytesPerRow
        func luma6(x: Int, y: Int) -> Double {
            let cy = min(max(y, 0), h - 1)
            let cx = min(max(x, 0), w - 1)
            let off = cy * bpr6 + cx * 4
            return 0.299 * Double(ptr6[off]) + 0.587 * Double(ptr6[off + 1]) + 0.114 * Double(ptr6[off + 2])
        }
        let topTileLuma = luma6(x: compactCenterX, y: compactCenterY)
        let bottomEmptyLuma = luma6(x: compactCenterX, y: 550)
        XCTAssertLessThan(topTileLuma, bottomEmptyLuma - 3.0, "6-col compact tile must render near the top, not flipped to bottom")

        canvas.end()
        XCTAssertEqual(canvas.pooledTileCount, 0)
    }

    /// Verifies M7 & R2-M1: per-item pinch gates are keyed strictly by `itemID`
    /// with 0% cross-item collisions, never shift when sync inserts or removes
    /// items ahead of them, and lazily apply `setAllPinchGates(hydrated:)` to
    /// newly mounted items.
    func testPinchGateIndexStableAcrossSyncInsertions() {
        let state = LibraryViewState()
        let existing = (0..<120).map { "existing-\($0)" }
        state.gridSections = [existing]
        let before = Dictionary(uniqueKeysWithValues: existing.map { ($0, ObjectIdentifier(state.pinchGate(for: $0))) })

        // Simulate CloudKit inserting 7 new photos at the very front of section 0
        // and splitting into a second section mid-settle.
        let inserted = (0..<7).map { "synced-new-\($0)" }
        state.gridSections = [inserted + Array(existing.prefix(40)), Array(existing.dropFirst(40))]

        var shifted = 0
        for id in existing where ObjectIdentifier(state.pinchGate(for: id)) != before[id] {
            shifted += 1
        }
        XCTAssertEqual(shifted, 0, "Mid-settle sync insertions must not shift any existing item's pinch gate")

        // Verify 0% cross-item collisions across a 200-cell viewport + prefetch window.
        let uniqueGates = Set((0..<200).map { ObjectIdentifier(state.pinchGate(for: "photo-\($0)")) })
        XCTAssertEqual(uniqueGates.count, 200, "Per-item pinch gates must have 0% collisions across mounted cells")

        // Verify `setAllPinchGates(hydrated: false)` applies lazily to unseen items too.
        state.setAllPinchGates(hydrated: false)
        XCTAssertFalse(state.pinchGate(for: "never-seen-before-item").isHydrated)
        XCTAssertTrue(state.hasDehydratedPinchGates)
        state.setAllPinchGates(hydrated: true)
        XCTAssertTrue(state.pinchGate(for: "never-seen-before-item").isHydrated)
        XCTAssertFalse(state.hasDehydratedPinchGates)
    }

    /// Verifies M9: writing `LibraryThumbnailSize.storageKey` through standard
    /// `UserDefaults` immediately updates an external `@AppStorage` observer
    /// while leaving `LibraryView`'s isolated `LibraryFilterState` untouched.
    func testUserDefaultsColumnWriteUpdatesExternalAppStorage() {
        UserDefaults.standard.set(6, forKey: LibraryThumbnailSize.storageKey)
        final class Box { var observed = 0 }
        let box = Box()
        struct ExternalObserver: View {
            @AppStorage(LibraryThumbnailSize.storageKey) var cols = LibraryThumbnailSize.defaultColumns
            let box: Box
            var body: some View {
                let _ = { box.observed = cols }()
                Color.clear
            }
        }
        let host = NSHostingView(rootView: ExternalObserver(box: box))
        host.frame = NSRect(x: 0, y: 0, width: 10, height: 10)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(box.observed, 6)

        UserDefaults.standard.set(4, forKey: LibraryThumbnailSize.storageKey)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(box.observed, 4, "External @AppStorage observer must receive column changes immediately")
    }

    /// Verifies that writing `LibraryThumbnailSize.storageKey` into
    /// `UserDefaults.standard` does NOT invalidate `LibraryLaunchDefaultsState`
    /// (used by `ContentView`/`LibraryView`) or `LibraryFilterState` (used by
    /// `LibraryFilterBar`/`LibraryView`), while writing their own keys stays
    /// bi-directionally synchronized.
    func testUnrelatedUserDefaultsWriteDoesNotInvalidateLaunchOrFilterState() {
        let suiteName = "moments.test.defaults-isolation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let launch = LibraryLaunchDefaultsState(defaults: defaults)
        let filters = LibraryFilterState(defaults: defaults)

        final class Counter { var launchBuilds = 0; var filterBuilds = 0 }
        let counter = Counter()

        struct LaunchObserverView: View {
            let launch: LibraryLaunchDefaultsState
            let counter: Counter
            var body: some View {
                let _ = launch.firstLaunchCompleted
                let _ = { counter.launchBuilds += 1 }()
                Color.clear
            }
        }
        struct FilterObserverView: View {
            let filters: LibraryFilterState
            let counter: Counter
            var body: some View {
                let _ = filters.typeRaw
                let _ = filters.query
                let _ = filters.placeFilterID
                let _ = { counter.filterBuilds += 1 }()
                Color.clear
            }
        }

        let launchHost = NSHostingView(rootView: LaunchObserverView(launch: launch, counter: counter))
        launchHost.frame = NSRect(x: 0, y: 0, width: 10, height: 10)
        launchHost.layoutSubtreeIfNeeded()
        let filterHost = NSHostingView(rootView: FilterObserverView(filters: filters, counter: counter))
        filterHost.frame = NSRect(x: 0, y: 0, width: 10, height: 10)
        filterHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let launchBefore = counter.launchBuilds
        let filterBefore = counter.filterBuilds

        // Writing grid column count must cause ZERO rebuilds of launch or filter observers.
        defaults.set(8, forKey: LibraryThumbnailSize.storageKey)
        defaults.set(3, forKey: LibraryThumbnailSize.storageKey)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        launchHost.layoutSubtreeIfNeeded()
        filterHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(counter.launchBuilds, launchBefore, "Unrelated UserDefaults write must not re-evaluate launch observer")
        XCTAssertEqual(counter.filterBuilds, filterBefore, "Unrelated UserDefaults write must not re-evaluate filter observer")

        // Writing their own keys directly into UserDefaults updates them immediately.
        defaults.set(true, forKey: LibraryLaunchState.appStorageKey)
        defaults.set("Kyoto", forKey: LibraryFilterKeys.query)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        launchHost.layoutSubtreeIfNeeded()
        filterHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(launch.firstLaunchCompleted)
        XCTAssertEqual(filters.query, "Kyoto")
        XCTAssertGreaterThan(counter.launchBuilds, launchBefore)
        XCTAssertGreaterThan(counter.filterBuilds, filterBefore)

        // Mutating the observable mirror persists back to UserDefaults.
        filters.typeRaw = LibraryFilterKeys.encodeType(mediaType: .video, favoritesOnly: true)
        XCTAssertEqual(defaults.string(forKey: LibraryFilterKeys.type), filters.typeRaw)
    }

    /// Verifies M8: `ThumbnailView` keeps showing its last bitmap via the
    /// non-observed fallback box when the RAM cache evicts that photo and its
    /// edition bumps (rotation/edit), preventing a blank grey flash.
    func testThumbnailViewRetainsFallbackAfterCacheEvictionAndEditionBump() throws {
        let cache = ThumbnailCache.shared
        let id = "m8-fallback-\(UUID().uuidString)"
        let size = NSSize(width: 40, height: 40)
        let img = NSImage(size: size)
        img.lockFocus()
        NSColor.systemRed.setFill()
        NSRect(origin: .zero, size: size).fill()
        img.unlockFocus()

        cache.registerHotTexture(id: id, image: img, pixelWidth: 280, pixelHeight: 280)
        defer { cache.editions.bump([id]) }

        let view = ThumbnailView(
            source: ThumbnailSource(id: id),
            width: 280,
            height: 280
        )
        .frame(width: 80, height: 80)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 80, height: 80)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()

        // Bump edition (simulating photo rotation/edit), which misses the old RAM key.
        cache.editions.bump([id])
        XCTAssertNil(cache.cachedImage(for: id, width: 280, height: 280))
        XCTAssertNil(cache.bestCachedImage(for: id))
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()

        // Render the NSHostingView and verify the center pixel is still red
        // (our fallback stand-in), NOT the grey placeholder tint.
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let centerColor = try XCTUnwrap(rep.colorAt(x: 40, y: 40)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(centerColor.redComponent, 0.7, "ThumbnailView flashed blank instead of keeping fallback stand-in: \(centerColor)")
        XCTAssertLessThan(centerColor.greenComponent, 0.35, "Expected red fallback pixel, got \(centerColor)")
    }

    /// Verifies M5: section header faces + CollectionMemoryLines + People strip
    /// (with relation filter pills, `?` unnamed label, `person.fill` fallback,
    /// and photo count) render cleanly into Retina bitmaps.
    func testSectionHeaderFacesAndPeopleStripRendering() throws {
        let renderer = LibraryPinchTextRenderer()
        renderer.warmUp(scale: 2)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let alice = PeopleStripEntry(id: "p-alice", personID: "alice", clusterID: nil, name: "Alice", cover: nil, mediaIDs: ["item-1"], relation: .kind(.mother))
        let unnamed = PeopleStripEntry(id: "c-unnamed", personID: nil, clusterID: "c1", name: nil, cover: nil, mediaIDs: ["item-2"], relation: nil)

        let stripImg = renderer.renderPeopleStrip(
            entries: [alice, unnamed],
            showsRelationFilter: true,
            selectedRelationFilter: .family,
            width: 800,
            height: 140,
            scale: 2
        )
        XCTAssertNotNil(stripImg)

        let section = LibrarySection(id: "trip:t1", title: "Kyoto", itemIDs: ["item-1", "item-2"], startDate: baseDate, endDate: baseDate, videoCount: 0)
        let mem = CollectionMemory(
            id: "cm-1",
            scope: .trip,
            scopeKey: "t1",
            text: "Walked through Fushimi Inari before sunrise.",
            authorAccountID: MomentsAccount.localID,
            sourceNoteID: "note-ai-1"
        )
        let snapshot = LibraryPinchSnapshot(
            sections: [section],
            itemByID: [:],
            stackCounts: [:],
            sectionDayKeys: [:],
            sectionMemories: [section.id: [mem]],
            showsPeopleStrip: true,
            visiblePeopleEntries: [alice, unnamed],
            showsPeopleRelationFilter: true,
            peopleRelationFilter: .family
        )
        let ctx = LibraryPinchCanvasContext(
            snapshot: snapshot,
            placeNotesByKey: [:],
            commentCounts: [:],
            memoryDrafts: [:],
            selectedIDs: [],
            aiPlaceFixIDs: [],
            floatingMemoryItemID: nil,
            floatingMemoryLayoutText: nil,
            peopleEntries: [alice, unnamed],
            topContentHeight: 140,
            backingScale: 2,
            gridWidth: 800,
            renderer: renderer
        )
        XCTAssertEqual(ctx.sectionFaces(for: section).map { $0.id }, ["p-alice"])
        let headerH = ctx.headerHeight(for: 0, renderer: renderer)
        XCTAssertGreaterThan(headerH, 50)
        let headerImg = renderer.renderSectionHeader(section: section, width: 800, height: headerH, context: ctx)
        XCTAssertNotNil(headerImg)
    }

    /// Verifies R2-M3: settle `.scrollWheel` filtering ignores trackpad
    /// `.mayBegin`, `.cancelled`, `.ended` (without momentum), and zero-delta
    /// resting events, while interrupting on real trackpad/mouse wheel motion.
    func testScrollWheelFilterIgnoresMayBeginCancelledEndedAndZeroDelta() {
        XCTAssertFalse(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .mayBegin, momentumPhase: [], deltaX: 0, deltaY: 0))
        XCTAssertFalse(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .mayBegin, momentumPhase: [], deltaX: 0, deltaY: 5))
        XCTAssertFalse(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .cancelled, momentumPhase: [], deltaX: 0, deltaY: 3))
        XCTAssertFalse(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .ended, momentumPhase: [], deltaX: 0, deltaY: 4))
        XCTAssertFalse(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .ended, momentumPhase: .ended, deltaX: 0, deltaY: 4))
        XCTAssertFalse(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .began, momentumPhase: [], deltaX: 0.2, deltaY: -0.4))
        XCTAssertFalse(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .changed, momentumPhase: [], deltaX: 0, deltaY: 0))

        // Active trackpad scroll, active momentum, and discrete mouse wheel interrupt settle.
        XCTAssertTrue(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .began, momentumPhase: [], deltaX: 0, deltaY: -4))
        XCTAssertTrue(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .changed, momentumPhase: [], deltaX: 3, deltaY: 0))
        XCTAssertTrue(LibraryPinchScrollFilter.shouldInterruptSettle(phase: .ended, momentumPhase: .changed, deltaX: 0, deltaY: -6))
        XCTAssertTrue(LibraryPinchScrollFilter.shouldInterruptSettle(phase: [], momentumPhase: [], deltaX: 0, deltaY: -12))
    }

    /// Verifies R2-S3: selecting a relation filter with zero matching people
    /// keeps `visiblePeopleEntries` empty rather than falling back to all people.
    func testPeopleStripRespectsEmptyRelationFilterMatch() {
        let renderer = LibraryPinchTextRenderer()
        let alice = PeopleStripEntry(id: "p-alice", personID: "alice", clusterID: nil, name: "Alice", cover: nil, mediaIDs: ["item-1"], relation: .kind(.friend))

        let emptyFilteredSnapshot = LibraryPinchSnapshot(
            sections: [],
            itemByID: [:],
            stackCounts: [:],
            sectionDayKeys: [:],
            sectionMemories: [:],
            showsPeopleStrip: true,
            visiblePeopleEntries: [],
            showsPeopleRelationFilter: true,
            peopleRelationFilter: .family
        )
        let filteredCtx = LibraryPinchCanvasContext(
            snapshot: emptyFilteredSnapshot,
            placeNotesByKey: [:],
            commentCounts: [:],
            memoryDrafts: [:],
            selectedIDs: [],
            aiPlaceFixIDs: [],
            floatingMemoryItemID: nil,
            floatingMemoryLayoutText: nil,
            peopleEntries: [alice],
            topContentHeight: 140,
            backingScale: 2,
            gridWidth: 800,
            renderer: renderer
        )
        XCTAssertTrue(filteredCtx.visiblePeopleEntries.isEmpty, "Zero-match relation filter must not fall back to all peopleEntries")

        let unfilteredSnapshot = LibraryPinchSnapshot(
            sections: [],
            itemByID: [:],
            stackCounts: [:],
            sectionDayKeys: [:],
            sectionMemories: [:],
            showsPeopleStrip: true,
            visiblePeopleEntries: [],
            showsPeopleRelationFilter: true,
            peopleRelationFilter: .all
        )
        let unfilteredCtx = LibraryPinchCanvasContext(
            snapshot: unfilteredSnapshot,
            placeNotesByKey: [:],
            commentCounts: [:],
            memoryDrafts: [:],
            selectedIDs: [],
            aiPlaceFixIDs: [],
            floatingMemoryItemID: nil,
            floatingMemoryLayoutText: nil,
            peopleEntries: [alice],
            topContentHeight: 140,
            backingScale: 2,
            gridWidth: 800,
            renderer: renderer
        )
        XCTAssertEqual(unfilteredCtx.visiblePeopleEntries.map(\.id), ["p-alice"])
    }

    /// Verifies P1-4 policy: under Reduce Motion, small pinches stay on the
    /// current step without flipping, crossing the geometric midpoint plus
    /// hysteresis switches directly to the target step symmetrically, and
    /// extremes clamp cleanly.
    func testReduceMotionPolicyStepsWithoutContinuousScaling() {
        let steps = [3, 4, 5, 6, 8, 10, 12]
        let gridWidth = 1000.0
        let w4 = LibraryPinchZoom.photoWidth(columns: 4, gridWidth: gridWidth)
        let w3 = LibraryPinchZoom.photoWidth(columns: 3, gridWidth: gridWidth)
        let w5 = LibraryPinchZoom.photoWidth(columns: 5, gridWidth: gridWidth)
        let mid43 = sqrt(w4 * w3)
        let mid45 = sqrt(w4 * w5)

        // Small inward/outward pinches stay on 4 cols (unlike normal motion's 3% denser flip).
        XCTAssertEqual(LibraryPinchReduceMotionPolicy.stepDuringGesture(fingerWidth: w4 * 0.95, current: 4, steps: steps, gridWidth: gridWidth), 4)
        XCTAssertEqual(LibraryPinchReduceMotionPolicy.stepDuringGesture(fingerWidth: w4 * 1.10, current: 4, steps: steps, gridWidth: gridWidth), 4)
        // Inside the ±2% hysteresis band around midpoint stays on current step.
        XCTAssertEqual(LibraryPinchReduceMotionPolicy.stepDuringGesture(fingerWidth: mid43 * 1.01, current: 4, steps: steps, gridWidth: gridWidth), 4)
        XCTAssertEqual(LibraryPinchReduceMotionPolicy.stepDuringGesture(fingerWidth: mid45 / 1.01, current: 4, steps: steps, gridWidth: gridWidth), 4)
        // Past midpoint + hysteresis switches cleanly in both directions.
        XCTAssertEqual(LibraryPinchReduceMotionPolicy.stepDuringGesture(fingerWidth: mid43 * 1.03, current: 4, steps: steps, gridWidth: gridWidth), 3)
        XCTAssertEqual(LibraryPinchReduceMotionPolicy.stepDuringGesture(fingerWidth: mid45 / 1.03, current: 4, steps: steps, gridWidth: gridWidth), 5)
        // Multi-step fast pinch jumps directly to nearest step.
        let w8 = LibraryPinchZoom.photoWidth(columns: 8, gridWidth: gridWidth)
        XCTAssertEqual(LibraryPinchReduceMotionPolicy.stepDuringGesture(fingerWidth: w8, current: 4, steps: steps, gridWidth: gridWidth), 8)
    }

    /// Verifies P1-4 & P3-4 on `LibraryPinchDriver` headlessly:
    /// 1) Reduce Motion keeps visual scale locked at 1.000 throughout pinch &
    ///    crossfade (duration `MotionTiming.fadeIn`), stepping only on threshold/lift.
    /// 2) Interruption (window resign / cancel), abnormal lift watchdog timeout,
    ///    and recognizer reset all remove the canvas and restore a legal column step.
    func testPinchDriverReduceMotionAndInterruptionFallback() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let baseDate = Date(timeIntervalSince1970: 1_700_200_000)
        var items: [MediaItem] = []
        for i in 0..<24 {
            let item = MediaItem(
                id: "rm-photo-\(i)", captureDate: baseDate.addingTimeInterval(Double(i) * 600),
                kind: .photo, width: 1200, height: 900, source: .demo, title: "P\(i)"
            )
            context.insert(item)
            items.append(item)
        }
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let selection = SelectionModel()
        let noteService = PhotoNoteService()
        let state = LibraryViewState()
        state.windowWidth = 1200
        state.gridColumns = 4
        state.chosenGridColumns = 4
        let ids = items.map(\.id)
        state.gridSections = [ids]
        state.pinchSnapshot = LibraryPinchSnapshot(
            sections: [LibrarySection(id: "sec-rm", title: "Trip", itemIDs: ids, startDate: baseDate, endDate: baseDate, videoCount: 0)],
            itemByID: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }),
            stackCounts: [:], sectionDayKeys: [:], sectionMemories: [:], showsPeopleStrip: false
        )

        let geometry = LibraryPinch.ScrollReading()
        geometry.size = CGSize(width: 1000, height: 700)
        let host = LibraryPinchCanvasHost.HostView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        host.layoutSubtreeIfNeeded()

        var isReduceMotion = true
        func makeEnv() -> LibraryPinchDriver.Environment {
            LibraryPinchDriver.Environment(
                state: state, selection: selection, store: store, noteService: noteService,
                geometry: geometry, scrollTo: { _, _ in },
                isReduceMotionEnabled: { isReduceMotion },
                chosenColumns: { state.chosenGridColumns ?? 4 },
                setChosenColumns: { state.chosenGridColumns = $0 },
                persistChosenColumns: { state.chosenGridColumns = $0 }
            )
        }

        let driver = LibraryPinchDriver()
        let env = makeEnv()
        driver.attach(host: host, environment: env)

        // 1. Reduce Motion: sub-threshold spread stays at 1.000x without changing columns.
        driver.changed(magnification: 1.10, startLocation: CGPoint(x: 500, y: 350), environment: env)
        XCTAssertTrue(driver.hasActiveSession)
        XCTAssertFalse(host.canvas.isHidden)
        XCTAssertEqual(driver.activeColumns, 4)
        XCTAssertEqual(driver.drawnWidth / driver.laidOutWidth, 1.0, accuracy: 0.0001)
        XCTAssertEqual(host.canvas.activeRenderedScale, 1.0, accuracy: 0.0001)
        XCTAssertFalse(driver.hasActiveOutgoingFade)

        // Crossing midpoint + hysteresis switches to 3 cols with brief MotionTiming.fadeIn crossfade at 1.000x.
        driver.changed(magnification: 1.35, startLocation: CGPoint(x: 500, y: 350), environment: env)
        XCTAssertEqual(driver.activeColumns, 3)
        XCTAssertEqual(driver.drawnWidth / driver.laidOutWidth, 1.0, accuracy: 0.0001)
        XCTAssertEqual(host.canvas.activeRenderedScale, 1.0, accuracy: 0.0001)
        XCTAssertTrue(driver.hasActiveOutgoingFade)
        XCTAssertEqual(driver.activeOutgoingFadeDuration ?? 0, MotionTiming.fadeIn, accuracy: 0.0001)

        // Interrupting mid-pinch (e.g. window switch / cancel) commits legal step and removes canvas.
        driver.handleGestureCancelledIfNeeded(environment: env)
        XCTAssertFalse(driver.hasActiveSession)
        XCTAssertFalse(driver.hasActiveSettle)
        XCTAssertTrue(host.canvas.isHidden)
        XCTAssertFalse(state.isCanvasPinching)
        XCTAssertNil(state.pinchPreviewColumns)
        XCTAssertEqual(state.gridColumns, 3)
        XCTAssertTrue(LibraryThumbnailSize.steps(windowWidth: state.windowWidth).contains(state.gridColumns))

        // 2. Live mid-pinch Reduce Motion toggle (starting from 4 cols so 1.12x is inside range):
        //    (a) false -> true via NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        //        immediately snaps the rendered CALayer scale from 1.12x back to 1.000x.
        state.gridColumns = 4
        state.chosenGridColumns = 4
        isReduceMotion = false
        driver.changed(magnification: 1.12, startLocation: CGPoint(x: 500, y: 350), environment: env)
        XCTAssertEqual(host.canvas.activeRenderedScale, 1.12, accuracy: 0.001, "Normal motion should scale canvas continuously")
        isReduceMotion = true
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertEqual(driver.drawnWidth / driver.laidOutWidth, 1.0, accuracy: 0.0001)
        XCTAssertEqual(host.canvas.activeRenderedScale, 1.0, accuracy: 0.0001, "Workspace Reduce Motion ON must immediately redraw canvas to 1.000x")

        //    (b) true -> false mid-pinch resumes continuous scaling on the next changed(),
        //        and flipping false -> true again BEFORE next changed() also redraws to 1.000x
        //        without skipping redrawCanvas.
        isReduceMotion = false
        driver.changed(magnification: 1.14, startLocation: CGPoint(x: 500, y: 350), environment: env)
        XCTAssertGreaterThan(host.canvas.activeRenderedScale, 1.05, "Toggling Reduce Motion OFF mid-pinch should resume scaling")
        isReduceMotion = true
        driver.changed(magnification: 1.13, startLocation: CGPoint(x: 500, y: 350), environment: env)
        XCTAssertEqual(driver.drawnWidth / driver.laidOutWidth, 1.0, accuracy: 0.0001)
        XCTAssertEqual(host.canvas.activeRenderedScale, 1.0, accuracy: 0.0001, "changed() after false->true toggle must not leave stale scale on canvas")
        driver.handleGestureCancelledIfNeeded(environment: env)
        XCTAssertTrue(host.canvas.isHidden)

        // 3. Direct notification delivery for all window/app/menu interruption observers
        //    (offscreen unshown NSWindow: never ordered front, zero screen impact).
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let docView = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 1400))
        let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 1400))
        docView.addSubview(anchorView)
        scrollView.documentView = docView
        state.marquee.anchorView = anchorView

        let offscreenWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let containerView = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        containerView.addSubview(scrollView)
        containerView.addSubview(host)
        offscreenWindow.contentView = containerView
        driver.attach(host: host, environment: env)
        XCTAssertTrue(host.window === offscreenWindow)
        XCTAssertFalse(offscreenWindow.isVisible, "Offscreen test window must never become visible")

        let windowNotifications: [Notification.Name] = [
            NSWindow.didResignKeyNotification,
            NSWindow.didResignMainNotification,
            NSWindow.willBeginSheetNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.willCloseNotification
        ]
        for name in windowNotifications {
            isReduceMotion = false
            driver.changed(magnification: 0.85, startLocation: CGPoint(x: 500, y: 350), environment: env)
            XCTAssertTrue(driver.hasActiveSession, "Pinch did not start before \(name.rawValue)")
            XCTAssertTrue(docView.isHidden, "Document view was not hidden during active pinch before \(name.rawValue)")
            NotificationCenter.default.post(name: name, object: offscreenWindow)
            XCTAssertFalse(driver.hasActiveSession, "\(name.rawValue) did not end active pinch")
            XCTAssertFalse(driver.hasActiveSettle, "\(name.rawValue) left settle active")
            XCTAssertTrue(host.canvas.isHidden, "\(name.rawValue) left canvas visible")
            XCTAssertFalse(docView.isHidden, "\(name.rawValue) did not restore hidden document view")
            XCTAssertFalse(state.isCanvasPinching)
            XCTAssertNil(state.pinchPreviewColumns)
            XCTAssertTrue(LibraryThumbnailSize.steps(windowWidth: state.windowWidth).contains(state.gridColumns))
        }

        let appNotifications: [Notification.Name] = [
            NSApplication.didResignActiveNotification,
            NSApplication.didHideNotification,
            NSMenu.didBeginTrackingNotification
        ]
        for name in appNotifications {
            driver.changed(magnification: 0.85, startLocation: CGPoint(x: 500, y: 350), environment: env)
            XCTAssertTrue(driver.hasActiveSession)
            NotificationCenter.default.post(name: name, object: nil)
            XCTAssertFalse(driver.hasActiveSession, "\(name.rawValue) did not end active pinch")
            XCTAssertTrue(host.canvas.isHidden, "\(name.rawValue) left canvas visible")
            XCTAssertFalse(docView.isHidden, "\(name.rawValue) did not restore hidden document view")
            XCTAssertTrue(LibraryThumbnailSize.steps(windowWidth: state.windowWidth).contains(state.gridColumns))
        }

        // 4. interruptForExternalInteraction() must cancel active pinchRecognizer so
        //    residual trackpad deltas cannot immediately restart a stray pinch.
        let attachedRecognizer = try XCTUnwrap(driver.pinchRecognizer, "Expected pinchRecognizer attached to scrollView")
        attachedRecognizer.shouldBeginHandler = { true }
        if let cg = CGEvent(source: nil) {
            cg.type = CGEventType(rawValue: 29)!
            cg.setIntegerValueField(CGEventField(rawValue: 55)!, value: 29)
            cg.setIntegerValueField(CGEventField(rawValue: 110)!, value: 8)
            cg.setDoubleValueField(CGEventField(rawValue: 113)!, value: 0.15)
            cg.setIntegerValueField(CGEventField(rawValue: 132)!, value: 1)
            if let nsEvent = NSEvent(cgEvent: cg) {
                attachedRecognizer.magnify(with: nsEvent)
            }
        }
        XCTAssertTrue(attachedRecognizer.isActive)
        XCTAssertTrue(driver.hasActiveSession)
        driver.interruptForExternalInteraction()
        XCTAssertFalse(attachedRecognizer.isActive, "interruptForExternalInteraction must cancel active pinchRecognizer")
        XCTAssertFalse(driver.hasActiveSession)
        XCTAssertTrue(host.canvas.isHidden)
        XCTAssertFalse(docView.isHidden)
        // A trailing `.changed` event after interrupt must respect `shouldBeginHandler`
        // instead of bypassing it with stale `isActive == true`.
        attachedRecognizer.shouldBeginHandler = { false }
        if let cg = CGEvent(source: nil) {
            cg.type = CGEventType(rawValue: 29)!
            cg.setIntegerValueField(CGEventField(rawValue: 55)!, value: 29)
            cg.setIntegerValueField(CGEventField(rawValue: 110)!, value: 8)
            cg.setDoubleValueField(CGEventField(rawValue: 113)!, value: 0.05)
            cg.setIntegerValueField(CGEventField(rawValue: 132)!, value: 2)
            if let nsEvent = NSEvent(cgEvent: cg) {
                attachedRecognizer.magnify(with: nsEvent)
            }
        }
        XCTAssertFalse(attachedRecognizer.isActive)
        XCTAssertFalse(driver.hasActiveSession)

        // 5. Abnormal lift watchdog: missing `.ended` recovers automatically after timeout
        //    (and reusing the Timer across consecutive changed() events still fires cleanly).
        isReduceMotion = false
        driver.abnormalLiftTimeout = 0.05
        driver.changed(magnification: 0.78, startLocation: CGPoint(x: 500, y: 350), environment: env)
        driver.changed(magnification: 0.72, startLocation: CGPoint(x: 500, y: 350), environment: env)
        XCTAssertTrue(driver.hasActiveSession)
        XCTAssertFalse(host.canvas.isHidden)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(driver.hasActiveSession, "Abnormal-lift watchdog did not clean up stalled pinch")
        XCTAssertFalse(driver.hasActiveSettle)
        XCTAssertTrue(host.canvas.isHidden, "Canvas remained visible after abnormal-lift recovery")
        XCTAssertFalse(docView.isHidden)
        XCTAssertFalse(state.isCanvasPinching)
        XCTAssertNil(state.pinchPreviewColumns)
        XCTAssertTrue(LibraryThumbnailSize.steps(windowWidth: state.windowWidth).contains(state.gridColumns))

        // 6. Recognizer forced reset while active invokes onCancelled.
        let recognizer = LibraryPinchGestureRecognizer()
        var cancelledCount = 0
        recognizer.onCancelled = { cancelledCount += 1 }
        if let cg = CGEvent(source: nil) {
            cg.type = CGEventType(rawValue: 29)!
            cg.setIntegerValueField(CGEventField(rawValue: 55)!, value: 29)
            cg.setIntegerValueField(CGEventField(rawValue: 110)!, value: 8)
            cg.setDoubleValueField(CGEventField(rawValue: 113)!, value: 0.1)
            cg.setIntegerValueField(CGEventField(rawValue: 132)!, value: 1)
            if let nsEvent = NSEvent(cgEvent: cg) {
                recognizer.magnify(with: nsEvent)
            }
        }
        XCTAssertTrue(recognizer.isActive)
        recognizer.reset()
        XCTAssertFalse(recognizer.isActive)
        XCTAssertEqual(cancelledCount, 1, "Forced recognizer reset while active must notify onCancelled")

        driver.teardown(state: state, detachRecognizer: true)
        offscreenWindow.contentView = nil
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
