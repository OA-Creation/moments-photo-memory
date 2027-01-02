import CoreLocation
import Combine
import Foundation
import MapKit
import Network
import SwiftData
import SwiftUI
import MomentsCore

/// One map for every photo with a location. Zoomed out to the whole world it
/// is a globe with the visited countries; zoomed in it shows places and the
/// routes between them. Pins are the photos themselves, like Apple Photos.
struct MapScreen: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(PhotoStackModel.self) private var stacks
    @Environment(LibraryStore.self) private var store
    @Environment(SharingController.self) private var sharing: SharingController?
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SceneStorage(MacFootprintsScopePolicy.sceneStorageKey) private var storedScopeRaw = FootprintsScope.all.rawValue
    @SceneStorage(MacWishlistPolicy.showsPinsStorageKey) private var showsWishlistPins = WishlistDisplayPolicy.default.showsDashedPinsByDefault
    @Query(sort: \WishlistPlace.createdAt, order: .reverse) private var wishlistPlaces: [WishlistPlace]
    // The map's places and photos are read off `@MainActor` (via `PhotoReplica`'s
    // `PlaceTable` / `MapPhotoSource` with background `ModelContext` fallback);
    // screenshots imported before they were skipped on import stay off the map.

    @State private var cameraPosition = MapCameraPosition.camera(
        MapCamera(
            centerCoordinate: CLLocationCoordinate2D(latitude: 20, longitude: 0),
            distance: FootprintsCameraTarget.globeDistanceMetres
        )
    )
    @State private var latitudeDelta = 90.0
    @State private var cameraDistance = FootprintsCameraTarget.globeDistanceMetres
    @State private var mapStyle: MapScreenStyle = .satellite
    @State private var selectedClusterID: String?
    /// A pin click also reaches the map's background tap; ignore that echo
    /// so the photo strip does not close right after it opens.
    @State private var lastMarkerSelection = Date.distantPast
    @StateObject private var networkMonitor = MapNetworkMonitor()

    /// Size of the map area; the globe overview is fitted to it.
    @State private var mapSize: CGSize = .zero
    /// The globe is refitted on resize until the person moves the camera.
    @State private var isShowingGlobeOverview = true
    /// MapKit reports a programmatic camera with its own distance value, so
    /// the first report after a move is the baseline for spotting user zooms.
    @State private var awaitingProgrammaticCamera = false
    /// The last camera MapKit reported and the flight under way.
    @State private var cameraWatch = MapCameraWatch()
    @State private var programmaticDistance: Double?
    /// The scope the camera was last framed for, so each opening frames once.
    @State private var fittedScopeGeneration: Int?
    @State private var showingCountries = false
    @State private var showingCities = false
    @State private var wishlist = MacWishlistUIState()
    @State private var wishlistMatches = LastResult<MacWishlistMatchInput, WishlistMatchResult>()

    /// Clustering and routes are rebuilt only when items, the Library filter
    /// or the zoom level change, not on every render or selection change.
    @State private var cachedSnapshot: PlacesViewModel.Snapshot?
    /// Pin labels, worked out once per snapshot instead of on every render.
    @State private var clusterNames: [String: String] = [:]
    /// Photo counts per pin (a burst counts once), also once per snapshot.
    @State private var pinCounts: [String: Int] = [:]
    /// On the globe, pins that would overlap are drawn as one.
    @State private var worldClusters: [PlaceCluster] = []
    @State private var worldCellDegrees = 0.0
    /// The globe's routes, capped: a close view's snapshot keeps every segment,
    /// so the globe must never hand that whole list to MapKit.
    @State private var globeSegments: [RouteSegment] = []
    /// Below the globe, only the pins and routes the camera can see.
    @State private var viewport: MapViewport?
    @State private var visibleClusters: [PlaceCluster] = []
    @State private var visibleSegments: [RouteSegment] = []
    /// Name and photo count of every merged pin, keyed "world|id" or
    /// "near|id" so the two lists never overwrite each other's entries.
    @State private var mergedNames: [String: String] = [:]
    @State private var mergedCounts: [String: Int] = [:]
    /// The visited-countries input for the full (unscoped by Together/year)
    /// footprint set, so toggling `All footprints | Together` never re-geocodes.
    @State private var baseWorldInput: FootprintsInput?
    @State private var baseWorld = MapWorldState()
    @State private var itemsByID: [String: MediaItem] = [:]
    @State private var itemsByIDKey: (serial: Int, revision: Int)?
    /// Cached nearest-place index built off `@MainActor` and reused across
    /// zoom/year/filter updates whenever places did not change.
    @State private var cachedPlaceIndex: (serial: Int, placeRevision: Int, index: NearestPlaceIndex)?
    /// Photos whose pin stands where a person put it, not the camera.
    @State private var manualIDs: Set<String> = []
    /// The hand-set coordinates, read again only when the store changed, not
    /// when the zoom moves the pins to another level.
    /// Keyed on serial and both revisions: a save that changes only an override
    /// moves `groupSourcesRevision`, not `revision`.
    @State private var manualCoordinates: (serial: Int, revision: Int, overrides: Int, points: [String: GeoPoint])?
    /// Moves when a save changed only hand-set coordinates (a partner's
    /// sync, an Undo), which does not move `store.revision`, so the pins
    /// are built again. Not every override save: most change no coordinate.
    @State private var manualGeneration = 0
    @State private var manualRefreshTask: Task<Void, Never>?
    @State private var world = MapWorldState()
    @State private var togetherEvaluation: MapTogetherEvaluation = .empty
    @State private var togetherEvaluations = LastResult<MapTogetherInput, MapTogetherEvaluation>()
    @State private var togetherContext: MapTogetherContext = .empty
    @State private var togetherVisiblePhotoIDs: Set<String>?
    @State private var togetherGeocodeRevision = 0
    /// Created once per screen; it reads its cache file from disk.
    @State private var geocodeResolver: FootprintsGeocodeResolver?
    /// Active year filter from the bottom scrubber (`nil` = all years).
    @State private var selectedYear: Int? = nil
    /// Distinct years present in the current map scope before year filtering.
    @State private var availableYears: [Int] = []

    private let viewModel = PlacesViewModel()

    /// Above this camera altitude the map is a globe: city pins, countries and
    /// the whole trip's route. Below it, places and local routes.
    static let worldDistanceMetres = 3_000_000.0

    private var isWorldView: Bool { cameraDistance >= Self.worldDistanceMetres }

    private var snapshot: PlacesViewModel.Snapshot {
        cachedSnapshot ?? PlacesViewModel.Snapshot(level: .city, stops: [], clusters: [], routeSegments: [], coordinateByID: [:])
    }

    private var requestedScope: FootprintsScope {
        FootprintsScope(rawValue: storedScopeRaw) ?? .all
    }

    private var footprintsScopeBinding: Binding<FootprintsScope> {
        Binding(
            get: { togetherEvaluation.effectiveScope },
            set: { storedScopeRaw = $0.rawValue }
        )
    }

    private var snapshotKey: Int {
        var hasher = Hasher()
        // The store bumps `revision` when anything the pins are built from
        // changes: a photo's time or place, a place's name or its rename.
        hasher.combine(store.revision)
        hasher.combine(store.relationRevision)
        hasher.combine(manualGeneration)
        // The photos this map was opened for, and the Library filters.
        hasher.combine(selection.mapScopeGeneration)
        hasher.combine(selection.libraryFiltersActive)
        if selection.libraryFiltersActive { hasher.combine(selection.visibleGeneration) }
        hasher.combine(MapTogetherFootprints.isSharingActive(sharing?.phase))
        hasher.combine(MapTogetherFootprints.sharedTripIDs(from: sharing))
        hasher.combine(storedScopeRaw)
        hasher.combine(selectedYear)
        hasher.combine(togetherGeocodeRevision)
        hasher.combine(viewModel.level(for: latitudeDelta))
        return hasher.finalize()
    }

    struct MapStoreVersion: Equatable, Sendable {
        let serial: Int
        let revision: Int
        let placeRevision: Int
        let overridesRevision: Int
    }

    struct MapBuildWritebackDecision: Equatable, Sendable {
        let shouldApplySnapshot: Bool
        let shouldCacheManualCoordinates: Bool
        let shouldScheduleManualRefresh: Bool
    }

    /// Decides whether an off-main snapshot build may commit its snapshot and
    /// caches given the store version captured before `Task.detached` vs the
    /// live store version when returning to `@MainActor`.
    static func buildWritebackDecision(
        captured: MapStoreVersion,
        current: MapStoreVersion,
        usedCachedManualPoints: Bool
    ) -> MapBuildWritebackDecision {
        guard current.serial == captured.serial,
              current.revision == captured.revision,
              current.placeRevision == captured.placeRevision else {
            return MapBuildWritebackDecision(
                shouldApplySnapshot: false,
                shouldCacheManualCoordinates: false,
                shouldScheduleManualRefresh: false
            )
        }
        let overridesMatched = current.overridesRevision == captured.overridesRevision
        return MapBuildWritebackDecision(
            shouldApplySnapshot: true,
            shouldCacheManualCoordinates: !usedCachedManualPoints && overridesMatched,
            shouldScheduleManualRefresh: !overridesMatched
        )
    }

    /// Decides whether an off-main `refreshManualCoordinates()` result may
    /// update `manualCoordinates` without overwriting a newer store state.
    static func shouldAcceptManualRefresh(
        captured: MapStoreVersion,
        current: MapStoreVersion
    ) -> Bool {
        current.serial == captured.serial
            && current.revision == captured.revision
            && current.overridesRevision == captured.overridesRevision
    }

    private var currentStoreVersion: MapStoreVersion {
        MapStoreVersion(
            serial: store.serial,
            revision: store.revision,
            placeRevision: store.placeRevision,
            overridesRevision: store.groupSourcesRevision
        )
    }

    /// After a save that may have changed only overrides: reads the
    /// hand-set coordinates off the main thread and rebuilds pins when they moved.
    private func refreshManualCoordinates(baselinePoints: [String: GeoPoint]? = nil) {
        guard let fallbackPrevious = baselinePoints ?? manualCoordinates?.points else { return }
        let captured = currentStoreVersion
        if let cached = manualCoordinates,
           cached.serial == captured.serial,
           cached.revision == captured.revision,
           cached.overrides == captured.overridesRevision {
            return
        }
        manualRefreshTask?.cancel()
        let container = modelContext.container
        manualRefreshTask = Task {
            let points = await Task.detached(priority: .userInitiated) {
                ManualLocationIndex.coordinates(in: container)
            }.value
            guard !Task.isCancelled else { return }
            guard Self.shouldAcceptManualRefresh(captured: captured, current: currentStoreVersion) else { return }
            let previous = manualCoordinates?.points ?? fallbackPrevious
            manualCoordinates = (captured.serial, captured.revision, captured.overridesRevision, points)
            if points != previous { manualGeneration &+= 1 }
        }
    }

    private var selectedCluster: PlaceCluster? {
        guard !isWorldView else { return nil }
        if let selectedClusterID {
            return snapshot.clusters.first { $0.id == selectedClusterID }
        }
        return viewModel.selectedCluster(
            in: snapshot,
            selectedItemIDs: selection.selectedItemIDs,
            focusedItemID: selection.focusedItemID
        )
    }

    /// Every photo of the selected place, a burst's shots included.
    private var selectedClusterItems: [MediaItem] {
        guard let selectedCluster else { return [] }
        return selectedCluster.stopIDs
            .compactMap { itemsByID[$0] }
            .filter { selection.isOnMap($0.id) }
            .sorted { ($0.effectiveCaptureDate ?? .distantPast, $0.id) < ($1.effectiveCaptureDate ?? .distantPast, $1.id) }
    }

    /// The strip's photos: a burst shows once, as its cover, as in the Library.
    private var selectedItems: [MediaItem] {
        let sorted = selectedClusterItems
        let shown = Set(stacks.collapse(sorted.map(\.id)).map(\.id))
        return sorted.filter { shown.contains($0.id) }
    }

    var body: some View {
        // The large map is what a small map opens into: it shows the photos
        // that small map stood for (one chapter's, one person's, or all of
        // them), narrowed by the Library filters, which its Filter button
        // opens. The window's back button returns to where the small map was.
        mapArea
        .compactLibraryFilters()
        .navigationTitle(selection.mapScope?.title ?? String(localized: "Footprints", table: "MainWindow"))
        #if DEBUG
        .onAppear {
            PageProbe.shellReady(token: PageProbe.phaseToken)
        }
        #endif
        .onChange(of: store.groupSourcesRevision) { refreshManualCoordinates() }
        .task(id: snapshotKey) {
            #if DEBUG
            let probeToken = PageProbe.phaseToken
            #endif
            let scopeGeneration: Int = selection.mapScopeGeneration
            let isTopLevelFootprints: Bool = selection.mapScope == nil
            let scopedIDs: Set<String>? = Self.shownIDs(scope: selection.mapScope?.itemIDs, filtered: selection.filteredItemIDs)
            let container = modelContext.container
            // Wait for `MapPhotoSource.facts` first so `photoReplica` can catch
            // up before we snapshot store versions and read `placeTable()`.
            guard let facts = await MapPhotoSource.facts(from: store) else { return }
            guard let signals = await MapTogetherFootprints.loadSignals(from: store) else { return }
            guard !Task.isCancelled else { return }
            let relations = store.relations
            let mePersonID = relations.personID(for: .me)
            let partnerPersonID = relations.personID(for: .partner)
            let faceIndex: PeopleFaceIndex? = (mePersonID != nil || partnerPersonID != nil) ? await store.peopleIndex() : nil
            guard !Task.isCancelled else { return }
            let myFacePhotoIDs: Set<String> = mePersonID.flatMap { faceIndex?.photoIDs(personID: $0) } ?? []
            let partnerFacePhotoIDs: Set<String> = partnerPersonID.flatMap { faceIndex?.photoIDs(personID: $0) } ?? []
            let sharedTripIDs = MapTogetherFootprints.sharedTripIDs(from: sharing)
            let hasPartnerOrSharing = MapTogetherFootprints.hasPartnerOrSharing(
                sharingPhase: sharing?.phase,
                sharedTripIDs: sharedTripIDs,
                partnerPersonID: partnerPersonID,
                signalsByID: signals
            )
            let capturedVersion = currentStoreVersion
            let cachedManualPoints: [String: GeoPoint]? = {
                guard let cached = manualCoordinates,
                      cached.serial == capturedVersion.serial,
                      cached.revision == capturedVersion.revision,
                      cached.overrides == capturedVersion.overridesRevision else { return nil }
                return cached.points
            }()
            let reusedPlaceIndex: NearestPlaceIndex? = {
                guard let cached = cachedPlaceIndex,
                      cached.serial == capturedVersion.serial,
                      cached.placeRevision == capturedVersion.placeRevision else { return nil }
                return cached.index
            }()
            let placeTable: PlaceTable? = reusedPlaceIndex == nil ? store.photoReplica.placeTable() : nil
            let delta = latitudeDelta
            let model = viewModel
            let requestedYear = selectedYear
            let requestedScope = self.requestedScope
            let calendar = Calendar.current
            let existingBaseSignature = baseWorldInput?.signature
            let existingBaseSnapshot = baseWorld.snapshot
            let currentGeocoding = baseWorld.geocoding
            let currentOffline = baseWorld.offline
            let currentNothingFound = baseWorld.nothingFound
            let built = await Task.detached(priority: .userInitiated) {
                let manual: [String: GeoPoint] = cachedManualPoints ?? ManualLocationIndex.coordinates(in: container)
                let entries: NearestPlaceIndex = reusedPlaceIndex
                    ?? placeTable.map(NearestPlaceIndex.init(placeTable:))
                    ?? Self.buildPlaceIndex(in: container)
                let allOrdered: [MapPhotoFacts] = MapPhotoStops.ordered(facts, visibleIDs: scopedIDs)
                let allFootprintStops: [PhotoStop] = MapPhotoStops.footprintStops(allOrdered, manualCoordinates: manual)
                let baseInput = FootprintsInput(stops: allFootprintStops)
                let baseSnapshot: FootprintsSnapshot = existingBaseSignature == baseInput.signature
                    ? existingBaseSnapshot
                    : FootprintsCalculator.snapshot(for: baseInput)
                let factsByID = Dictionary(allOrdered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let context = MapTogetherContext(
                    signalsByID: signals, factsByID: factsByID,
                    mePersonID: mePersonID, partnerPersonID: partnerPersonID,
                    myFacePhotoIDs: myFacePhotoIDs, partnerFacePhotoIDs: partnerFacePhotoIDs,
                    sharedTripIDs: sharedTripIDs, hasPartnerOrSharing: hasPartnerOrSharing,
                    isTopLevelFootprints: isTopLevelFootprints
                )
                let baseEval = MapTogetherFootprints.evaluate(
                    snapshot: baseSnapshot, geocoding: currentGeocoding,
                    offline: currentOffline, nothingFound: currentNothingFound,
                    context: context, requestedScope: requestedScope
                )
                let scopeOrdered: [MapPhotoFacts] = baseEval.effectiveScope == .together
                    ? allOrdered.filter { baseEval.result.togetherPhotoIDs.contains($0.id) }
                    : allOrdered
                let years: [Int] = FootprintsYearFilter.years(in: scopeOrdered, calendar: calendar)
                let effectiveYear: Int? = requestedYear.flatMap { years.contains($0) ? $0 : nil }
                let ordered: [MapPhotoFacts] = FootprintsYearFilter.filtering(scopeOrdered, year: effectiveYear, calendar: calendar)
                let orderedIDs = Set(ordered.map(\.id))
                let displayedEval = effectiveYear == nil ? baseEval : MapTogetherFootprints.evaluate(
                    snapshot: baseSnapshot, geocoding: currentGeocoding,
                    offline: currentOffline, nothingFound: currentNothingFound,
                    context: context, requestedScope: requestedScope, visiblePhotoIDs: orderedIDs
                )
                let displayedWorldSnapshot: FootprintsSnapshot = (baseEval.effectiveScope == .all && effectiveYear == nil)
                    ? baseSnapshot
                    : MapTogetherFootprints.filteredSnapshot(
                        from: baseSnapshot, keepingPhotoIDs: orderedIDs,
                        orderedStops: allFootprintStops, scope: baseEval.effectiveScope
                    )
                let stops: [PhotoStop] = MapPhotoStops.stops(ordered, manualCoordinates: manual)
                let snapshot = model.snapshot(stops: stops, latitudeDelta: delta)
                var names: [String: String] = [:]
                for cluster in snapshot.clusters {
                    names[cluster.id] = Self.displayName(of: cluster, index: entries)
                }
                return (
                    snapshot: snapshot, names: names, baseInput: baseInput, baseSnapshot: baseSnapshot,
                    displayedWorldSnapshot: displayedWorldSnapshot, displayedEval: displayedEval,
                    context: context, orderedIDs: orderedIDs, years: years,
                    effectiveYear: effectiveYear, manual: manual, placeIndex: entries
                )
            }.value
            guard !Task.isCancelled else { return }
            let liveVersion = currentStoreVersion
            let writeback = Self.buildWritebackDecision(
                captured: capturedVersion,
                current: liveVersion,
                usedCachedManualPoints: cachedManualPoints != nil
            )
            guard writeback.shouldApplySnapshot else { return }
            if availableYears != built.years { availableYears = built.years }
            if selectedYear != built.effectiveYear { selectedYear = built.effectiveYear }
            if writeback.shouldCacheManualCoordinates {
                manualCoordinates = (
                    capturedVersion.serial,
                    capturedVersion.revision,
                    capturedVersion.overridesRevision,
                    built.manual
                )
            }
            if reusedPlaceIndex == nil {
                cachedPlaceIndex = (capturedVersion.serial, capturedVersion.placeRevision, built.placeIndex)
            }
            if itemsByIDKey?.serial != capturedVersion.serial || itemsByIDKey?.revision != capturedVersion.revision {
                itemsByID = store.itemsByID
                itemsByIDKey = (capturedVersion.serial, capturedVersion.revision)
            }
            let previousTarget = world.snapshot.cameraTarget
            togetherContext = built.context
            togetherVisiblePhotoIDs = built.effectiveYear == nil ? nil : built.orderedIDs
            baseWorld.snapshot = built.baseSnapshot
            world = MapWorldState(
                snapshot: built.displayedWorldSnapshot,
                geocoding: baseWorld.geocoding,
                nothingFound: baseWorld.nothingFound,
                offline: baseWorld.offline,
                isGeocoding: baseWorld.isGeocoding,
                didEncounterGeocodingError: baseWorld.didEncounterGeocodingError
            )
            if baseWorld.geocoding != currentGeocoding
                || baseWorld.offline != currentOffline
                || baseWorld.nothingFound != currentNothingFound {
                recomputeTogetherEvaluationOnMain()
                if MapTogetherFootprints.needsPinRebuildAfterGeocoding(
                    previous: built.displayedEval,
                    updated: togetherEvaluation
                ) {
                    togetherGeocodeRevision &+= 1
                }
            } else {
                togetherEvaluation = built.displayedEval
                togetherEvaluations.keep(built.displayedEval, for: togetherInput(requestedScope: requestedScope))
            }
            manualIDs = Set(built.manual.keys)
            clusterNames = built.names
            cachedSnapshot = built.snapshot
            keepSelectedCluster(in: built.snapshot)
            // Also clears the world grid and rebuilds both pin layers.
            refreshPinCounts()
            if isShowingGlobeOverview,
               !built.displayedWorldSnapshot.cityClusters.isEmpty,
               previousTarget != built.displayedWorldSnapshot.cameraTarget {
                moveCamera(to: globePosition(built.displayedWorldSnapshot.cameraTarget), isGlobe: true, animated: false)
            }
            if baseWorldInput?.signature != built.baseInput.signature {
                baseWorldInput = built.baseInput
            }
            if writeback.shouldScheduleManualRefresh {
                refreshManualCoordinates(baselinePoints: built.manual)
            }
            #if DEBUG
            let segmentCount: Int = isWorldView ? globeSegments.count : visibleSegments.count
            let clusterCount: Int = isWorldView ? worldClusters.count : visibleClusters.count
            PageProbe.note("routes \(segmentCount), pins \(clusterCount), world view \(isWorldView)")
            PageProbe.contentReady(token: probeToken)
            #endif
            // A photo's small map: fly to that photo once the pins exist.
            if let requested = selection.mapFocusRequest {
                selection.mapFocusRequest = nil
                fittedScopeGeneration = scopeGeneration
                focus(on: requested)
            } else if scopedIDs != nil, fittedScopeGeneration != scopeGeneration, !built.snapshot.stops.isEmpty {
                // Opened for some photos (a chapter, a person, a place): frame
                // exactly those, once, instead of the whole globe.
                fittedScopeGeneration = scopeGeneration
                selectedClusterID = nil
                moveCamera(to: .region(viewModel.initialRegion(for: built.snapshot.stops)), isGlobe: false, animated: false)
            }
        }
        .task(id: baseWorldInput?.signature) {
            guard baseWorldInput != nil else { return }
            await resolveBaseWorldGeocoding()
        }
        .onChange(of: storedScopeRaw) { _, _ in
            selectedClusterID = nil
            showingCountries = false
            showingCities = false
            wishlist.closeAllPopovers()
        }
        .onChange(of: showsWorldSummary) { _, shown in
            if !shown { showingCountries = false; showingCities = false }
            wishlist.handleWorldSummaryVisibilityChange(isShown: shown)
        }
        .onChange(of: showsWishlistPins) { _, shown in
            wishlist.handlePinsVisibilityChange(showsPins: shown)
        }
        .onChange(of: wishlist.isAnyPopoverOpen) { _, open in
            if open { wishlist.tripNames = MacWishlistBridge.tripNames(for: wishlistPlaces, in: modelContext) } else { wishlist.highlightedID = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { note in
            if (note.object as? String) == WishlistDismissalState.decisionKey {
                wishlist.dismissalState = MacWishlistBridge.readDismissalState()
            }
        }
        .sheet(isPresented: $wishlist.showingAddSheet) {
            MacAddWishlistSheet { name, city, country, point, reason in
                if let added = MacWishlistBridge.addWish(displayName: name, cityName: city, countryCode: country, point: point, reason: reason, in: modelContext) {
                    wishlist.highlightedID = added.id
                    if let point {
                        let altitude = max(cameraDistance, Self.worldDistanceMetres * 1.1)
                        moveCamera(to: .camera(MapCamera(centerCoordinate: point.coordinate, distance: altitude)), isGlobe: true)
                    }
                }
            }
        }
        .onChange(of: selection.focusedItemID) { _, focusedItemID in
            focus(on: focusedItemID)
        }
        // A request made while the map is already showing (e.g. from the viewer).
        .onChange(of: selection.mapFocusRequest) { _, requested in
            guard let requested else { return }
            selection.mapFocusRequest = nil
            focus(on: requested)
        }
        .onChange(of: selection.selectedItemIDs) { _, selectedItemIDs in
            guard let selectedClusterID,
                  let cluster = snapshot.clusters.first(where: { $0.id == selectedClusterID }) else { return }
            if selectedItemIDs.isDisjoint(with: cluster.stopIDs) {
                self.selectedClusterID = nil
            }
        }
        .onChange(of: selection.mapScopeGeneration) { _, _ in
            selectedClusterID = nil
        }
        .onChange(of: latitudeDelta) { _, _ in
            if let selectedClusterID,
               !snapshot.clusters.contains(where: { $0.id == selectedClusterID }) {
                self.selectedClusterID = nil
            }
        }
        // Stack detection finishes after the snapshot, and a person can unstack
        // a burst: every pin's count has to follow.
        .onChange(of: stacks.generation) { _, _ in
            refreshPinCounts()
        }
        // The selected place is drawn on its own, so it can sit just outside
        // the visible pins until the camera reports again.
        .onChange(of: selectedClusterID) { _, _ in
            updateVisibleClusters()
            rememberOpenPlace()
        }
    }

    private var mapArea: some View {
        ZStack(alignment: .top) {
            GeometryReader { proxy in
                mapView
                    .onChange(of: proxy.size, initial: true) { _, size in
                        mapSize = size
                        refitGlobeOverview()
                    }
            }
            // Map ignores the safe area. Flush against the floating sidebar or
            // the title bar it would extend under them and centre the globe on
            // the hidden part; a 1 pt gap keeps it inside its own frame.
            .padding(.leading, 1)
            .padding(.top, 1)
            .clipped()
            .overlay(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    topBar
                    if isWishlistAvailable, !wishlist.isAnyPopoverOpen, !showingCountries, !showingCities {
                        MacWishlistOverlayBanner(
                            litUpName: wishlist.litUpNotice?.name, prompt: wishlistMatchResult.primaryPrompt,
                            onAccept: { acceptWishlistArrival($0) },
                            onDismiss: { wishlist.dismissalState = MacWishlistBridge.dismissArrival($0) }
                        )
                    }
                    if networkMonitor.isOffline {
                        mapStatus(text: "Map tiles unavailable", systemImage: "wifi.exclamationmark")
                            .accessibilityIdentifier("map.offlineStatus")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if selectedCluster != nil, !selectedItems.isEmpty {
                    bottomStrip
                } else {
                    yearScrubberBar
                }
            }
            .overlay(alignment: .bottomLeading) { manualLegend }
            #if DEBUG
            .background {
                if MapCameraTrace.isEnabled { MapCameraTraceProbe() }
            }
            #endif

            if snapshot.isEmpty, cachedSnapshot != nil {
                emptyState
            }
        }
    }

    // MARK: Map

    private var mapView: some View {
        // Worked out once per render instead of inside every pin.
        let selectedID = selectedCluster?.id
        let wishlistActive = isWishlistAvailable
        let wishlistPins = wishlistActive ? visibleWishlistPins : []
        let arrivingWishIDs = wishlistActive ? Set(wishlistMatchResult.pendingPrompts.map(\.wishID)) : []
        let wishlistByID = wishlistActive ? Dictionary(wishlistPlaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) : [:]
        return Map(position: $cameraPosition, interactionModes: [.pan, .zoom, .rotate, .pitch]) {
            ForEach(isWorldView ? globeSegments : visibleSegments) { segment in
                if let from = segment.from.center, let to = segment.to.center {
                    let coordinates = [from.coordinate, to.coordinate]
                    MapPolyline(MKGeodesicPolyline(coordinates: coordinates, count: coordinates.count))
                        .stroke(Paper.accent.opacity(0.8), lineWidth: isWorldView ? 2.5 : 3)
                        .mapOverlayLevel(level: .aboveRoads)

                    if !isWorldView, !snapshot.twoWayRouteIDs.contains(segment.id) {
                        Annotation(coordinate: midpoint(from, to), anchor: .center) {
                            Image(systemName: "arrowtriangle.right.fill")
                                .font(.caption2)
                                .foregroundStyle(Paper.accent)
                                .rotationEffect(.radians(routeBearing(from, to)))
                                .accessibilityHidden(true)
                        } label: {
                            EmptyView()
                        }
                    }
                }
            }

            ForEach(isWorldView ? worldClusters : visibleClusters) { cluster in
                if let center = cluster.center {
                    Annotation(coordinate: center.coordinate, anchor: .bottom) {
                        photoPin(cluster, selectedID: selectedID)
                    } label: {
                        Text(clusterDisplayName(cluster))
                    }
                }
            }

            ForEach(wishlistPins) { entry in
                if let point = entry.coordinate {
                    Annotation(coordinate: point.coordinate, anchor: .center) {
                        MacWishlistPinView(
                            wishID: entry.id, displayName: entry.displayName,
                            isOwn: AuthorNames.isLocal(wishlistByID[entry.id]?.proposedByAccountID),
                            isArriving: arrivingWishIDs.contains(entry.id), isLitUp: false, reduceMotion: reduceMotion
                        ) {
                            lastMarkerSelection = Date()
                            showingCountries = false; showingCities = false
                            wishlist.handlePinTap(wishID: entry.id, showsWorldSummary: showsWorldSummary)
                        }
                        .popover(isPresented: wishlistPinPopoverBinding(for: entry.id), arrowEdge: .bottom) { wishlistPopover }
                    } label: { EmptyView() }
                }
            }
            if wishlistActive, let pin = wishlist.litUpPin {
                Annotation(coordinate: pin.point.coordinate, anchor: .center) {
                    MacWishlistPinView(wishID: pin.id, displayName: pin.name, isOwn: true, isArriving: false, isLitUp: true, reduceMotion: reduceMotion) {}
                } label: { EmptyView() }
            }
        }
        .mapStyle(mapStyle.value)
        .mapControls {
            MapCompass()
            MapScaleView()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("map.view")
        .accessibilityLabel(Text("Map"))
        .onMapCameraChange(frequency: .continuous) { context in
            // A plain object: remembering the camera redraws nothing.
            cameraWatch.latest = MapFlightCamera(context.camera)
            cameraWatch.latestRegion = context.region
            #if DEBUG
            MapCameraTrace.record(distance: context.camera.distance)
            #endif
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            // Every frame of a flight is a camera move of its own; only the
            // last one, where the flight was going, counts.
            if let target = cameraWatch.flightTarget, !MapFlightCamera(context.camera).isClose(to: target) {
                return
            }
            cameraSettled(distance: context.camera.distance, region: context.region)
        }
        .onDisappear {
            cameraWatch.cancelFlight()
            manualRefreshTask?.cancel()
            manualRefreshTask = nil
            wishlist.confirmationTask?.cancel()
            wishlist.confirmationTask = nil
        }
        .onTapGesture {
            guard Date().timeIntervalSince(lastMarkerSelection) > 0.4 else { return }
            closePanel()
        }
    }

    /// The camera came to rest: show the pins and routes around it, and work
    /// out whether it is still the globe overview a resize may refit.
    private func cameraSettled(distance: Double, region: MKCoordinateRegion) {
        defer {
            updateWorldClusters()
            updateVisibleClusters()
        }
        viewport = MapViewport(
            centerLatitude: region.center.latitude,
            centerLongitude: region.center.longitude,
            latitudeDelta: region.span.latitudeDelta,
            longitudeDelta: region.span.longitudeDelta
        )
        latitudeDelta = region.span.latitudeDelta
        cameraDistance = distance
        // Down among the places the camera is the person's, whatever
        // brought it there: a resize must never pull it back to the globe.
        if distance < Self.worldDistanceMetres {
            isShowingGlobeOverview = false
            awaitingProgrammaticCamera = false
            return
        }
        if awaitingProgrammaticCamera {
            awaitingProgrammaticCamera = false
            programmaticDistance = distance
            return
        }
        guard isShowingGlobeOverview, let programmaticDistance else { return }
        // Zooming by hand changes the distance; keep the person's camera.
        if abs(distance - programmaticDistance) > programmaticDistance * 0.05 {
            isShowingGlobeOverview = false
        }
    }

    /// The person stopped a flight with a click, scroll or pinch: the camera
    /// stays where it is and is theirs, and MapKit may never report it again,
    /// so settle on its last report.
    private func flightInterrupted() {
        isShowingGlobeOverview = false
        awaitingProgrammaticCamera = false
        guard let latest = cameraWatch.latest, let region = cameraWatch.latestRegion else { return }
        cameraSettled(distance: latest.distance, region: region)
    }

    /// A photo standing on the map: the place's first photo in a white frame,
    /// with the number of photos there when there is more than one.
    private func photoPin(_ cluster: PlaceCluster, selectedID: String?) -> some View {
        let isSelected = cluster.id == selectedID
        let side: CGFloat = isWorldView ? 34 : 46
        let cover = cluster.stopIDs.lazy.compactMap { itemsByID[$0] }.first
        // A burst counts once; a merged pin counts all the photos it stands for.
        let photoCount = mergedCounts[mergedKey(cluster.id)]
            ?? pinCounts[cluster.id]
            ?? cluster.stopIDs.count
        let isManual = isPlacedByHand(cluster)
        return Button {
            pinClicked(cluster)
        } label: {
            VStack(spacing: 0) {
                Group {
                    if let cover {
                        ThumbnailView(item: cover, width: Int(side * 2), height: Int(side * 2))
                    } else {
                        RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous).fill(Paper.well)
                    }
                }
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                .padding(2.5)
                .background(isSelected ? Paper.accent : Paper.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if photoCount > 1 {
                        Text(photoCount, format: .number)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .frame(minWidth: 18, minHeight: 18)
                            .background(Paper.accent, in: Capsule())
                            .overlay(Capsule().stroke(.white, lineWidth: 1.5))
                            .offset(x: 7, y: -7)
                    }
                }
                // A hollow pin: every photo here was placed by hand.
                .overlay(alignment: .bottomLeading) {
                    if isManual {
                        ManualLocationPin(size: 13)
                            .padding(3)
                            .background(Paper.printPaper, in: Circle())
                            .offset(x: -6, y: 6)
                    }
                }
                MapPinPointer()
                    .fill(isSelected ? Paper.accent : Paper.printPaper)
                    .frame(width: 12, height: 6)
            }
            .compositingGroup()
            .shadow(color: Paper.shadow.opacity(0.28), radius: 4, y: 2)
            .scaleEffect(isSelected ? 1.08 : 1)
            .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isSelected)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .help(clusterDisplayName(cluster))
        .accessibilityLabel(clusterDisplayName(cluster))
        .accessibilityValue(isManual
            ? Text(String(localized: "\(photoCount) photos")) + Text(verbatim: ", ") + Text(String(localized: "Set by hand"))
            : Text(String(localized: "\(photoCount) photos")))
        .accessibilityIdentifier("map.marker.\(cluster.stopIDs.first ?? cluster.id)")
    }

    // MARK: Overlays

    private func isPlacedByHand(_ cluster: PlaceCluster) -> Bool {
        !manualIDs.isEmpty && !cluster.stopIDs.isEmpty && cluster.stopIDs.allSatisfy(manualIDs.contains)
    }

    /// Says what the hollow pin means, only while the map shows both kinds
    /// and no place's photos are open along the bottom.
    @ViewBuilder
    private var manualLegend: some View {
        let shown = isWorldView ? worldClusters : visibleClusters
        if !manualIDs.isEmpty, selectedCluster == nil,
           shown.contains(where: isPlacedByHand), shown.contains(where: { !isPlacedByHand($0) }) {
            HStack(spacing: 6) {
                ManualLocationPin(size: 13)
                Text(String(localized: "Set by hand"))
                    .font(.caption)
                    .foregroundStyle(Paper.ink)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Paper.raised.opacity(0.94), in: Capsule())
            .padding(.leading, 12)
            .padding(.bottom, availableYears.count >= FootprintsYearFilter.minimumYears ? 48 : 32)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("map.legend.manual")
        }
    }

    private var showsWorldSummary: Bool {
        isWorldView && (!world.snapshot.cityClusters.isEmpty || isWishlistAvailable)
    }

    /// The countries card and the map controls share one row when they fit, so
    /// they can never overlap: as the window narrows the buttons drop their
    /// words first, then the map style becomes a small menu, and finally the
    /// stats card stacks above the right-aligned controls (for example in
    /// German `Together` + geocoding states at 900×600).
    private var topBar: some View {
        ViewThatFits(in: .horizontal) {
            topBarRow(.full)
            topBarRow(.iconButtons)
            topBarRow(.compact)
            topBarStacked
        }
        .padding(14)
    }

    private enum ToolbarFit { case full, iconButtons, compact }

    private func topBarRow(_ fit: ToolbarFit) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if showsWorldSummary {
                worldSummary.fixedSize()
            }
            Spacer(minLength: 0)
            HStack(alignment: .top, spacing: 8) {
                if togetherEvaluation.showsToggle {
                    scopeSwitch
                }
                mapToolbar(fit)
            }
        }
    }

    private var topBarStacked: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsWorldSummary {
                HStack(spacing: 0) {
                    worldSummary.fixedSize()
                    Spacer(minLength: 0)
                }
            }
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 8) {
                        if togetherEvaluation.showsToggle { scopeSwitch }
                        mapToolbar(.iconButtons)
                    }
                    HStack(alignment: .top, spacing: 8) {
                        if togetherEvaluation.showsToggle { scopeSwitch }
                        mapToolbar(.compact)
                    }
                    VStack(alignment: .trailing, spacing: 8) {
                        if togetherEvaluation.showsToggle { scopeSwitch }
                        mapToolbar(.compact)
                    }
                }
            }
        }
    }

    private var scopeSwitch: some View {
        Picker(
            String(localized: "Footprints scope", table: "MainWindow"),
            selection: footprintsScopeBinding
        ) {
            ForEach(FootprintsScope.allCases, id: \.self) { scope in
                Text(scope.macSegmentTitle).tag(scope)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .padding(8)
        .paperFloatingPanel()
        .accessibilityLabel(String(localized: "Footprints scope", table: "MainWindow"))
        .accessibilityIdentifier("map.scope")
    }

    private func mapToolbar(_ fit: ToolbarFit) -> some View {
        HStack(spacing: 8) {
            if fit == .compact {
                TrailingMenuButton(
                    accessibilityLabel: String(localized: "Map style"),
                    help: String(localized: "Map style"),
                    style: .borderless
                ) {
                    TrailingMenuItem.sectionHeader(String(localized: "Map style"))
                    MapScreenStyle.allCases.map { style in
                        TrailingMenuItem.action(
                            title: style.localizedTitle,
                            isSelected: mapStyle == style
                        ) {
                            mapStyle = style
                        }
                    }
                } label: {
                    Image(systemName: "map")
                }
            } else {
                Picker("Map style", selection: $mapStyle) {
                    ForEach(MapScreenStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            // Two different jobs, so two buttons: back out to every country,
            // or frame exactly the places the photos were taken.
            Group {
                Button("Whole world", systemImage: "globe.europe.africa") {
                    #if DEBUG
                    MapCameraTrace.begin(distance: cameraDistance)
                    #endif
                    showGlobe()
                }
                .help("Back out to the globe with every country you visited")
                .accessibilityIdentifier("map.globe")

                Button("Zoom to photos", systemImage: "photo.on.rectangle") {
                    #if DEBUG
                    MapCameraTrace.begin(distance: cameraDistance)
                    #endif
                    fitAll()
                }
                .help("Zoom in to the places your photos were taken")
                .disabled(snapshot.stops.isEmpty)
                .accessibilityIdentifier("map.fit")
            }
            .labelStyle(fit == .full ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.iconOnly))
        }
        .fixedSize()
        .padding(8)
        .paperFloatingPanel()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("map.toolbar")
    }

    /// Countries and cities are two separate lists, so they are two separate
    /// buttons; the distance stays plain text. The lists open from here
    /// instead of taking room beside the globe.
    private var worldSummary: some View {
        let statistics = world.statistics
        let summary = togetherEvaluation.displayedSummary
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            if togetherEvaluation.effectiveScope == .together {
                HStack(spacing: 4) {
                    Image(systemName: "person.2.fill")
                        .font(.caption)
                        .accessibilityHidden(true)
                    Text("Together", tableName: "MainWindow")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(Paper.accent)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("map.stats.togetherBadge")
            }

            MapStatDisclosureButton(
                count: summary.countryCount,
                title: "Countries",
                helpText: "Visited countries",
                identifier: "map.stats.countries",
                isActive: showingCountries
            ) {
                showingCities = false; wishlist.showingPopover = false; showingCountries.toggle()
            }
            .popover(isPresented: $showingCountries, arrowEdge: .bottom) {
                countryList
            }

            MapStatDisclosureButton(
                count: summary.cityCount,
                title: "Cities",
                helpText: "Visited cities",
                identifier: "map.stats.cities",
                isActive: showingCities
            ) {
                showingCountries = false; wishlist.showingPopover = false; showingCities.toggle()
            }
            .popover(isPresented: $showingCities, arrowEdge: .bottom) {
                cityList
            }

            if isWishlistAvailable {
                MacWishlistStatButton(
                    count: WishlistMatcher.visibleCount(from: MacWishlistBridge.entries(from: wishlistPlaces), for: .macStatsBar),
                    isActive: wishlist.showingPopover
                ) {
                    showingCountries = false; showingCities = false; wishlist.toggleStatsPopover()
                }
                .popover(isPresented: $wishlist.showingPopover, arrowEdge: .bottom) { wishlistPopover }
            }

            worldStat(value: statistics.formattedKilometres, title: "Kilometres")
            if world.isGeocoding {
                WaitingLine(text: String(localized: "Looking up countries"))
                    .font(.caption)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .paperFloatingPanel()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("map.stats")
    }

    private func worldStat(value: String, title: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(Paper.ink)
            Text(title)
                .font(.caption)
                .foregroundStyle(Paper.muted)
        }
    }

    private var countryList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Visited countries")
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 6)
                if world.didEncounterGeocodingError {
                    Label("Offline: new places named from the built-in map", systemImage: "wifi.slash")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
                ForEach(world.countrySummaries) { country in
                    MapPlaceListRow(
                        flag: country.flag,
                        name: country.name,
                        photoCount: country.photoCount,
                        rowIdentifier: "map.country.\(country.id)",
                        photosIdentifier: "map.country.photos.\(country.id)",
                        onShowOnMap: {
                            showingCountries = false
                            guard let center = country.firstCenter else { return }
                            flyTo(center, latitudeDelta: 8)
                        },
                        onShowPhotos: {
                            showingCountries = false
                            selection.showInLibrary(itemIDs(clusterIDs: country.clusterIDs), title: country.name)
                        }
                    )
                }
            }
            .padding(.bottom, 10)
        }
        .frame(width: 280)
        .frame(maxHeight: 360)
    }

    /// The same list as the countries, one row per big city.
    private var cityList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Visited cities")
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 6)
                if world.didEncounterGeocodingError {
                    Label("Offline: new places named from the built-in map", systemImage: "wifi.slash")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
                // The places Apple's lookup could not name come after the
                // cities, and the photos taken on the way last.
                ForEach(world.citySummaries + world.unnamedPlaces + world.journeys) { city in
                    MapPlaceListRow(
                        flag: city.flag,
                        name: city.name,
                        photoCount: city.photoCount,
                        rowIdentifier: "map.city.\(city.id)",
                        photosIdentifier: "map.city.photos.\(city.id)",
                        onShowOnMap: {
                            showingCities = false
                            guard let center = city.firstCenter else { return }
                            flyTo(center, latitudeDelta: 0.6)
                        },
                        onShowPhotos: {
                            showingCities = false
                            selection.showInLibrary(itemIDs(clusterIDs: city.clusterIDs), title: city.name)
                        }
                    )
                }
            }
            .padding(.bottom, 10)
        }
        .frame(width: 280)
        .frame(maxHeight: 360)
    }

    // MARK: Wishlist

    private var isWishlistAvailable: Bool { MacWishlistPolicy.current.isAvailable(isTopLevelFootprints: selection.mapScope == nil) }

    private var wishlistMatchResult: WishlistMatchResult {
        guard isWishlistAvailable, !wishlistPlaces.isEmpty else { return .empty }
        return wishlistMatches.value(for: MacWishlistMatchInput(
            wishes: MacWishlistBridge.entries(from: wishlistPlaces),
            snapshot: baseWorld.snapshot, geocoding: baseWorld.geocoding, offline: baseWorld.offline,
            context: togetherContext, manualCoordinates: manualCoordinates?.points ?? [:], dismissalState: wishlist.dismissalState
        ), calculate: MacWishlistBridge.evaluate)
    }

    private var visibleWishlistPins: [WishlistEntry] {
        WishlistMatcher.visibleMapPins(from: MacWishlistBridge.entries(from: wishlistPlaces), userShowsPins: showsWishlistPins)
    }

    private func wishlistPinPopoverBinding(for wishID: String) -> Binding<Bool> {
        Binding(
            get: { wishlist.pinPopoverID == wishID },
            set: { if !$0, wishlist.pinPopoverID == wishID { wishlist.pinPopoverID = nil } }
        )
    }

    private var wishlistPopover: some View {
        let active = wishlistPlaces.filter { !$0.isVisited }
        let visited = wishlistPlaces.filter(\.isVisited).sorted { ($0.visitedAt ?? .distantPast) > ($1.visitedAt ?? .distantPast) }
        let arrivals = Dictionary(wishlistMatchResult.pendingPrompts.map { ($0.wishID, $0) }, uniquingKeysWith: { first, _ in first })
        return MacWishlistPopover(
            activePlaces: active, visitedPlaces: visited, arrivingMatchesByWishID: arrivals,
            tripNamesByID: wishlist.tripNames, highlightedWishID: wishlist.highlightedID, showsPins: $showsWishlistPins,
            onAdd: { wishlist.openAddSheet() },
            onSelectPlace: { wishlist.closeAllPopovers(); if let lat = $0.latitude, let lon = $0.longitude { flyTo(GeoPoint(latitude: lat, longitude: lon), latitudeDelta: 4) } },
            onMarkVisited: { let m = arrivals[$0.id]; wishlist.handleWishRemovedFromPins(wishID: $0.id); _ = MacWishlistBridge.markVisited($0, visitedAt: m?.latestPhotoDate ?? .now, tripID: m?.suggestedTripID, in: modelContext); announceWishlistLitUp($0) },
            onReopen: { _ = MacWishlistBridge.reopen($0, in: modelContext); wishlist.dismissalState = MacWishlistBridge.readDismissalState() },
            onRemove: { wishlist.handleWishRemovedFromPins(wishID: $0.id); _ = MacWishlistBridge.remove($0, in: modelContext); wishlist.dismissalState = MacWishlistBridge.readDismissalState() },
            onOpenTrip: { wishlist.closeAllPopovers(); selection.showTrip($0) }
        )
    }

    private func acceptWishlistArrival(_ match: WishlistArrivalMatch) {
        guard let place = wishlistPlaces.first(where: { $0.id == match.wishID }) else { return }
        _ = MacWishlistBridge.markVisited(place, visitedAt: match.latestPhotoDate ?? .now, tripID: match.suggestedTripID, in: modelContext)
        announceWishlistLitUp(place)
    }

    private func announceWishlistLitUp(_ place: WishlistPlace) {
        let name = place.displayName
        wishlist.tripNames = MacWishlistBridge.tripNames(for: wishlistPlaces, in: modelContext)
        PaperAnnouncement.post(String(format: String(localized: "Added “%@” to your footprints", table: "MainWindow"), name))
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            wishlist.litUpNotice = (place.id, name)
            if let lat = place.latitude, let lon = place.longitude { wishlist.litUpPin = (place.id, name, GeoPoint(latitude: lat, longitude: lon)) }
        }
        wishlist.confirmationTask?.cancel()
        wishlist.confirmationTask = Task {
            try? await Task.sleep(for: Motion.confirmationLifetime); guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion)) { wishlist.litUpNotice = nil; wishlist.litUpPin = nil }
        }
    }

    /// Height of the photo row; a horizontal ScrollView otherwise takes all
    /// the vertical space it is offered and the strip covers the map.
    private static let photoRowHeight: CGFloat = 112

    @ViewBuilder
    private var bottomStrip: some View {
        if let selectedCluster, !selectedItems.isEmpty {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        selection.showInLibrary(selectedClusterItems.map(\.id), title: clusterDisplayName(selectedCluster))
                    } label: {
                        Text(clusterDisplayName(selectedCluster))
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .buttonStyle(.plain)
                    .help("Show in Moments")
                    .accessibilityIdentifier("map.panel.title")
                    HStack(spacing: 4) {
                        Text(selectedItems.count, format: .number)
                            .font(.caption)
                            .rollingDigits(selectedItems.count)
                        Text("photos")
                            .font(.caption)
                    }
                    .foregroundStyle(Paper.muted)
                    .fixedSize()
                    Spacer(minLength: 8)
                    Button {
                        selection.showInLibrary(selectedClusterItems.map(\.id), title: clusterDisplayName(selectedCluster))
                    } label: {
                        Label("Show in Moments", systemImage: "photo.on.rectangle")
                            .font(.callout)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("map.panel.show-in-library")
                    Button {
                        closePanel()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.cancelAction)
                    .help("Close")
                    .accessibilityLabel("Close photo strip")
                    .accessibilityIdentifier("map.panel.close")
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .padding(.top, 8)

                MapBottomStripScrollRow(
                    clusterID: selectedCluster.id,
                    items: selectedItems,
                    rowHeight: Self.photoRowHeight,
                    reduceMotion: reduceMotion,
                    onOpen: { open(itemID: $0) },
                    onShowInMoments: { selection.revealInLibrary($0) },
                    onOpenChapter: { selection.showTrip($0) }
                )
            }
            .frame(maxWidth: 720)
            // Opaque: map labels must not show through the photo strip.
            .paperFloatingPanel()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("map.panel")
            .padding(14)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    struct StripStep: Equatable {
        let anchorIndex: Int
        let scrollTargetIndex: Int
    }

    static func stripStep(currentAnchor: Int, delta: Int, count: Int, visibleCount: Int = 4) -> StripStep? {
        guard count > 0 else { return nil }
        let maxAnchor = max(0, count - visibleCount)
        let nextAnchor = min(max(0, currentAnchor + delta), maxAnchor)
        let targetIndex = delta > 0 ? min(nextAnchor + visibleCount - 1, count - 1) : nextAnchor
        return StripStep(anchorIndex: nextAnchor, scrollTargetIndex: targetIndex)
    }

    /// Slim warm-glass year-filter pill bar along the bottom of the map
    /// (`All · 2024 · 2025 · 2026`), shown only when geotagged photos span at
    /// least two distinct years and no place photo strip is open.
    @ViewBuilder
    private var yearScrubberBar: some View {
        if availableYears.count >= FootprintsYearFilter.minimumYears {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    yearPill(label: String(localized: "All"), year: nil)
                        .accessibilityIdentifier("map.year.all")
                    ForEach(availableYears, id: \.self) { year in
                        yearPill(label: String(year), year: year)
                            .accessibilityIdentifier("map.year.\(year)")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
            .scrollIndicators(.never)
            .fixedSize(horizontal: true, vertical: true)
            .frame(maxWidth: 520)
            .background(Paper.raised.opacity(0.94), in: Capsule())
            .shadow(color: Paper.shadow.opacity(0.14), radius: 10, y: 3)
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("map.yearScrubber")
            .transition(.opacity)
        }
    }

    private func yearPill(label: String, year: Int?) -> some View {
        MapYearPillButton(label: label, isSelected: selectedYear == year) {
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                selectedClusterID = nil
                selectedYear = year
            }
        }
    }

    /// Distinguishes "no geotagged photos at all" from "active filters or year
    /// left no geotagged photos", offering one-click reset for the latter.
    static func hasFilteredEmptyState(selectedYear: Int?, libraryFiltersActive: Bool) -> Bool {
        selectedYear != nil || libraryFiltersActive
    }

    private func resetMapFilters() {
        selectedYear = nil
        if selection.libraryFiltersActive {
            LibraryFilterState.shared.clearFilters(includingSearch: true)
        }
    }

    /// No pins: none of the photos this map was opened for has a location, or
    /// the active year/Library filters match no geotagged photos.
    private var emptyState: some View {
        let filtered = Self.hasFilteredEmptyState(selectedYear: selectedYear, libraryFiltersActive: selection.libraryFiltersActive)
        let togetherEmpty = !filtered && togetherEvaluation.effectiveScope == .together
        return VStack(spacing: 12) {
            PaperEmptyState(
                symbol: togetherEmpty ? "person.2" : "mappin.slash",
                title: filtered
                    ? String(localized: "No matching photos")
                    : togetherEmpty
                        ? String(localized: "No places together yet", table: "MainWindow")
                        : String(localized: "No geotagged photos"),
                message: filtered
                    ? String(localized: "Try changing your filters.")
                    : togetherEmpty
                        ? String(localized: "Places from shared chapters or days you both photographed appear here.", table: "MainWindow")
                        : String(localized: "Add a location to see places and routes.")
            )
            if filtered {
                Button(String(localized: "Clear filters")) {
                    resetMapFilters()
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("map.empty.clearFilters")
            } else if togetherEmpty {
                Button(String(localized: "Show all footprints", table: "MainWindow")) {
                    storedScopeRaw = FootprintsScope.all.rawValue
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("map.empty.showAll")
            }
        }
        .padding(.bottom, (filtered || togetherEmpty) ? 14 : 0)
        .frame(maxWidth: 320)
        .fixedSize(horizontal: false, vertical: true)
        .paperFloatingPanel()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .accessibilityIdentifier("map.empty")
    }

    private func mapStatus(text: LocalizedStringKey, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.callout)
            .foregroundStyle(Paper.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Paper.raised, in: Capsule())
            .shadow(color: Paper.shadow.opacity(0.12), radius: 6, y: 2)
    }

    /// Background fallback when `PhotoReplica`'s `PlaceTable` is unavailable:
    /// reads `Place` and override rows in two batch fetches on a fresh
    /// `ModelContext` off `@MainActor`.
    nonisolated static func buildPlaceIndex(in container: ModelContainer) -> NearestPlaceIndex {
        TripsScreen.placeIndex(in: ModelContext(container))
    }

    /// Localized VoiceOver label for a map strip card (avoids reading raw filenames/UUIDs).
    static func stripCardAccessibilityLabel(kind: MediaKind, captureDate: Date?) -> String {
        let kindText: String
        switch kind {
        case .video: kindText = String(localized: "Video")
        case .live: kindText = String(localized: "Live Photo")
        case .photo: kindText = String(localized: "Photo")
        }
        guard let captureDate else { return kindText }
        return "\(kindText), \(captureDate.formatted(date: .abbreviated, time: .omitted))"
    }

    // MARK: Behaviour

    /// Ids of pins that stand for several places start with this.
    private static let mergedPinPrefix = "grid-"
    /// Keys of the globe's merged-pin entries and of the visible ones.
    private static let worldKeyPrefix = "world|"
    private static let nearKeyPrefix = "near|"

    /// Cell size for merging globe pins: bigger cells the farther the camera.
    private var worldCellSize: Double {
        switch cameraDistance {
        case ..<6_000_000: return 2
        case ..<12_000_000: return 4
        default: return 8
        }
    }

    /// Photo counts per pin, rebuilt when stacks change: a burst counts once,
    /// and unstaking one brings its photos back into the count.
    private func refreshPinCounts() {
        pinCounts = Dictionary(
            snapshot.clusters.map { ($0.id, stacks.foldedCount($0.stopIDs)) },
            uniquingKeysWith: { first, _ in first }
        )
        // The globe's lines are rebuilt with its pins. A close view's snapshot
        // keeps every segment (`limit: .max`), so the globe gets at most 400 of
        // them and never draws a close-up route list.
        let worldSegments = MapRoutes.longest(snapshot.routeSegments, limit: 400)
        if worldSegments != globeSegments { globeSegments = worldSegments }
        worldCellDegrees = 0
        updateWorldClusters()
        updateVisibleClusters()
    }

    /// Recomputed only when the snapshot or the cell size changes.
    private func updateWorldClusters() {
        let size = worldCellSize
        guard size != worldCellDegrees else { return }
        worldCellDegrees = size
        let merged = MapPinGrid.merge(snapshot.clusters, cellDegrees: size)
        // A merged id can repeat at another cell size with other members, so its
        // name and count are rebuilt from scratch, never kept from last time.
        updateMergedEntries(for: merged, members: snapshot.clusters, prefix: Self.worldKeyPrefix)
        worldClusters = merged
    }

    /// Below the globe: the pins and routes the camera can see, so MapKit never
    /// has to draw thousands of annotations and polylines at once.
    private func updateVisibleClusters() {
        guard !isWorldView, let viewport else {
            clearMergedEntries(withPrefix: Self.nearKeyPrefix)
            if !visibleClusters.isEmpty { visibleClusters = [] }
            if !visibleSegments.isEmpty { visibleSegments = [] }
            return
        }

        var kept = viewport.clusters(snapshot.clusters)
        if let selectedClusterID {
            kept.removeAll { $0.id == selectedClusterID }
        }
        // Taken before merging: a merged pin is named after its first member.
        let members = kept
        if kept.count > 150 {
            kept = MapPinGrid.merge(kept, cellDegrees: max(viewport.latitudeDelta / 8, 0.0005))
        }
        // The selected place is drawn on its own, even when it sits just outside
        // the visible pins.
        if let selectedClusterID,
           let selected = snapshot.clusters.first(where: { $0.id == selectedClusterID }) {
            kept.append(selected)
        }
        updateMergedEntries(for: kept, members: members, prefix: Self.nearKeyPrefix)

        // A cluster keeps its id when its first photo stays, and a route keeps
        // "from->to", so ids alone miss a moved centre, new members or new
        // endpoints. Compare the values so the map never draws stale geometry.
        if kept != visibleClusters {
            visibleClusters = kept
        }
        let segments = MapRoutes.longest(viewport.segments(snapshot.routeSegments), limit: 400)
        if segments != visibleSegments {
            visibleSegments = segments
        }
    }

    /// Rebuilds one view's merged-pin names and counts from scratch: when a
    /// merged pin combines multiple distinct cities/places, labels it with the
    /// largest city plus the count of additional places instead of showing only
    /// one city name (`A-09`).
    private func updateMergedEntries(for pins: [PlaceCluster], members: [PlaceCluster], prefix: String) {
        var memberByStopID: [String: PlaceCluster] = [:]
        for member in members {
            for stopID in member.stopIDs where memberByStopID[stopID] == nil {
                memberByStopID[stopID] = member
            }
        }
        let unknown = String(localized: "Unknown place")
        var names = mergedNames.filter { !$0.key.hasPrefix(prefix) }
        var counts = mergedCounts.filter { !$0.key.hasPrefix(prefix) }
        for cluster in pins where cluster.id.hasPrefix(Self.mergedPinPrefix) {
            var seenMemberIDs = Set<String>()
            var mergedMembers: [PlaceCluster] = []
            for stopID in cluster.stopIDs {
                if let member = memberByStopID[stopID], seenMemberIDs.insert(member.id).inserted {
                    mergedMembers.append(member)
                }
            }
            let info = MapPinGrid.mergedLabelInfo(
                members: mergedMembers,
                nameOf: { member in clusterNames[member.id] ?? member.name },
                unknownName: unknown
            )
            names[prefix + cluster.id] = Self.formatMergedClusterLabel(
                primaryName: info.primaryName,
                extraPlaceCount: info.extraPlaceCount
            )
            counts[prefix + cluster.id] = stacks.foldedCount(cluster.stopIDs)
        }
        if names != mergedNames { mergedNames = names }
        if counts != mergedCounts { mergedCounts = counts }
    }

    /// Formats a merged globe pin label: `"<TopCity>"` when all merged stops
    /// share one place, or localized `"<TopCity> & N more"` when multiple
    /// distinct cities/places are grouped together.
    nonisolated static func formatMergedClusterLabel(primaryName: String, extraPlaceCount: Int) -> String {
        guard extraPlaceCount > 0 else { return primaryName }
        return String(format: String(localized: "%1$@ & %2$lld more"), primaryName, Int64(extraPlaceCount))
    }

    private func clearMergedEntries(withPrefix prefix: String) {
        if mergedNames.contains(where: { $0.key.hasPrefix(prefix) }) {
            mergedNames = mergedNames.filter { !$0.key.hasPrefix(prefix) }
        }
        if mergedCounts.contains(where: { $0.key.hasPrefix(prefix) }) {
            mergedCounts = mergedCounts.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    /// The merged-pin key of the view a pin is drawn in: the globe's pins and
    /// the visible pins keep separate entries.
    private func mergedKey(_ id: String) -> String {
        (isWorldView ? Self.worldKeyPrefix : Self.nearKeyPrefix) + id
    }

    /// The photos the map shows: the ones it was opened for, narrowed by the
    /// Library filters while any is on. `nil` is every photo.
    nonisolated static func shownIDs(scope: Set<String>?, filtered: Set<String>?) -> Set<String>? {
        guard let filtered else { return scope }
        guard let scope else { return filtered }
        return scope.intersection(filtered)
    }

    /// A pin's name: its own name, else the nearest named place within 1.5 km
    /// of its centre, else "Unknown place".
    nonisolated private static func displayName(of cluster: PlaceCluster, index: NearestPlaceIndex) -> String {
        if let name = cluster.name, !name.isEmpty { return name }
        if let center = cluster.center, let name = index.nearestName(to: center, within: 1_500) { return name }
        return String(localized: "Unknown place")
    }

    private func clusterDisplayName(_ cluster: PlaceCluster) -> String {
        mergedNames[mergedKey(cluster.id)]
            ?? clusterNames[cluster.id]
            ?? String(localized: "Unknown place")
    }

    /// On the globe a pin flies down to its city; closer in it opens the
    /// place's photos along the bottom. A merged pin below the globe first
    /// zooms in on the places it stands for.
    private func pinClicked(_ cluster: PlaceCluster) {
        lastMarkerSelection = Date()
        if isWorldView {
            guard let center = cluster.center else { return }
            flyTo(center, latitudeDelta: viewModel.thresholds.city * 0.9)
            return
        }
        if cluster.id.hasPrefix(Self.mergedPinPrefix), let center = cluster.center {
            flyTo(center, latitudeDelta: max((viewport?.latitudeDelta ?? 1) / 4, 0.002))
            return
        }
        selectedClusterID = cluster.id
        selection.select(viewModel.selectionIDs(for: cluster), focus: cluster.stopIDs.first)
    }

    private func closePanel() {
        // A selection made in another screen with no visible strip stays.
        guard selectedCluster != nil, !selectedItems.isEmpty else { return }
        selectedClusterID = nil
        selection.clear()
    }

    /// A photo in the strip opens in the large viewer, paging through the strip.
    private func open(itemID: String) {
        lastMarkerSelection = Date()
        selection.select([itemID], focus: itemID)
        selection.openViewer(itemID, in: selectedClusterItems.map(\.id))
    }

    /// A cluster id names its zoom level and its first photo, so the same
    /// place gets another id in a snapshot built at another level. When that
    /// happens, keep the strip open on the selected photos' new cluster.
    private func keepSelectedCluster(in newSnapshot: PlacesViewModel.Snapshot) {
        guard let selectedClusterID else { return }
        let isStillThere: Bool = newSnapshot.clusters.contains { cluster in
            cluster.id == selectedClusterID
        }
        guard !isStillThere else { return }
        let focusedID: String? = selection.focusedItemID
        let selectedID: String? = selection.selectedItemIDs.sorted().first { itemID in
            newSnapshot.coordinateByID[itemID] != nil
        }
        let anchor: String? = focusedID ?? selectedID
        self.selectedClusterID = anchor.flatMap { itemID in
            newSnapshot.cluster(containing: itemID)?.id
        }
    }

    /// Tells the window which place is open, so the back button can bring
    /// the map back to it after a jump to the Library or a chapter.
    private func rememberOpenPlace() {
        var itemID: String? = nil
        if let selectedClusterID,
           let cluster = snapshot.clusters.first(where: { (cluster: PlaceCluster) -> Bool in cluster.id == selectedClusterID }) {
            if let focused = selection.focusedItemID, cluster.stopIDs.contains(focused) {
                itemID = focused
            } else {
                itemID = cluster.stopIDs.first
            }
        }
        if selection.mapOpenPlaceItemID != itemID { selection.mapOpenPlaceItemID = itemID }
    }

    private func focus(on itemID: String?) {
        // A pin clicked here is already on screen; only selections made in
        // other screens move the camera.
        guard Date().timeIntervalSince(lastMarkerSelection) > 0.4 else { return }
        guard let itemID, let coordinate = snapshot.coordinateByID[itemID] else { return }
        moveCamera(to: .region(viewModel.focusRegion(for: coordinate)), isGlobe: false)
        selectedClusterID = snapshot.cluster(containing: itemID)?.id
    }

    /// "Zoom to photos": frame the city group nearest the middle of what is on
    /// screen, so its routes fill the map. With no group to pick, or a group
    /// whose photos are not in the current snapshot, fall back to every photo.
    private func fitAll() {
        let allStops: [PhotoStop] = snapshot.stops
        guard !allStops.isEmpty else { return }
        let point: GeoPoint = focusPoint
        let cluster: PlaceCluster? = FootprintsFocus.nearestCluster(to: point, in: world.snapshot.cityClusters)
        let clusterStopIDs: Set<String> = Set(cluster?.stopIDs ?? [])
        let clusterStops: [PhotoStop] = allStops.filter { stop in
            clusterStopIDs.contains(stop.id)
        }
        let stops: [PhotoStop] = clusterStops.isEmpty ? allStops : clusterStops
        selectedClusterID = nil
        moveCamera(to: .region(viewModel.initialRegion(for: stops)), isGlobe: false)
    }

    /// The middle of the map on screen, or the globe's target before MapKit
    /// has reported a region.
    private var focusPoint: GeoPoint {
        guard let viewport else { return world.snapshot.cameraTarget.center }
        return GeoPoint(latitude: viewport.centerLatitude, longitude: viewport.centerLongitude)
    }

    private func flyTo(_ center: GeoPoint, latitudeDelta: Double) {
        let region = MKCoordinateRegion(
            center: center.coordinate,
            span: MKCoordinateSpan(latitudeDelta: latitudeDelta, longitudeDelta: latitudeDelta)
        )
        moveCamera(to: .region(region), isGlobe: false)
    }

    private func showGlobe() {
        selectedClusterID = nil
        moveCamera(to: globePosition(world.snapshot.cameraTarget), isGlobe: true)
    }

    private func refitGlobeOverview() {
        guard isShowingGlobeOverview else { return }
        moveCamera(to: globePosition(world.snapshot.cameraTarget), isGlobe: true, animated: false)
    }

    /// The globe fills most of the shorter side of the map and stays whole.
    private func globePosition(_ target: FootprintsCameraTarget) -> MapCameraPosition {
        .camera(MapCamera(centerCoordinate: target.coordinate, distance: FootprintsCameraTarget.globeDistance(fitting: mapSize)))
    }

    private func moveCamera(to position: MapCameraPosition, isGlobe: Bool, animated: Bool = true) {
        isShowingGlobeOverview = isGlobe
        var reducesMotion: Bool = reduceMotion
        #if DEBUG
        MapCameraTrace.note("reduceMotion=\(reduceMotion)")
        if MapCameraTrace.forcesMotion { reducesMotion = false }
        #endif
        guard animated, !reducesMotion, let target = flightCamera(for: position) else {
            #if DEBUG
            MapCameraTrace.note("path=instant")
            #endif
            cameraWatch.cancelFlight()
            // MapKit reports nothing for a move to where the camera already is,
            // so only a real move waits for its report.
            awaitingProgrammaticCamera = isGlobe && position != cameraPosition
            cameraPosition = position
            return
        }
        let start: MapFlightCamera = cameraWatch.latest ?? MapFlightCamera(cameraPosition.camera ?? MapCamera(
            centerCoordinate: world.snapshot.cameraTarget.coordinate,
            distance: FootprintsCameraTarget.globeDistanceMetres
        ))
        if start.isClose(to: target) {
            cameraWatch.cancelFlight()
            awaitingProgrammaticCamera = false
            return
        }
        awaitingProgrammaticCamera = isGlobe
        // A flight through the zoom levels instead of SwiftUI's animation,
        // which moves the distance evenly in metres and so does most of the
        // zooming in the last frames (see MapFlight). MapKit's own keyframe
        // animator showed the destination for one frame before starting, so
        // the flight sets the camera itself, frame by frame. Only the map
        // reads the position, so a frame redraws the map and nothing else.
        let flight = MapFlight(from: start, to: target, distanceCeiling: FootprintsCameraTarget.globeDistance(fitting: mapSize))
        #if DEBUG
        MapCameraTrace.note("path=flight \(String(format: "%.2f", flight.duration))s")
        #endif
        let binding: Binding<MapCameraPosition> = $cameraPosition
        cameraWatch.fly(flight, interrupted: flightInterrupted) { camera in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                binding.wrappedValue = .camera(MapCamera(camera))
            }
        }
    }

    /// Where a camera position puts the camera; a region becomes the
    /// distance that fits it in the map, looking straight down, north up.
    private func flightCamera(for position: MapCameraPosition) -> MapFlightCamera? {
        if let camera = position.camera {
            return MapFlightCamera(camera)
        }
        guard let region = position.region else { return nil }
        let distance: Double = MapFlight.distance(
            fittingLatitudeDelta: region.span.latitudeDelta,
            longitudeDelta: region.span.longitudeDelta,
            at: region.center.latitude,
            width: Double(mapSize.width),
            height: Double(mapSize.height)
        )
        let ceiling: Double = FootprintsCameraTarget.globeDistance(fitting: mapSize)
        return MapFlightCamera(
            latitude: region.center.latitude,
            longitude: region.center.longitude,
            distance: min(distance, ceiling)
        )
    }

    @MainActor
    private func resolveBaseWorldGeocoding() async {
        let snapshot = baseWorld.snapshot
        guard !snapshot.cityClusters.isEmpty else {
            baseWorld.setGeocodingStatus(isGeocoding: false, didEncounterError: false)
            world.setGeocodingStatus(isGeocoding: false, didEncounterError: false)
            return
        }
        baseWorld.setGeocodingStatus(isGeocoding: true, didEncounterError: false)
        world.setGeocodingStatus(isGeocoding: true, didEncounterError: false)
        let resolver = geocodeResolver ?? FootprintsGeocodeResolver.forThisLaunch()
        geocodeResolver = resolver
        // Names arrive as they are found: at the shared pace of about 40
        // lookups a minute, a large library takes minutes to name in full.
        let batch = await resolver.resolve(clusters: snapshot.cityClusters, probes: snapshot.probes) { partial in
            guard !Task.isCancelled else { return }
            applyGeocodingUpdate(partial, isGeocoding: true, didEncounterError: false)
        }
        guard !Task.isCancelled else { return }
        applyGeocodingUpdate(batch, isGeocoding: false, didEncounterError: batch.didEncounterError)
    }

    @MainActor
    private func applyGeocodingUpdate(_ batch: FootprintsGeocodeBatch, isGeocoding: Bool, didEncounterError: Bool) {
        baseWorld.apply(batch, isGeocoding: isGeocoding, didEncounterError: didEncounterError)
        world.apply(batch, isGeocoding: isGeocoding, didEncounterError: didEncounterError)
        let previousEvaluation = togetherEvaluation
        recomputeTogetherEvaluationOnMain()
        if MapTogetherFootprints.needsPinRebuildAfterGeocoding(
            previous: previousEvaluation,
            updated: togetherEvaluation
        ) {
            togetherGeocodeRevision &+= 1
        }
    }

    @MainActor
    private func recomputeTogetherEvaluationOnMain() {
        togetherEvaluation = togetherEvaluations.value(
            for: togetherInput(requestedScope: requestedScope), calculate: MapTogetherFootprints.evaluate
        )
    }

    private func togetherInput(requestedScope: FootprintsScope) -> MapTogetherInput {
        MapTogetherInput(
            snapshot: baseWorld.snapshot, geocoding: baseWorld.geocoding,
            offline: baseWorld.offline, nothingFound: baseWorld.nothingFound,
            context: togetherContext, requestedScope: requestedScope,
            visiblePhotoIDs: togetherVisiblePhotoIDs
        )
    }

    private func itemIDs(clusterIDs: [String]) -> [String] {
        let ids = Set(clusterIDs)
        return (world.snapshot.cityClusters + world.snapshot.journeys.map(\.cluster))
            .filter { ids.contains($0.id) }
            .flatMap(\.stopIDs)
    }

    private func midpoint(_ from: GeoPoint, _ to: GeoPoint) -> CLLocationCoordinate2D {
        GeoPoint.centre(of: [from, to])?.coordinate ?? from.coordinate
    }

    private func routeBearing(_ from: GeoPoint, _ to: GeoPoint) -> Double {
        let radians = Double.pi / 180
        let latitude1 = from.latitude * radians
        let latitude2 = to.latitude * radians
        let deltaLongitude = (to.longitude - from.longitude) * radians
        return atan2(
            sin(deltaLongitude) * cos(latitude2),
            cos(latitude1) * sin(latitude2) - sin(latitude1) * cos(latitude2) * cos(deltaLongitude)
        )
    }
}

/// Visited countries for the globe: city clusters and their reverse-geocoded
/// countries, independent of the current zoom level.
private struct MapWorldState {
    var snapshot = FootprintsSnapshot.empty
    var geocoding: [String: FootprintsGeocodeResult] = [:]
    /// Clusters Apple's lookup knew nothing about.
    var nothingFound: Set<String> = []
    /// What the map built into the app says about the clusters Apple's
    /// lookup could not name.
    var offline: [String: OfflinePlace] = [:]
    var isGeocoding = false
    var didEncounterGeocodingError = false

    mutating func setGeocodingStatus(isGeocoding: Bool, didEncounterError: Bool) {
        self.isGeocoding = isGeocoding
        self.didEncounterGeocodingError = didEncounterError
    }

    mutating func apply(_ batch: FootprintsGeocodeBatch, isGeocoding: Bool, didEncounterError: Bool) {
        geocoding = batch.results
        nothingFound = batch.nothingFound
        offline = batch.offline
        self.isGeocoding = isGeocoding
        self.didEncounterGeocodingError = didEncounterError
    }

    var statistics: FootprintsStatistics {
        FootprintsCalculator.statistics(for: snapshot, geocoding: geocoding, offline: offline, nothingFound: nothingFound)
    }

    var countrySummaries: [FootprintsCountrySummary] {
        FootprintsCountrySummary.build(clusters: snapshot.cityClusters, geocoding: geocoding, offline: offline)
    }

    var citySummaries: [FootprintsCitySummary] {
        FootprintsCitySummary.build(clusters: snapshot.cityClusters, geocoding: geocoding)
    }

    /// After the cities, not counted among them.
    var unnamedPlaces: [FootprintsCitySummary] {
        FootprintsCitySummary.unnamedPlaces(clusters: snapshot.cityClusters, nothingFound: nothingFound, offline: offline, geocoding: geocoding)
    }

    /// Last, not counted.
    var journeys: [FootprintsCitySummary] {
        FootprintsCitySummary.journeys(snapshot.journeys, geocoding: geocoding, offline: offline)
    }
}

/// The small point under a photo pin.
private struct MapPinPointer: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private enum MapScreenStyle: String, CaseIterable, Identifiable {
    case satellite
    case standard

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .satellite: return "Satellite"
        case .standard: return "Standard"
        }
    }

    var localizedTitle: String {
        switch self {
        case .satellite: return String(localized: "Satellite")
        case .standard: return String(localized: "Standard")
        }
    }

    /// Satellite with labels: a real globe from far away and readable
    /// street and place names up close.
    var value: MapStyle {
        switch self {
        case .satellite: return .hybrid(elevation: .realistic)
        case .standard: return .standard(elevation: .realistic)
        }
    }
}

@MainActor
private final class MapNetworkMonitor: ObservableObject, @unchecked Sendable {
    @Published private(set) var isOffline = false
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor [weak self] in
                self?.isOffline = offline
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.example.Moments.map-network"))
    }

    deinit {
        monitor.cancel()
    }
}

