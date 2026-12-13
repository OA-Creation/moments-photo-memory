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
        // Waits for the off-main reads a warm-up started, so none reads the
        // store after its folder is removed below.
        await LibrarySearchIndex.resetAndWaitForReadsForTests()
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

    // MARK: - Mac Perf 1G: Residual main-thread stalls

    /// Verifies that:
    /// 1) `TripsScreen.buildInputsFromReplica` builds `NearestPlaceIndex` off the
    ///    main thread from `PhotoReplica.placeTable()` without faulting `Place`
    ///    models on main (fixing the 191 ms `prebuild chapters` stall).
    /// 2) When `PhotoReplica` cannot answer (timed out during a background full
    ///    read), `TripsScreen.buildInputsOffMainThread` produces identical
    ///    `ChaptersBuildInputs` off the main thread without blocking main for >1 s.
    func testChaptersReplicaInputsAndOffMainFallbackAvoidMainThreadStall() async throws {
        let storeURL: URL = folder.appending(path: "Chapters1G.store")
        let photoCount = 10_000
        let placeCount = 400
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        do {
            let seedCtx = ModelContext(container)
            seedCtx.autosaveEnabled = false
            var places: [Place] = []
            for idx in 0..<placeCount {
                let place = Place(
                    id: String(format: "p1g-%04d", idx),
                    name: "Synthetic Place \(idx)",
                    kind: .city,
                    latitude: 35.0 + Double(idx % 50) * 0.02,
                    longitude: 139.0 + Double(idx / 50) * 0.02
                )
                seedCtx.insert(place)
                places.append(place)
            }
            let renamed = PlaceOverride(
                mediaID: nil,
                accountID: MomentsAccount.localID,
                nameOverride: "Renamed Harbor 1G",
                place: places[0]
            )
            seedCtx.insert(renamed)

            var trips: [Trip] = []
            for idx in 0..<25 {
                let trip = Trip(id: "t1g-\(idx)", name: "Trip 1G \(idx)")
                seedCtx.insert(trip)
                trips.append(trip)
            }
            let group = UserGroup(id: "g1g-0", name: "Chapter 1G", kind: .chapter)
            seedCtx.insert(group)
            for idx in 0..<photoCount {
                let photo = MediaItem(
                    id: String(format: "ph1g-%05d", idx),
                    captureDate: base.addingTimeInterval(Double(idx) * 1_200),
                    latitude: 35.0 + Double(idx % 50) * 0.02,
                    longitude: 139.0 + Double(idx % 8) * 0.02,
                    isScreenshot: idx % 30 == 5,
                    title: "Photo \(idx)",
                    tripID: idx % 2 == 0 ? trips[idx % trips.count].id : nil
                )
                seedCtx.insert(photo)
                photo.place = places[idx % places.count]
                if idx % 2 == 0 { photo.trip = trips[idx % trips.count] }
                if idx % 250 == 0 {
                    seedCtx.insert(Memory(
                        id: "m1g-\(idx)",
                        text: "Memory note \(idx)",
                        author: .me,
                        createdAt: base.addingTimeInterval(Double(idx)),
                        updatedAt: base.addingTimeInterval(Double(idx)),
                        mediaItem: photo,
                        mediaID: photo.id
                    ))
                    seedCtx.insert(UserGroupItem(id: "gm1g-\(idx)", groupID: group.id, mediaID: photo.id))
                }
            }
            try seedCtx.save()
        }

        // Write snapshot then reopen fresh container so `Place` and `MediaItem` models start cold.
        let warmStore = LibraryStore()
        warmStore.start(context: container.mainContext)
        let warmReady: Bool = await waitUntil(timeout: 60) {
            !warmStore.isInitialLoadInProgress && warmStore.photoReplica.isCurrent
        }
        XCTAssertTrue(warmReady)
        let wrote: Bool = await warmStore.photoReplica.writeSnapshotNow()
        XCTAssertTrue(wrote)

        let freshContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let store = LibraryStore()
        store.start(context: freshContainer.mainContext)
        let hydrated: Bool = await waitUntil(timeout: 60) {
            !store.isInitialLoadInProgress && store.photoReplica.isReady
        }
        XCTAssertTrue(hydrated)

        let calendar = Calendar(identifier: .gregorian)
        let key: Int = TripsScreen.buildKey(store: store, calendar: calendar)

        // 1. Measure off-main `buildInputsFromReplica` (including off-main `NearestPlaceIndex`).
        var replicaInputs: ChaptersBuildInputs?
        let replicaTask = Task { @MainActor in
            replicaInputs = await TripsScreen.buildInputsFromReplica(
                key: key,
                store: store,
                context: freshContainer.mainContext,
                calendar: calendar,
                waitForCurrent: .seconds(5)
            )
        }
        let replicaWait = await waitMeasuringMainStall(timeout: 30) { replicaInputs != nil }
        await replicaTask.value
        let unwrappedReplica: ChaptersBuildInputs = try XCTUnwrap(replicaInputs)
        XCTAssertTrue(replicaWait.met)

        // 2. Measure off-main fallback `buildInputsOffMainThread` (used when replica times out).
        var offMainInputs: ChaptersBuildInputs?
        let fallbackTask = Task { @MainActor in
            offMainInputs = await TripsScreen.buildInputsOffMainThread(
                key: key,
                store: store,
                context: freshContainer.mainContext,
                calendar: calendar
            )
        }
        let fallbackWait = await waitMeasuringMainStall(timeout: 30) { offMainInputs != nil }
        await fallbackTask.value
        let unwrappedOffMain: ChaptersBuildInputs = try XCTUnwrap(offMainInputs)
        XCTAssertTrue(fallbackWait.met)

        // 3. Compare against legacy synchronous main-thread baseline.
        let syncStarted: CFTimeInterval = CACurrentMediaTime()
        let syncRows: TripsScreen.ChaptersRows = TripsScreen.chaptersRows(context: freshContainer.mainContext)
        let syncPlaceStart: CFTimeInterval = CACurrentMediaTime()
        let syncPlaceIndex = NearestPlaceIndex(places: store.places)
        let syncPlaceMs: Double = (CACurrentMediaTime() - syncPlaceStart) * 1_000
        let syncInputs: ChaptersBuildInputs = TripsScreen.buildInputs(
            key: key,
            store: store,
            rows: syncRows,
            calendar: calendar
        )
        let syncTotalMs: Double = (CACurrentMediaTime() - syncStarted) * 1_000

        // Equivalence checks.
        XCTAssertEqual(unwrappedReplica.sourceItems, syncInputs.sourceItems)
        XCTAssertEqual(unwrappedOffMain.sourceItems, syncInputs.sourceItems)
        XCTAssertEqual(unwrappedOffMain.chapterSources.map(\.id), syncInputs.chapterSources.map(\.id))
        let probePoint = GeoPoint(latitude: 35.0, longitude: 139.0)
        XCTAssertEqual(
            unwrappedReplica.placeIndex.nearestName(to: probePoint, within: 100_000),
            "Renamed Harbor 1G",
            "Replica placeIndex must honor local PlaceOverride rename"
        )
        XCTAssertEqual(
            unwrappedReplica.placeIndex.nearestName(to: probePoint, within: 100_000),
            syncPlaceIndex.nearestName(to: probePoint, within: 100_000)
        )
        XCTAssertEqual(
            unwrappedOffMain.placeIndex.nearestName(to: probePoint, within: 100_000),
            syncPlaceIndex.nearestName(to: probePoint, within: 100_000)
        )

        print(String(
            format: "PERF-1G-CHAPTERS: syncTotal=%.1fms syncPlaces=%.1fms replicaMaxMainGap=%.1fms offMainFallbackMaxMainGap=%.1fms",
            syncTotalMs,
            syncPlaceMs,
            replicaWait.maxGapMs,
            fallbackWait.maxGapMs
        ))
        XCTAssertLessThan(replicaWait.maxGapMs, 50, "buildInputsFromReplica must not stall main thread")
        XCTAssertLessThan(fallbackWait.maxGapMs, 80, "buildInputsOffMainThread must not stall main thread")

        withExtendedLifetime(container) {}
        withExtendedLifetime(freshContainer) {}
    }

    /// Verifies that large sliced face inserts and updates (such as face scan +
    /// clustering while `PhotoReplica` is mid full-read) preload lightweight
    /// `FaceRecord`s off the main thread without faulting `FaceObservation`
    /// models (or their crop/embedding blobs) on main.
    func testBulkFaceSlicesPreloadOffMainWithoutMainThreadFetch() async throws {
        let savedCheck: Bool = LibraryStore.checksRecordReads
        LibraryStore.checksRecordReads = false
        defer { LibraryStore.checksRecordReads = savedCheck }

        let storeURL: URL = folder.appending(path: "Faces1G.store")
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        do {
            let ctx = ModelContext(container)
            for idx in 0..<200 {
                ctx.insert(MediaItem(id: "f1g-photo-\(idx)", captureDate: base.addingTimeInterval(Double(idx) * 60)))
            }
            try ctx.save()
        }

        let store = LibraryStore()
        store.start(context: container.mainContext)
        let ready: Bool = await waitUntil(timeout: 30) { store.photoReplica.isCurrent }
        XCTAssertTrue(ready)

        // Hold replica reads to simulate `PhotoReplica` busy in a full read.
        store.photoReplica.holdsReads = true
        defer { store.photoReplica.holdsReads = false }

        let faceCount = 3_000
        let bigCrop = Data(repeating: 0xAB, count: 4_096)
        let bigEmbed = Data(repeating: 0xCD, count: 2_048)
        let fetchedBeforeInsert: Int = LibraryStore.newModelsFetched
        let refreshesBeforeInsert: Int = store.refreshCount

        do {
            let bg = ModelContext(container)
            bg.autosaveEnabled = false
            for idx in 0..<faceCount {
                bg.insert(FaceObservation(
                    id: String(format: "f1g-face-%05d", idx),
                    mediaID: "f1g-photo-\(idx % 200)",
                    rect: (x: 0.1, y: 0.2, w: 0.2, h: 0.2),
                    embedding: bigEmbed,
                    cropData: bigCrop,
                    quality: 0.85,
                    personID: nil
                ))
            }
            try bg.save()
        }

        let insertWait = await waitMeasuringMainStall(timeout: 60) {
            store.refreshCount > refreshesBeforeInsert && store.faces.count == faceCount
        }
        XCTAssertTrue(insertWait.met, "3,000 inserted faces never landed")
        XCTAssertEqual(
            LibraryStore.newModelsFetched - fetchedBeforeInsert,
            0,
            "sliced face insert must preload off-main instead of fetching FaceObservation on main"
        )

        // Simulate face clustering updating all 3,000 placeholder faces in a background save.
        let refreshesBeforeCluster: Int = store.refreshCount
        do {
            let bg = ModelContext(container)
            bg.autosaveEnabled = false
            let all: [FaceObservation] = try bg.fetch(FetchDescriptor<FaceObservation>())
            for (idx, face) in all.enumerated() {
                face.personID = idx % 2 == 0 ? "person-\(idx % 10)" : nil
                face.clusterID = "cluster-\(idx % 15)"
            }
            try bg.save()
        }

        let clusterWait = await waitMeasuringMainStall(timeout: 60) {
            store.refreshCount > refreshesBeforeCluster && !store.personIDsByPhoto(cached: true).isEmpty
        }
        XCTAssertTrue(clusterWait.met, "3,000 clustered face updates never landed")
        XCTAssertEqual(store.personIDsByPhoto(cached: true), store.personIDsByPhoto(cached: false))

        let freshStore = LibraryStore()
        freshStore.start(context: container.mainContext)
        XCTAssertEqual(store.measures, freshStore.measures, "preloaded face slices must match fresh full fetch")

        print(String(
            format: "PERF-1G-FACES: insert3kMaxMainGap=%.1fms cluster3kMaxMainGap=%.1fms newModelsFetched=%d",
            insertWait.maxGapMs,
            clusterWait.maxGapMs,
            LibraryStore.newModelsFetched - fetchedBeforeInsert
        ))
        XCTAssertLessThan(insertWait.maxGapMs, 80, "bulk face insert must stay responsive on main")
        XCTAssertLessThan(clusterWait.maxGapMs, 80, "bulk face clustering update must stay responsive on main")

        withExtendedLifetime(container) {}
    }

    /// Verifies that background `LibrarySearchIndex.warmUp` after bulk `Trip` /
    /// written-text saves does not stall the main thread with synchronous
    /// `fetchAllWritten` + `SearchIndex.update`, while still answering typing
    /// (`matchingIDs`) immediately and accurately.
    func testSearchWarmUpOffloadsWrittenAndBulkRefreshOffMain() async throws {
        let storeURL: URL = folder.appending(path: "Search1G.store")
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let calendar = Calendar(identifier: .gregorian)
        let photoCount = 8_000
        let tripCount = 60

        do {
            let ctx = ModelContext(container)
            ctx.autosaveEnabled = false
            var trips: [Trip] = []
            for idx in 0..<tripCount {
                let trip = Trip(id: "s1g-trip-\(idx)", name: "Original Journey \(idx)")
                ctx.insert(trip)
                trips.append(trip)
            }
            for idx in 0..<photoCount {
                let trip = trips[idx % tripCount]
                let photo = MediaItem(
                    id: String(format: "s1g-photo-%05d", idx),
                    captureDate: base.addingTimeInterval(Double(idx) * 600),
                    tripID: trip.id
                )
                ctx.insert(photo)
                photo.trip = trip
                if idx % 40 == 0 {
                    ctx.insert(Memory(
                        id: "s1g-mem-\(idx)",
                        text: "Baseline memory \(idx)",
                        author: .me,
                        mediaItem: photo,
                        mediaID: photo.id
                    ))
                }
            }
            try ctx.save()
        }

        let store = LibraryStore()
        store.start(context: container.mainContext)
        let storeReady: Bool = await waitUntil(timeout: 60) { !store.isInitialLoadInProgress }
        XCTAssertTrue(storeReady)

        // Build full index first.
        LibrarySearchIndex.reset()
        await LibrarySearchIndex.warmUpNowForTests(store: store, people: [], context: container.mainContext, calendar: calendar)
        LibrarySearchIndex.finishReading()
        XCTAssertTrue(LibrarySearchIndex.isReady)

        // Bulk rename all 60 trips (touching all 8,000 photos) from a background context.
        let markBefore: LibraryStore.SearchSourceMark = store.searchSourceMark
        do {
            let bg = ModelContext(container)
            let trips: [Trip] = try bg.fetch(FetchDescriptor<Trip>())
            for (idx, trip) in trips.enumerated() {
                trip.name = "Renamed Expedition \(idx)"
            }
            try bg.save()
        }
        let sawMark: Bool = await waitUntil(timeout: 10) { store.searchSourceMark != markBefore }
        XCTAssertTrue(sawMark)

        // Measure synchronous main-thread cost of `warmUp` right after bulk save.
        let warmStarted: CFTimeInterval = CACurrentMediaTime()
        LibrarySearchIndex.warmUp(store: store, people: [], personIndex: [:], context: container.mainContext, calendar: calendar)
        let warmSyncMs: Double = (CACurrentMediaTime() - warmStarted) * 1_000

        // Wait for background written read + chunked slices to settle while measuring main-thread gaps.
        let settleWait = await waitMeasuringMainStall(timeout: 60) { LibrarySearchIndex.isReady }
        XCTAssertTrue(settleWait.met, "off-main written read and slices never finished")

        let foundNew: Set<String>? = LibrarySearchIndex.matchingIDs(
            query: "Expedition",
            store: store,
            people: [],
            personIndex: [:],
            context: container.mainContext,
            calendar: calendar
        )
        let foundOld: Set<String>? = LibrarySearchIndex.matchingIDs(
            query: "Original",
            store: store,
            people: [],
            personIndex: [:],
            context: container.mainContext,
            calendar: calendar
        )
        XCTAssertEqual(foundNew?.count, photoCount, "every photo must match the renamed trips")
        XCTAssertEqual(foundOld?.count ?? 0, 0, "old trip names must no longer match")

        // Also verify immediate typing while an off-main written read is in flight.
        let markBeforeTyping: LibraryStore.SearchSourceMark = store.searchSourceMark
        do {
            let bg = ModelContext(container)
            let trips: [Trip] = try bg.fetch(FetchDescriptor<Trip>())
            for (idx, trip) in trips.enumerated() {
                trip.name = "Immediate Voyage \(idx)"
            }
            try bg.save()
        }
        let sawSecondMark: Bool = await waitUntil(timeout: 10) { store.searchSourceMark != markBeforeTyping }
        XCTAssertTrue(sawSecondMark)
        LibrarySearchIndex.warmUp(store: store, people: [], personIndex: [:], context: container.mainContext, calendar: calendar)
        let immediate: Set<String>? = LibrarySearchIndex.matchingIDs(
            query: "Voyage",
            store: store,
            people: [],
            personIndex: [:],
            context: container.mainContext,
            calendar: calendar
        )
        XCTAssertEqual(immediate?.count, photoCount, "typing must cancel off-main read and answer immediately")

        print(String(
            format: "PERF-1G-SEARCH: warmUpSyncCall=%.2fms settleMaxMainGap=%.1fms settleWall=%.1fms",
            warmSyncMs,
            settleWait.maxGapMs,
            settleWait.wallMs
        ))
        XCTAssertLessThan(warmSyncMs, 20, "background warmUp must not synchronously run fetchAllWritten + SearchIndex.update on main")

        withExtendedLifetime(container) {}
    }
}
