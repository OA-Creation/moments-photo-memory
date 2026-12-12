import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

public enum PhotosImportError: LocalizedError, Equatable {
    case permissionDenied(PhotosAuthorizationStatus)
    case noAssets

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let status):
            switch status {
            case .limited: return String(localized: "Apple Photos access is limited. Select more photos in System Settings or continue with the selected photos.")
            case .restricted: return String(localized: "Apple Photos access is restricted by macOS.")
            default: return String(localized: "Apple Photos access is denied. Allow photo access in System Settings to import.")
            }
        case .noAssets:
            return String(localized: "No photos or videos matched the Apple Photos selection.")
        }
    }
}

public struct PhotosImportPreview: Equatable, Sendable {
    public let selection: PhotosImportSelection
    public let count: Int
    /// Screenshots in the selection that the import leaves out, because
    /// "Also import screenshots" is not ticked.
    public let screenshotCount: Int
    /// Whether `count` takes screenshots in: a count made the other way is
    /// counted again.
    public let includesScreenshots: Bool

    public init(selection: PhotosImportSelection, count: Int, screenshotCount: Int = 0, includesScreenshots: Bool = false) {
        self.selection = selection
        self.count = count
        self.screenshotCount = screenshotCount
        self.includesScreenshots = includesScreenshots
    }
}

public struct PhotosImporter {
    public let source: any PhotosAssetSource
    public let configuration: ImportConfiguration
    public let geocoder: any ImportGeocoder
    public let geocodeCache: ImportGeocodeCache
    public let mapper: PhotosMetadataMapper
    /// Review item 16: chapters of the same trip already in Moments take the
    /// photos of an import the person starts (`SameTripImport`). Nil, as
    /// before, leaves every chapter of such an import its own; the import
    /// controller sets it while the switch is on. Photos Moments adds by
    /// itself keep their own rule (`canReuseExistingTrip`).
    var sameTrip: SameTripImport.Setting?

    public init(
        source: any PhotosAssetSource,
        configuration: ImportConfiguration = ImportConfiguration(),
        geocoder: (any ImportGeocoder)? = nil,
        geocodeCache: ImportGeocodeCache? = nil,
        mapper: PhotosMetadataMapper = PhotosMetadataMapper()
    ) {
        self.source = source
        self.configuration = configuration
        self.geocoder = geocoder ?? CoreLocationImportGeocoder()
        self.geocodeCache = geocodeCache ?? ImportGeocodeCache(fileURL: ImportGeocodeCache.defaultFileURL)
        self.mapper = mapper
    }

    public func requestAccess() async -> PhotosAuthorizationStatus {
        let status = source.authorizationStatus
        return status == .notDetermined ? await source.requestAuthorization() : status
    }

    public func preview(selection: PhotosImportSelection) async throws -> PhotosImportPreview {
        let status = await requestAccess()
        guard status.canRead else { throw PhotosImportError.permissionDenied(status) }
        let includes = ScreenshotImportChoice.includesScreenshots()
        let counts = try await source.previewCount(selection: selection, includesScreenshots: includes)
        return PhotosImportPreview(
            selection: selection,
            count: counts.count,
            screenshotCount: counts.screenshotCount,
            includesScreenshots: includes
        )
    }

