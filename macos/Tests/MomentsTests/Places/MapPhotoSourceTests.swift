import AppKit
import Foundation
import SwiftData
import SwiftUI
import XCTest
@testable import Moments
import MomentsCore

/// The map reads its photos from the replica's records and gives the same
/// pins and footprints the models give, before and after saves, and while a
/// changed photo waits to be read again. Synthetic data, in-memory stores.
@MainActor
final class MapPhotoSourceTests: XCTestCase {
    private let base: Date = Date(timeIntervalSince1970: 1_715_947_200)
    private var container: ModelContainer?
    private var wasEnabled: Bool = false

    override func setUp() async throws {
        wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        MapPhotoSource.sliceSize = 2_000
        PhotoReplica.isEnabled = wasEnabled
        container = nil
    }

    private func makeStore() throws -> (LibraryStore, ModelContext) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        for index in 0..<300 {
            // Same hour for runs of three, so ties fall to the id; some
            // undated, some without a place, some with a corrected date,
            // some screenshots (which stay off the map).
            let hasPlace: Bool = index % 4 != 3
            let photo: MediaItem = MediaItem(
                id: "photo-\(String(format: "%03d", 299 - index))",
                captureDate: index % 17 == 0 ? nil : base.addingTimeInterval(Double(index / 3) * 3_600),
                latitude: hasPlace ? 0.001 * Double(index % 40) : nil,
                longitude: hasPlace ? 0.002 * Double(index % 25) : nil,
                isScreenshot: index % 29 == 5,
                userCorrectedCaptureDateUTC: index % 11 == 0 ? base.addingTimeInterval(-86_400 * Double(index)) : nil
            )
            context.insert(photo)
        }
        try context.save()
        let store: LibraryStore = LibraryStore()
        store.start(context: context)
        return (store, context)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The map's stops and footprints from the store's photos both ways: the
    /// models (as the map read them before) and `MapPhotoSource`.
    private func assertSameAsModels(
        _ store: LibraryStore,
        _ label: String,
        path: MapPhotoSource.Path,
        waitForCurrent: Duration = .zero,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let models: [MediaItem] = store.regularItems
        XCTAssertFalse(models.isEmpty, label, file: file, line: line)
        let read: [MapPhotoFacts]? = await MapPhotoSource.facts(from: store, waitForCurrent: waitForCurrent)
        XCTAssertEqual(MapPhotoSource.lastPath, path, label, file: file, line: line)
        let facts: [MapPhotoFacts] = try XCTUnwrap(read, label, file: file, line: line)
        XCTAssertEqual(facts, models.map(MapPhotoFacts.init(item:)), label, file: file, line: line)
        let manual: [String: GeoPoint] = [models[1].id: GeoPoint(latitude: 0.3, longitude: 0.3)]
        let scopes: [Set<String>?] = [nil, Set(models.prefix(40).map(\.id)), []]
        for scope in scopes {
            let ordered: [MapPhotoFacts] = MapPhotoStops.ordered(facts, visibleIDs: scope)
            XCTAssertEqual(
                MapPhotoStops.stops(ordered, manualCoordinates: manual),
                Self.oldStops(models, visibleItemIDs: scope, manualCoordinates: manual),
                label, file: file, line: line
            )
            XCTAssertEqual(
                MapPhotoStops.footprintStops(ordered, manualCoordinates: manual),
                Self.oldFootprints(models, visibleItemIDs: scope, manualCoordinates: manual),
                label, file: file, line: line
            )
            XCTAssertEqual(
                PlacesViewModel().photoStops(from: models, visibleItemIDs: scope, manualCoordinates: manual),
                Self.oldStops(models, visibleItemIDs: scope, manualCoordinates: manual),
                label, file: file, line: line
            )
            XCTAssertEqual(
                FootprintsCalculator.input(from: models, visibleItemIDs: scope, manualCoordinates: manual).stops,
                Self.oldFootprints(models, visibleItemIDs: scope, manualCoordinates: manual),
                label, file: file, line: line
            )
        }
    }

