import Foundation
import MomentsCore

/// Centralized copy and visibility policy for the Mac Footprints
/// `All footprints | Together` segmented switch (Batch 5 P-Map / M2).
struct MacFootprintsScopePolicy: Equatable, Sendable {
    static let current = MacFootprintsScopePolicy()
    static let sceneStorageKey = "map.footprintsScope"

    let filterPolicy: TogetherFootprintsPolicy
    let hidesOnScopedMapOverlay: Bool

    init(filterPolicy: TogetherFootprintsPolicy = .default, hidesOnScopedMapOverlay: Bool = true) {
        self.filterPolicy = filterPolicy
        self.hidesOnScopedMapOverlay = hidesOnScopedMapOverlay
    }
}

extension FootprintsScope {
    var macSegmentTitle: String {
        switch self {
        case .all: return String(localized: "All footprints", table: "MainWindow")
        case .together: return String(localized: "Together", table: "MainWindow")
        }
    }
}

/// Plain-value per-photo signals fed into `MomentsCore.TogetherFootprintsFilter`.
struct MapTogetherPhotoSignals: Equatable, Sendable {
    let id: String
    let tripID: String?
    let owner: TogetherParticipant
    let dayKey: String?
    let timeZoneOffsetMinutes: Int?
    let timeZoneIdentifier: String?

    init(id: String, tripID: String? = nil, owner: TogetherParticipant = .me,
         dayKey: String? = nil, timeZoneOffsetMinutes: Int? = nil, timeZoneIdentifier: String? = nil) {
        self.id = id; self.tripID = tripID; self.owner = owner
        self.dayKey = dayKey; self.timeZoneOffsetMinutes = timeZoneOffsetMinutes
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    init(record: PhotoRecord) {
        let isOwn = record.ownerAccountID.map { $0 == MomentsAccount.localID }
            ?? (record.sourceRaw != SyncModelCoding.sharedSourceRaw)
        self.init(
            id: record.id, tripID: record.tripRelationID ?? record.tripID, owner: isOwn ? .me : .partner,
            dayKey: record.dayKey, timeZoneOffsetMinutes: record.localTimeZoneOffsetMinutes,
            timeZoneIdentifier: record.timeZoneIdentifier
        )
    }

    init(item: MediaItem) {
        self.init(
            id: item.id, tripID: item.trip?.id ?? item.tripID,
            owner: SyncModelCoding.isOwnPhoto(item) ? .me : .partner,
            dayKey: PhotoNoteDay.key(
                localDayKey: item.localDayKey,
                dateWasCorrected: item.userCorrectedCaptureDateUTC != nil,
                effectiveCaptureDate: item.effectiveCaptureDate
            ),
            timeZoneOffsetMinutes: item.localTimeZoneOffsetMinutes,
            timeZoneIdentifier: item.timeZoneIdentifier
        )
    }
}

/// Immutable snapshot of sharing, face-relation, and photo signals for evaluation.
struct MapTogetherContext: Equatable, Sendable {
    let signalsByID: [String: MapTogetherPhotoSignals]
    let factsByID: [String: MapPhotoFacts]
    let mePersonID: String?
    let partnerPersonID: String?
    let myFacePhotoIDs: Set<String>
    let partnerFacePhotoIDs: Set<String>
    let sharedTripIDs: Set<String>
    let hasPartnerOrSharing: Bool
    let isTopLevelFootprints: Bool
    /// Each photo's local day. It never depends on place names, so it is worked
    /// out once here, off the main thread, not again for every name that arrives.
    let dayOrdinalByID: [String: Int]

    init(signalsByID: [String: MapTogetherPhotoSignals], factsByID: [String: MapPhotoFacts],
         mePersonID: String?, partnerPersonID: String?,
         myFacePhotoIDs: Set<String>, partnerFacePhotoIDs: Set<String>, sharedTripIDs: Set<String>,
         hasPartnerOrSharing: Bool, isTopLevelFootprints: Bool) {
        self.signalsByID = signalsByID; self.factsByID = factsByID
        self.mePersonID = mePersonID; self.partnerPersonID = partnerPersonID
        self.myFacePhotoIDs = myFacePhotoIDs; self.partnerFacePhotoIDs = partnerFacePhotoIDs
        self.sharedTripIDs = sharedTripIDs
        self.hasPartnerOrSharing = hasPartnerOrSharing; self.isTopLevelFootprints = isTopLevelFootprints
        var days: [String: Int] = [:]
        days.reserveCapacity(max(signalsByID.count, factsByID.count))
        func addDay(of id: String) {
            let signal = signalsByID[id]
            days[id] = TogetherFootprintsPhoto.resolveDayOrdinal(
                dayKey: signal?.dayKey, date: factsByID[id]?.date,
                timeZoneOffsetMinutes: signal?.timeZoneOffsetMinutes,
                timeZoneIdentifier: signal?.timeZoneIdentifier
            )
        }
        for id in factsByID.keys { addDay(of: id) }
        for id in signalsByID.keys where factsByID[id] == nil { addDay(of: id) }
        dayOrdinalByID = days
    }