/// Lets one control switch between label styles depending on the room it has.
private struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView

    init<S: LabelStyle>(_ style: S) {
        make = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View {
        make(configuration)
    }
}

private struct MapStatDisclosureButton: View {
    let count: Int
    let title: LocalizedStringKey
    let helpText: LocalizedStringKey
    let identifier: String
    let isActive: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(count, format: .number)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(isActive ? Paper.accent : Paper.ink)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(isActive ? Paper.accent : Paper.muted)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isActive ? Paper.accent : Paper.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
                    .fill(isActive ? Paper.accent.opacity(0.08) : (isHovered ? Paper.wellHover : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityIdentifier(identifier)
    }
}

private struct MapPlaceListRow: View {
    let flag: String
    let name: String
    let photoCount: Int
    let rowIdentifier: String
    let photosIdentifier: String
    let onShowOnMap: () -> Void
    let onShowPhotos: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onShowOnMap) {
                HStack(spacing: 10) {
                    Text(flag)
                        .font(.title3)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .foregroundStyle(Paper.ink)
                        Text(String(localized: "\(photoCount) photos"))
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                    }
                    Spacer(minLength: 8)
                }
                .padding(.leading, 16)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show on the map")
            .accessibilityIdentifier(rowIdentifier)

            Button(action: onShowPhotos) {
                Image(systemName: "photo.on.rectangle")
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .padding(.trailing, 8)
            .help(String(format: String(localized: "Show photos from %@"), name))
            .accessibilityLabel(String(format: String(localized: "Show photos from %@"), name))
            .accessibilityIdentifier(photosIdentifier)
        }
        .background(isHovered ? Paper.wellHover : Color.clear)
        .onHover { isHovered = $0 }
    }
}