    func testRecordsGiveTheSameStopsAsModels() async throws {
        let (store, context) = try makeStore()
        let ready: Bool = await waitUntil { store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        XCTAssertNotNil(store.photoReplica.snapshot())
        try await assertSameAsModels(store, "first read", path: .snapshot)

        // A moved photo, a corrected date, a place taken away: right after
        // the save (records waiting, models read for those) and once read.
        let models: [MediaItem] = store.regularItems
        models[3].latitude = 0.25
        models[3].longitude = 0.25
        models[7].userCorrectedCaptureDateUTC = base.addingTimeInterval(-1)
        models[9].latitude = nil
        models[9].longitude = nil
        try context.save()
        XCTAssertNil(store.photoReplica.record(for: models[3].id))
        try await assertSameAsModels(store, "save waiting", path: .records)
        let caughtUp: Bool = await waitUntil { store.photoReplica.isCurrent }
        XCTAssertTrue(caughtUp)
        try await assertSameAsModels(store, "save read", path: .snapshot)

        // Right after another save, the map waits for the records to catch
        // up instead of reading them one by one on the main thread.
        store.regularItems[5].latitude = 0.125
        try context.save()
        XCTAssertFalse(store.photoReplica.photosAreCurrent)
        try await assertSameAsModels(store, "waited for the save", path: .snapshot, waitForCurrent: .seconds(5))

        // Faces waiting to be read (a face scan) do not hold the photos back:
        // a face's read is held in flight while the map reads.
        let heldBefore: Int = store.photoReplica.heldReads
        store.photoReplica.holdsReads = true
        defer { store.photoReplica.holdsReads = false }
        context.insert(FaceObservation(
            id: "face-map",
            mediaID: models[4].id,
            rect: (x: 0.1, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data([1, 2, 3]),
            cropData: Data([4, 5]),
            quality: 0.5,
            personID: nil
        ))
        try context.save()
        let held: Bool = await waitUntil { store.photoReplica.heldReads > heldBefore }
        XCTAssertTrue(held)
        XCTAssertFalse(store.photoReplica.isCurrent)
        XCTAssertTrue(store.photoReplica.photosAreCurrent)
        try await assertSameAsModels(store, "faces waiting", path: .snapshot)
    }

    /// Two live rows with one string id have no record (the replica answers
    /// for neither): each is read from its own model, as the map always did.
    func testTwoRowsWithOneIdAreEachReadFromTheirModel() async throws {
        let (store, context) = try makeStore()
        context.insert(MediaItem(id: "photo-001", captureDate: base.addingTimeInterval(-60), latitude: 0.4, longitude: 0.4))
        try context.save()
        let ready: Bool = await waitUntil { store.photoReplica.isCurrent && store.regularIDs.filter { $0 == "photo-001" }.count == 2 }
        XCTAssertTrue(ready)
        try await assertSameAsModels(store, "duplicate id, snapshot", path: .snapshot)
        store.regularItems[0].latitude = 0.05
        try context.save()
        try await assertSameAsModels(store, "duplicate id, records", path: .records)
    }

    /// Read in many small slices, with a yield between: the same facts, in
    /// the same order, on both main-thread paths.
    func testSlicedReadsGiveTheSameFacts() async throws {
        MapPhotoSource.sliceSize = 7
        let (store, context) = try makeStore()
        let ready: Bool = await waitUntil { store.photoReplica.isCurrent }
        XCTAssertTrue(ready)
        // The save's read held in flight, and the store done with the save
        // (a read that yields gives up when the store's revision moves).
        let revision: Int = store.revision
        store.photoReplica.holdsReads = true
        defer { store.photoReplica.holdsReads = false }
        store.regularItems[2].latitude = 0.33
        try context.save()
        let applied: Bool = await waitUntil { store.revision != revision }
        XCTAssertTrue(applied)
        XCTAssertFalse(store.photoReplica.photosAreCurrent)
        try await assertSameAsModels(store, "sliced, records", path: .records)
        store.photoReplica.holdsReads = false
        PhotoReplica.isEnabled = false
        let (offStore, _) = try makeStore()
        try await assertSameAsModels(offStore, "sliced, models", path: .models)
    }

    func testWithTheReplicaOffTheModelsAreRead() async throws {
        PhotoReplica.isEnabled = false
        let (store, _) = try makeStore()
        XCTAssertFalse(store.photoReplica.isReady)
        try await assertSameAsModels(store, "replica off", path: .models)
    }

    func testManualLocationIndexReadsOffMainActorAndMatchesMainContext() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        context.insert(PlaceOverride(
            id: "ov-coord",
            mediaID: "photo-1",
            latitude: 31.63,
            longitude: -7.98
        ))
        context.insert(PlaceOverride(
            id: "ov-name-only",
            placeID: "place-2",
            mediaID: "photo-2"
        ))
        context.insert(PlaceOverride(
            id: "ov-no-media",
            latitude: 12.34,
            longitude: 56.78
        ))
        try context.save()

        let mainResult = ManualLocationIndex.coordinates(in: context)
        let backgroundResult = await Task.detached(priority: .userInitiated) {
            ManualLocationIndex.coordinates(in: container)
        }.value

        XCTAssertEqual(backgroundResult, mainResult)
        XCTAssertEqual(backgroundResult.count, 1)
        XCTAssertEqual(backgroundResult["photo-1"], GeoPoint(latitude: 31.63, longitude: -7.98))
    }

    func testBuildPlaceIndexOffMainActorMatchesMainActorPlacesIndex() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        let city = Place(id: "city-1", name: "Synthetic City", kind: .city, latitude: 35.68, longitude: 139.76)
        let spot = Place(id: "spot-1", name: "Synthetic Garden", kind: .spot, latitude: 35.681, longitude: 139.761, parent: city)
        let unlocated = Place(id: "spot-none", name: "No Coords", kind: .spot)
        [city, spot, unlocated].forEach(context.insert)
        context.insert(PlaceOverride(
            id: "ov-rename-spot",
            placeID: spot.id,
            nameOverride: "Renamed Garden",
            place: spot
        ))
        try context.save()

        let expected = NearestPlaceIndex(places: [city, spot, unlocated])
        let built = await Task.detached(priority: .userInitiated) {
            MapScreen.buildPlaceIndex(in: container)
        }.value

        let probe = GeoPoint(latitude: 35.6812, longitude: 139.7612)
        XCTAssertEqual(built.nearestName(to: probe, within: 1_500), expected.nearestName(to: probe, within: 1_500))
        XCTAssertEqual(built.nearestName(to: probe, within: 1_500), "Renamed Garden")
        XCTAssertNil(built.nearestName(to: GeoPoint(latitude: 0, longitude: 0), within: 1_500))
    }