    static let empty = MapTogetherContext(
        signalsByID: [:], factsByID: [:], mePersonID: nil, partnerPersonID: nil,
        myFacePhotoIDs: [], partnerFacePhotoIDs: [], sharedTripIDs: [],
        hasPartnerOrSharing: false, isTopLevelFootprints: true
    )
}

/// View-model output produced by `MapTogetherFootprints.evaluate(...)`.
struct MapTogetherEvaluation: Equatable, Sendable {
    let result: TogetherFootprintsResult
    let showsToggle: Bool
    let effectiveScope: FootprintsScope
    let displayedSummary: FootprintsCountSummary

    static let empty = MapTogetherEvaluation(
        result: TogetherFootprintsFilter.evaluate(photos: []),
        showsToggle: false, effectiveScope: .all, displayedSummary: .empty
    )
}

/// Everything `MapTogetherFootprints.evaluate(...)` reads, so that a batch of
/// place names that changes nothing is answered by `LastResult`.
struct MapTogetherInput: Equatable {
    let snapshot: FootprintsSnapshot
    let geocoding: [String: FootprintsGeocodeResult]
    let offline: [String: OfflinePlace]
    let nothingFound: Set<String>
    let context: MapTogetherContext
    let requestedScope: FootprintsScope
    let visiblePhotoIDs: Set<String>?
}

/// Bridges Mac `LibraryStore` / `FootprintsSnapshot` state into
/// `MomentsCore.TogetherFootprintsFilter` without duplicating the rule.
enum MapTogetherFootprints {
    @MainActor
    static func loadSignals(from store: LibraryStore) async -> [String: MapTogetherPhotoSignals]? {
        let ids = store.regularIDs, models = store.regularItems, revision = store.revision
        guard ids.count == models.count, store.photoReplica.isReady,
              let handOff = store.photoReplica.photosSnapshot().map(SnapshotHandOff.init) else {
            return Dictionary(
                models.enumerated().compactMap { index, item in
                    (index < ids.count && store.isRemovedPendingRebuild(ids[index]))
                        ? nil : (item.id, MapTogetherPhotoSignals(item: item))
                },
                uniquingKeysWith: { first, _ in first }
            )
        }
        let extracted: ([String: MapTogetherPhotoSignals], [Int]) = await Task.detached(priority: .userInitiated) {
            guard let snapshot = handOff.take() else { return ([:], Array(ids.indices)) }
            var signals: [String: MapTogetherPhotoSignals] = [:]
            signals.reserveCapacity(ids.count)
            var missing: [Int] = []
            for (index, id) in ids.enumerated() {
                if let record = snapshot.tables.record(for: id) { signals[id] = MapTogetherPhotoSignals(record: record) }
                else { missing.append(index) }
            }
            return (signals, missing)
        }.value
        guard !Task.isCancelled, store.revision == revision else { return nil }
        var signals = extracted.0
        for index in extracted.1 where !store.isRemovedPendingRebuild(ids[index]) {
            signals[models[index].id] = MapTogetherPhotoSignals(item: models[index])
        }
        return signals
    }

    @MainActor
    static func sharedTripIDs(from sharing: SharingController?) -> Set<String> {
        sharing.map { $0.effectiveSharedTripIDs.union($0.sharedTripIDs) } ?? []
    }

    static func isSharingActive(_ phase: SharingController.Phase?) -> Bool {
        if case .invited = phase { return true }
        if case .shared = phase { return true }
        return false
    }

