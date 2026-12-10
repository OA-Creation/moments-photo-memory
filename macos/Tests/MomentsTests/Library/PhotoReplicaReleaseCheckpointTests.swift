import Foundation
import MomentsCore
import QuartzCore
import SwiftData
import XCTest
@testable import Moments

/// Release checkpoint for the photo replica at 50,000 synthetic photos:
/// verifies that the replica and its launch snapshot produce 100% identical
/// counts, ordering, chapter segmentation, favorites, filters, filter menus,
/// date-picker days and map stops as the direct SwiftData model path, and
/// that a corrupted or missing launch snapshot falls back cleanly to a full
/// read with zero data loss. Synthetic data in a temporary folder only.
@MainActor
final class PhotoReplicaReleaseCheckpointTests: XCTestCase {
    private static let totalPhotos = 50_000
    private let base: Date = Date(timeIntervalSince1970: 1_700_000_000)
    private var folder: URL = FileManager.default.temporaryDirectory
    private var saved: (enabled: Bool, snapshot: Bool, quiet: Double, interval: Double, check: Double, settle: Double) = (false, false, 0, 0, 0, 0)

    override func setUp() async throws {
        saved = (
            PhotoReplica.isEnabled,
            PhotoReplica.usesSnapshot,
            PhotoReplica.snapshotQuietSeconds,
            PhotoReplica.snapshotIntervalSeconds,
            PhotoReplica.snapshotCheckDelaySeconds,
            PhotoReplica.snapshotSettleSeconds
        )
        PhotoReplica.isEnabled = true
        PhotoReplica.usesSnapshot = true
        PhotoReplica.snapshotQuietSeconds = 3_600
        PhotoReplica.snapshotIntervalSeconds = 0
        PhotoReplica.snapshotCheckDelaySeconds = 3_600
        PhotoReplica.snapshotSettleSeconds = 0
        LibraryFilterOptionsCache.resetForTests()
        folder = FileManager.default.temporaryDirectory.appending(
            path: "moments-replica-50k-checkpoint-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        PagePrebuilder.shared.cancel()
        PhotoReplica.isEnabled = saved.enabled
        PhotoReplica.usesSnapshot = saved.snapshot
        PhotoReplica.snapshotQuietSeconds = saved.quiet
        PhotoReplica.snapshotIntervalSeconds = saved.interval
        PhotoReplica.snapshotCheckDelaySeconds = saved.check
        PhotoReplica.snapshotSettleSeconds = saved.settle
        LibraryFilterOptionsCache.resetForTests()
        try? FileManager.default.removeItem(at: folder)
    }

    private func waitUntil(timeout: TimeInterval = 120, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// Seeds a 50,000-photo synthetic on-disk library with hierarchical places,
    /// renamed places, chapters (trips), favorites (local and partner),
    /// written and blank memories, photo-level place overrides, tags,
    /// corrected dates, screenshots, videos, trashed photos and faces.
    private func seedLibrary(at storeURL: URL) throws -> (expectedLive: Int, expectedRegular: Int, expectedScreenshots: Int, expectedDeleted: Int, expectedFavorites: Int, expectedFaces: Int) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let context = ModelContext(container)
        context.autosaveEnabled = false

        var cities: [Place] = []
        var spots: [Place] = []
        for cityIndex in 0..<5 {
            let city = Place(id: "place-city-\(cityIndex)", name: "Synthetic City \(cityIndex)", kind: .city)
            context.insert(city)
            cities.append(city)
            let area = Place(id: "place-area-\(cityIndex)", name: "Unknown area", kind: .area, parent: city)
            context.insert(area)
            let spot = Place(id: "place-spot-\(cityIndex)", name: "Spot \(cityIndex)", kind: .spot, parent: area)
            context.insert(spot)
            spots.append(spot)
        }
        // Rename one city via local override so place-table name resolution is exercised.
        context.insert(PlaceOverride(nameOverride: "Synthetic Harbour Renamed", place: cities[1]))

        var trips: [Trip] = []
        for tripIndex in 0..<25 {
            let trip = Trip(id: "trip-\(tripIndex)", name: "Synthetic Trip \(tripIndex)")
            if tripIndex % 5 == 0 { trip.overrideName = "Synthetic Chapter Override \(tripIndex)" }
            context.insert(trip)
            trips.append(trip)
        }

        let seaTag = Tag(id: "tag-sea", displayName: "Synthetic Sea")
        let trailTag = Tag(id: "tag-trail", displayName: "Synthetic Trail")
        context.insert(seaTag)
        context.insert(trailTag)

        var expectedLive = 0
        var expectedRegular = 0
        var expectedScreenshots = 0
        var expectedDeleted = 0
        var expectedFavorites = 0
        var expectedFaces = 0

        let batchSize = 5_000
        for batchStart in stride(from: 0, to: Self.totalPhotos, by: batchSize) {
            let batchEnd: Int = min(batchStart + batchSize, Self.totalPhotos)
            autoreleasepool {
                for index in batchStart..<batchEnd {
                    let isDeleted: Bool = index % 100 == 99
                    let isScreenshot: Bool = !isDeleted && (index % 25 == 7)
                    let isVideo: Bool = !isScreenshot && (index % 37 == 3)
                    let hasCoordinates: Bool = index % 5 != 4
                    // Spread across ~3 years with clusters of timestamps so sort tie-breaking
                    // and month/chapter sections are exercised at scale.
                    let captureDate: Date? = index % 500 == 0 ? nil : base.addingTimeInterval(Double(index / 2) * 3_600)
                    let correctedDate: Date? = index % 113 == 0 ? base.addingTimeInterval(Double(index) * 1_800 - 86_400 * 30) : nil
                    let localDayKey: String? = index % 17 == 0 ? "2024-06-\(String(format: "%02d", 1 + index % 28))" : nil
                    let trip: Trip? = (index % 3 == 0) ? trips[(index / 2_000) % trips.count] : nil

                    let photo = MediaItem(
                        id: String(format: "photo-%05d", index),
                        captureDate: captureDate,
                        latitude: hasCoordinates ? 35.0 + Double(index % 40) * 0.01 : nil,
                        longitude: hasCoordinates ? 139.0 + Double(index % 30) * 0.01 : nil,
                        kind: isVideo ? .video : .photo,
                        isScreenshot: isScreenshot,
                        title: "Synthetic \(index)",
                        tripID: trip?.id,
                        localDayKey: localDayKey,
                        userCorrectedCaptureDateUTC: correctedDate
                    )
                    context.insert(photo)
                    if isDeleted {
                        photo.deletedAt = base.addingTimeInterval(Double(index))
                        expectedDeleted += 1
                    } else {
                        expectedLive += 1
                        if isScreenshot {
                            expectedScreenshots += 1
                        } else {
                            expectedRegular += 1
                        }
                    }

                    if index % 6 != 5 {
                        photo.place = (index % 2 == 0) ? spots[index % spots.count] : cities[index % cities.count]
                    }
                    if let trip {
                        photo.trip = trip
                    }
                    if index % 19 == 1 {
                        photo.timeZoneIdentifier = "Asia/Tokyo"
                        photo.localTimeZoneOffsetMinutes = 540
                    }
                    if index % 29 == 4 {
                        photo.addTag(seaTag, context: context)
                    }
                    if index % 53 == 4 {
                        photo.addTag(trailTag, context: context)
                    }
                    if index % 41 == 0 {
                        context.insert(PlaceOverride(
                            mediaID: photo.id,
                            nameOverride: index % 82 == 0 ? "Synthetic Corner \(index % 7)" : "   ",
                            mediaItem: photo
                        ))
                    }
                    if index % 10 == 1 {
                        let localFav: Bool = index % 20 == 1
                        let accountID: String = localFav ? MomentsAccount.localID : "synthetic-partner"
                        let flag: Bool = index % 40 != 21
                        context.insert(Favorite(mediaID: photo.id, accountID: accountID, isFavorite: flag, mediaItem: photo))
                        if !isDeleted && !isScreenshot && localFav && flag {
                            expectedFavorites += 1
                        }
                    }
                    if index % 31 == 5 {
                        let text: String = index % 62 == 36 ? "   " : "Synthetic memory \(index)"
                        context.insert(Memory(
                            id: "memory-\(index)",
                            text: text,
                            author: index % 93 == 5 ? .partner : .me,
                            createdAt: base.addingTimeInterval(Double(index)),
                            updatedAt: base.addingTimeInterval(Double(index)),
                            mediaItem: photo,
                            mediaID: photo.id
                        ))
                    }
                    if index % 200 == 2 {
                        context.insert(FaceObservation(
                            id: "face-\(index)",
                            mediaID: photo.id,
                            rect: (x: 0.1, y: 0.2, w: 0.25, h: 0.25),
                            embedding: Data([1, 2, 3, 4]),
                            cropData: Data([5, 6]),
                            quality: 0.75,
                            personID: index % 400 == 2 ? "person-0" : nil
                        ))
                        expectedFaces += 1
                    }
                }
            }
            try context.save()
        }

        return (expectedLive, expectedRegular, expectedScreenshots, expectedDeleted, expectedFavorites, expectedFaces)
    }

    private func regroupInput(
        items: [LibraryPhotoFacts],
        screenshots: [LibraryPhotoFacts],
        criteria: LibraryFilterCriteria,
        store: LibraryStore,
        tripNames: [String: String],
        calendar: Calendar
    ) -> LibraryRegroupEngine.Input {
        var places: [String: LibraryPlaceFacts] = [:]
        places.reserveCapacity(store.places.count)
        for place in store.places {
            places[place.id] = LibraryPlaceFacts(place: place)
        }
        return LibraryRegroupEngine.Input(
            items: items,
            screenshots: screenshots,
            scopeIDs: nil,
            criteria: criteria,
            editingItemID: nil,
            personIDsByMediaID: [:],
            searchMatches: nil,
            places: places,
            tripNames: tripNames,
            stackIndex: .empty,
            calendar: calendar
        )
    }

    private static func chaptersShape(_ result: ChaptersBuildResult) -> [String: [String]] {
        var shape: [String: [String]] = [:]
        for trip in result.document.trips {
            shape["shelf:" + trip.id + ":" + trip.name] = trip.orderedItems.map(\.id)
        }
        for (id, trip) in result.chapterDocs {
            shape["chapter:" + id + ":" + trip.name] = trip.orderedItems.map(\.id)
        }
        return shape
    }

    /// Compares counts, ordering, chapter segmentation, favorites/filters,
    /// filter menus, date-picker days and map stops between a replica/snapshot
    /// store and a replica-off model store at 50,000 photos.
    private func assertFullConsistency(
        replicaStore: LibraryStore,
        replicaContext: ModelContext,
        modelStore: LibraryStore,
        modelContext: ModelContext,
        expectedFavorites: Int,
        label: String
    ) async throws {
        let calendar: Calendar = .current

        // 1. Hub counts and ordering.
        XCTAssertEqual(replicaStore.items.count, modelStore.items.count, "\(label): live count")
        XCTAssertEqual(replicaStore.regularItems.count, modelStore.regularItems.count, "\(label): regular count")
        XCTAssertEqual(replicaStore.screenshotItems.count, modelStore.screenshotItems.count, "\(label): screenshot count")
        XCTAssertEqual(replicaStore.deletedItems.count, modelStore.deletedItems.count, "\(label): deleted count")
        XCTAssertEqual(replicaStore.itemIDs, modelStore.itemIDs, "\(label): live order")
        XCTAssertEqual(replicaStore.regularIDs, modelStore.regularIDs, "\(label): regular order")
        XCTAssertEqual(replicaStore.screenshotIDs, modelStore.screenshotIDs, "\(label): screenshot order")
        XCTAssertEqual(replicaStore.deletedItems.map(\.id), modelStore.deletedItems.map(\.id), "\(label): deleted order")

        // 2. Chapters segmentation & ordering (ChaptersPhotoSource + TripsScreen.build).
        let replicaInputs: ChaptersBuildInputs? = await TripsScreen.buildInputsFromReplica(
            key: 1,
            store: replicaStore,
            context: replicaContext,
            calendar: calendar,
            waitForCurrent: .zero
        )
        XCTAssertEqual(ChaptersPhotoSource.lastAnswered, true, "\(label): chapters answered from replica")
        let unwrappedReplicaInputs: ChaptersBuildInputs = try XCTUnwrap(replicaInputs, "\(label): replica chapter inputs")
        let modelInputs: ChaptersBuildInputs = TripsScreen.buildInputs(
            key: 2,
            store: modelStore,
            rows: TripsScreen.chaptersRows(context: modelContext),
            calendar: calendar
        )
        XCTAssertEqual(unwrappedReplicaInputs.sourceItems, modelInputs.sourceItems, "\(label): chapter source items")
        let shownIDs: Set<String> = Set(modelInputs.sourceItems.map(\.id))
        XCTAssertEqual(unwrappedReplicaInputs.sourceTrips.count, modelInputs.sourceTrips.count, "\(label): trip count")
        for (lhs, rhs) in zip(unwrappedReplicaInputs.sourceTrips, modelInputs.sourceTrips) {
            XCTAssertEqual(lhs.id, rhs.id, "\(label): trip id")
            XCTAssertEqual(lhs.name, rhs.name, "\(label): trip name")
            XCTAssertEqual(Set(lhs.itemIDs), Set(rhs.itemIDs).intersection(shownIDs), "\(label): trip photos for \(lhs.id)")
        }
        let replicaChapters: ChaptersBuildResult = await TripsScreen.build(unwrappedReplicaInputs)
        let modelChapters: ChaptersBuildResult = await TripsScreen.build(modelInputs)
        XCTAssertEqual(Self.chaptersShape(replicaChapters), Self.chaptersShape(modelChapters), "\(label): built chapters")
        XCTAssertFalse(replicaChapters.document.trips.isEmpty, "\(label): built chapters non-empty")

        // 3. Library grouping, sorting, favorites & filters (LibraryPhotoFactsCache + LibraryRegroupEngine).
        let trips: [Trip] = try replicaContext.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\.id)]))
        let memories: [Memory] = try replicaContext.fetch(FetchDescriptor<Memory>())
        let overrides: [Moments.PlaceOverride] = try replicaContext.fetch(FetchDescriptor<Moments.PlaceOverride>())
        var tripNames: [String: String] = [:]
        for trip in trips where tripNames[trip.id] == nil { tripNames[trip.id] = trip.effectiveName }

        let factsCache = LibraryPhotoFactsCache()
        let factsTuple = try XCTUnwrap(
            factsCache.factsNow(store: replicaStore, memories: memories, overrides: overrides, favoritesMatter: true),
            "\(label): facts from replica"
        )
        XCTAssertEqual(
            factsCache.readFromRecordsCount,
            replicaStore.regularIDs.count + replicaStore.screenshotIDs.count,
            "\(label): every photo fact came from replica records"
        )

        let filterCases: [(name: String, criteria: LibraryFilterCriteria)] = [
            ("default", .default),
            ("favorites", LibraryFilterCriteria(favoritesOnly: true)),
            ("hasMemory", LibraryFilterCriteria(memoryFilter: .hasMemory)),
            ("place", LibraryFilterCriteria(placeID: "place-city-0")),
            ("trip", LibraryFilterCriteria(tripKey: "trip-0")),
            ("videos", LibraryFilterCriteria(mediaType: .video)),
            ("favoritesAndMemory", LibraryFilterCriteria(favoritesOnly: true, memoryFilter: .hasMemory))
        ]
        for testCase in filterCases {
            let input: LibraryRegroupEngine.Input = regroupInput(
                items: factsTuple.regular,
                screenshots: factsTuple.screenshots,
                criteria: testCase.criteria,
                store: replicaStore,
                tripNames: tripNames,
                calendar: calendar
            )
            let replicaOutput: LibraryRegroupEngine.Output = try XCTUnwrap(
                LibraryRegroupEngine.run(input),
                "\(label): regroup \(testCase.name)"
            )
            let modelPasses = LibraryFilterEngine.regroupPasses(
                scopedItems: modelStore.regularItems,
                allItems: modelStore.items,
                hasScope: false,
                criteria: testCase.criteria,
                editingItemID: nil,
                personIDsByMediaID: [:],
                searchMatches: nil
            )
            let modelSections: [LibrarySection] = LibraryFilterEngine.sections(
                forVisibleItems: modelPasses.visible,
                by: .story,
                sortOrder: .newestFirst
            )
            XCTAssertEqual(replicaOutput.filteredIDs, Set(modelPasses.filtered.map(\.id)), "\(label): filteredIDs (\(testCase.name))")
            XCTAssertEqual(replicaOutput.visibleIDs, modelPasses.visible.map(\.id), "\(label): visibleIDs order (\(testCase.name))")
            XCTAssertEqual(replicaOutput.publishedIDs, modelPasses.publishedIDs, "\(label): publishedIDs (\(testCase.name))")
            XCTAssertEqual(
                replicaOutput.unfolded.map(\.id),
                modelSections.map(\.id),
                "\(label): section ids (\(testCase.name))"
            )
            XCTAssertEqual(
                replicaOutput.unfolded.map(\.itemIDs),
                modelSections.map(\.itemIDs),
                "\(label): section itemIDs (\(testCase.name))"
            )
            if testCase.name == "favorites" {
                XCTAssertEqual(replicaOutput.filteredIDs.count, expectedFavorites, "\(label): favorites count")
            }
        }

        // 4. Filter menus & date-picker days.
        LibraryFilterOptionsCache.resetForTests()
        let replicaOptions: LibraryFilterOptionSet = LibraryFilterOptionsCache.options(
            store: replicaStore,
            trips: trips,
            key: 101,
            sourceKey: 101
        )
        LibraryFilterOptionsCache.resetForTests()
        let modelOptions: LibraryFilterOptionSet = LibraryFilterOptionsCache.options(
            for: modelStore.regularItems,
            key: 102,
            sourceKey: 102
        )
        XCTAssertEqual(replicaOptions, modelOptions, "\(label): filter options")

        LibraryFilterOptionsCache.resetForTests()
        let replicaDays: Set<Date> = LibraryFilterOptionsCache.photoDays(store: replicaStore)
        let currentCalendar: Calendar = .current
        let modelDays: Set<Date> = Set(
            modelStore.regularItems.compactMap { (item: MediaItem) -> Date? in
                item.effectiveCaptureDate.map(currentCalendar.startOfDay(for:))
            }
        )
        XCTAssertEqual(replicaDays, modelDays, "\(label): date-picker days")

        // 5. Map photo source (snapshot vs models).
        let replicaMapRead: [MapPhotoFacts]? = await MapPhotoSource.facts(from: replicaStore, waitForCurrent: .zero)
        let replicaMapFacts: [MapPhotoFacts] = try XCTUnwrap(replicaMapRead, "\(label): map facts from replica")
        XCTAssertEqual(MapPhotoSource.lastPath, .snapshot, "\(label): map used replica snapshot")
        let modelMapRead: [MapPhotoFacts]? = await MapPhotoSource.facts(from: modelStore, waitForCurrent: .zero)
        let modelMapFacts: [MapPhotoFacts] = try XCTUnwrap(modelMapRead, "\(label): map facts from models")
        XCTAssertEqual(MapPhotoSource.lastPath, .models, "\(label): map baseline used models")
        XCTAssertEqual(replicaMapFacts, modelMapFacts, "\(label): map facts match")
        let replicaOrdered: [MapPhotoFacts] = MapPhotoStops.ordered(replicaMapFacts, visibleIDs: nil)
        let modelOrdered: [MapPhotoFacts] = MapPhotoStops.ordered(modelMapFacts, visibleIDs: nil)
        XCTAssertEqual(
            MapPhotoStops.stops(replicaOrdered, manualCoordinates: [:]),
            MapPhotoStops.stops(modelOrdered, manualCoordinates: [:]),
            "\(label): map stops match"
        )
        XCTAssertEqual(
            MapPhotoStops.footprintStops(replicaOrdered, manualCoordinates: [:]),
            MapPhotoStops.footprintStops(modelOrdered, manualCoordinates: [:]),
            "\(label): footprint stops match"
        )
    }

    func testFiftyThousandPhotoReplicaAndLaunchSnapshotMatchModelsAndRecoverLosslessly() async throws {
        let totalStarted: CFTimeInterval = CACurrentMediaTime()
        let storeURL: URL = folder.appending(path: "Moments.store")
        let snapshotFileURL: URL = URL(fileURLWithPath: storeURL.path + ".replica")

        let seedStarted: CFTimeInterval = CACurrentMediaTime()
        let counts = try seedLibrary(at: storeURL)
        let seedSeconds: Double = CACurrentMediaTime() - seedStarted
        XCTAssertEqual(counts.expectedLive + counts.expectedDeleted, Self.totalPhotos)

        // Baseline model-only store (PhotoReplica off).
        PhotoReplica.isEnabled = false
        let modelContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let modelStore = LibraryStore()
        modelStore.start(context: modelContainer.mainContext)
        XCTAssertFalse(modelStore.photoReplica.isReady)
        XCTAssertEqual(modelStore.items.count, counts.expectedLive)
        XCTAssertEqual(modelStore.regularItems.count, counts.expectedRegular)
        XCTAssertEqual(modelStore.screenshotItems.count, counts.expectedScreenshots)
        XCTAssertEqual(modelStore.deletedItems.count, counts.expectedDeleted)

        // Phase 1: First launch with PhotoReplica on (full read + write launch snapshot).
        PhotoReplica.isEnabled = true
        let firstContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let firstStore = LibraryStore()
        let fullReadStarted: CFTimeInterval = CACurrentMediaTime()
        firstStore.start(context: firstContainer.mainContext)
        let firstReady: Bool = await waitUntil(timeout: 120) { () -> Bool in firstStore.photoReplica.isCurrent }
        let fullReadSeconds: Double = CACurrentMediaTime() - fullReadStarted
        XCTAssertTrue(firstReady, "50k replica full read never completed")
        XCTAssertEqual(firstStore.photoReplica.fullReads, 1)
        let fullTables: ReplicaTables = try XCTUnwrap(firstStore.photoReplica.snapshot()?.tables)
        XCTAssertEqual(fullTables.recordByRow.count, Self.totalPhotos)
        XCTAssertEqual(fullTables.faceByRow.count, counts.expectedFaces)

        let writeStarted: CFTimeInterval = CACurrentMediaTime()
        let wroteSnapshot: Bool = await firstStore.photoReplica.writeSnapshotNow()
        let writeSeconds: Double = CACurrentMediaTime() - writeStarted
        XCTAssertTrue(wroteSnapshot, "50k snapshot write failed: \(firstStore.photoReplica.lastSnapshotWriteFailure ?? "")")
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotFileURL.path))

        // Phase 2: Cold launch from the 50k launch snapshot + full consistency check BEFORE any full read.
        PhotoReplica.snapshotCheckDelaySeconds = 3_600
        let snapshotContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let snapshotStore = LibraryStore()
        let snapshotLoadStarted: CFTimeInterval = CACurrentMediaTime()
        snapshotStore.start(context: snapshotContainer.mainContext)
        let snapshotLoaded: Bool = await waitUntil(timeout: 60) { () -> Bool in
            snapshotStore.photoReplica.snapshotsRead == 1 && snapshotStore.photoReplica.photosAreCurrent
        }
        let snapshotLoadSeconds: Double = CACurrentMediaTime() - snapshotLoadStarted
        XCTAssertTrue(
            snapshotLoaded,
            "50k snapshot did not load: \(snapshotStore.photoReplica.lastSnapshotDropReason ?? "none") \(snapshotStore.photoReplica.lastSnapshotDropDetail ?? "")"
        )
        XCTAssertEqual(snapshotStore.photoReplica.snapshotsDropped, 0)
        XCTAssertEqual(snapshotStore.photoReplica.fullReads, 0, "snapshot must answer before any full read")

        // Verify all 50,000 photo records decoded from the snapshot match full-read records.
        var snapshotRecordMatches = 0
        for (_, fullRecord) in fullTables.recordByRow {
            if fullRecord.isDeleted {
                XCTAssertNil(snapshotStore.photoReplica.record(for: fullRecord.id))
            } else {
                let fromSnapshot: PhotoRecord = try XCTUnwrap(
                    snapshotStore.photoReplica.record(for: fullRecord.id),
                    "missing snapshot record for \(fullRecord.id)"
                )
                XCTAssertTrue(fromSnapshot.sameValuesApartFromRows(as: fullRecord), "record mismatch for \(fullRecord.id)")
                snapshotRecordMatches += 1
            }
        }
        XCTAssertEqual(snapshotRecordMatches, counts.expectedLive)

        let compareStarted: CFTimeInterval = CACurrentMediaTime()
        try await assertFullConsistency(
            replicaStore: snapshotStore,
            replicaContext: snapshotContainer.mainContext,
            modelStore: modelStore,
            modelContext: modelContainer.mainContext,
            expectedFavorites: counts.expectedFavorites,
            label: "50k launch snapshot"
        )
        let compareSeconds: Double = CACurrentMediaTime() - compareStarted
        XCTAssertEqual(snapshotStore.photoReplica.fullReads, 0, "entire 50k comparison ran purely from the launch snapshot")

        // Phase 2b: Cold launch with the scheduled background check enabled -> verifies 0 discrepancies and loads faces.
        PhotoReplica.snapshotCheckDelaySeconds = 0.2
        let checkedContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let checkedReplica = PhotoReplica()
        checkedReplica.start(container: checkedContainer)
        let checkedLoaded: Bool = await waitUntil(timeout: 60) { () -> Bool in checkedReplica.snapshotsRead == 1 }
        XCTAssertTrue(checkedLoaded, "50k snapshot check launch failed to load snapshot")
        let generationBeforeCheck: Int = checkedReplica.generation
        let checkDone: Bool = await waitUntil(timeout: 120) { () -> Bool in checkedReplica.isCurrent }
        XCTAssertTrue(checkDone, "background check full read never finished")
        XCTAssertEqual(checkedReplica.fullReads, 1)
        XCTAssertEqual(checkedReplica.changes(since: generationBeforeCheck)?.photoIDs, [], "background check found snapshot differences")
        XCTAssertEqual(checkedReplica.snapshot()?.tables.faceByRow.count, counts.expectedFaces)

        // Phase 3: Corrupted snapshot file -> dropped, removed, rebuilt via full read without data loss.
        PhotoReplica.snapshotCheckDelaySeconds = 3_600
        try Data("corrupted-replica-snapshot-bytes".utf8).write(to: snapshotFileURL, options: .atomic)
        let corruptedContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let corruptedStore = LibraryStore()
        corruptedStore.start(context: corruptedContainer.mainContext)
        let recoveredFromCorruption: Bool = await waitUntil(timeout: 120) { () -> Bool in corruptedStore.photoReplica.isCurrent }
        XCTAssertTrue(recoveredFromCorruption, "replica did not recover from corrupted snapshot")
        XCTAssertEqual(corruptedStore.photoReplica.snapshotsRead, 0)
        XCTAssertEqual(corruptedStore.photoReplica.snapshotsDropped, 1)
        XCTAssertEqual(corruptedStore.photoReplica.lastSnapshotDropReason, "unreadable")
        XCTAssertEqual(corruptedStore.photoReplica.fullReads, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotFileURL.path), "corrupted snapshot file must be removed")
        XCTAssertEqual(corruptedStore.photoReplica.snapshot()?.tables.recordByRow.count, Self.totalPhotos)
        XCTAssertEqual(corruptedStore.items.count, counts.expectedLive)
        XCTAssertEqual(corruptedStore.deletedItems.count, counts.expectedDeleted)
        try await assertFullConsistency(
            replicaStore: corruptedStore,
            replicaContext: corruptedContainer.mainContext,
            modelStore: modelStore,
            modelContext: modelContainer.mainContext,
            expectedFavorites: counts.expectedFavorites,
            label: "50k corrupted snapshot fallback"
        )

        // Phase 4: Missing snapshot file -> direct full read fallback without data loss.
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotFileURL.path))
        let missingContainer: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        let missingStore = LibraryStore()
        missingStore.start(context: missingContainer.mainContext)
        let recoveredFromMissing: Bool = await waitUntil(timeout: 120) { () -> Bool in missingStore.photoReplica.isCurrent }
        XCTAssertTrue(recoveredFromMissing, "replica did not build when snapshot file is missing")
        XCTAssertEqual(missingStore.photoReplica.snapshotsRead, 0)
        XCTAssertEqual(missingStore.photoReplica.snapshotsDropped, 0)
        XCTAssertEqual(missingStore.photoReplica.fullReads, 1)
        XCTAssertEqual(missingStore.photoReplica.snapshot()?.tables.recordByRow.count, Self.totalPhotos)
        XCTAssertEqual(missingStore.items.count, counts.expectedLive)
        XCTAssertEqual(missingStore.regularItems.count, counts.expectedRegular)
        XCTAssertEqual(missingStore.screenshotItems.count, counts.expectedScreenshots)
        XCTAssertEqual(missingStore.deletedItems.count, counts.expectedDeleted)

        let totalSeconds: Double = CACurrentMediaTime() - totalStarted
        print(String(
            format: "REPLICA-50K-CHECKPOINT: total=%.2fs seed=%.2fs fullRead=%.2fs snapshotWrite=%.2fs snapshotLoad=%.2fs compare=%.2fs",
            totalSeconds, seedSeconds, fullReadSeconds, writeSeconds, snapshotLoadSeconds, compareSeconds
        ))

        withExtendedLifetime(modelContainer) {}
        withExtendedLifetime(firstContainer) {}
        withExtendedLifetime(snapshotContainer) {}
        withExtendedLifetime(checkedContainer) {}
        withExtendedLifetime(corruptedContainer) {}
        withExtendedLifetime(missingContainer) {}
    }
}