    func testBuildWritebackAndManualRefreshRejectStaleVersionsAndScheduleOverrideCatchUp() {
        let baseVersion = MapScreen.MapStoreVersion(serial: 2, revision: 10, placeRevision: 4, overridesRevision: 7)

        // Exact version match caches manual coordinates only when freshly read.
        XCTAssertEqual(
            MapScreen.buildWritebackDecision(captured: baseVersion, current: baseVersion, usedCachedManualPoints: false),
            MapScreen.MapBuildWritebackDecision(
                shouldApplySnapshot: true,
                shouldCacheManualCoordinates: true,
                shouldScheduleManualRefresh: false
            )
        )
        XCTAssertEqual(
            MapScreen.buildWritebackDecision(captured: baseVersion, current: baseVersion, usedCachedManualPoints: true),
            MapScreen.MapBuildWritebackDecision(
                shouldApplySnapshot: true,
                shouldCacheManualCoordinates: false,
                shouldScheduleManualRefresh: false
            )
        )

        // Override-only bump during initial load or rebuild must not overwrite newer
        // overrides and must trigger a follow-up refresh even if manual cache was nil.
        let newerOverrides = MapScreen.MapStoreVersion(serial: 2, revision: 10, placeRevision: 4, overridesRevision: 8)
        XCTAssertEqual(
            MapScreen.buildWritebackDecision(captured: baseVersion, current: newerOverrides, usedCachedManualPoints: false),
            MapScreen.MapBuildWritebackDecision(
                shouldApplySnapshot: true,
                shouldCacheManualCoordinates: false,
                shouldScheduleManualRefresh: true
            )
        )

        // Stale serial, revision, or placeRevision must reject snapshot and cache writebacks.
        for staleCurrent in [
            MapScreen.MapStoreVersion(serial: 3, revision: 10, placeRevision: 4, overridesRevision: 7),
            MapScreen.MapStoreVersion(serial: 2, revision: 11, placeRevision: 4, overridesRevision: 7),
            MapScreen.MapStoreVersion(serial: 2, revision: 10, placeRevision: 5, overridesRevision: 7)
        ] {
            XCTAssertEqual(
                MapScreen.buildWritebackDecision(captured: baseVersion, current: staleCurrent, usedCachedManualPoints: false),
                MapScreen.MapBuildWritebackDecision(
                    shouldApplySnapshot: false,
                    shouldCacheManualCoordinates: false,
                    shouldScheduleManualRefresh: false
                )
            )
        }

        // Manual refresh accepts only when serial, revision, and overridesRevision all match.
        XCTAssertTrue(MapScreen.shouldAcceptManualRefresh(captured: baseVersion, current: baseVersion))
        XCTAssertFalse(MapScreen.shouldAcceptManualRefresh(
            captured: baseVersion,
            current: MapScreen.MapStoreVersion(serial: 3, revision: 10, placeRevision: 4, overridesRevision: 7)
        ))
        XCTAssertFalse(MapScreen.shouldAcceptManualRefresh(
            captured: baseVersion,
            current: MapScreen.MapStoreVersion(serial: 2, revision: 11, placeRevision: 4, overridesRevision: 7)
        ))
        XCTAssertFalse(MapScreen.shouldAcceptManualRefresh(
            captured: baseVersion,
            current: MapScreen.MapStoreVersion(serial: 2, revision: 10, placeRevision: 4, overridesRevision: 8)
        ))
    }