    static func hasPartnerOrSharing(
        sharingPhase: SharingController.Phase?, sharedTripIDs: Set<String>,
        partnerPersonID: String?, signalsByID: [String: MapTogetherPhotoSignals]
    ) -> Bool {
        if isSharingActive(sharingPhase) || !sharedTripIDs.isEmpty { return true }
        if let partner = partnerPersonID?.trimmingCharacters(in: .whitespacesAndNewlines), !partner.isEmpty { return true }
        return signalsByID.values.contains { $0.owner == .partner }
    }

    static func makePhotos(
        snapshot: FootprintsSnapshot, geocoding: [String: FootprintsGeocodeResult],
        offline: [String: OfflinePlace], nothingFound: Set<String>, context: MapTogetherContext
    ) -> [TogetherFootprintsPhoto] {
        var photos: [TogetherFootprintsPhoto] = []
        photos.reserveCapacity(snapshot.photoCount + snapshot.journeys.reduce(0) { $0 + $1.cluster.stopIDs.count })
        for cluster in snapshot.cityClusters {
            let geocode = geocoding[cluster.id], offlinePlace = offline[cluster.id]
            let isUnnamed = geocode == nil && (nothingFound.contains(cluster.id) || offlinePlace != nil)
            for stopID in cluster.stopIDs {
                let signal = context.signalsByID[stopID]
                photos.append(TogetherFootprintsPhoto(
                    id: stopID, tripID: signal?.tripID,
                    countryCode: geocode?.countryCode ?? offlinePlace?.countryCode,
                    cityName: geocode?.cityName, cityClusterID: cluster.id,
                    dayOrdinal: context.dayOrdinalByID[stopID],
                    owner: signal?.owner, faces: resolvedFaces(for: stopID, context: context),
                    isInTransit: false, isUnnamedPlace: isUnnamed
                ))
            }
        }
        for journey in snapshot.journeys {
            for stopID in journey.cluster.stopIDs {
                let signal = context.signalsByID[stopID]
                photos.append(TogetherFootprintsPhoto(
                    id: stopID, tripID: signal?.tripID,
                    dayOrdinal: context.dayOrdinalByID[stopID],
                    owner: signal?.owner, isInTransit: true
                ))
            }
        }
        return photos
    }

    static func evaluate(_ input: MapTogetherInput) -> MapTogetherEvaluation {
        evaluate(
            snapshot: input.snapshot, geocoding: input.geocoding, offline: input.offline,
            nothingFound: input.nothingFound, context: input.context,
            requestedScope: input.requestedScope, visiblePhotoIDs: input.visiblePhotoIDs
        )
    }

    static func evaluate(
        snapshot: FootprintsSnapshot, geocoding: [String: FootprintsGeocodeResult],
        offline: [String: OfflinePlace], nothingFound: Set<String>,
        context: MapTogetherContext, requestedScope: FootprintsScope,
        visiblePhotoIDs: Set<String>? = nil, policy: MacFootprintsScopePolicy = .current
    ) -> MapTogetherEvaluation {
        let photos = makePhotos(
            snapshot: snapshot, geocoding: geocoding, offline: offline,
            nothingFound: nothingFound, context: context
        )
        let baseResult = TogetherFootprintsFilter.evaluate(
            photos: photos, sharedTripIDs: context.sharedTripIDs, policy: policy.filterPolicy
        )
        let showsToggle = (!policy.hidesOnScopedMapOverlay || context.isTopLevelFootprints)
            && baseResult.shouldShowTogetherToggle(hasPartnerOrSharing: context.hasPartnerOrSharing, policy: policy.filterPolicy)
        let effectiveScope: FootprintsScope = showsToggle ? requestedScope : .all
        let displayedResult = visiblePhotoIDs.map { visible in
            // Preserve qualification already decided by `baseResult` so a year
            // slice that keeps only one half of a timezone-split same-city
            // same-day pair still counts its country and city consistently with
            // the displayed pins and popovers.
            let preserved = photos.compactMap { photo -> TogetherFootprintsPhoto? in
                guard visible.contains(photo.id) else { return nil }
                return TogetherFootprintsPhoto(
                    id: photo.id, tripID: photo.tripID,
                    isInSharedChapter: baseResult.togetherPhotoIDs.contains(photo.id),
                    countryCode: photo.countryCode, cityName: photo.cityName,
                    cityClusterID: photo.cityClusterID, dayOrdinal: photo.dayOrdinal,
                    owner: photo.owner, faces: photo.faces,
                    isInTransit: photo.isInTransit, isUnnamedPlace: photo.isUnnamedPlace
                )
            }
            return TogetherFootprintsFilter.evaluate(
                photos: preserved,
                sharedTripIDs: [],
                policy: TogetherFootprintsPolicy(
                    includeSharedChapters: true,
                    faceMatchMode: .disabled,
                    matchBothOwnersInSameCityDay: false,
                    allowCrossChannelSameCityDay: false
                )
            )
        } ?? baseResult
        return MapTogetherEvaluation(
            result: baseResult, showsToggle: showsToggle, effectiveScope: effectiveScope,
            displayedSummary: displayedResult.summary(for: effectiveScope)
        )
    }