/// Value state for `MapBottomStripScrollRow`'s paging arrows so closing and
/// reopening the strip or switching places always resets the anchor to `0`.
struct MapStripScrollState: Equatable {
    private(set) var clusterID: String?
    private(set) var anchorIndex: Int = 0

    mutating func open(clusterID: String) {
        self.clusterID = clusterID
        self.anchorIndex = 0
    }

    mutating func close() {
        clusterID = nil
        anchorIndex = 0
    }

    mutating func clamp(itemCount: Int, visibleCount: Int = 4) {
        anchorIndex = min(anchorIndex, max(0, itemCount - visibleCount))
    }

    mutating func step(by delta: Int, itemCount: Int, visibleCount: Int = 4) -> Int? {
        guard let step = MapScreen.stripStep(
            currentAnchor: anchorIndex,
            delta: delta,
            count: itemCount,
            visibleCount: visibleCount
        ) else { return nil }
        anchorIndex = step.anchorIndex
        return step.scrollTargetIndex
    }

    var isPreviousDisabled: Bool { anchorIndex <= 0 }

    func isNextDisabled(itemCount: Int, visibleCount: Int = 4) -> Bool {
        anchorIndex >= max(0, itemCount - visibleCount)
    }
}

/// Owns the bottom photo strip's scroll anchor so closing and reopening the
/// strip (or switching clusters) always starts cleanly at index `0`.
struct MapBottomStripScrollRow: View {
    let clusterID: String
    let items: [MediaItem]
    let rowHeight: CGFloat
    let reduceMotion: Bool
    let onOpen: (String) -> Void
    let onShowInMoments: (String) -> Void
    let onOpenChapter: (String) -> Void