    func testBottomStripScrollStateResetsOnCloseReopenAndClusterSwitch() {
        var state = MapStripScrollState()
        state.open(clusterID: "cluster-A")
        XCTAssertEqual(state.anchorIndex, 0)
        XCTAssertTrue(state.isPreviousDisabled)
        XCTAssertFalse(state.isNextDisabled(itemCount: 8))

        // Step forward twice (0 -> 3 -> 4) to the end of an 8-photo strip.
        XCTAssertEqual(state.step(by: 3, itemCount: 8), 6)
        XCTAssertEqual(state.anchorIndex, 3)
        XCTAssertFalse(state.isPreviousDisabled)
        XCTAssertFalse(state.isNextDisabled(itemCount: 8))

        XCTAssertEqual(state.step(by: 3, itemCount: 8), 7)
        XCTAssertEqual(state.anchorIndex, 4)
        XCTAssertTrue(state.isNextDisabled(itemCount: 8))

        // Closing and reopening the same cluster must reset anchor to 0 so Next works again.
        state.close()
        XCTAssertNil(state.clusterID)
        XCTAssertEqual(state.anchorIndex, 0)
        state.open(clusterID: "cluster-A")
        XCTAssertEqual(state.anchorIndex, 0)
        XCTAssertTrue(state.isPreviousDisabled)
        XCTAssertFalse(state.isNextDisabled(itemCount: 8))

        // Stepping forward and switching directly to another cluster also resets to 0.
        XCTAssertEqual(state.step(by: 3, itemCount: 8), 6)
        XCTAssertEqual(state.anchorIndex, 3)
        state.open(clusterID: "cluster-B")
        XCTAssertEqual(state.anchorIndex, 0)
        XCTAssertTrue(state.isPreviousDisabled)
        XCTAssertFalse(state.isNextDisabled(itemCount: 6))

        // Shrinking itemCount clamps the anchor cleanly without going negative.
        XCTAssertEqual(state.step(by: 3, itemCount: 8), 6)
        state.clamp(itemCount: 5)
        XCTAssertEqual(state.anchorIndex, 1)
    }

