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
    /// How many fresh photos one batch writes to disk during a large Apple Photos
    /// import (newest first), so recent years appear within seconds while the
    /// rest continues in the background (product #16).
    public static let defaultBatchSize = 1_500
    /// Up to this many fresh photos are hashed inline during import (fast for
    /// incremental additions and small selections); larger imports defer
    /// perceptual hashing to `PhotosPerceptualHashBackfillScheduler`.
    public static let defaultInlinePerceptualHashLimit = 50

    public let source: any PhotosAssetSource
    public let configuration: ImportConfiguration
    public let geocoder: any ImportGeocoder
    public let geocodeCache: ImportGeocodeCache
    public let mapper: PhotosMetadataMapper
    public var batchSize: Int
    public var inlinePerceptualHashLimit: Int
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
        mapper: PhotosMetadataMapper = PhotosMetadataMapper(),
        batchSize: Int = PhotosImporter.defaultBatchSize,
        inlinePerceptualHashLimit: Int = PhotosImporter.defaultInlinePerceptualHashLimit
    ) {
        self.source = source
        self.configuration = configuration
        self.geocoder = geocoder ?? CoreLocationImportGeocoder()
        self.geocodeCache = geocodeCache ?? ImportGeocodeCache(fileURL: ImportGeocodeCache.liveFileURL)
        self.mapper = mapper
        self.batchSize = max(1, batchSize)
        self.inlinePerceptualHashLimit = max(0, inlinePerceptualHashLimit)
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
    /// `reusingExistingClusters` reuses boundary trips and places already on
    /// disk when resuming an interrupted multi-batch import.
    public func importPhotos(
        selection: PhotosImportSelection,
        container: ModelContainer,
        followingEdits: Bool = false,
        reusingExistingClusters: Bool = false,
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
        let isIncrementalRefresh: Bool = {
            if case .identifiers = selection { return true }
            return false
        }()

        // Scope initial fetch, dedupe, ModelContext, and sorting inside a helper so
        // temporary 50k arrays and initialContext are released before batching begins.
        var prepared = try await prepareImport(
            selection: selection,
            includesScreenshots: includesScreenshots,
            isIncrementalRefresh: isIncrementalRefresh,
            followingEdits: followingEdits,
            container: container,
            progress: progress
        )
        if let earlySummary = prepared.earlySummary {
            return earlySummary
        }

        var batches: [[PhotosAssetDescriptor]?] = prepared.batches.map(Optional.some)
        var pendingBatchStops: [[PhotoStop]] = prepared.pendingBatchStops
        let totalFreshCount = prepared.totalFreshCount
        let shouldHashInline = prepared.shouldHashInline
        let hasUnlinkedOwnSynced = prepared.hasUnlinkedOwnSynced
        let batchCount = batches.count
        var processedCount = 0
        var totalImportedCount = prepared.recoveredCount
        var totalSkippedCount = prepared.initialSkippedCount
        var totalPlaceCount = 0
        var totalCollectionCount = 0
        var totalRouteCount = 0
        var allImportedItemIDs = prepared.recoveredItemIDs
        var allSummaries: [ImportTripSummary] = []
        var allJoined: [SameTripJoin.Joined] = []
        var knownPhotos = prepared.existingPhotos
        var libraryStops = prepared.libraryStops
        // Release `prepared`'s references before the loop so clearing `batches[i]`
        // and `pendingBatchStops[i]` actually frees memory between batches.
        prepared.batches = []
        prepared.pendingBatchStops = []
        prepared.existingPhotos = []
        prepared.libraryStops = []
        prepared.recoveredItemIDs = []
        var importCreatedTripIDs = Set<String>()
        let geocodeGate = ImportGeocodeGate()

        for batchIndex in 0..<batchCount {
            try Task.checkCancellation()
            guard let rawBatch = batches[batchIndex] else { continue }
            batches[batchIndex] = nil
            let batchLocalIDs = rawBatch.map(\.localIdentifier)
            let isContinuing = batchCount > 1 && batchIndex > 0
            let continuingMessage = String(localized: "Importing the rest of your photos…", table: "PhotosLocalizable")
            let tripReusePolicy: TripReusePolicy = isIncrementalRefresh
                ? .anyOwnTrip
                : (reusingExistingClusters ? .untouchedSuggestions : (importCreatedTripIDs.isEmpty ? .none : .inSession(importCreatedTripIDs)))
            // Include remaining unimported batches' coordinates/dates as read-only
            // usual-place context so Batch 0 recognizes home instead of creating bogus trips.
            let batchContextStops: [PhotoStop]
            if batchIndex + 1 < pendingBatchStops.count {
                var combined = libraryStops
                for futureIndex in (batchIndex + 1)..<pendingBatchStops.count {
                    combined.append(contentsOf: pendingBatchStops[futureIndex])
                }
                batchContextStops = combined
            } else {
                batchContextStops = libraryStops
            }
            let batchResult = try await importBatch(
                rawBatch: rawBatch,
                batchIndex: batchIndex,
                batchCount: batchCount,
                totalFreshCount: totalFreshCount,
                processedBeforeBatch: processedCount,
                includesScreenshots: includesScreenshots,
                isIncrementalRefresh: isIncrementalRefresh,
                tripReusePolicy: tripReusePolicy,
                reuseExistingPlaces: isIncrementalRefresh || reusingExistingClusters || batchIndex > 0,
                shouldHashInline: shouldHashInline,
                hasUnlinkedOwnSynced: hasUnlinkedOwnSynced,
                geocodeGate: geocodeGate,
                contextStops: batchContextStops,
                knownPhotos: &knownPhotos,
                libraryStops: &libraryStops,
                container: container,
                continuingMessage: isContinuing ? continuingMessage : nil,
                progress: progress
            )
            source.evictCachedAssets(for: batchLocalIDs)
            if batchIndex < pendingBatchStops.count { pendingBatchStops[batchIndex] = [] }
            importCreatedTripIDs.formUnion(batchResult.insertedTripIDs)
            totalImportedCount += batchResult.importedCount
            totalSkippedCount += batchResult.skippedCount
            totalPlaceCount += batchResult.placeCount
            totalCollectionCount += batchResult.collectionCount
            totalRouteCount += batchResult.routeCount
            allImportedItemIDs.append(contentsOf: batchResult.importedItemIDs)
            allSummaries.append(contentsOf: batchResult.trips)
            allJoined.append(contentsOf: batchResult.joined)
            processedCount += rawBatch.count

            if batchCount > 1 && batchIndex + 1 < batchCount {
                progress(ImportProgress(phase: .saving, completed: processedCount, total: totalFreshCount, message: continuingMessage))
            }
        }

        progress(ImportProgress(
            phase: .finished,
            completed: totalFreshCount,
            total: totalFreshCount,
            message: totalImportedCount == 0
                ? String(localized: "Apple Photos import is already up to date")
                : String(localized: "Apple Photos import complete")
        ))

        return ImportSummary(
            importedCount: totalImportedCount,
            skippedCount: totalSkippedCount,
            tripCount: allSummaries.count,
            placeCount: totalPlaceCount,
            collectionCount: totalCollectionCount,
            routeCount: totalRouteCount,
            trips: allSummaries,
            importedItemIDs: allImportedItemIDs,
            joined: allJoined
        )
    }

    private struct PreparedImport {
        var earlySummary: ImportSummary? = nil
        var batches: [[PhotosAssetDescriptor]] = []
        var pendingBatchStops: [[PhotoStop]] = []
        var totalFreshCount: Int = 0
        var recoveredCount: Int = 0
        var initialSkippedCount: Int = 0
        var recoveredItemIDs: [String] = []
        var existingPhotos: Set<String> = []
        var libraryStops: [PhotoStop] = []
        var shouldHashInline: Bool = false
        var hasUnlinkedOwnSynced: Bool = false
    }

    private func prepareImport(
        selection: PhotosImportSelection,
        includesScreenshots: Bool,
        isIncrementalRefresh: Bool,
        followingEdits: Bool,
        container: ModelContainer,
        progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> PreparedImport {
        let fetched = try await source.fetchLightweightAssets(selection: selection, includesScreenshots: includesScreenshots)
        let assets = fetched.filter {
            !$0.isSkippedOnImport
                && !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(
                    localIdentifier: $0.localIdentifier,
                    cloudIdentifier: $0.cloudIdentifier
                )
        }
        if assets.isEmpty {
            if case .identifiers = selection {
                return PreparedImport(earlySummary: ImportSummary(importedCount: 0, skippedCount: fetched.count, tripCount: 0, placeCount: 0, collectionCount: 0, routeCount: 0, trips: []))
            }
            throw PhotosImportError.noAssets
        }
        progress(ImportProgress(phase: .scanning, completed: assets.count, total: assets.count, message: String(localized: "Found Apple Photos assets")))

        // Dedupe first via lightweight projected fetches so incremental imports
        // never materialize 50,000 full MediaItem rows and already-imported
        // assets never pay per-asset PHAssetResource or cloud-ID lookups.
        let initialContext = ModelContext(container)
        let photosSource = ImportSources.photosSource(context: initialContext)
        if !followingEdits { photosSource.lastImportedAt = .now }

        var existingPhotos = Set<String>()
        var recoveredCount = 0
        var recoveredItemIDs: [String] = []
        if isIncrementalRefresh {
            let matching = try ChunkedFetch.photosItemsOrThrow(
                withLocalIdentifiers: assets.map(\.localIdentifier),
                onlyPhotosSource: false,
                propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier],
                context: initialContext
            )
            for item in matching {
                if let localID = item.photosLocalIdentifier { existingPhotos.insert(localID) }
            }
        } else {
            var knownDescriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> { $0.photosLocalIdentifier != nil }
            )
            knownDescriptor.propertiesToFetch = [
                \MediaItem.id,
                \MediaItem.photosLocalIdentifier,
                \MediaItem.deletedAt,
                \MediaItem.ownerAccountID
            ]
            let knownItems = try initialContext.fetch(knownDescriptor)
            var deletedByPhotosID: [String: MediaItem] = [:]
            for item in knownItems {
                guard let localID = item.photosLocalIdentifier else { continue }
                existingPhotos.insert(localID)
                if item.deletedAt != nil, deletedByPhotosID[localID] == nil {
                    deletedByPhotosID[localID] = item
                }
            }
            // Choosing photos to import brings back the ones in Recently Deleted;
            // background refreshes of new or changed assets never do.
            for asset in assets {
                guard let item = deletedByPhotosID[asset.localIdentifier],
                      item.deletedAt != nil,
                      RecentlyDeleted.canDelete(item) else { continue }
                item.deletedAt = nil
                item.deletedBy = nil
                item.updatedAt = .now
                recoveredCount += 1
                recoveredItemIDs.append(item.id)
            }
        }

        var seenFreshLocalIDs = Set<String>()
        let freshAssets = assets.filter {
            guard isIncrementalRefresh || !existingPhotos.contains($0.localIdentifier) else { return false }
            return seenFreshLocalIDs.insert($0.localIdentifier).inserted
        }
        let initialSkippedCount = assets.count - freshAssets.count - recoveredCount
        guard !freshAssets.isEmpty else {
            try initialContext.save()
            progress(ImportProgress(phase: .finished, completed: 0, total: 0, message: String(localized: "Apple Photos import is already up to date")))
            return PreparedImport(earlySummary: ImportSummary(
                importedCount: recoveredCount,
                skippedCount: initialSkippedCount,
                tripCount: 0,
                placeCount: 0,
                collectionCount: 0,
                routeCount: 0,
                trips: [],
                importedItemIDs: recoveredItemIDs
            ))
        }
        if initialContext.hasChanges {
            try initialContext.save()
        }
        // Evict already-imported PHAsset handles before batching begins.
        source.retainCachedAssets(for: seenFreshLocalIDs)

        let sharedSourceRaw = SyncModelCoding.sharedSourceRaw
        let localOwnerID: String? = MomentsAccount.localID
        let unlinkedCountDescriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> {
                $0.photosLocalIdentifier == nil && $0.sourceRaw == sharedSourceRaw && $0.ownerAccountID == localOwnerID
            }
        )
        let hasUnlinkedOwnSynced = try initialContext.fetchCount(unlinkedCountDescriptor) > 0
        let libraryStops = try Self.fetchLibraryStops(in: initialContext)

        // Newest-first ordering so the first batch written to disk shows the
        // person's recent years within seconds (product #16).
        let orderedFresh: [PhotosAssetDescriptor] = isIncrementalRefresh
            ? freshAssets
            : freshAssets.sorted { lhs, rhs in
                let leftDate = lhs.creationDate ?? lhs.modificationDate ?? .distantPast
                let rightDate = rhs.creationDate ?? rhs.modificationDate ?? .distantPast
                if leftDate != rightDate { return leftDate > rightDate }
                return lhs.localIdentifier < rhs.localIdentifier
            }

        let effectiveBatchSize = max(1, batchSize)
        let batches: [[PhotosAssetDescriptor]]
        if isIncrementalRefresh || orderedFresh.count <= effectiveBatchSize {
            batches = [orderedFresh]
        } else {
            batches = stride(from: 0, to: orderedFresh.count, by: effectiveBatchSize).map {
                Array(orderedFresh[$0..<min($0 + effectiveBatchSize, orderedFresh.count)])
            }
        }
        let pendingBatchStops: [[PhotoStop]] = batches.count > 1
            ? batches.map { slice in
                slice.compactMap { asset in
                    guard let date = asset.creationDate, let location = asset.location else { return nil }
                    return PhotoStop(id: "pending:\(asset.localIdentifier)", date: date, coordinate: location)
                }
            }
            : []
        let shouldHashInline = isIncrementalRefresh
            || hasUnlinkedOwnSynced
            || orderedFresh.count <= inlinePerceptualHashLimit

        return PreparedImport(
            batches: batches,
            pendingBatchStops: pendingBatchStops,
            totalFreshCount: orderedFresh.count,
            recoveredCount: recoveredCount,
            initialSkippedCount: initialSkippedCount,
            recoveredItemIDs: recoveredItemIDs,
            existingPhotos: existingPhotos,
            libraryStops: libraryStops,
            shouldHashInline: shouldHashInline,
            hasUnlinkedOwnSynced: hasUnlinkedOwnSynced
        )
    }

    private enum TripReusePolicy { case none, anyOwnTrip, inSession(Set<String>), untouchedSuggestions }

    private struct BatchImportOutcome {
        let importedCount: Int
        let skippedCount: Int
        let placeCount: Int
        let collectionCount: Int
        let routeCount: Int
        let importedItemIDs: [String]
        let insertedTripIDs: Set<String>
        let trips: [ImportTripSummary]
        let joined: [SameTripJoin.Joined]
    }

    private func importBatch(
        rawBatch: [PhotosAssetDescriptor],
        batchIndex: Int,
        batchCount: Int,
        totalFreshCount: Int,
        processedBeforeBatch: Int,
        includesScreenshots: Bool,
        isIncrementalRefresh: Bool,
        tripReusePolicy: TripReusePolicy,
        reuseExistingPlaces: Bool,
        shouldHashInline: Bool,
        hasUnlinkedOwnSynced: Bool,
        geocodeGate: ImportGeocodeGate,
        contextStops: [PhotoStop],
        knownPhotos: inout Set<String>,
        libraryStops: inout [PhotoStop],
        container: ModelContainer,
        continuingMessage: String?,
        progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> BatchImportOutcome {
        let enrichedAll = try await source.enrichAssets(rawBatch)
        let enriched = enrichedAll.filter {
            !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(
                localIdentifier: $0.localIdentifier,
                cloudIdentifier: $0.cloudIdentifier
            )
        }
        let echoSkipped = rawBatch.count - enriched.count
        guard !enriched.isEmpty else {
            return BatchImportOutcome(importedCount: 0, skippedCount: echoSkipped, placeCount: 0, collectionCount: 0, routeCount: 0, importedItemIDs: [], insertedTripIDs: [], trips: [], joined: [])
        }

        let context = ModelContext(container)
        let existingByPhotosID: [String: MediaItem]
        if isIncrementalRefresh {
            let fetchedExisting = try ChunkedFetch.photosItemsOrThrow(
                withLocalIdentifiers: enriched.map(\.localIdentifier),
                onlyPhotosSource: false,
                context: context
            )
            existingByPhotosID = Dictionary(fetchedExisting.compactMap { item in
                item.photosLocalIdentifier.map { ($0, item) }
            }, uniquingKeysWith: { first, _ in first })
        } else {
            existingByPhotosID = [:]
        }

        let readingMessage = continuingMessage ?? String(localized: "Reading Apple Photos metadata")
        let hashes: [String: String]
        if shouldHashInline {
            let hashIdentifiers = Set(enriched.compactMap { asset -> String? in
                guard asset.mediaType == .image else { return nil }
                if !isIncrementalRefresh { return asset.localIdentifier }
                return existingByPhotosID[asset.localIdentifier]?.perceptualHash == nil ? asset.localIdentifier : nil
            })
            let hashTargets: [String] = enriched.map(\.localIdentifier).filter { hashIdentifiers.contains($0) }
            let readWithoutThumbnail = enriched.count - hashTargets.count
            hashes = try await perceptualHashes(of: hashTargets) { done in
                progress(ImportProgress(
                    phase: .readingMetadata,
                    completed: processedBeforeBatch + readWithoutThumbnail + done,
                    total: totalFreshCount,
                    message: readingMessage
                ))
            }
        } else {
            hashes = [:]
        }

        var mapped: [PhotosMappedAsset] = []
        mapped.reserveCapacity(enriched.count)
        for asset in enriched {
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
        progress(ImportProgress(
            phase: .readingMetadata,
            completed: processedBeforeBatch + enriched.count,
            total: totalFreshCount,
            message: readingMessage
        ))

        // Own photos synced from another device via `moments-own` arrive with
        // `sourceRaw == "shared"`, `isOwnPhoto == true`, and no local Apple
        // Photos identifier. Re-bind matching incoming assets in place so
        // device swaps never duplicate the library or drop memories/favorites.
        var reboundCount = 0
        var batchRecoveredCount = 0
        var batchRecoveredIDs: [String] = []
        var reboundByLocalID: [String: MediaItem] = [:]
        if hasUnlinkedOwnSynced {
            let sharedSourceRaw = SyncModelCoding.sharedSourceRaw
            let localOwnerID: String? = MomentsAccount.localID
            let unlinkedDescriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> {
                    $0.photosLocalIdentifier == nil && $0.sourceRaw == sharedSourceRaw && $0.ownerAccountID == localOwnerID
                }
            )
            let unlinkedOwnSynced = try context.fetch(unlinkedDescriptor).filter { item in
                SyncModelCoding.isFromZone(item) && SyncModelCoding.isOwnPhoto(item)
            }
            reboundByLocalID = matchUnlinkedOwnSyncedItems(
                mapped: mapped,
                unlinkedOwnSynced: unlinkedOwnSynced,
                alreadyLinkedLocalIDs: knownPhotos
            )
            if !reboundByLocalID.isEmpty {
                for entry in mapped {
                    guard let existingItem = reboundByLocalID[entry.asset.localIdentifier] else { continue }
                    let before = batchRecoveredCount
                    rebindOwnSyncedItem(
                        existingItem,
                        to: entry,
                        recoverDeleted: !isIncrementalRefresh,
                        recoveredCount: &batchRecoveredCount
                    )
                    if batchRecoveredCount > before { batchRecoveredIDs.append(existingItem.id) }
                    knownPhotos.insert(entry.asset.localIdentifier)
                    reboundCount += 1
                }
            }
        }

        // Photos can bring a photo back under a new local identifier, for
        // example when iCloud Photos is turned on again. Its iCloud
        // identifier finds the photo already here, with its words, favorite
        // and place in a chapter.
        let returning = try lostPhotos(for: mapped, leavingOut: knownPhotos, context: context)
        let followed = returning.isEmpty ? [] : PhotosDeletedWithPhotos.identifiers()
        for entry in mapped {
            guard let existingItem = returning[entry.asset.localIdentifier] else { continue }
            let wasFollowed = existingItem.photosLocalIdentifier.map(followed.contains) ?? false
            let before = batchRecoveredCount
            rebindOwnSyncedItem(
                existingItem,
                to: entry,
                recoverDeleted: wasFollowed || !isIncrementalRefresh,
                recoveredCount: &batchRecoveredCount
            )
            if batchRecoveredCount > before { batchRecoveredIDs.append(existingItem.id) }
            reboundByLocalID[entry.asset.localIdentifier] = existingItem
            knownPhotos.insert(entry.asset.localIdentifier)
            reboundCount += 1
        }

        let fresh = reboundByLocalID.isEmpty
            ? mapped
            : mapped.filter { reboundByLocalID[$0.asset.localIdentifier] == nil }
        let batchSkipped = echoSkipped + (reboundCount - batchRecoveredCount)
        guard !fresh.isEmpty else {
            if context.hasChanges { try context.save() }
            return BatchImportOutcome(
                importedCount: batchRecoveredCount,
                skippedCount: batchSkipped,
                placeCount: 0,
                collectionCount: 0,
                routeCount: 0,
                importedItemIDs: batchRecoveredIDs,
                insertedTripIDs: [],
                trips: [],
                joined: []
            )
        }

        let metadata = fresh.map(\.metadata)
        let organizingMessage = continuingMessage ?? String(localized: "Organizing Apple Photos")
        let geocodeMessage = continuingMessage ?? String(localized: "Looking up places")
        let organizer = ImportOrganizer(
            configuration: configuration,
            geocoder: geocoder,
            geocodeCache: geocodeCache,
            geocodeGate: geocodeGate,
            geocodeProgress: { done, budget in
                progress(ImportProgress(
                    phase: .organizing,
                    completed: batchCount > 1 ? processedBeforeBatch : done,
                    total: batchCount > 1 ? totalFreshCount : budget,
                    message: geocodeMessage
                ))
            }
        )
        let plan = try await organizer.organize(metadata, library: contextStops)
        await geocodeCache.persist()
        progress(ImportProgress(
            phase: .organizing,
            completed: processedBeforeBatch + metadata.count,
            total: totalFreshCount,
            message: organizingMessage
        ))

        let mappedByMetadataID = Dictionary(uniqueKeysWithValues: fresh.map { ($0.metadata.id, $0) })
        let existingTrips = try context.fetch(FetchDescriptor<Trip>())
        let existingPlaces = try context.fetch(FetchDescriptor<Place>())
        let newMetadataIDs = Set(
            fresh
                .filter { !knownPhotos.contains($0.asset.localIdentifier) }
                .map(\.metadata.id)
        )
        let saveResult = try await save(
            plan: plan,
            mappedByMetadataID: mappedByMetadataID,
            existingByPhotosID: existingByPhotosID,
            existingTripsByID: Dictionary(existingTrips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            existingPlacesByID: Dictionary(existingPlaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            newMetadataIDs: newMetadataIDs,
            tripReusePolicy: tripReusePolicy,
            reuseExistingPlaces: reuseExistingPlaces,
            context: context,
            progressOffset: processedBeforeBatch,
            progressTotal: totalFreshCount,
            continuingMessage: continuingMessage,
            progress: progress
        )

        for entry in fresh {
            knownPhotos.insert(entry.asset.localIdentifier)
        }
        for organized in plan.media where newMetadataIDs.contains(organized.metadata.id) {
            if let date = organized.metadata.exactCaptureDate,
               let latitude = organized.metadata.latitude,
               let longitude = organized.metadata.longitude {
                libraryStops.append(PhotoStop(
                    id: organized.metadata.id,
                    date: date,
                    coordinate: GeoPoint(latitude: latitude, longitude: longitude),
                    localDayOrdinal: PhotoStop.dayOrdinal(from: organized.localDayKey),
                    timeZoneOffsetMinutes: organized.metadata.timeZoneOffsetMinutes
                ))
            }
        }

        // Review item 16: now that the photos are saved in chapters of their
        // own, the chapters of the same trip already in Moments take the new
        // ones, judged as the chapters are now (`SameTripImport`).
        var joined: [SameTripJoin.Joined] = []
        if !isIncrementalRefresh, let sameTrip, !saveResult.insertedTripIDs.isEmpty {
            try Task.checkCancellation()
            let made: [SameTripJoin.NewChapter] = SameTripImport.newChapters(
                plan,
                made: { (id: String) -> Bool in saveResult.insertedTripIDs.contains(id) },
                isNew: { (id: String) -> Bool in newMetadataIDs.contains(id) }
            )
            joined = await SameTripImport.joinNewChapters(made, container: container, setting: sameTrip, configuration: configuration)
        }

        let summaries: [ImportTripSummary] = SameTripImport.summaries(
            of: plan.trips.filter { saveResult.insertedTripIDs.contains($0.id) },
            plan: plan,
            joined: joined
        )
        let importedIDs = fresh.map(\.metadata.id) + batchRecoveredIDs
        return BatchImportOutcome(
            importedCount: fresh.count + batchRecoveredCount,
            skippedCount: batchSkipped,
            placeCount: saveResult.insertedPlaceIDs.count,
            collectionCount: plan.collectionCount,
            routeCount: plan.routeCount,
            importedItemIDs: importedIDs,
            insertedTripIDs: saveResult.insertedTripIDs,
            trips: summaries,
            joined: joined
        )
    }

    private static func fetchLibraryStops(in context: ModelContext) throws -> [PhotoStop] {
        let predicate = #Predicate<MediaItem> { $0.deletedAt == nil }
        var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
        descriptor.propertiesToFetch = [
            \MediaItem.id,
            \MediaItem.captureDate,
            \MediaItem.latitude,
            \MediaItem.longitude,
            \MediaItem.localDayKey,
            \MediaItem.localTimeZoneOffsetMinutes
        ]
        let items: [MediaItem] = try context.fetch(descriptor)
        return items.compactMap { item in
            guard let date = item.captureDate,
                  let latitude = item.latitude,
                  let longitude = item.longitude else { return nil }
            return PhotoStop(
                id: item.id,
                date: date,
                coordinate: GeoPoint(latitude: latitude, longitude: longitude),
                localDayOrdinal: PhotoStop.dayOrdinal(from: item.localDayKey),
                timeZoneOffsetMinutes: item.localTimeZoneOffsetMinutes
            )
        }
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

    /// This person's photos no longer in Photos whose iCloud identifier one of
    /// `mapped` has, by that asset's local identifier.
    private func lostPhotos(
        for mapped: [PhotosMappedAsset], leavingOut known: Set<String>, context: ModelContext
    ) throws -> [String: MediaItem] {
        var localIDByCloudID: [String: String] = [:]
        for entry in mapped where !known.contains(entry.asset.localIdentifier) {
            if let cloudID = entry.asset.cloudIdentifier, !cloudID.isEmpty { localIDByCloudID[cloudID] = entry.asset.localIdentifier }
        }
        guard !localIDByCloudID.isEmpty else { return [:] }
        let photos = MediaSource.photos.rawValue
        let missing: Bool? = true
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { $0.sourceRaw == photos && $0.photosAssetMissing == missing && $0.photosCloudIdentifier != nil }
        )
        var found: [String: MediaItem] = [:]
        for item in try context.fetch(descriptor) where RecentlyDeleted.canDelete(item) {
            guard let cloudID = item.photosCloudIdentifier, let localID = localIDByCloudID[cloudID] else { continue }
            // A photo still in the library goes before one in Recently Deleted.
            if let other = found[localID], other.deletedAt == nil || item.deletedAt != nil { continue }
            found[localID] = item
        }
        return found
    }

    private func rebindOwnSyncedItem(
        _ existing: MediaItem,
        to mapped: PhotosMappedAsset,
        recoverDeleted: Bool,
        recoveredCount: inout Int
    ) {
        let asset = mapped.asset
        // Only what other devices get counts as a change of the photo: the
        // rest is this Mac's own, and must not make the photo look changed
        // later than an edit elsewhere.
        var syncedChange = false
        existing.photosLocalIdentifier = asset.localIdentifier
        // Photos can fail to say it: the one that came by sync stays then.
        if let cloudID = asset.cloudIdentifier, !cloudID.isEmpty, existing.photosCloudIdentifier != cloudID {
            existing.photosCloudIdentifier = cloudID
            syncedChange = true
        }
        existing.photosAlbumIdentifiersRaw = encodeAlbumIDs(asset.albumIdentifiers)
        existing.photosMediaSubtypesRaw = asset.mediaSubtypes.rawValue
        existing.photosAssetMissing = false
        existing.source = .photos
        if existing.title.isEmpty {
            existing.title = mapped.metadata.fileName
        }
        if existing.perceptualHash == nil, let perceptualHash = mapped.perceptualHash {
            existing.perceptualHash = perceptualHash
            syncedChange = true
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
            syncedChange = true
        }
        if syncedChange { existing.updatedAt = .now }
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
        try await Self.perceptualHashes(using: source, of: identifiers, progress: progress)
    }

    static func perceptualHashes(
        using source: any PhotosAssetSource,
        of identifiers: [String],
        progress: (Int) -> Void
    ) async throws -> [String: String] {
        guard !identifiers.isEmpty else { return [:] }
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
        tripReusePolicy: TripReusePolicy,
        reuseExistingPlaces: Bool,
        context: ModelContext,
        progressOffset: Int,
        progressTotal: Int,
        continuingMessage: String?,
        progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> SaveResult {
        let isReusableTrip: ((Trip) -> Bool)? = try {
            switch tripReusePolicy {
            case .none:
                return nil
            case .anyOwnTrip:
                return { !TripRegrouping.isReceived($0) }
            case .inSession, .untouchedSuggestions:
                let setting = sameTrip ?? SameTripImport.Setting()
                if let log = setting.correctionLog { SameTripImport.readDatesByHand(fromLog: log, defaults: setting.decisions) }
                let locked = TripAssignmentLocks.lockedIDs(defaults: setting.decisions)
                let covered = Set(TripCoverChoice.decode(setting.decisions.string(forKey: TripCoverChoice.defaultsKey) ?? "").keys)
                let byHand = SameTripImport.datesByHand(defaults: setting.decisions)
                let tripScope = NoteMemoryScope.trip.rawValue
                let remembered = Set(try context.fetch(FetchDescriptor<CollectionMemory>(
                    predicate: #Predicate { $0.scopeRaw == tripScope }
                )).map(\.scopeKey))
                return { existing in
                    if case .inSession(let sessionIDs) = tripReusePolicy, !sessionIDs.contains(existing.id) { return false }
                    return existing.isSuggestion
                        && !byHand.contains(existing.id)
                        && !TripRegrouping.isTouched(existing, remembered: remembered, covered: covered, locked: locked, sharing: setting.sharing)
                }
            }
        }()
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
                } else if let isReusableTrip,
                          let existing = (existingTripsByID.values
                            .filter {
                                isReusableTrip($0) && canReuseExistingTrip($0, trip: trip, newMedia: newMedia)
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
                } else if reuseExistingPlaces,
                          let existing = existingPlacesByID.values.first(where: {
                              matchingPlace($0, organized: place, clusterer: clusterer)
                          }) {
                    placeModels[place.id] = existing
                } else {
                    let model = Place(id: place.id, name: place.name, kind: place.kind, latitude: place.latitude,
                                      longitude: place.longitude, updatedBy: MomentsAccount.localID)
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
                // Without iCloud Photos there is no answer; the known one
                // still finds the photo again later or on another Mac.
                existing.photosCloudIdentifier = asset.cloudIdentifier ?? existing.photosCloudIdentifier
                existing.photosAlbumIdentifiersRaw = encodeAlbumIDs(asset.albumIdentifiers)
                existing.photosMediaSubtypesRaw = asset.mediaSubtypes.rawValue
                existing.photosAssetMissing = false
                if existing.perceptualHash == nil, let perceptualHash = mapped.perceptualHash {
                    existing.perceptualHash = perceptualHash
                }
                existing.updatedAt = .now
                progress(ImportProgress(
                    phase: .saving,
                    completed: progressOffset + index + 1,
                    total: progressTotal,
                    message: continuingMessage ?? String(localized: "Updating Apple Photos import")
                ))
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
            progress(ImportProgress(
                phase: .saving,
                completed: progressOffset + index + 1,
                total: progressTotal,
                message: continuingMessage ?? String(localized: "Saving Apple Photos import")
            ))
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
        let newStart = min(existing.startDate ?? start, start)
        let newEnd = max(existing.endDate ?? end, end)
        if existing.startDate != newStart || existing.endDate != newEnd {
            existing.startDate = newStart
            existing.endDate = newEnd
            existing.updatedAt = .now
        }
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

/// Fills missing `perceptualHash` values for imported Apple Photos images in
/// low-priority background batches after import has already put the library on
/// disk (S-07). Pauses on Low Power Mode or elevated thermal state.
public struct PhotosPerceptualHashBackfill {
    public let source: any PhotosAssetSource
    public let batchSize: Int

    public init(source: any PhotosAssetSource, batchSize: Int = 200) {
        self.source = source
        self.batchSize = max(1, batchSize)
    }

    @Sendable
    public static func defaultShouldPause() -> Bool {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return true }
        switch info.thermalState {
        case .serious, .critical: return true
        default: return false
        }
    }

    /// Backfills missing perceptual hashes newest-first, saving every `batchSize`
    /// items. Returns the number of items updated in this pass.
    @discardableResult
    public func run(
        container: ModelContainer,
        shouldPause: @escaping @Sendable () -> Bool = PhotosPerceptualHashBackfill.defaultShouldPause
    ) async throws -> Int {
        guard source.authorizationStatus.canRead, !shouldPause() else { return 0 }
        let candidates: [(id: String, localID: String)] = try {
            let context = ModelContext(container)
            let photosRaw = MediaSource.photos.rawValue
            let videoRaw = MediaKind.video.rawValue
            let notMissing: Bool? = false
            let predicate = #Predicate<MediaItem> { item in
                if item.sourceRaw == photosRaw && item.deletedAt == nil && item.perceptualHash == nil {
                    return item.kindRaw != videoRaw && (item.photosAssetMissing == nil || item.photosAssetMissing == notMissing)
                } else {
                    return false
                }
            }
            var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
            descriptor.propertiesToFetch = [
                \MediaItem.id,
                \MediaItem.photosLocalIdentifier,
                \MediaItem.captureDate
            ]
            let items: [MediaItem] = try context.fetch(descriptor)
            return items
                .sorted { lhs, rhs in
                    let leftDate = lhs.captureDate ?? .distantPast
                    let rightDate = rhs.captureDate ?? .distantPast
                    return leftDate == rightDate ? lhs.id < rhs.id : leftDate > rightDate
                }
                .compactMap { item in
                    guard let localID = item.photosLocalIdentifier, !localID.isEmpty else { return nil }
                    return (id: item.id, localID: localID)
                }
        }()
        guard !candidates.isEmpty else { return 0 }

        var filled = 0
        for start in stride(from: 0, to: candidates.count, by: batchSize) {
            try Task.checkCancellation()
            if shouldPause() { break }
            let slice = Array(candidates[start..<min(start + batchSize, candidates.count)])
            let hashes = try await PhotosImporter.perceptualHashes(using: source, of: slice.map(\.localID)) { _ in }
            try Task.checkCancellation()
            if !hashes.isEmpty {
                let context = ModelContext(container)
                let items = try ChunkedFetch.itemsOrThrow(
                    withIDs: slice.map(\.id),
                    propertiesToFetch: [\MediaItem.id, \MediaItem.photosLocalIdentifier, \MediaItem.perceptualHash],
                    context: context
                )
                var changed = false
                for item in items {
                    guard item.perceptualHash == nil,
                          let localID = item.photosLocalIdentifier,
                          let hash = hashes[localID] else { continue }
                    item.perceptualHash = hash
                    filled += 1
                    changed = true
                }
                if changed { try context.save() }
            }
            await Task.yield()
        }
        return filled
    }
}

/// Runs at most one background perceptual-hash backfill at a time and pauses
/// while any Apple Photos import is active so they do not compete for PhotoKit.
@MainActor
final class PhotosPerceptualHashBackfillScheduler {
    static let shared = PhotosPerceptualHashBackfillScheduler()

    private var task: Task<Void, Never>?
    private var generation = 0
    private var activeImports = 0
    private var container: ModelContainer?
    private var source: (any PhotosAssetSource)?
    private let runInUnitTests: Bool
    private let shouldPause: @Sendable () -> Bool
    private let runBackfill: @Sendable (ModelContainer, any PhotosAssetSource) async throws -> Int
    private let onError: (@Sendable (any Error) -> Void)?
    nonisolated(unsafe) private var powerObservers: [NSObjectProtocol] = []

    init(
        runInUnitTests: Bool = false,
        shouldPause: @escaping @Sendable () -> Bool = PhotosPerceptualHashBackfill.defaultShouldPause,
        runBackfill: (@Sendable (ModelContainer, any PhotosAssetSource) async throws -> Int)? = nil,
        onError: (@Sendable (any Error) -> Void)? = nil
    ) {
        self.runInUnitTests = runInUnitTests
        self.shouldPause = shouldPause
        self.runBackfill = runBackfill ?? { container, source in
            try await PhotosPerceptualHashBackfill(source: source).run(container: container, shouldPause: shouldPause)
        }
        self.onError = onError
    }

    deinit {
        for observer in powerObservers { NotificationCenter.default.removeObserver(observer) }
    }

    var isRunning: Bool { task != nil }

    func start(container: ModelContainer, source: any PhotosAssetSource) {
        self.container = container
        self.source = source
        installPowerObserversIfNeeded()
        guard task == nil, activeImports == 0 else { return }
        #if DEBUG
        if !runInUnitTests && UnitTestHostDelegate.isUnitTestHost { return }
        #endif
        generation += 1
        let current = generation
        let runner = runBackfill
        let errorHandler = onError
        task = Task.detached(priority: .utility) { [weak self] in
            do {
                _ = try await runner(container, source)
            } catch is CancellationError {
                // Cancelled by an active import; endImport() restarts backfill.
            } catch {
                MomentsLog.error(.importing, "photos-perceptual-hash-backfill-failed", error: error)
                errorHandler?(error)
            }
            await MainActor.run { [weak self] in
                guard let self, self.generation == current else { return }
                self.task = nil
            }
        }
    }

    func beginImport() {
        activeImports += 1
        generation += 1
        task?.cancel()
        task = nil
    }

    func endImport() {
        activeImports = max(0, activeImports - 1)
        if activeImports == 0, let container, let source {
            start(container: container, source: source)
        }
    }

    private func installPowerObserversIfNeeded() {
        guard powerObservers.isEmpty else { return }
        let names: [Notification.Name] = [.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification]
        powerObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.shouldPause(), let container = self.container, let source = self.source else { return }
                    self.start(container: container, source: source)
                }
            }
        }
    }
}

