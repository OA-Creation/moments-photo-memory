import Foundation
import MomentsCore
import Observation
import QuartzCore
import SwiftData
import XCTest
@testable import Moments

/// Headless 50,000-photo performance & correctness tests for Mac Perf 1C:
/// - Non-blocking cold launch hydration (`LibraryStore.start` via `PhotoReplica` snapshot & fallback)
/// - Off-main `LibraryPhotoFactsCache` bulk fill
/// - Off-main `LibrarySearchIndex` initial warmup (`search: prepare`)
/// - O(1) incremental `LibraryStore.personIDsByPhoto` after single-face edits on 32,000 faces
/// - O(1) precomputed `TimelineTrip` covers/stops/membership & `LibrarySectionMemories.make`
/// - `SelectionModel.viewerRequest` observation isolation from `ContentView`
@MainActor
final class LaunchAndPagesPerfTests: XCTestCase {
    private static let totalPhotos = 50_000
    private static let totalFaces = 32_000
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private var folder: URL = FileManager.default.temporaryDirectory
    private var savedReplica: (enabled: Bool, snapshot: Bool, quiet: Double, interval: Double, check: Double, settle: Double) = (false, false, 0, 0, 0, 0)
    private var savedThreshold: Int = 500

    override func setUp() async throws {
        savedReplica = (
            PhotoReplica.isEnabled,
            PhotoReplica.usesSnapshot,
            PhotoReplica.snapshotQuietSeconds,
            PhotoReplica.snapshotIntervalSeconds,
            PhotoReplica.snapshotCheckDelaySeconds,
            PhotoReplica.snapshotSettleSeconds
        )
        savedThreshold = LibraryStore.asyncLaunchPhotoThreshold
        PhotoReplica.isEnabled = true
        PhotoReplica.usesSnapshot = true
        PhotoReplica.snapshotQuietSeconds = 3_600
        PhotoReplica.snapshotIntervalSeconds = 0
        PhotoReplica.snapshotCheckDelaySeconds = 3_600
        PhotoReplica.snapshotSettleSeconds = 0
        LibraryStore.asyncLaunchPhotoThreshold = 500
        LibrarySearchIndex.reset()
        LibraryPhotoFactsCache.shared.reset()
        folder = FileManager.default.temporaryDirectory.appending(
            path: "moments-1c-perf-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        LibrarySearchIndex.reset()
        LibraryPhotoFactsCache.shared.reset()
        PhotoReplica.isEnabled = savedReplica.enabled
        PhotoReplica.usesSnapshot = savedReplica.snapshot
        PhotoReplica.snapshotQuietSeconds = savedReplica.quiet
        PhotoReplica.snapshotIntervalSeconds = savedReplica.interval
        PhotoReplica.snapshotCheckDelaySeconds = savedReplica.check
        PhotoReplica.snapshotSettleSeconds = savedReplica.settle
        LibraryStore.asyncLaunchPhotoThreshold = savedThreshold
        try? FileManager.default.removeItem(at: folder)
    }

    private func waitUntil(timeout: TimeInterval = 120, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Measures the longest main-thread stall while waiting for `condition`
    /// by ticking every 5 ms on the main actor.
    private func waitMeasuringMainStall(timeout: TimeInterval = 120, _ condition: () -> Bool) async -> (met: Bool, wallMs: Double, maxGapMs: Double) {
        let started: CFTimeInterval = CACurrentMediaTime()
        var lastTick: CFTimeInterval = started
        var maxGap: CFTimeInterval = 0
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let now: CFTimeInterval = CACurrentMediaTime()
            maxGap = max(maxGap, now - lastTick)
            if condition() {
                return (true, (now - started) * 1_000, maxGap * 1_000)
            }
            lastTick = CACurrentMediaTime()
            try? await Task.sleep(for: .milliseconds(5))
        }
        let end: CFTimeInterval = CACurrentMediaTime()
        return (condition(), (end - started) * 1_000, max(maxGap, end - lastTick) * 1_000)
    }

    private func seedLargeLibrary(at storeURL: URL) throws -> (live: Int, regular: Int, screenshots: Int, deleted: Int, faces: Int, places: Int) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let context = ModelContext(container)
        context.autosaveEnabled = false

        var places: [Place] = []
        for index in 0..<200 {
            let place = Place(id: "place-\(index)", name: "Synthetic City \(index)", kind: .city)
            context.insert(place)
            places.append(place)
        }
        var trips: [Trip] = []
        for index in 0..<25 {
            let trip = Trip(id: "trip-\(index)", name: "Synthetic Trip \(index)")
            context.insert(trip)
            trips.append(trip)
        }
        let tag = Tag(id: "tag-coast", displayName: "Synthetic Coast")
        context.insert(tag)

        var expectedLive = 0
        var expectedRegular = 0
        var expectedScreenshots = 0
        var expectedDeleted = 0
        var expectedFaces = 0

        let batchSize = 5_000
        for batchStart in stride(from: 0, to: Self.totalPhotos, by: batchSize) {
            let batchEnd: Int = min(batchStart + batchSize, Self.totalPhotos)
            autoreleasepool {
                for index in batchStart..<batchEnd {
                    let isDeleted: Bool = index % 100 == 99
                    let isScreenshot: Bool = !isDeleted && (index % 25 == 7)
                    let photo = MediaItem(
                        id: String(format: "photo-%05d", index),
                        captureDate: base.addingTimeInterval(Double(index) * 1_800),
                        latitude: 35.0 + Double(index % 50) * 0.01,
                        longitude: 139.0 + Double(index % 40) * 0.01,
                        kind: index % 37 == 3 ? .video : .photo,
                        isScreenshot: isScreenshot,
                        title: "Synthetic \(index)",
                        tripID: index % 3 == 0 ? trips[index % trips.count].id : nil
                    )
                    context.insert(photo)
                    photo.place = places[index % places.count]
                    if index % 3 == 0 { photo.trip = trips[index % trips.count] }
                    if isDeleted {
                        photo.deletedAt = base.addingTimeInterval(Double(index))
                        expectedDeleted += 1
                    } else {
                        expectedLive += 1
                        if isScreenshot { expectedScreenshots += 1 } else { expectedRegular += 1 }
                    }
                    if index % 100 == 0 {
                        photo.addTag(tag, context: context)
                        context.insert(Memory(
                            id: "mem-\(index)",
                            text: "Synthetic sunset note \(index)",
                            author: .me,
                            createdAt: base.addingTimeInterval(Double(index)),
                            updatedAt: base.addingTimeInterval(Double(index)),
                            mediaItem: photo,
                            mediaID: photo.id
                        ))
                    }
                    if expectedFaces < Self.totalFaces && index < Self.totalFaces {
                        context.insert(FaceObservation(
                            id: String(format: "face-%05d", index),
                            mediaID: photo.id,
                            rect: (x: 0.1, y: 0.2, w: 0.2, h: 0.2),
                            embedding: Data([1, 2, 3, 4]),
                            cropData: Data([5, 6]),
                            quality: 0.8,
                            personID: index % 3 == 0 ? "person-\(index % 20)" : nil
                        ))
                        expectedFaces += 1
                    }
                }
            }
            try context.save()
        }
        return (expectedLive, expectedRegular, expectedScreenshots, expectedDeleted, expectedFaces, places.count)
    }