    func testMapStripPhotoButtonHidesVisibleDateTextFromVoiceOver() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let item = MediaItem(id: "strip-vo-1", captureDate: base)
        context.insert(item)
        try context.save()

        // The ZStack label speaks the capture date once.
        let cardLabel = MapScreen.stripCardAccessibilityLabel(kind: item.kind, captureDate: item.effectiveCaptureDate)
        XCTAssertEqual(cardLabel.components(separatedBy: "2024").count - 1, 1)

        // Compare the `AccessibilityAttachmentModifier` attached to `dateCaptionView`
        // directly against reference `.accessibilityHidden(true)` / `(false)` views
        // so removing or toggling `.accessibilityHidden(true)` fails immediately.
        func normalizedAccessibilityModifierDump(_ view: Any) -> String? {
            func findModifier(_ value: Any, depth: Int = 0) -> Any? {
                guard depth < 12 else { return nil }
                if String(reflecting: type(of: value)) == "SwiftUI.AccessibilityAttachmentModifier" {
                    return value
                }
                for child in Mirror(reflecting: value).children {
                    if let found = findModifier(child.value, depth: depth + 1) { return found }
                }
                return nil
            }
            guard let modifier = findModifier(view) else { return nil }
            var text = ""
            dump(modifier, to: &text)
            // Strip object-identity `#N` counters and anonymous context pointers so structural equality is deterministic.
            return text
                .replacingOccurrences(of: #" #\d+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\$[0-9a-fA-F]+"#, with: "$ADDR", options: .regularExpression)
        }

        let actual = normalizedAccessibilityModifierDump(
            MapStripPhotoButton.dateCaptionView(for: item.effectiveCaptureDate, isHovered: false)
        )
        let expectedHidden = try XCTUnwrap(normalizedAccessibilityModifierDump(Text("ref").accessibilityHidden(true)))
        let expectedVisible = try XCTUnwrap(normalizedAccessibilityModifierDump(Text("ref").accessibilityHidden(false)))
        XCTAssertNotEqual(expectedHidden, expectedVisible)
        XCTAssertEqual(
            actual,
            expectedHidden,
            "MapStripPhotoButton.dateCaptionView must apply .accessibilityHidden(true) to avoid VoiceOver reading the date twice"
        )
    }