    @State private var scrollState = MapStripScrollState()

    var body: some View {
        ScrollViewReader { proxy in
            HStack(spacing: 4) {
                if items.count > 4 {
                    MapStripStepButton(
                        systemImage: "chevron.left",
                        label: String(localized: "Previous photo"),
                        identifier: "map.panel.scroll.previous",
                        isDisabled: scrollState.isPreviousDisabled
                    ) {
                        stepStrip(by: -3, proxy: proxy)
                    }
                }
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(items) { item in
                            MapStripPhotoButton(
                                item: item,
                                onOpen: { onOpen(item.id) },
                                onShowInMoments: { onShowInMoments(item.id) },
                                onOpenChapter: item.tripID.map { tripID in { onOpenChapter(tripID) } }
                            )
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, items.count > 4 ? 4 : 12)
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.hidden)
                .frame(height: rowHeight)
                if items.count > 4 {
                    MapStripStepButton(
                        systemImage: "chevron.right",
                        label: String(localized: "Next photo"),
                        identifier: "map.panel.scroll.next",
                        isDisabled: scrollState.isNextDisabled(itemCount: items.count)
                    ) {
                        stepStrip(by: 3, proxy: proxy)
                    }
                }
            }
            .padding(.horizontal, items.count > 4 ? 4 : 0)
            .onAppear { scrollState.open(clusterID: clusterID) }
            .onDisappear { scrollState.close() }
            .onChange(of: clusterID, initial: true) { _, nextID in
                scrollState.open(clusterID: nextID)
            }
            .onChange(of: items.count) { _, newCount in
                scrollState.clamp(itemCount: newCount)
            }
        }
    }

    private func stepStrip(by delta: Int, proxy: ScrollViewProxy) {
        guard let targetIndex = scrollState.step(by: delta, itemCount: items.count) else { return }
        let targetID = items[targetIndex].id
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            proxy.scrollTo(targetID, anchor: delta < 0 ? .leading : .trailing)
        }
    }
}