    /// True when geocoding arrival changed the effective scope or the qualifying
    /// `Together` photo set so pins, routes, and `world.snapshot` must rebuild
    /// alongside `worldSummary`.
    static func needsPinRebuildAfterGeocoding(
        previous: MapTogetherEvaluation,
        updated: MapTogetherEvaluation
    ) -> Bool {
        updated.effectiveScope != previous.effectiveScope
            || (updated.effectiveScope == .together
                && updated.result.togetherPhotoIDs != previous.result.togetherPhotoIDs)
    }

    /// Projects `base` to `keptIDs`, keeping surviving cluster IDs intact so
    /// already-resolved geocoding and offline entries apply with zero re-geocoding.
    static func filteredSnapshot(
        from base: FootprintsSnapshot, keepingPhotoIDs keptIDs: Set<String>,
        orderedStops: [PhotoStop], scope: FootprintsScope
    ) -> FootprintsSnapshot {
        let stopsByID = Dictionary(orderedStops.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func narrow(_ cluster: PlaceCluster) -> PlaceCluster? {
            let stopIDs = cluster.stopIDs.filter { keptIDs.contains($0) }
            guard !stopIDs.isEmpty else { return nil }
            return PlaceCluster(
                id: cluster.id, level: cluster.level, stopIDs: stopIDs,
                center: GeoPoint.centre(of: stopIDs.compactMap { stopsByID[$0]?.coordinate }) ?? cluster.center,
                firstDate: stopIDs.compactMap { stopsByID[$0]?.date }.min() ?? cluster.firstDate,
                name: cluster.name
            )
        }
        let keptClusters = base.cityClusters.compactMap(narrow)
        let survivingIDs = Set(keptClusters.map(\.id))
        let keptJourneys: [FootprintsJourney] = scope == .all ? base.journeys.compactMap { journey in
            guard let cluster = narrow(journey.cluster) else { return nil }
            return FootprintsJourney(
                cluster: cluster,
                fromClusterID: journey.fromClusterID.flatMap { survivingIDs.contains($0) ? $0 : nil },
                toClusterID: journey.toClusterID.flatMap { survivingIDs.contains($0) ? $0 : nil }
            )
        } : []
        let keptDatedStops = orderedStops.filter { keptIDs.contains($0.id) && $0.date != .distantPast }
        return FootprintsSnapshot(
            cityClusters: keptClusters,
            overviewSegments: RouteBuilder(stops: keptDatedStops, clusterer: PlaceClusterer()).overview(level: .city),
            cameraTarget: FootprintsCalculator.cameraTarget(for: keptClusters),
            probes: base.probes.filter { survivingIDs.contains($0.key) },
            journeys: keptJourneys
        )
    }

    private static func resolvedFaces(for photoID: String, context: MapTogetherContext) -> Set<TogetherParticipant> {
        var personIDs: Set<String> = []
        if let meID = context.mePersonID, context.myFacePhotoIDs.contains(photoID) { personIDs.insert(meID) }
        if let partnerID = context.partnerPersonID, context.partnerFacePhotoIDs.contains(photoID) { personIDs.insert(partnerID) }
        return personIDs.isEmpty ? [] : TogetherParticipant.faces(
            in: personIDs, mePersonID: context.mePersonID, partnerPersonID: context.partnerPersonID
        )
    }

    private final class SnapshotHandOff: @unchecked Sendable {
        private var snapshot: ReplicaSnapshot?
        init(_ snapshot: ReplicaSnapshot) { self.snapshot = snapshot }
        func take() -> ReplicaSnapshot? { defer { snapshot = nil }; return snapshot }
    }
}