    func testMapScreenPolishHelpersCoverFilteredEmptyStateLabelsAndStripSteps() {
        XCTAssertFalse(MapScreen.hasFilteredEmptyState(selectedYear: nil, libraryFiltersActive: false))
        XCTAssertTrue(MapScreen.hasFilteredEmptyState(selectedYear: 2024, libraryFiltersActive: false))
        XCTAssertTrue(MapScreen.hasFilteredEmptyState(selectedYear: nil, libraryFiltersActive: true))

        let sampleDate = Date(timeIntervalSince1970: 1_715_947_200)
        let photoLabel = MapScreen.stripCardAccessibilityLabel(kind: .photo, captureDate: sampleDate)
        let videoLabel = MapScreen.stripCardAccessibilityLabel(kind: .video, captureDate: nil)
        let liveLabel = MapScreen.stripCardAccessibilityLabel(kind: .live, captureDate: sampleDate)
        XCTAssertFalse(photoLabel.isEmpty)
        XCTAssertFalse(videoLabel.isEmpty)
        XCTAssertFalse(liveLabel.isEmpty)
        XCTAssertNotEqual(photoLabel, videoLabel)
        XCTAssertNotEqual(photoLabel, liveLabel)

        XCTAssertNil(MapScreen.stripStep(currentAnchor: 0, delta: 3, count: 0))
        // 5-photo strip: one forward step reaches the final card (index 4).
        XCTAssertEqual(
            MapScreen.stripStep(currentAnchor: 0, delta: 3, count: 5, visibleCount: 4),
            MapScreen.StripStep(anchorIndex: 1, scrollTargetIndex: 4)
        )
        XCTAssertEqual(
            MapScreen.stripStep(currentAnchor: 1, delta: -3, count: 5, visibleCount: 4),
            MapScreen.StripStep(anchorIndex: 0, scrollTargetIndex: 0)
        )
        // 10-photo strip: two forward steps walk 0 -> 3 (scroll 6) -> 6 (scroll 9).
        XCTAssertEqual(
            MapScreen.stripStep(currentAnchor: 0, delta: 3, count: 10, visibleCount: 4),
            MapScreen.StripStep(anchorIndex: 3, scrollTargetIndex: 6)
        )
        XCTAssertEqual(
            MapScreen.stripStep(currentAnchor: 3, delta: 3, count: 10, visibleCount: 4),
            MapScreen.StripStep(anchorIndex: 6, scrollTargetIndex: 9)
        )
    }

    // The map's code before it read records, kept here to compare with.

    private static func oldStops(_ items: [MediaItem], visibleItemIDs: Set<String>?, manualCoordinates: [String: GeoPoint]) -> [PhotoStop] {
        items
            .filter { (item: MediaItem) -> Bool in visibleItemIDs?.contains(item.id) ?? true }
            .sorted { (lhs: MediaItem, rhs: MediaItem) -> Bool in
                let leftDate: Date = lhs.effectiveCaptureDate ?? .distantPast
                let rightDate: Date = rhs.effectiveCaptureDate ?? .distantPast
                if leftDate != rightDate { return leftDate < rightDate }
                return lhs.id < rhs.id
            }
            .map { (item: MediaItem) -> PhotoStop in
                let camera: GeoPoint? = item.latitude.flatMap { (latitude: Double) -> GeoPoint? in
                    item.longitude.map { (longitude: Double) -> GeoPoint in GeoPoint(latitude: latitude, longitude: longitude) }
                }
                return PhotoStop(id: item.id, date: item.effectiveCaptureDate ?? .distantPast, coordinate: manualCoordinates[item.id] ?? camera)
            }
    }

    private static func oldFootprints(_ items: [MediaItem], visibleItemIDs: Set<String>?, manualCoordinates: [String: GeoPoint]) -> [PhotoStop] {
        items
            .compactMap { (item: MediaItem) -> PhotoStop? in
                guard visibleItemIDs?.contains(item.id) ?? true else { return nil }
                let coordinate: GeoPoint
                if let manual = manualCoordinates[item.id] {
                    coordinate = manual
                } else if let latitude = item.latitude, let longitude = item.longitude, latitude.isFinite, longitude.isFinite {
                    coordinate = GeoPoint(latitude: latitude, longitude: longitude)
                } else {
                    return nil
                }
                return PhotoStop(id: item.id, date: item.effectiveCaptureDate ?? .distantPast, coordinate: coordinate)
            }
            .sorted { (lhs: PhotoStop, rhs: PhotoStop) -> Bool in
                if lhs.date != rhs.date { return lhs.date < rhs.date }
                return lhs.id < rhs.id
            }
    }
}