    func testFiftyThousandLaunchHydrationAndSearchWarmupNonBlocking() async throws {
        let storeURL: URL = folder.appending(path: "Moments.store")
        let snapshotURL: URL = URL(fileURLWithPath: storeURL.path + ".replica")
        let counts = try seedLargeLibrary(at: storeURL)
        XCTAssertEqual(counts.live + counts.deleted, Self.totalPhotos)
        XCTAssertEqual(counts.faces, Self.totalFaces)

        // 1. Baseline: OLD synchronous launch path (PhotoReplica off).
        PhotoReplica.isEnabled = false
        let oldContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let oldStore = LibraryStore()
        let oldStartBegan: CFTimeInterval = CACurrentMediaTime()
        oldStore.start(context: oldContainer.mainContext)
        let oldStartMainMs: Double = (CACurrentMediaTime() - oldStartBegan) * 1_000
        XCTAssertEqual(oldStore.items.count, counts.live)
        XCTAssertEqual(oldStore.faces.count, counts.faces)
        XCTAssertEqual(oldStore.places.count, counts.places)

        // 2. First launch with PhotoReplica on (no snapshot yet -> off-main full read) + write launch snapshot.
        PhotoReplica.isEnabled = true
        let firstContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let firstStore = LibraryStore()
        let firstStartBegan: CFTimeInterval = CACurrentMediaTime()
        firstStore.start(context: firstContainer.mainContext)
        let firstStartMainMs: Double = (CACurrentMediaTime() - firstStartBegan) * 1_000
        XCTAssertTrue(firstStore.isInitialLoadInProgress, "50k store must defer initial load off main thread")
        let firstHydrated = await waitMeasuringMainStall(timeout: 120) { () -> Bool in
            !firstStore.isInitialLoadInProgress && firstStore.photoReplica.isCurrent
        }
        XCTAssertTrue(firstHydrated.met, "off-main full-read hydration never completed")
        XCTAssertEqual(firstStore.measures, oldStore.measures, "full-read hydration measures must match sync fetch")
        XCTAssertEqual(firstStore.itemIDs, oldStore.itemIDs)
        XCTAssertEqual(firstStore.faces.count, oldStore.faces.count)
        let wrote: Bool = await firstStore.photoReplica.writeSnapshotNow()
        XCTAssertTrue(wrote, "failed to write 50k snapshot: \(firstStore.photoReplica.lastSnapshotWriteFailure ?? "")")
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL.path))

        // 3. Cold launch WITH 50k launch snapshot (target path for `open a large library`).
        let snapContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let snapStore = LibraryStore()
        let snapStartBegan: CFTimeInterval = CACurrentMediaTime()
        snapStore.start(context: snapContainer.mainContext)
        let snapStartMainMs: Double = (CACurrentMediaTime() - snapStartBegan) * 1_000
        XCTAssertTrue(snapStore.isInitialLoadInProgress)
        let snapHydrated = await waitMeasuringMainStall(timeout: 60) { () -> Bool in
            !snapStore.isInitialLoadInProgress && snapStore.photoReplica.snapshotsRead == 1
        }
        XCTAssertTrue(snapHydrated.met, "50k snapshot hydration never completed")
        XCTAssertEqual(snapStore.photoReplica.fullReads, 0, "snapshot launch must not wait for a full read")
        XCTAssertEqual(snapStore.items.count, oldStore.items.count)
        XCTAssertEqual(snapStore.regularItems.count, oldStore.regularItems.count)
        XCTAssertEqual(snapStore.screenshotItems.count, oldStore.screenshotItems.count)
        XCTAssertEqual(snapStore.deletedItems.count, oldStore.deletedItems.count)
        XCTAssertEqual(snapStore.itemIDs, oldStore.itemIDs)
        XCTAssertEqual(snapStore.regularIDs, oldStore.regularIDs)
        XCTAssertEqual(snapStore.screenshotIDs, oldStore.screenshotIDs)
        XCTAssertEqual(snapStore.deletedItems.map(\.id), oldStore.deletedItems.map(\.id))
        XCTAssertEqual(snapStore.faces.count, oldStore.faces.count)
        XCTAssertEqual(snapStore.places.count, oldStore.places.count)
        XCTAssertEqual(snapStore.measures, oldStore.measures, "snapshot + parallel face hydration must produce identical measures")
        XCTAssertEqual(snapStore.personIDsByPhoto(cached: true), oldStore.personIDsByPhoto(cached: false))

        // 4. Off-main LibraryPhotoFactsCache bulk fill.
        let factsCache = LibraryPhotoFactsCache()
        let memories: [Memory] = try snapContainer.mainContext.fetch(FetchDescriptor<Memory>())
        let overrides: [Moments.PlaceOverride] = try snapContainer.mainContext.fetch(FetchDescriptor<Moments.PlaceOverride>())
        let factsTask = Task { @MainActor in
            await factsCache.factsSnapshot(store: snapStore, memories: memories, overrides: overrides, favoritesMatter: false)
        }
        var factsResult: LibraryPhotoFactsSnapshot?
        let factsWait = await waitMeasuringMainStall(timeout: 30) { () -> Bool in
            factsCache.readFromRecordsCount == counts.live
        }
        factsResult = await factsTask.value
        XCTAssertNotNil(factsResult)
        XCTAssertEqual(factsCache.readFromRecordsCount, counts.live)

        // 5. Off-main LibrarySearchIndex initial warmup (`search: prepare`).
        LibrarySearchIndex.reset()
        let searchTask = Task { @MainActor in
            await LibrarySearchIndex.warmUpNowForTests(store: snapStore, people: [], context: snapContainer.mainContext)
        }
        let searchWait = await waitMeasuringMainStall(timeout: 30) { () -> Bool in
            // Wait until the detached prepare installs state.
            LibrarySearchIndex.writtenRowsRead > 0
        }
        await searchTask.value
        XCTAssertTrue(searchWait.met, "off-main search warmup never installed written rows")
        XCTAssertLessThan(searchWait.maxGapMs, 100, "off-main search warmup must not block main thread")

        // 6. Incremental `personIDsByPhoto` after editing 1 face on 32,000 faces.
        let editedFace: FaceObservation = try XCTUnwrap(snapStore.faces.first)
        let beforeFaceEdit: [String: Set<String>] = snapStore.personIDsByPhoto(cached: true)
        editedFace.personID = "person-renamed-99"
        try snapContainer.mainContext.save()
        // Immediately (before settled batch apply): unapplied-face patch path.
        let patchStart: CFTimeInterval = CACurrentMediaTime()
        let patchedImmediate: [String: Set<String>] = snapStore.personIDsByPhoto(cached: true)
        let patchMs: Double = (CACurrentMediaTime() - patchStart) * 1_000
        let fullRebuildStart: CFTimeInterval = CACurrentMediaTime()
        let fullRebuilt: [String: Set<String>] = snapStore.personIDsByPhoto(cached: false)
        let fullRebuildMs: Double = (CACurrentMediaTime() - fullRebuildStart) * 1_000
        XCTAssertEqual(patchedImmediate, fullRebuilt, "incremental unapplied face patch must match full scan")
        XCTAssertNotEqual(beforeFaceEdit[editedFace.mediaID], patchedImmediate[editedFace.mediaID])

        // After settled apply: O(1) settled path.
        let applied: Bool = await waitUntil(timeout: 10) { () -> Bool in snapStore.refreshCount > 1 }
        XCTAssertTrue(applied)
        let settledStart: CFTimeInterval = CACurrentMediaTime()
        let settledIndex: [String: Set<String>] = snapStore.personIDsByPhoto(cached: true)
        let settledMs: Double = (CACurrentMediaTime() - settledStart) * 1_000
        XCTAssertEqual(settledIndex, snapStore.personIDsByPhoto(cached: false), "settled incremental index must match full scan")

        // 7. Corrupted snapshot fallback -> automatic drop + off-main full read without data loss.
        try Data("corrupted-1c-bytes".utf8).write(to: snapshotURL, options: .atomic)
        let corruptContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let corruptStore = LibraryStore()
        corruptStore.start(context: corruptContainer.mainContext)
        let corruptRecovered: Bool = await waitUntil(timeout: 120) { () -> Bool in
            !corruptStore.isInitialLoadInProgress && corruptStore.photoReplica.isCurrent
        }
        XCTAssertTrue(corruptRecovered)
        XCTAssertEqual(corruptStore.photoReplica.snapshotsDropped, 1)
        XCTAssertEqual(corruptStore.items.count, counts.live)
        XCTAssertEqual(corruptStore.faces.count, counts.faces)

        print(String(
            format: "PERF-1C-50K: syncStart=%.1fms asyncStartCall=%.2fms snapHydrateWall=%.1fms snapHydrateMaxMainGap=%.1fms fullReadHydrateMaxMainGap=%.1fms factsBulkMaxMainGap=%.1fms searchWarmupMaxMainGap=%.1fms facePatch=%.3fms faceSettled=%.4fms faceFullScan=%.1fms",
            oldStartMainMs,
            snapStartMainMs,
            snapHydrated.wallMs,
            snapHydrated.maxGapMs,
            firstHydrated.maxGapMs,
            factsWait.maxGapMs,
            searchWait.maxGapMs,
            patchMs,
            settledMs,
            fullRebuildMs
        ))

        // Hard sanity bounds (generous for Debug builds; Release is even faster).
        XCTAssertLessThan(snapStartMainMs, 50, "LibraryStore.start() itself must return almost immediately")
        XCTAssertLessThan(patchMs, 50, "incremental unapplied personIDsByPhoto patch must stay well under 50 ms")
        XCTAssertLessThan(settledMs, 5, "settled personIDsByPhoto must be O(1)")

        withExtendedLifetime(oldContainer) {}
        withExtendedLifetime(firstContainer) {}
        withExtendedLifetime(snapContainer) {}
        withExtendedLifetime(corruptContainer) {}
    }

    func testChapterCoversAndSectionMemoriesScale() throws {
        // Build a 5,000-photo chapter across 25 days and verify O(1) covers / routeStops / containsItem.
        var days: [TimelineDay] = []
        var allItemMap: [String: Int] = [:]
        var photoIndex = 0
        for dayIndex in 0..<25 {
            var events: [TimelineEvent] = []
            for placeIndex in 0..<4 {
                var items: [TimelineItemSnapshot] = []
                for _ in 0..<50 {
                    let id = String(format: "chap-photo-%05d", photoIndex)
                    allItemMap[id] = photoIndex
                    items.append(TimelineItemSnapshot(
                        id: id,
                        date: base.addingTimeInterval(Double(photoIndex) * 600),
                        latitude: 35.0 + Double(placeIndex) * 0.1,
                        longitude: 139.0 + Double(dayIndex) * 0.05
                    ))
                    photoIndex += 1
                }
                events.append(.place(TimelinePlace(
                    id: "p-\(dayIndex)-\(placeIndex)",
                    date: base.addingTimeInterval(Double(dayIndex) * 86_400),
                    name: "Spot \(placeIndex)",
                    cityName: "City \(placeIndex)",
                    items: items
                )))
            }
            days.append(TimelineDay(
                id: "day-\(dayIndex)",
                date: base.addingTimeInterval(Double(dayIndex) * 86_400),
                events: events
            ))
        }
        let trip = TimelineTrip(id: "big-trip", name: "Big Trip", days: days, startDate: base)
        XCTAssertEqual(trip.itemCount, 5_000)
        XCTAssertEqual(trip.covers.count, 3)
        XCTAssertEqual(trip.routeStops.count, 4)
        XCTAssertTrue(trip.containsItem(id: "chap-photo-04999"))
        XCTAssertFalse(trip.containsItem(id: "missing"))
        XCTAssertTrue(trip.hasAtLeastTwoItems(in: allItemMap))

        let readsStarted: CFTimeInterval = CACurrentMediaTime()
        for _ in 0..<100 {
            _ = trip.covers
            _ = trip.routeStops
            _ = trip.containsItem(id: "chap-photo-02500")
            _ = trip.hasAtLeastTwoItems(in: allItemMap)
            _ = trip.endDate
            _ = trip.itemCount
        }
        let readsMs: Double = (CACurrentMediaTime() - readsStarted) * 1_000
        XCTAssertLessThan(readsMs, 10, "100 reads of precomputed TimelineTrip properties must be O(1) (< 10 ms), got \(readsMs) ms")

        // Verify LibrarySectionMemories.make O(sections + memories) matches and preserves order.
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        var sections: [LibrarySection] = []
        var dayKeysBySection: [String: Set<String>] = [:]
        var memories: [CollectionMemory] = []
        for idx in 0..<200 {
            let sectionID = idx % 2 == 0 ? "trip:t-\(idx)" : "month:2024-\(idx)"
            sections.append(LibrarySection(id: sectionID, title: "S\(idx)", itemIDs: ["p-\(idx)"], startDate: base, endDate: base))
            dayKeysBySection[sectionID] = ["2024-01-\(String(format: "%02d", 1 + idx % 28))", "2024-02-\(String(format: "%02d", 1 + idx % 28))"]
        }
        for idx in 0..<500 {
            let memory: CollectionMemory
            if idx % 3 == 0 {
                memory = CollectionMemory(id: "cm-\(idx)", scope: .trip, scopeKey: "t-\((idx % 100) * 2)", text: "Trip memory \(idx)")
            } else {
                memory = CollectionMemory(id: "cm-\(idx)", scope: .day, scopeKey: "2024-01-\(String(format: "%02d", 1 + idx % 28))", text: "Day memory \(idx)")
            }
            context.insert(memory)
            memories.append(memory)
        }
        let memStarted: CFTimeInterval = CACurrentMediaTime()
        let matched = LibrarySectionMemories.make(sections: sections, dayKeysBySection: dayKeysBySection, memories: memories)
        let memMs: Double = (CACurrentMediaTime() - memStarted) * 1_000
        XCTAssertFalse(matched.isEmpty)
        XCTAssertTrue(LibrarySectionMemories.sameIDs(matched, matched))
        // Verify memories within each section preserve original array order.
        let indexByID: [String: Int] = Dictionary(uniqueKeysWithValues: memories.enumerated().map { ($1.id, $0) })
        for (_, list) in matched {
            let orders: [Int] = list.compactMap { indexByID[$0.id] }
            XCTAssertEqual(orders, orders.sorted(), "section memories must preserve input order")
        }
        print(String(format: "PERF-1C-PAGES: chapter100Reads=%.3fms sectionMemories200x500=%.2fms", readsMs, memMs))
        XCTAssertLessThan(memMs, 50, "LibrarySectionMemories.make should stay well under 50 ms")
    }

    func testViewerRequestIsolationDoesNotInvalidateParentObservation() {
        let selection = SelectionModel()
        var parentInvalidated = false
        var overlayInvalidated = false

        // Parent (ContentView.body) observes navigation state, NOT viewerRequest.
        withObservationTracking {
            _ = selection.mapScope
            _ = selection.backTarget
            _ = selection.libraryScope
            _ = selection.openTripID
            _ = selection.requestedDestination
        } onChange: {
            parentInvalidated = true
        }

        // Child overlay (PhotoViewerOverlay) observes viewerRequest.
        withObservationTracking {
            _ = selection.viewerRequest
        } onChange: {
            overlayInvalidated = true
        }

        // Open, page, and close viewer.
        selection.viewerRequest = ViewerRequest(itemIDs: ["photo-00001", "photo-00002"], itemID: "photo-00001")
        selection.viewerRequest = ViewerRequest(itemIDs: ["photo-00001", "photo-00002"], itemID: "photo-00002")
        selection.viewerRequest = nil

        XCTAssertFalse(parentInvalidated, "Opening/closing PhotoViewer must not invalidate ContentView observation")
        XCTAssertTrue(overlayInvalidated, "PhotoViewerOverlay must observe viewerRequest changes")
    }
}