    /// `followingEdits` reads photos already in the library again after an
    /// edit in Apple Photos: their date, place and size change, nothing
    /// else (no review reasons, and the source keeps its last import time).
    public func importPhotos(
        selection: PhotosImportSelection,
        container: ModelContainer,
        followingEdits: Bool = false,
        progress: @escaping @Sendable (ImportProgress) -> Void = { _ in }
    ) async throws -> ImportSummary {
        let status = await requestAccess()
        guard status.canRead else { throw PhotosImportError.permissionDenied(status) }
        // Release any PHAsset handles fetched during this import pass whether
        // the import finishes, returns early, fails, or is cancelled.
        defer { source.clearAssetCache() }
        // Screenshots are left out before anything else, so they are neither
        // imported, refreshed, brought back from Recently Deleted nor counted
        // as already present, unless the person ticked "Also import
        // screenshots" (`ScreenshotImportChoice`); then they come in as
        // ordinary photos. Ones imported before stay as they are.
        let includesScreenshots = ScreenshotImportChoice.includesScreenshots()
        let fetched = try await source.fetchAssets(selection: selection)
        let assets = fetched.filter {
            !$0.isSkippedOnImport
                && !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(
                    localIdentifier: $0.localIdentifier,
                    cloudIdentifier: $0.cloudIdentifier
                )
        }
        if assets.isEmpty {
            if case .identifiers = selection {
                return ImportSummary(importedCount: 0, skippedCount: fetched.count, tripCount: 0, placeCount: 0, collectionCount: 0, routeCount: 0, trips: [])
            }
            throw PhotosImportError.noAssets
        }
        progress(ImportProgress(phase: .scanning, completed: assets.count, total: assets.count, message: String(localized: "Found Apple Photos assets")))

        let context = ModelContext(container)
        let existing = try context.fetch(FetchDescriptor<MediaItem>())
        let existingByPhotosID = Dictionary(existing.compactMap { item in
            item.photosLocalIdentifier.map { ($0, item) }
        }, uniquingKeysWith: { first, _ in first })
        let isIncrementalRefresh: Bool = {
            if case .identifiers = selection { return true }
            return false
        }()
        let existingPhotos = Set(existingByPhotosID.keys)
        let photosSource = ImportSources.photosSource(context: context)
        if !followingEdits { photosSource.lastImportedAt = .now }
        // Choosing photos to import brings back the ones in Recently Deleted;
        // background refreshes of new or changed assets never do.
        var recoveredCount = 0
        if !isIncrementalRefresh {
            for asset in assets {
                guard let item = existingByPhotosID[asset.localIdentifier], item.deletedAt != nil, RecentlyDeleted.canDelete(item) else { continue }
                item.deletedAt = nil
                item.deletedBy = nil
                item.updatedAt = .now
                recoveredCount += 1
            }
        }
        let freshAssets = assets.filter { isIncrementalRefresh || !existingPhotos.contains($0.localIdentifier) }
        let skippedCount = assets.count - freshAssets.count - recoveredCount
        guard !freshAssets.isEmpty else {
            try context.save()
            progress(ImportProgress(phase: .finished, completed: 0, total: 0, message: String(localized: "Apple Photos import is already up to date")))
            return ImportSummary(importedCount: recoveredCount, skippedCount: skippedCount, tripCount: 0, placeCount: 0, collectionCount: 0, routeCount: 0, trips: [])
        }

        let hashIdentifiers = Set(freshAssets.compactMap { asset -> String? in
            guard asset.mediaType == .image else { return nil }
            if !isIncrementalRefresh { return asset.localIdentifier }
            return existingByPhotosID[asset.localIdentifier]?.perceptualHash == nil ? asset.localIdentifier : nil
        })
        let hashTargets: [String] = freshAssets.map(\.localIdentifier).filter { hashIdentifiers.contains($0) }
        // Photos that need no thumbnail count as read from the start, so the
        // bar covers every photo as it did when they were read one by one.
        let readWithoutThumbnail: Int = freshAssets.count - hashTargets.count
        let hashes: [String: String] = try await perceptualHashes(of: hashTargets) { done in
            progress(ImportProgress(phase: .readingMetadata, completed: readWithoutThumbnail + done, total: freshAssets.count, message: String(localized: "Reading Apple Photos metadata")))
        }
        var mapped: [PhotosMappedAsset] = []
        mapped.reserveCapacity(freshAssets.count)
        for asset in freshAssets {
            try Task.checkCancellation()
            let mappedAsset = mapper.map(asset)
            mapped.append(PhotosMappedAsset(
                asset: mappedAsset.asset,
                metadata: mappedAsset.metadata,
                // Asked for: shown like any photo, never hidden as a screenshot.
                isScreenshot: mappedAsset.isScreenshot && !includesScreenshots,
                isFavorite: mappedAsset.isFavorite,
                perceptualHash: hashes[asset.localIdentifier]
            ))
        }
        progress(ImportProgress(phase: .readingMetadata, completed: freshAssets.count, total: freshAssets.count, message: String(localized: "Reading Apple Photos metadata")))

        // Own photos synced from another device via `moments-own` arrive with
        // `sourceRaw == "shared"`, `isOwnPhoto == true`, and no local Apple
        // Photos identifier. Re-bind matching incoming assets in place so
        // device swaps never duplicate the library or drop memories/favorites.
        let unlinkedOwnSynced = existing.filter { item in
            item.photosLocalIdentifier == nil
                && SyncModelCoding.isFromZone(item)
                && SyncModelCoding.isOwnPhoto(item)
        }
        let reboundByLocalID = matchUnlinkedOwnSyncedItems(
            mapped: mapped,
            unlinkedOwnSynced: unlinkedOwnSynced,
            alreadyLinkedLocalIDs: existingPhotos
        )
        if !reboundByLocalID.isEmpty {
            for entry in mapped {
                guard let existingItem = reboundByLocalID[entry.asset.localIdentifier] else { continue }
                rebindOwnSyncedItem(
                    existingItem,
                    to: entry,
                    recoverDeleted: !isIncrementalRefresh,
                    recoveredCount: &recoveredCount
                )
            }
        }
        let fresh = reboundByLocalID.isEmpty
            ? mapped
            : mapped.filter { reboundByLocalID[$0.asset.localIdentifier] == nil }
        let totalSkippedCount = assets.count - fresh.count - recoveredCount
        guard !fresh.isEmpty else {
            try context.save()
            progress(ImportProgress(phase: .finished, completed: mapped.count, total: mapped.count, message: String(localized: "Apple Photos import is already up to date")))
            return ImportSummary(importedCount: recoveredCount, skippedCount: totalSkippedCount, tripCount: 0, placeCount: 0, collectionCount: 0, routeCount: 0, trips: [])
        }

        let metadata = fresh.map(\.metadata)
        let organizer = ImportOrganizer(
            configuration: configuration,
            geocoder: geocoder,
            geocodeCache: geocodeCache,
            geocodeProgress: { done, budget in
                progress(ImportProgress(phase: .organizing, completed: done, total: budget, message: String(localized: "Looking up places")))
            }
        )
        let plan = try await organizer.organize(metadata, library: ImportOrganizer.libraryStops(existing))
        await geocodeCache.persist()
        progress(ImportProgress(phase: .organizing, completed: metadata.count, total: metadata.count, message: String(localized: "Organizing Apple Photos")))

        let mappedByMetadataID = Dictionary(uniqueKeysWithValues: fresh.map { ($0.metadata.id, $0) })
        // Incremental refreshes still organize existing assets to refresh derived metadata,
        // but only new assets may create persisted trip/place suggestions below.
        let existingTrips = try context.fetch(FetchDescriptor<Trip>())
        let existingPlaces = try context.fetch(FetchDescriptor<Place>())
        let newMetadataIDs = Set(
            fresh
                .filter { !existingPhotos.contains($0.asset.localIdentifier) }
                .map(\.metadata.id)
        )
        let saveResult = try await save(
            plan: plan,
            mappedByMetadataID: mappedByMetadataID,
            existingByPhotosID: existingByPhotosID,
            existingTripsByID: Dictionary(existingTrips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            existingPlacesByID: Dictionary(existingPlaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            newMetadataIDs: newMetadataIDs,
            reuseExistingClusters: isIncrementalRefresh,
            context: context,
            progress: progress
        )
        // Review item 16: now that the photos are saved in chapters of their
        // own, the chapters of the same trip already in Moments take the new
        // ones, judged as the chapters are now (`SameTripImport`).
        var joined: [SameTripJoin.Joined] = []
        if !isIncrementalRefresh, let sameTrip {
            // Stopped once its photos are saved: they stay in chapters of
            // their own, as the import made them.
            try Task.checkCancellation()
            let made: [SameTripJoin.NewChapter] = SameTripImport.newChapters(
                plan,
                made: { (id: String) -> Bool in saveResult.insertedTripIDs.contains(id) },
                isNew: { (id: String) -> Bool in newMetadataIDs.contains(id) }
            )
            joined = await SameTripImport.joinNewChapters(made, container: container, setting: sameTrip, configuration: configuration)
        }
        progress(ImportProgress(phase: .finished, completed: fresh.count, total: fresh.count, message: String(localized: "Apple Photos import complete")))

        let summaries: [ImportTripSummary] = SameTripImport.summaries(
            of: plan.trips.filter { saveResult.insertedTripIDs.contains($0.id) },
            plan: plan,
            joined: joined
        )
        return ImportSummary(
            importedCount: fresh.count + recoveredCount,
            skippedCount: totalSkippedCount,
            tripCount: summaries.count,
            placeCount: saveResult.insertedPlaceIDs.count,
            collectionCount: plan.collectionCount,
            routeCount: plan.routeCount,
            trips: summaries,
            joined: joined
        )
    }

    private func matchUnlinkedOwnSyncedItems(
        mapped: [PhotosMappedAsset],
        unlinkedOwnSynced: [MediaItem],
        alreadyLinkedLocalIDs: Set<String>
    ) -> [String: MediaItem] {
        guard !unlinkedOwnSynced.isEmpty else { return [:] }
        let candidates = mapped.filter { !alreadyLinkedLocalIDs.contains($0.asset.localIdentifier) }
        guard !candidates.isEmpty else { return [:] }

        var matched: [String: MediaItem] = [:]
        var claimedExistingIDs = Set<String>()

        let orderedExisting = unlinkedOwnSynced.sorted { lhs, rhs in
            let lhsDeleted = lhs.deletedAt != nil
            let rhsDeleted = rhs.deletedAt != nil
            if lhsDeleted != rhsDeleted { return !lhsDeleted }
            return lhs.id < rhs.id
        }

        // Prefer an exact Apple Photos cloud identifier match when present.
        var existingByCloudID: [String: [MediaItem]] = [:]
        for item in orderedExisting {
            if let cloudID = item.photosCloudIdentifier, !cloudID.isEmpty {
                existingByCloudID[cloudID, default: []].append(item)
            }
        }
        if !existingByCloudID.isEmpty {
            for entry in candidates {
                guard let cloudID = entry.asset.cloudIdentifier, !cloudID.isEmpty,
                      let pool = existingByCloudID[cloudID],
                      let target = pool.first(where: { !claimedExistingIDs.contains($0.id) }) else {
                    continue
                }
                matched[entry.asset.localIdentifier] = target
                claimedExistingIDs.insert(target.id)
            }
        }

        let remainingIncoming = candidates.filter { matched[$0.asset.localIdentifier] == nil }
        guard !remainingIncoming.isEmpty else { return matched }

        let matcher = SamePhotoMatcher()
        let incomingByJoinID = Dictionary(remainingIncoming.compactMap { entry -> (String, (PhotosMappedAsset, JoinPhoto))? in
            guard let date = entry.metadata.exactCaptureDate else { return nil }
            let location: GeoPoint? = {
                guard let lat = entry.metadata.latitude, let lon = entry.metadata.longitude else { return nil }
                return GeoPoint(latitude: lat, longitude: lon)
            }()
            let joinID = "incoming:\(entry.asset.localIdentifier)"
            let photo = JoinPhoto(
                id: joinID,
                captureDate: date,
                location: location,
                pixelWidth: entry.metadata.width,
                pixelHeight: entry.metadata.height,
                isVideo: entry.metadata.kind == .video,
                duration: entry.metadata.duration,
                perceptualHash: entry.perceptualHash,
                fileChecksum: nil
            )
            return (joinID, (entry, photo))
        }, uniquingKeysWith: { first, _ in first })
        guard !incomingByJoinID.isEmpty else { return matched }

        func matchPass(against pool: [MediaItem]) {
            let unclaimedIncoming = incomingByJoinID.values
                .filter { matched[$0.0.asset.localIdentifier] == nil }
                .map(\.1)
            guard !unclaimedIncoming.isEmpty else { return }

            var existingByJoinID: [String: MediaItem] = [:]
            var existingPhotos: [JoinPhoto] = []
            for item in pool where !claimedExistingIDs.contains(item.id) {
                guard let date = item.captureDate ?? item.userCorrectedCaptureDateUTC else { continue }
                let location: GeoPoint? = {
                    guard let lat = item.latitude, let lon = item.longitude else { return nil }
                    return GeoPoint(latitude: lat, longitude: lon)
                }()
                let joinID = "existing:\(item.id)"
                existingByJoinID[joinID] = item
                existingPhotos.append(JoinPhoto(
                    id: joinID,
                    captureDate: date,
                    location: location,
                    pixelWidth: item.width,
                    pixelHeight: item.height,
                    isVideo: item.kind == .video,
                    duration: item.duration,
                    perceptualHash: item.perceptualHash,
                    fileChecksum: item.originalContentHash
                ))
            }
            guard !existingPhotos.isEmpty else { return }

            let pairs = matcher.pairs(unclaimedIncoming, in: existingPhotos)
            for (incomingJoinID, existingJoinID) in pairs {
                guard let incomingEntry = incomingByJoinID[incomingJoinID]?.0,
                      let existingItem = existingByJoinID[existingJoinID],
                      !claimedExistingIDs.contains(existingItem.id) else { continue }
                matched[incomingEntry.asset.localIdentifier] = existingItem
                claimedExistingIDs.insert(existingItem.id)
            }
        }

        matchPass(against: orderedExisting.filter { $0.deletedAt == nil })
        matchPass(against: orderedExisting.filter { $0.deletedAt != nil })
        return matched
    }

    private func rebindOwnSyncedItem(
        _ existing: MediaItem,
        to mapped: PhotosMappedAsset,
        recoverDeleted: Bool,
        recoveredCount: inout Int
    ) {
        let asset = mapped.asset
        existing.photosLocalIdentifier = asset.localIdentifier
        existing.photosCloudIdentifier = asset.cloudIdentifier
        existing.photosAlbumIdentifiersRaw = encodeAlbumIDs(asset.albumIdentifiers)
        existing.photosMediaSubtypesRaw = asset.mediaSubtypes.rawValue
        existing.photosAssetMissing = false
        existing.source = .photos
        if existing.title.isEmpty {
            existing.title = mapped.metadata.fileName
        }
        if existing.perceptualHash == nil, let perceptualHash = mapped.perceptualHash {
            existing.perceptualHash = perceptualHash
        }
        if existing.captureDateSourceRaw == nil {
            existing.captureDateSourceRaw = mapped.metadata.captureDateSource.rawValue
        }
        if existing.originalCaptureDateUTC == nil {
            existing.originalCaptureDateUTC = mapped.metadata.exactCaptureDate
        }
        if existing.importedAt == nil {
            existing.importedAt = .now
        }
        if recoverDeleted, existing.deletedAt != nil, RecentlyDeleted.canDelete(existing) {
            existing.deletedAt = nil
            existing.deletedBy = nil
            recoveredCount += 1
        }
        existing.updatedAt = .now
    }

    /// How many small thumbnails are asked of Photos at once. Photos answers
    /// each request on its own queue; one at a time left the Mac idle
    /// between answers.
    static let thumbnailRequestsAtOnce = 8

    /// The fingerprint of each photo's 64-pixel thumbnail, by local
    /// identifier, several requests in flight at once. A photo whose
    /// thumbnail Photos can't give without the network gets none, as before.
    func perceptualHashes(
        of identifiers: [String],
        progress: (Int) -> Void
    ) async throws -> [String: String] {
        guard !identifiers.isEmpty else { return [:] }
        let source = self.source
        var hashes: [String: String] = [:]
        hashes.reserveCapacity(identifiers.count)
        try await withThrowingTaskGroup(of: (String, String?).self) { group in
            var next = 0
            var done = 0
            while done < identifiers.count {
                while next < identifiers.count, next - done < Self.thumbnailRequestsAtOnce {
                    let identifier: String = identifiers[next]
                    next += 1
                    group.addTask {
                        try Task.checkCancellation()
                        guard let thumbnail = await source.thumbnailImage(
                            forLocalIdentifier: identifier,
                            targetSize: CGSize(width: 64, height: 64),
                            networkAccessAllowed: false
                        ) else { return (identifier, nil) }
                        return (identifier, PerceptualHash.dHash(thumbnail))
                    }
                }
                guard let result: (String, String?) = try await group.next() else { break }
                if let hash = result.1 { hashes[result.0] = hash }
                done += 1
                progress(done)
            }
        }
        return hashes
    }

    @discardableResult
    public func markMissing(localIdentifiers: [String], in container: ModelContainer) throws -> Int {
        guard !localIdentifiers.isEmpty else { return 0 }
        let context = ModelContext(container)
        let items = try ChunkedFetch.photosItemsOrThrow(
            withLocalIdentifiers: localIdentifiers,
            propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier, \MediaItem.photosAssetMissing],
            context: context
        )
        var count = 0
        for item in items {
            item.photosAssetMissing = true
            item.updatedAt = .now
            count += 1
        }
        if count > 0 { try context.save() }
        return count
    }

    private struct SaveResult {
        let insertedTripIDs: Set<String>
        let insertedPlaceIDs: Set<String>
    }

    private func save(
        plan: OrganizedImportPlan,
        mappedByMetadataID: [String: PhotosMappedAsset],
        existingByPhotosID: [String: MediaItem],
        existingTripsByID: [String: Trip],
        existingPlacesByID: [String: Place],
        newMetadataIDs: Set<String>,
        reuseExistingClusters: Bool,
        context: ModelContext,
        progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> SaveResult {
        var tripModels: [String: Trip] = [:]
        var insertedTripIDs = Set<String>()
        let newTripIDs = Set(plan.media.compactMap { media in
            newMetadataIDs.contains(media.metadata.id) ? media.tripID : nil
        })
        let newMediaByTripID = Dictionary(grouping: plan.media.filter { newMetadataIDs.contains($0.metadata.id) }, by: \.tripID)
        for trip in plan.trips {
            let newMedia = newMediaByTripID[trip.id] ?? []
            if newTripIDs.contains(trip.id) {
                if let existing = existingTripsByID[trip.id] {
                    tripModels[trip.id] = existing
                } else if reuseExistingClusters,
                          let existing = (existingTripsByID.values
                            // A trip from the other person's Mac is theirs:
                            // new photos here never join it on their own.
                            .filter {
                                canReuseExistingTrip(
                                    $0,
                                    trip: trip,
                                    newMedia: newMedia
                                ) && !TripRegrouping.isReceived($0)
                            }
                            .min { lhs, rhs in
                                tripTimeDistance(lhs, trip: trip) == tripTimeDistance(rhs, trip: trip)
                                    ? (lhs.startDate ?? .distantFuture, lhs.id) < (rhs.startDate ?? .distantFuture, rhs.id)
                                    : tripTimeDistance(lhs, trip: trip) < tripTimeDistance(rhs, trip: trip)
                            }) {
                    tripModels[trip.id] = existing
                } else {
                    let model = Trip(id: trip.id, name: trip.name, startDate: trip.startDate, endDate: trip.endDate, suggestionStatusRaw: "suggestion")
                    context.insert(model)
                    tripModels[trip.id] = model
                    insertedTripIDs.insert(trip.id)
                }
            } else if let existing = existingTripsByID[trip.id] {
                tripModels[trip.id] = existing
            }
            if let existing = tripModels[trip.id], !insertedTripIDs.contains(trip.id) {
                widenTripDates(existing, to: newMedia)
            }
        }
        var placeModels: [String: Place] = [:]
        var insertedPlaceIDs = Set<String>()
        let newPlaceIDs = placeIDsToPersist(in: plan, newMetadataIDs: newMetadataIDs)
        let clusterer = PlaceClusterer(maximumTimeGap: configuration.maximumTimeGap)
        for place in plan.places {
            if newPlaceIDs.contains(place.id) {
                if let existing = existingPlacesByID[place.id] {
                    placeModels[place.id] = existing
                } else if reuseExistingClusters,
                          let existing = existingPlacesByID.values.first(where: {
                              matchingPlace($0, organized: place, clusterer: clusterer)
                          }) {
                    placeModels[place.id] = existing
                } else {
                    let model = Place(id: place.id, name: place.name, kind: place.kind, latitude: place.latitude, longitude: place.longitude)
                    context.insert(model)
                    placeModels[place.id] = model
                    insertedPlaceIDs.insert(place.id)
                }
            } else if let existing = existingPlacesByID[place.id] {
                placeModels[place.id] = existing
            }
        }
        for place in plan.places {
            if let parentID = place.parentID { placeModels[place.id]?.parent = placeModels[parentID] }
        }
        // Screenshots the person asked for: the screen-image sweep never
        // hides them.
        var askedScreenshots: [String] = []
        for (index, organized) in plan.media.enumerated() {
            try Task.checkCancellation()
            guard let mapped = mappedByMetadataID[organized.metadata.id] else { continue }
            let asset = mapped.asset
            if let existing = existingByPhotosID[asset.localIdentifier] {
                if existing.userCorrectedCaptureDateUTC == nil,
                   let exactCaptureDate = organized.metadata.exactCaptureDate {
                    existing.captureDate = exactCaptureDate
                }
                existing.latitude = organized.metadata.latitude
                existing.longitude = organized.metadata.longitude
                existing.kind = organized.metadata.kind
                existing.width = organized.metadata.width
                existing.height = organized.metadata.height
                // Once hidden, a photo stays hidden: `ScreenImageSweep` hides
                // screen images that Photos never marked as screenshots.
                if mapped.isScreenshot { existing.isScreenshot = true }
                existing.duration = organized.metadata.duration
                // A `.zoneUnknown` zone is only a placeholder (the device zone,
                // or the built-in map's with `ImportZoneFromBuiltInMap` on) for
                // a city still waiting for its name. It must never replace a
                // zone and day key the item already has; `PlaceNameBackfill`
                // repairs the placeholder later.
                let zoneIsGuess = organized.timeConfidence == .zoneUnknown
                if existing.userCorrectedCaptureDateUTC == nil, !zoneIsGuess {
                    existing.localDayKey = organized.localDayKey
                    existing.timeZoneIdentifier = organized.timeZoneIdentifier
                    existing.timeConfidenceRaw = organized.timeConfidence.rawValue
                }
                // A photo taken out of a trip by hand stays out.
                if existing.trip == nil, !TripAssignmentLocks.isLocked(existing.id), let trip = organized.tripID.flatMap({ tripModels[$0] }) {
                    existing.trip = trip
                    existing.tripID = trip.id
                }
                if existing.place == nil,
                   let placeID = organized.placeID,
                   let place = placeModels[placeID] {
                    existing.place = place
                }
                existing.photosCloudIdentifier = asset.cloudIdentifier
                existing.photosAlbumIdentifiersRaw = encodeAlbumIDs(asset.albumIdentifiers)
                existing.photosMediaSubtypesRaw = asset.mediaSubtypes.rawValue
                existing.photosAssetMissing = false
                if existing.perceptualHash == nil, let perceptualHash = mapped.perceptualHash {
                    existing.perceptualHash = perceptualHash
                }
                existing.updatedAt = .now
                progress(ImportProgress(phase: .saving, completed: index + 1, total: plan.media.count, message: String(localized: "Updating Apple Photos import")))
                continue
            }
            let model = MediaItem(
                id: organized.metadata.id,
                captureDate: organized.metadata.exactCaptureDate,
                latitude: organized.metadata.latitude,
                longitude: organized.metadata.longitude,
                kind: organized.metadata.kind,
                width: organized.metadata.width,
                height: organized.metadata.height,
                isScreenshot: mapped.isScreenshot,
                source: .photos,
                title: organized.metadata.fileName,
                tripID: organized.tripID,
                trip: organized.tripID.flatMap { tripModels[$0] },
                originalBookmarkData: nil,
                originalFileName: nil,
                originalContentHash: nil,
                captureDateSourceRaw: organized.metadata.captureDateSource.rawValue,
                localTimeZoneOffsetMinutes: organized.metadata.timeZoneOffsetMinutes,
                localDayKey: organized.localDayKey,
                duration: organized.metadata.duration,
                importedAt: .now,
                originalCaptureDateUTC: organized.metadata.exactCaptureDate,
                captureDateHintUTC: organized.metadata.dateHintUTC,
                timeZoneIdentifier: organized.timeZoneIdentifier,
                timeConfidenceRaw: organized.timeConfidence.rawValue,
                sourceReferencesRaw: nil,
                photosLocalIdentifier: asset.localIdentifier,
                photosCloudIdentifier: asset.cloudIdentifier,
                photosAlbumIdentifiersRaw: encodeAlbumIDs(asset.albumIdentifiers),
                photosMediaSubtypesRaw: asset.mediaSubtypes.rawValue,
                photosAssetMissing: false,
                perceptualHash: mapped.perceptualHash
            )
            model.place = organized.placeID.flatMap { placeModels[$0] }
            context.insert(model)
            if !mapped.isScreenshot, asset.mediaSubtypes.contains(.screenshot) { askedScreenshots.append(model.id) }
            if mapped.isFavorite { model.setFavorite(true, context: context) }
            progress(ImportProgress(phase: .saving, completed: index + 1, total: plan.media.count, message: String(localized: "Saving Apple Photos import")))
        }
        try context.save()
        ScreenshotImportChoice.keep(askedScreenshots)
        return SaveResult(insertedTripIDs: insertedTripIDs, insertedPlaceIDs: insertedPlaceIDs)
    }

    private func canReuseExistingTrip(_ existing: Trip, trip: OrganizedTrip, newMedia: [OrganizedMedia]) -> Bool {
        guard tripOverlapsOrIsWithinGap(existing, trip: trip) else { return false }

        let existingLocations = existing.items.compactMap { item -> (date: Date, id: String, coordinate: GeoPoint)? in
            guard let latitude = item.latitude, let longitude = item.longitude else { return nil }
            return (item.captureDate ?? .distantPast, item.id, GeoPoint(latitude: latitude, longitude: longitude))
        }
        for media in newMedia {
            guard let latitude = media.metadata.latitude,
                  let longitude = media.metadata.longitude else {
                guard existing.isSuggestion else { return false }
                continue
            }
            guard let nearest = existingLocations.min(by: { lhs, rhs in
                let lhsDistance = lhs.coordinate.distance(to: GeoPoint(latitude: latitude, longitude: longitude))
                let rhsDistance = rhs.coordinate.distance(to: GeoPoint(latitude: latitude, longitude: longitude))
                return lhsDistance == rhsDistance
                    ? (lhs.date, lhs.id) < (rhs.date, rhs.id)
                    : lhsDistance < rhsDistance
            }) else {
                guard existing.isSuggestion else { return false }
                continue
            }
            guard ImportOrganizer.tripCoordinatesCanJoin(
                nearest.coordinate,
                GeoPoint(latitude: latitude, longitude: longitude),
                configuration: configuration
            ) else { return false }
        }
        return true
    }

    private func tripTimeDistance(_ existing: Trip, trip: OrganizedTrip) -> TimeInterval {
        guard let candidateStart = trip.startDate ?? trip.endDate,
              let candidateEnd = trip.endDate ?? trip.startDate,
              let existingStart = existing.startDate ?? existing.endDate,
              let existingEnd = existing.endDate ?? existing.startDate else { return .infinity }
        let start = min(candidateStart, candidateEnd)
        let end = max(candidateStart, candidateEnd)
        let oldStart = min(existingStart, existingEnd)
        let oldEnd = max(existingStart, existingEnd)
        return max(0, max(start.timeIntervalSince(oldEnd), oldStart.timeIntervalSince(end)))
    }

    private func tripOverlapsOrIsWithinGap(_ existing: Trip, trip: OrganizedTrip) -> Bool {
        tripTimeDistance(existing, trip: trip) <= configuration.maximumTimeGap
    }

    private func widenTripDates(_ existing: Trip, to media: [OrganizedMedia]) {
        let dates = media.compactMap(\.metadata.exactCaptureDate)
        guard let start = dates.min(), let end = dates.max() else { return }
        existing.startDate = min(existing.startDate ?? start, start)
        existing.endDate = max(existing.endDate ?? end, end)
    }

    private func matchingPlace(_ existing: Place, organized: OrganizedPlace, clusterer: PlaceClusterer) -> Bool {
        guard existing.kind == organized.kind,
              let existingLatitude = existing.latitude,
              let existingLongitude = existing.longitude,
              let latitude = organized.latitude,
              let longitude = organized.longitude else { return false }
        let existingName = normalizedPlaceName(existing.name)
        let organizedName = normalizedPlaceName(organized.name)
        let generatedSpotPrefix = normalizedPlaceName(String(localized: "Spot")) + " "
        let namesMatch = existingName == organizedName
        let generatedSpotLabelsMatch = organized.kind == .spot
            && existingName.hasPrefix(generatedSpotPrefix)
            && organizedName.hasPrefix(generatedSpotPrefix)
        guard namesMatch || generatedSpotLabelsMatch else { return false }
        let radius: Double
        switch organized.kind {
        case .spot: radius = 1_000
        case .area: radius = clusterer.areaRadiusMeters
        case .city: radius = clusterer.cityRadiusMeters
        }
        return GeoPoint(latitude: existingLatitude, longitude: existingLongitude)
            .distance(to: GeoPoint(latitude: latitude, longitude: longitude)) <= radius
    }

    private func normalizedPlaceName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private func placeIDsToPersist(in plan: OrganizedImportPlan, newMetadataIDs: Set<String>) -> Set<String> {
        var placeIDs = Set(plan.media.compactMap { media in
            newMetadataIDs.contains(media.metadata.id) ? media.placeID : nil
        })
        var addedPlaceID = true
        while addedPlaceID {
            addedPlaceID = false
            for place in plan.places where placeIDs.contains(place.id) {
                if let parentID = place.parentID, placeIDs.insert(parentID).inserted {
                    addedPlaceID = true
                }
            }
        }
        return placeIDs
    }

    private func encodeAlbumIDs(_ ids: [String]) -> String? {
        guard !ids.isEmpty, let data = try? JSONEncoder().encode(ids) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

