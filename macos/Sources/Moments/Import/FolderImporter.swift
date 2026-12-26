import CoreLocation
import Foundation
import MomentsCore
import SwiftData

struct CoreLocationImportGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        // Keep the geocoder so a cancelled or timed-out lookup really stops:
        // the async CLGeocoder API ignores task cancellation.
        let geocoder = CLGeocoder()
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        // A cancellation that lands before the request goes out can't cancel it.
        try Task.checkCancellation()
        let placemarks: [CLPlacemark]
        do {
            placemarks = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[CLPlacemark], Error>) in
                    geocoder.reverseGeocodeLocation(location) { placemarks, error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: placemarks ?? []) }
                    }
                }
            } onCancel: {
                geocoder.cancelGeocode()
            }
        } catch CLError.geocodeFoundNoResult {
            // Open sea or remote land: a lasting answer, not a failure to retry.
            placemarks = []
        }
        guard let placemark = placemarks.first else { return ImportGeocodeResult() }
        return Self.makeResult(
            countryCode: placemark.isoCountryCode,
            country: placemark.country,
            administrativeArea: placemark.administrativeArea,
            subAdministrativeArea: placemark.subAdministrativeArea,
            locality: placemark.locality,
            subLocality: placemark.subLocality,
            areasOfInterest: placemark.areasOfInterest,
            name: placemark.name,
            timeZoneIdentifier: placemark.timeZone?.identifier
        )
    }

    /// Normalizes reverse-geocoded fields into Moments' `city -> area -> spot`
    /// hierarchy without inverting provinces/states under cities:
    /// - `city`: municipality-normalized city (`FootprintsCityName.pick`)
    /// - `area`: district / neighbourhood (`subLocality`, or `locality` for
    ///   province-level municipalities like Chongqing where `city` is the
    ///   administrative area) — never a province or state
    /// - `spot`: named point of interest (`areasOfInterest.first`) else `name`
    static func makeResult(
        countryCode: String?,
        country: String?,
        administrativeArea: String?,
        subAdministrativeArea: String?,
        locality: String?,
        subLocality: String?,
        areasOfInterest: [String]?,
        name: String?,
        timeZoneIdentifier: String?
    ) -> ImportGeocodeResult {
        func cleaned(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        let city = FootprintsCityName.pick(
            countryCode: countryCode,
            administrativeArea: administrativeArea,
            locality: locality,
            subAdministrativeArea: subAdministrativeArea
        )
        let admin = cleaned(administrativeArea)
        let loc = cleaned(locality)
        let subLoc = cleaned(subLocality)
        let rawArea: String?
        if let subLoc {
            rawArea = subLoc
        } else if let city, let admin, city.compare(admin, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame,
                  let loc, loc.compare(city, options: [.caseInsensitive, .widthInsensitive]) != .orderedSame {
            // Chinese province-level municipalities (e.g. Chongqing / Beijing):
            // `administrativeArea` is the city and `locality` is the district.
            rawArea = loc
        } else {
            rawArea = nil
        }
        let area: String?
        if let rawArea, let city, rawArea.compare(city, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame {
            area = nil
        } else {
            area = rawArea
        }
        let poi = areasOfInterest?.compactMap(cleaned).first
        let spot = poi ?? cleaned(name)
        return ImportGeocodeResult(
            city: city,
            area: area,
            spot: spot,
            timeZoneIdentifier: cleaned(timeZoneIdentifier),
            country: cleaned(country)
        )
    }
}

enum FolderImportError: LocalizedError {
    case notDirectory(URL)
    case noSupportedMedia
    case noSupportedFiles
    /// The folder went away while it was read: its disk was ejected, or it
    /// was moved or deleted.
    case folderGone(name: String, diskNotConnected: Bool)

    var errorDescription: String? {
        switch self {
        case .noSupportedFiles: return String(localized: "None of these files are photos or videos Moments can import.")
        case .notDirectory(let url): return String(localized: "The selected item is not a folder.") + " " + url.lastPathComponent
        case .noSupportedMedia: return String(localized: "No supported photos or videos were found in the folder.")
        case .folderGone(_, let diskNotConnected):
            // After "“Camera 2024” wasn't imported:", so without the name.
            return diskNotConnected ? String(localized: "Disk not connected") : String(localized: "The folder is no longer where it was")
        }
    }
}

/// Whose photos a folder import makes, and when their library is here.
struct FolderImportOwner: Sendable {
    /// Whether to go on, given how many photos have come from iCloud so far
    /// (`OwnLibraryWait`). Asked again until it says so.
    let mayStart: @MainActor @Sendable (_ photosFromICloud: Int) -> Bool
    /// `OwnLibrary.person(root:)`; asked once the import goes on.
    let person: @MainActor @Sendable () -> String?
    var pause: Duration = .seconds(1)
}

struct FolderImporter {
    /// Reads one file's metadata and content hash: the slow part of an import.
    let readMetadata: @Sendable (URL) async throws -> ImportedMediaMetadata
    let configuration: ImportConfiguration
    let geocoder: any ImportGeocoder
    let geocodeCache: ImportGeocodeCache
    /// true: look up now; false: leave the place to the background backfill.
    let geocodeDelay: @Sendable () async -> Bool
    /// Waits until one time-zone lookup may start. Time-zone cells are few
    /// (half-degree cells) and a wrong zone moves the capture date, so the
    /// import waits for them. Place names can come later.
    let timeZoneDelay: @Sendable () async -> Void
    /// What this folder's earlier, unfinished imports already read.
    let resumeStore: ImportResumeStore
    /// Files read between two checkpoint writes.
    let resumeBatchSize: Int
    /// Maximum concurrent metadata reads for large folders. Small folders stay
    /// serial so in-order cancellation/failure hooks remain deterministic.
    let maxConcurrentReads: Int
    /// Review item 16: chapters of the same trip already in Moments take
    /// this import's photos (`SameTripImport`). Nil, as before, leaves every
    /// chapter of the import its own; the import controller sets it while
    /// the switch is on.
    var sameTrip: SameTripImport.Setting?
    /// Nil for tests that are about something else: no wait, random photo IDs.
    var owner: FolderImportOwner?

    static let defaultReadConcurrency = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 8))
    static let parallelReadThreshold = 16
    /// Minimum interval between intermediate progress reports, avoiding
    /// thousands of MainActor/SwiftUI redraws during large folder imports.
    static let progressReportInterval: CFAbsoluteTime = 0.1

    init(
        configuration: ImportConfiguration = ImportConfiguration(),
        geocoder: any ImportGeocoder = CoreLocationImportGeocoder(),
        geocodeCache: ImportGeocodeCache? = nil,
        geocodeDelay: @escaping @Sendable () async -> Bool = {
            await ImportGeocodePacer.shared.startIfRoom()
        },
        timeZoneDelay: @escaping @Sendable () async -> Void = {
            await ImportGeocodePacer.shared.wait()
        },
        resumeStore: ImportResumeStore = .shared,
        resumeBatchSize: Int = 200,
        maxConcurrentReads: Int = FolderImporter.defaultReadConcurrency,
        readMetadata: @escaping @Sendable (URL) async throws -> ImportedMediaMetadata = { url in
            try await MediaMetadataReader().read(url: url)
        }
    ) {
        self.configuration = configuration
        self.geocoder = geocoder
        self.geocodeCache = geocodeCache ?? ImportGeocodeCache(fileURL: ImportGeocodeCache.liveFileURL)
        self.geocodeDelay = geocodeDelay
        self.timeZoneDelay = timeZoneDelay
        self.resumeStore = resumeStore
        self.resumeBatchSize = max(1, resumeBatchSize)
        self.maxConcurrentReads = max(1, maxConcurrentReads)
        self.readMetadata = readMetadata
    }

    /// Imports every photo and video in a folder and its subfolders.
    /// `relocatingSourceID` names an imported folder that moved: this folder
    /// is its new place, so the source and its photos' bookmarks point here
    /// from now on.
    func importFolder(
        _ folderURL: URL,
        relocatingSourceID: String? = nil,
        includingScreenshots: Bool = ScreenshotImportChoice.includesScreenshots(),
        container: ModelContainer,
        progress: @escaping @Sendable (ImportProgress) -> Void = { _ in }
    ) async throws -> ImportSummary {
        // Access first: a folder found again from its bookmark is only
        // readable inside it.
        let hasScopedAccess = folderURL.startAccessingSecurityScopedResource()
        defer {
            if hasScopedAccess { folderURL.stopAccessingSecurityScopedResource() }
        }
        // Its disk taken out while it waited its turn, or it moved away and
        // is still away when tried again: say so, not that a file could not
        // be opened or that it holds no photos. Asked of the disk first: a
        // URL may answer from resource values it cached on an earlier try,
        // and a scan of a folder that is not there finds nothing.
        if let gone = Self.folderGone(folderURL) { throw gone }
        var fresh: URL = folderURL
        fresh.removeAllCachedResourceValues()
        let directoryValues: URLResourceValues
        do {
            directoryValues = try fresh.resourceValues(forKeys: [.isDirectoryKey])
        } catch {
            if let gone = Self.folderGone(folderURL) { throw gone }
            throw error
        }
        guard directoryValues.isDirectory == true else {
            throw FolderImportError.notDirectory(folderURL)
        }
        let found: [URL] = scan(folderURL)
        // Gone between that look and the scan: nothing found is not "no photos".
        if found.isEmpty, let gone = Self.folderGone(folderURL) { throw gone }
        return try await importMedia(found, from: folderURL, wholeFolder: true, relocatingSourceID: relocatingSourceID, includingScreenshots: includingScreenshots, container: container, progress: progress)
    }

    /// Imports some files of one folder, as when they are dropped on the
    /// window, or the screenshots an import left out when the person asks
    /// for them after all. The folder is recorded as their source.
    func importFiles(
        _ files: [URL],
        in folderURL: URL,
        includingScreenshots: Bool = ScreenshotImportChoice.includesScreenshots(),
        container: ModelContainer,
        progress: @escaping @Sendable (ImportProgress) -> Void = { _ in }
    ) async throws -> ImportSummary {
        let urls = SupportedMediaFile.droppingRawCompanions(files.filter { url in
            SupportedMediaFile.isSupported(pathExtension: url.pathExtension)
                && (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        })
        return try await importMedia(urls, from: folderURL, wholeFolder: false, relocatingSourceID: nil, includingScreenshots: includingScreenshots, container: container, progress: progress)
    }

    /// `wholeFolder`: the folder was picked, and is open to the import;
    /// dropped files are open only themselves.
    private func importMedia(
        _ found: [URL],
        from folderURL: URL,
        wholeFolder: Bool,
        relocatingSourceID: String?,
        includingScreenshots: Bool,
        container: ModelContainer,
        progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> ImportSummary {
        // Screenshots (known screenshot file names) are left out, never
        // read, only counted, unless the person asked for them
        // (`ScreenshotImportChoice`). Ones imported before stay as they are.
        let screenshotFiles: [URL] = includingScreenshots
            ? []
            : found.filter { (url: URL) -> Bool in ScreenshotFileName.looksLikeScreenshot(url.lastPathComponent) }
        let leftOut: Set<URL> = Set(screenshotFiles)
        let urls = screenshotFiles.isEmpty ? found : found.filter { !leftOut.contains($0) }
        let screenshotCount = screenshotFiles.count
        guard !urls.isEmpty else {
            guard screenshotCount > 0 else { throw FolderImportError.noSupportedMedia }
            // Only screenshots: nothing to bring in, and nothing went wrong.
            return Self.nothingIn(screenshots: screenshotFiles, unreadable: [])
        }
        // Each line of the status bar names the folder: another may wait
        // behind this one. Its files are found: reading them starts.
        let name = folderURL.lastPathComponent
        progress(ImportProgress(phase: .readingMetadata, completed: 0, total: urls.count, message: String(localized: "Reading dates and places in “\(name)”")))

        let folderKey = Self.folderKey(folderURL)
        let (metadata, unreadable) = try await readAll(urls, in: folderURL, wholeFolder: wholeFolder, folderKey: folderKey, name: name, progress: progress)
        guard !metadata.isEmpty else {
            // No file could be read (not photos, or damaged): nothing goes
            // in, and the files are named so the person can look at them.
            await resumeStore.remove(forFolder: folderKey)
            return Self.nothingIn(screenshots: screenshotFiles, unreadable: unreadable)
        }
        let organizer = ImportOrganizer(
            configuration: configuration,
            geocoder: geocoder,
            geocodeCache: geocodeCache,
            geocodeDelay: geocodeDelay,
            timeZoneDelay: timeZoneDelay,
            geocodeProgress: { done, budget in
                progress(ImportProgress(phase: .organizing, completed: done, total: budget, message: String(localized: "Looking up places in “\(name)”")))
            }
        )
        let resolvedMetadata = try await organizer.resolveCaptureDates(metadata)
        let organizedMetadata = coalesceDuplicatesAndLivePairs(resolvedMetadata)
        let sourceFileCount = organizedMetadata.reduce(into: 0) { $0 += $1.sourceReferences.count }

        // What is there already is looked up below: on a new Mac the person's
        // library comes first. Nothing is in the store yet, so a cancel here
        // leaves nothing behind, and Resume goes on from what was read.
        if let owner {
            let sharedRaw: String = SyncModelCoding.sharedSourceRaw
            let fromICloud = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.sourceRaw == sharedRaw })
            while true {
                let count: Int = try ModelContext(container).fetchCount(fromICloud)
                if await owner.mayStart(count) { break }
                progress(ImportProgress(phase: .organizing, completed: 0, total: 0, message: String(localized: "Syncing your library with iCloud again")))
                try await Task.sleep(for: owner.pause)
            }
        }
        let person: String? = await owner?.person()

        let context = ModelContext(container)
        let relocated = relocatingSourceID.flatMap { ImportSources.relocate(sourceID: $0, to: folderURL, context: context) }
        let source = relocated ?? ImportSources.folderSource(for: folderURL, context: context)
        let existing = try context.fetch(FetchDescriptor<MediaItem>())
        // Own photos only participate in local folder deduplication and device-swap
        // re-binding so a partner's shared photo is never hijacked by local import.
        let ownExisting = existing.filter { SyncModelCoding.isOwnPhoto($0) }
        let orderedOwnExisting = ownExisting.sorted { lhs, rhs in
            let lhsDeleted = lhs.deletedAt != nil
            let rhsDeleted = rhs.deletedAt != nil
            if lhsDeleted != rhsDeleted { return !lhsDeleted }
            return lhs.id < rhs.id
        }
        let existingHashes = Set(orderedOwnExisting.compactMap(\.originalContentHash))
        let existingIDs = Set(existing.map(\.id))
        let ownIDs = Set(ownExisting.map(\.id))
        let existingByHash = Dictionary(orderedOwnExisting.compactMap { item in
            item.originalContentHash.map { ($0, item) }
        }, uniquingKeysWith: { first, _ in first })
        // Photos from before `FolderPhotoID` are named by their checksum.
        let existingByID = Dictionary(ownExisting.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let jsonEncoder = JSONEncoder()
        let jsonDecoder = JSONDecoder()
        // The source is new or touched (last import date) on every run.
        var didUpdateSourceMappings = true
        // Importing a folder again brings back its photos that were in
        // Recently Deleted: choosing the folder says "I want these".
        var recovered: [MediaItem] = []
        var recoveredSourceCount = 0
        var matchedIncomingIDs = Set<String>()
        var claimedExistingIDs = Set<String>()

        func attachToExisting(_ existingItem: MediaItem, from item: ImportedMediaMetadata) {
            let oldReferences = sourceReferencesFromJSON(existingItem.sourceReferencesRaw, decoder: jsonDecoder)
            let merged = Array(Set(oldReferences + item.sourceReferences)).sorted { $0.fileName < $1.fileName }
            if merged.count > oldReferences.count {
                existingItem.sourceReferencesRaw = sourceReferencesJSON(merged, encoder: jsonEncoder)
            }
            if Self.isUnlinkedOwnSynced(existingItem) {
                rebindOwnSyncedItem(existingItem, to: item)
            } else if relocated != nil, existingItem.importSourceIDs.contains(source.id), existingItem.source == .file {
                // The moved folder's photo: open it from its new place. Where
                // the file is stays on this Mac, so it is no change of the photo.
                existingItem.originalBookmarkData = item.bookmarkData
                if item.pairedVideoBookmarkData != nil {
                    existingItem.pairedVideoBookmarkData = item.pairedVideoBookmarkData
                }
            }
            existingItem.addImportSource(source.id)
            if existingItem.deletedAt != nil, RecentlyDeleted.canDelete(existingItem), !recovered.contains(where: { $0 === existingItem }) {
                recovered.append(existingItem)
                // This run's files for it, not ones found in other folders.
                recoveredSourceCount += item.sourceReferences.count
            }
        }

        for item in organizedMetadata where existingHashes.contains(item.contentHash) || ownIDs.contains(item.id) {
            guard let existingItem = existingByHash[item.contentHash] ?? existingByID[item.id] else { continue }
            matchedIncomingIDs.insert(item.id)
            claimedExistingIDs.insert(existingItem.id)
            attachToExisting(existingItem, from: item)
        }

        // Own photos synced from another device via `moments-own` arrive with
        // `sourceRaw == "shared"`, `isOwnPhoto == true`, and no local file
        // bookmark or Apple Photos identifier. Re-bind matching incoming files
        // in place (via SamePhotoMatcher when content hash wasn't matched above)
        // so device swaps preserve existing UUIDs, memories, favorites, tags,
        // faces, and chapters without duplicating the library.
        let remainingMetadata = organizedMetadata.filter { !matchedIncomingIDs.contains($0.id) }
        let unlinkedOwnSynced = orderedOwnExisting.filter {
            !claimedExistingIDs.contains($0.id) && Self.isUnlinkedOwnSynced($0)
        }
        let reboundByIncomingID = matchUnlinkedOwnSyncedItems(
            incoming: remainingMetadata,
            unlinkedOwnSynced: unlinkedOwnSynced
        )
        if !reboundByIncomingID.isEmpty {
            for item in remainingMetadata {
                guard let existingItem = reboundByIncomingID[item.id] else { continue }
                matchedIncomingIDs.insert(item.id)
                attachToExisting(existingItem, from: item)
            }
        }

        for item in recovered {
            item.deletedAt = nil
            item.deletedBy = nil
            item.updatedAt = .now
        }
        // Up to here a file goes by its checksum; from here on it is this
        // person's photo. An ID some other photo has is never used again.
        let fresh: [ImportedMediaMetadata] = organizedMetadata
            .filter { !matchedIncomingIDs.contains($0.id) }
            .map { (item: ImportedMediaMetadata) -> ImportedMediaMetadata in
                let id: String = FolderPhotoID.make(checksum: item.contentHash, person: person)
                return item.replacing(id: existingIDs.contains(id) ? FolderPhotoID.make(checksum: item.contentHash, person: nil) : id)
            }
        let freshSourceCount = fresh.reduce(into: 0) { $0 += $1.sourceReferences.count }
        let skippedCount = max(0, sourceFileCount - freshSourceCount - recoveredSourceCount)
        if fresh.isEmpty {
            await geocodeCache.persist()
            if didUpdateSourceMappings { try context.save() }
            await resumeStore.remove(forFolder: folderKey)
            return ImportSummary(
                importedCount: recovered.count, skippedCount: skippedCount, tripCount: 0, placeCount: 0, collectionCount: 0, routeCount: 0, trips: [],
                importedItemIDs: recovered.map(\.id), screenshotCount: screenshotCount, screenshotFiles: screenshotFiles, unreadableFiles: unreadable
            )
        }

        progress(ImportProgress(phase: .organizing, completed: 0, total: fresh.count, message: String(localized: "Sorting “\(name)” into chapters")))
        let plan = try await organizer.organize(
            fresh,
            sourceFolderName: folderURL.lastPathComponent,
            library: ImportOrganizer.libraryStops(existing)
        )
        await geocodeCache.persist()
        try Task.checkCancellation()

        let savingMessage = String(localized: "Adding “\(name)” to Moments")
        progress(ImportProgress(phase: .saving, completed: 0, total: fresh.count, message: savingMessage))
        var tripModels: [String: Trip] = [:]
        for trip in plan.trips {
            let model = Trip(
                id: trip.id,
                name: trip.name,
                startDate: trip.startDate,
                endDate: trip.endDate,
                suggestionStatusRaw: "suggestion"
            )
            context.insert(model)
            tripModels[trip.id] = model
        }
        var placeModels: [String: Place] = [:]
        for place in plan.places {
            let model = Place(
                id: place.id,
                name: place.name,
                kind: place.kind,
                latitude: place.latitude,
                longitude: place.longitude
            )
            context.insert(model)
            placeModels[place.id] = model
        }
        for place in plan.places {
            if let parentID = place.parentID {
                placeModels[place.id]?.parent = placeModels[parentID]
            }
        }
        let importedAt = Date.now
        var saveProgressThrottle = ProgressThrottler(interval: Self.progressReportInterval)
        for (index, organized) in plan.media.enumerated() {
            try Task.checkCancellation()
            let metadata = organized.metadata
            let model = MediaItem(
                id: metadata.id,
                captureDate: metadata.exactCaptureDate,
                latitude: metadata.latitude,
                longitude: metadata.longitude,
                kind: metadata.kind,
                width: metadata.width,
                height: metadata.height,
                source: .file,
                title: metadata.fileName,
                tripID: organized.tripID,
                trip: organized.tripID.flatMap { tripModels[$0] },
                originalBookmarkData: metadata.bookmarkData,
                originalFileName: metadata.fileName,
                originalContentHash: metadata.contentHash,
                captureDateSourceRaw: metadata.captureDateSource.rawValue,
                localTimeZoneOffsetMinutes: metadata.timeZoneOffsetMinutes,
                localDayKey: organized.localDayKey,
                duration: metadata.duration,
                importedAt: importedAt,
                originalCaptureDateUTC: metadata.exactCaptureDate,
                captureDateHintUTC: metadata.dateHintUTC,
                timeZoneIdentifier: organized.timeZoneIdentifier,
                timeConfidenceRaw: organized.timeConfidence.rawValue,
                sourceReferencesRaw: sourceReferencesJSON(metadata.sourceReferences, encoder: jsonEncoder),
                pairedVideoContentHash: metadata.pairedVideoContentHash,
                pairedVideoBookmarkData: metadata.pairedVideoBookmarkData,
                perceptualHash: metadata.perceptualHash
            )
            model.place = organized.placeID.flatMap { placeModels[$0] }
            model.importSourceIDsRaw = source.id
            context.insert(model)
            let completed = index + 1
            if saveProgressThrottle.shouldEmit(completed: completed, total: fresh.count) {
                progress(ImportProgress(phase: .saving, completed: completed, total: fresh.count, message: savingMessage))
            }
        }
        try context.save()
        if includingScreenshots {
            // Brought in on purpose: the screen-image sweep never hides them.
            let screenshots: [String] = plan.media
                .filter { (organized: OrganizedMedia) -> Bool in ScreenshotFileName.looksLikeScreenshot(organized.metadata.fileName) }
                .map(\.metadata.id)
            ScreenshotImportChoice.keep(screenshots)
        }
        // Saved: the next import of this folder starts afresh.
        await resumeStore.remove(forFolder: folderKey)
        // Review item 16: now that the photos are saved in chapters of their
        // own, the chapters of the same trip already in Moments take them,
        // judged as the chapters are now (`SameTripImport`).
        var joined: [SameTripJoin.Joined] = []
        if let sameTrip {
            let made: [SameTripJoin.NewChapter] = SameTripImport.newChapters(plan, made: { (_: String) -> Bool in true })
            joined = await SameTripImport.joinNewChapters(made, container: container, setting: sameTrip, configuration: configuration)
        }
        progress(ImportProgress(phase: .finished, completed: fresh.count, total: fresh.count, message: String(localized: "Import complete")))

        let summaries: [ImportTripSummary] = SameTripImport.summaries(of: plan.trips, plan: plan, joined: joined)
        return ImportSummary(
            importedCount: fresh.count + recovered.count,
            skippedCount: skippedCount,
            tripCount: summaries.count,
            placeCount: plan.places.count,
            collectionCount: plan.collectionCount,
            routeCount: plan.routeCount,
            trips: summaries,
            importedItemIDs: plan.media.map(\.metadata.id) + recovered.map(\.id),
            screenshotCount: screenshotCount,
            screenshotFiles: screenshotFiles,
            unreadableFiles: unreadable,
            joined: joined
        )
    }

    private static func isUnlinkedOwnSynced(_ item: MediaItem) -> Bool {
        item.photosLocalIdentifier == nil
            && item.originalBookmarkData == nil
            && SyncModelCoding.isFromZone(item)
            && SyncModelCoding.isOwnPhoto(item)
    }

    private func matchUnlinkedOwnSyncedItems(
        incoming: [ImportedMediaMetadata],
        unlinkedOwnSynced: [MediaItem]
    ) -> [String: MediaItem] {
        guard !incoming.isEmpty, !unlinkedOwnSynced.isEmpty else { return [:] }
        var matched: [String: MediaItem] = [:]
        var claimedExistingIDs = Set<String>()

        let matcher = SamePhotoMatcher()
        let incomingByJoinID = Dictionary(incoming.compactMap { item -> (String, (ImportedMediaMetadata, JoinPhoto))? in
            guard let date = item.exactCaptureDate else { return nil }
            let location: GeoPoint? = {
                guard let lat = item.latitude, let lon = item.longitude else { return nil }
                return GeoPoint(latitude: lat, longitude: lon)
            }()
            let joinID = "incoming:\(item.id)"
            let photo = JoinPhoto(
                id: joinID,
                captureDate: date,
                location: location,
                pixelWidth: item.width,
                pixelHeight: item.height,
                isVideo: item.kind == .video,
                duration: item.duration,
                perceptualHash: item.perceptualHash,
                fileChecksum: item.contentHash
            )
            return (joinID, (item, photo))
        }, uniquingKeysWith: { first, _ in first })
        guard !incomingByJoinID.isEmpty else { return [:] }

        func matchPass(against pool: [MediaItem]) {
            let unclaimedIncoming = incomingByJoinID.values
                .filter { matched[$0.0.id] == nil }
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
                guard let incomingItem = incomingByJoinID[incomingJoinID]?.0,
                      let existingItem = existingByJoinID[existingJoinID],
                      !claimedExistingIDs.contains(existingItem.id) else { continue }
                matched[incomingItem.id] = existingItem
                claimedExistingIDs.insert(existingItem.id)
            }
        }

        matchPass(against: unlinkedOwnSynced.filter { $0.deletedAt == nil })
        matchPass(against: unlinkedOwnSynced.filter { $0.deletedAt != nil })
        return matched
    }

    private func rebindOwnSyncedItem(_ existing: MediaItem, to item: ImportedMediaMetadata) {
        // As in `PhotosImporter.rebindOwnSyncedItem`: only what other devices
        // get counts as a change of the photo.
        var syncedChange = false
        existing.source = .file
        existing.originalBookmarkData = item.bookmarkData
        if item.pairedVideoBookmarkData != nil {
            existing.pairedVideoBookmarkData = item.pairedVideoBookmarkData
        }
        if existing.pairedVideoContentHash == nil, let pairedHash = item.pairedVideoContentHash {
            existing.pairedVideoContentHash = pairedHash
        }
        if existing.originalFileName == nil || existing.originalFileName?.isEmpty == true {
            existing.originalFileName = item.fileName
        }
        if existing.title.isEmpty {
            existing.title = item.fileName
        }
        if existing.originalContentHash == nil {
            existing.originalContentHash = item.contentHash
            syncedChange = true
        }
        if existing.perceptualHash == nil, let perceptualHash = item.perceptualHash {
            existing.perceptualHash = perceptualHash
            syncedChange = true
        }
        if existing.captureDateSourceRaw == nil {
            existing.captureDateSourceRaw = item.captureDateSource.rawValue
        }
        if existing.originalCaptureDateUTC == nil {
            existing.originalCaptureDateUTC = item.exactCaptureDate
        }
        if existing.importedAt == nil {
            existing.importedAt = .now
        }
        if syncedChange { existing.updatedAt = .now }
    }

    /// An import that found nothing to bring in.
    private static func nothingIn(screenshots: [URL], unreadable: [URL]) -> ImportSummary {
        ImportSummary(
            importedCount: 0, skippedCount: 0, tripCount: 0, placeCount: 0, collectionCount: 0, routeCount: 0, trips: [],
            screenshotCount: screenshots.count, screenshotFiles: screenshots, unreadableFiles: unreadable
        )
    }

    private enum FileReadOutcome: Sendable {
        case read(index: Int, key: String, fingerprint: ImportFileFingerprint?, metadata: ImportedMediaMetadata)
        case unreadable(index: Int, url: URL)
        case missing(index: Int)
    }

    private struct ProgressThrottler {
        let interval: CFAbsoluteTime
        private var lastEmit: CFAbsoluteTime = 0

        init(interval: CFAbsoluteTime) {
            self.interval = interval
        }

        mutating func shouldEmit(completed: Int, total: Int) -> Bool {
            if completed <= 1 || completed >= total {
                lastEmit = CFAbsoluteTimeGetCurrent()
                return true
            }
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastEmit >= interval {
                lastEmit = now
                return true
            }
            return false
        }
    }

    /// Reads every file, reusing what an earlier unfinished import of this
    /// folder already read for files whose size and modification time have
    /// not changed, so those are not hashed again. New reads are checkpointed
    /// every `resumeBatchSize` files, on cancellation, and once all files are
    /// read, so cancelling later (while organizing or saving) keeps them too.
    /// Files that can't be read are returned apart, in folder order.
    private func readAll(
        _ urls: [URL],
        in folderURL: URL,
        wholeFolder: Bool,
        folderKey: String,
        name: String,
        progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> (metadata: [ImportedMediaMetadata], unreadable: [URL]) {
        let saved = await resumeStore.entries(forFolder: folderKey)
        let readingMessage = String(localized: "Reading dates and places in “\(name)”")
        if urls.count <= Self.parallelReadThreshold || maxConcurrentReads <= 1 {
            return try await readAllSerially(
                urls,
                in: folderURL,
                wholeFolder: wholeFolder,
                folderKey: folderKey,
                saved: saved,
                readingMessage: readingMessage,
                progress: progress
            )
        }
        return try await readAllConcurrently(
            urls,
            in: folderURL,
            wholeFolder: wholeFolder,
            folderKey: folderKey,
            saved: saved,
            readingMessage: readingMessage,
            progress: progress
        )
    }

    private func readAllSerially(
        _ urls: [URL],
        in folderURL: URL,
        wholeFolder: Bool,
        folderKey: String,
        saved: [String: ImportResumeEntry],
        readingMessage: String,
        progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> (metadata: [ImportedMediaMetadata], unreadable: [URL]) {
        // Reads since the last checkpoint write.
        var pending: [String: ImportResumeEntry] = [:]
        var metadata: [ImportedMediaMetadata] = []
        var unreadable: [URL] = []
        metadata.reserveCapacity(urls.count)
        var progressThrottle = ProgressThrottler(interval: Self.progressReportInterval)
        do {
            for (index, url) in urls.enumerated() {
                try Task.checkCancellation()
                let fingerprint = ImportFileFingerprint(url: url)
                let key = url.standardizedFileURL.path
                if let fingerprint, let entry = saved[key], entry.fingerprint == fingerprint {
                    metadata.append(entry.metadata)
                } else {
                    do {
                        let read = try await readMetadata(url)
                        metadata.append(read)
                        // A changed file's new entry replaces its old one.
                        if let fingerprint {
                            pending[key] = ImportResumeEntry(fingerprint: fingerprint, metadata: read)
                        }
                    } catch {
                        // Stopped while reading it: not a file that can't be read.
                        if Task.isCancelled { throw CancellationError() }
                        // The folder went away (its disk ejected, or it was
                        // moved): not a folder of damaged files. The import
                        // stops here, keeping what it read, so Try Again goes
                        // on from there once it is back. The disk first, from
                        // the list of mounted disks: a disk just pulled out
                        // can still seem to hold its files for a moment.
                        if let out = Self.folderGone(folderURL, lookingAtTheFolder: false) { throw out }
                        if FileManager.default.fileExists(atPath: url.path) {
                            // One file that can't be read is left out and
                            // named; the rest of the folder goes on.
                            unreadable.append(url)
                        } else if wholeFolder, let gone = Self.folderGone(folderURL) {
                            throw gone
                        }
                        // Otherwise the file alone was taken away meanwhile:
                        // left out, as before.
                    }
                }
                if pending.count >= resumeBatchSize {
                    await resumeStore.append(pending, forFolder: folderKey)
                    pending.removeAll(keepingCapacity: true)
                }
                let completed = index + 1
                if progressThrottle.shouldEmit(completed: completed, total: urls.count) {
                    progress(ImportProgress(phase: .readingMetadata, completed: completed, total: urls.count, message: readingMessage))
                }
            }
        } catch {
            // Cancelled, or the folder went away: keep this run's reads, so
            // Resume or Try Again skips them too.
            await resumeStore.append(pending, forFolder: folderKey)
            throw error
        }
        await resumeStore.append(pending, forFolder: folderKey)
        return (metadata, unreadable)
    }

    private func readAllConcurrently(
        _ urls: [URL],
        in folderURL: URL,
        wholeFolder: Bool,
        folderKey: String,
        saved: [String: ImportResumeEntry],
        readingMessage: String,
        progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> (metadata: [ImportedMediaMetadata], unreadable: [URL]) {
        var orderedMetadata = [ImportedMediaMetadata?](repeating: nil, count: urls.count)
        var orderedUnreadable = [URL?](repeating: nil, count: urls.count)
        var toRead: [(index: Int, url: URL, key: String, fingerprint: ImportFileFingerprint?)] = []
        toRead.reserveCapacity(urls.count)

        var completedCount = 0
        var progressThrottle = ProgressThrottler(interval: Self.progressReportInterval)

        if saved.isEmpty {
            for (index, url) in urls.enumerated() {
                toRead.append((index: index, url: url, key: url.standardizedFileURL.path, fingerprint: nil))
            }
        } else {
            for (index, url) in urls.enumerated() {
                try Task.checkCancellation()
                let fingerprint = ImportFileFingerprint(url: url)
                let key = url.standardizedFileURL.path
                if let fingerprint, let entry = saved[key], entry.fingerprint == fingerprint {
                    orderedMetadata[index] = entry.metadata
                    completedCount += 1
                } else {
                    toRead.append((index: index, url: url, key: key, fingerprint: fingerprint))
                }
            }
            if completedCount > 0 {
                progress(ImportProgress(phase: .readingMetadata, completed: completedCount, total: urls.count, message: readingMessage))
            }
        }

        var pending: [String: ImportResumeEntry] = [:]
        let reader = self.readMetadata
        let concurrency = min(maxConcurrentReads, max(1, toRead.count))

        do {
            try await withThrowingTaskGroup(of: FileReadOutcome.self) { group in
                var nextToSchedule = 0

                func scheduleNext() {
                    guard nextToSchedule < toRead.count else { return }
                    let work = toRead[nextToSchedule]
                    nextToSchedule += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let fingerprint = work.fingerprint ?? ImportFileFingerprint(url: work.url)
                        do {
                            let read = try await reader(work.url)
                            return .read(index: work.index, key: work.key, fingerprint: fingerprint, metadata: read)
                        } catch {
                            if Task.isCancelled { throw CancellationError() }
                            if let out = Self.folderGone(folderURL, lookingAtTheFolder: false) { throw out }
                            if FileManager.default.fileExists(atPath: work.url.path) {
                                return .unreadable(index: work.index, url: work.url)
                            } else if wholeFolder, let gone = Self.folderGone(folderURL) {
                                throw gone
                            }
                            return .missing(index: work.index)
                        }
                    }
                }

                for _ in 0..<concurrency {
                    scheduleNext()
                }

                while let outcome = try await group.next() {
                    try Task.checkCancellation()
                    switch outcome {
                    case .read(let index, let key, let fingerprint, let read):
                        orderedMetadata[index] = read
                        if let fingerprint {
                            pending[key] = ImportResumeEntry(fingerprint: fingerprint, metadata: read)
                        }
                    case .unreadable(let index, let url):
                        orderedUnreadable[index] = url
                    case .missing:
                        break
                    }
                    completedCount += 1
                    if pending.count >= resumeBatchSize {
                        await resumeStore.append(pending, forFolder: folderKey)
                        pending.removeAll(keepingCapacity: true)
                    }
                    if progressThrottle.shouldEmit(completed: completedCount, total: urls.count) {
                        progress(ImportProgress(phase: .readingMetadata, completed: completedCount, total: urls.count, message: readingMessage))
                    }
                    scheduleNext()
                }
            }
        } catch {
            // Cancelled, or the folder went away: keep this run's reads, so
            // Resume or Try Again skips them too.
            await resumeStore.append(pending, forFolder: folderKey)
            throw error
        }
        await resumeStore.append(pending, forFolder: folderKey)
        return (orderedMetadata.compactMap { $0 }, orderedUnreadable.compactMap { $0 })
    }

    static func folderKey(_ folderURL: URL) -> String {
        folderURL.standardizedFileURL.path
    }

    /// Why the folder can't be read any more (its disk isn't connected, or
    /// it isn't where it was), or nil while it is there. The disk is asked
    /// of the list of mounted disks, which never waits on the disk itself;
    /// `lookingAtTheFolder: false` asks only that.
    static func folderGone(_ folderURL: URL, lookingAtTheFolder: Bool = true) -> FolderImportError? {
        let path: String = folderURL.standardizedFileURL.path
        let name: String = folderURL.lastPathComponent
        if DiskVolumes.isDisconnected(path: path, mountedVolumes: OriginalMediaBookmark.mountedVolumes()) {
            return .folderGone(name: name, diskNotConnected: true)
        }
        if lookingAtTheFolder, !FileManager.default.fileExists(atPath: path) {
            return .folderGone(name: name, diskNotConnected: false)
        }
        return nil
    }

    private func scan(_ folderURL: URL) -> [URL] {
        // Extension filtering avoids a LaunchServices content-type lookup,
        // which is unavailable for synthetic files in a test host.
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let enumerator = FileManager.default.enumerator(at: folderURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        var urls: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            if SupportedMediaFile.isSupported(pathExtension: url.pathExtension) { urls.append(url) }
        }
        return SupportedMediaFile.droppingRawCompanions(urls)
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private struct LivePairKey: Hashable {
        let parentDirectoryKey: String?
        let lowercasedBaseName: String
    }

    private func coalesceDuplicatesAndLivePairs(_ metadata: [ImportedMediaMetadata]) -> [ImportedMediaMetadata] {
        var byHash: [String: ImportedMediaMetadata] = [:]
        var order: [String] = []
        byHash.reserveCapacity(metadata.count)
        order.reserveCapacity(metadata.count)
        var hasVideo = false
        for item in metadata {
            if let existing = byHash[item.contentHash] {
                let references = existing.sourceReferences + item.sourceReferences
                byHash[item.contentHash] = existing.replacing(sourceReferences: references)
            } else {
                byHash[item.contentHash] = item
                order.append(item.contentHash)
                if item.kind == .video { hasVideo = true }
            }
        }
        let unique = order.compactMap { byHash[$0] }
        guard hasVideo else { return unique }

        var photosByKey: [LivePairKey: [ImportedMediaMetadata]] = [:]
        for photo in unique where photo.kind == .photo || photo.kind == .live {
            let key = LivePairKey(
                parentDirectoryKey: photo.parentDirectoryKey,
                lowercasedBaseName: photo.baseName.lowercased()
            )
            photosByKey[key, default: []].append(photo)
        }
        var liveByPhotoID: [String: ImportedMediaMetadata] = [:]
        var consumedVideoIDs = Set<String>()
        var consumedPhotoIDs = Set<String>()
        for video in unique where video.kind == .video {
            let key = LivePairKey(
                parentDirectoryKey: video.parentDirectoryKey,
                lowercasedBaseName: video.baseName.lowercased()
            )
            guard let bucket = photosByKey[key] else { continue }
            let candidates = bucket.filter { photo in
                guard !consumedPhotoIDs.contains(photo.id),
                      photo.baseName.caseInsensitiveCompare(video.baseName) == .orderedSame else { return false }
                guard abs(photo.captureDate.timeIntervalSince(video.captureDate)) <= 3 else { return false }
                if let photoIdentifier = photo.appleContentIdentifier,
                   let videoIdentifier = video.appleContentIdentifier {
                    return photoIdentifier == videoIdentifier
                }
                return true
            }
            guard let photo = candidates.min(by: { lhs, rhs in
                let leftGap = abs(lhs.captureDate.timeIntervalSince(video.captureDate))
                let rightGap = abs(rhs.captureDate.timeIntervalSince(video.captureDate))
                return leftGap == rightGap ? lhs.id < rhs.id : leftGap < rightGap
            }) else { continue }
            consumedVideoIDs.insert(video.id)
            consumedPhotoIDs.insert(photo.id)
            liveByPhotoID[photo.id] = photo.replacing(
                kind: .live,
                duration: video.duration,
                sourceReferences: photo.sourceReferences + video.sourceReferences,
                pairedVideoContentHash: video.contentHash,
                pairedVideoBookmarkData: video.bookmarkData
            )
        }
        return unique.compactMap { item in
            if consumedVideoIDs.contains(item.id) { return nil }
            return liveByPhotoID[item.id] ?? item
        }
    }

    private func sourceReferencesJSON(_ references: [ImportedSourceReference], encoder: JSONEncoder = JSONEncoder()) -> String? {
        guard let data = try? encoder.encode(references) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func sourceReferencesFromJSON(_ value: String?, decoder: JSONDecoder = JSONDecoder()) -> [ImportedSourceReference] {
        guard let value, let data = value.data(using: .utf8),
              let references = try? decoder.decode([ImportedSourceReference].self, from: data) else { return [] }
        return references
    }
}