private struct MapStripStepButton: View {
    let systemImage: String
    let label: String
    let identifier: String
    let isDisabled: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.muted)
                .opacity(isDisabled ? 0.35 : 1)
                .frame(width: 24, height: 75)
                .background(
                    !isDisabled && isHovered ? Paper.wellHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

struct MapStripPhotoButton: View {
    let item: MediaItem
    let onOpen: () -> Void
    let onShowInMoments: () -> Void
    let onOpenChapter: (() -> Void)?
    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .bottomTrailing) {
                    ThumbnailView(item: item, width: 224, height: 150)
                        .frame(width: 112, height: 75)
                        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
                                .strokeBorder(
                                    isHovered ? Paper.accent.opacity(0.6) : Paper.shadow.opacity(0.08),
                                    lineWidth: isHovered ? 1.5 : 0.5
                                )
                        )
                    if item.kind == .video {
                        HStack(spacing: 3) {
                            Image(systemName: "video.fill")
                                .font(.caption2)
                            if let durationText = LibraryMediaDurationFormat.text(for: item.duration) {
                                Text(verbatim: durationText)
                                    .font(.caption2.monospacedDigit())
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Paper.shadow.opacity(0.55), in: Capsule())
                        .padding(4)
                    } else if item.kind == .live {
                        Image(systemName: "livephoto")
                            .font(.caption2)
                            .foregroundStyle(.white)
                            .padding(4)
                            .shadow(color: Paper.shadow.opacity(0.4), radius: 2)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(MapScreen.stripCardAccessibilityLabel(kind: item.kind, captureDate: item.effectiveCaptureDate))
                .accessibilityIdentifier("map.panel.photo.\(item.id)")
                Self.dateCaptionView(for: item.effectiveCaptureDate, isHovered: isHovered)
            }
            .frame(width: 112, alignment: .leading)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Open photo")
        .contextMenu {
            Button("Open photo", action: onOpen)
            Button("Show in Moments", action: onShowInMoments)
            if let onOpenChapter {
                Button("Open Chapter", action: onOpenChapter)
            }
        }
    }

    /// Visible date caption beneath the thumbnail, hidden from VoiceOver
    /// because the thumbnail `ZStack` already speaks kind + capture date once.
    @ViewBuilder
    static func dateCaptionView(for date: Date?, isHovered: Bool) -> some View {
        if let date {
            Text(date, format: .dateTime.year().month().day())
                .font(.caption2)
                .foregroundStyle(isHovered ? Paper.ink : Paper.muted)
                .accessibilityHidden(true)
        }
    }
}

private struct MapYearPillButton: View {
    let label: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(isSelected ? Paper.accent : Paper.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    isSelected ? Paper.accent.opacity(0.12) : (isHovered ? Paper.wellHover : Color.clear),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
