// high-risk: the screen-image checks file, which also lists the photos the sweep hid (an older library's only record of them)
import CoreGraphics
import Foundation
import MomentsCore
import Photos
import SwiftData
import Vision

/// Hides "screen images" that Apple Photos did not mark as screenshots: an
/// order page saved from a shopping app, a screenshot forwarded through a chat
/// app, a stitched long screenshot, a saved receipt. `ScreenImageJudge` (in
/// MomentsCore) decides which photos are looked at and what counts.
///
/// A hidden photo is marked `isScreenshot`, so every page that leaves
/// screenshots out leaves it out too, and noted in `ScreenImageRecordStore`,
/// so Recently Deleted can list it with "Not a Screenshot". A photo brought
/// back that way is never hidden again. Nothing is deleted, and nothing leaves
/// the Mac: the classifier runs on a thumbnail already on disk, never one
/// downloaded from iCloud.
enum ScreenImageSweep {
    typealias Observations = [(identifier: String, confidence: Float)]

    /// A photo to look at, with what is needed to load and judge it.
    struct PendingPhoto: Sendable {
        let id: String
        let photosLocalIdentifier: String?
        let bookmark: Data?
        let pixelWidth: Int
        let pixelHeight: Int
        let updatedAt: Date

        init(
            id: String,
            photosLocalIdentifier: String?,
            bookmark: Data?,
            pixelWidth: Int,
            pixelHeight: Int,
            updatedAt: Date = .distantPast
        ) {
            self.id = id
            self.photosLocalIdentifier = photosLocalIdentifier
            self.bookmark = bookmark
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.updatedAt = updatedAt
        }

        var stackPhoto: PhotoStackAnalyzer.PendingPhoto {
            PhotoStackAnalyzer.PendingPhoto(id: id, photosLocalIdentifier: photosLocalIdentifier, bookmark: bookmark)
        }
    }

    /// Lightweight pixel/edit fingerprint so `VisionClassificationCache` never
    /// serves pre-edit labels after an Apple Photos edit or an in-place folder
    /// file change.
    nonisolated static func contentVersion(
        photosLocalIdentifier: String?,
        bookmark: Data?,
        pixelWidth: Int,
        pixelHeight: Int,
        updatedAt: Date
    ) -> String {
        if let localID = photosLocalIdentifier {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .authorized || status == .limited,
               let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject {
                let modifiedMs = Int64((asset.modificationDate?.timeIntervalSinceReferenceDate ?? 0) * 1_000)
                return "pk:\(modifiedMs):\(asset.pixelWidth)x\(asset.pixelHeight)"
            }
        }
        if let bookmark, let resolved = try? OriginalMediaBookmark.resolve(bookmark) {
            let scoped = resolved.url.startAccessingSecurityScopedResource()
            defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
            if let values = try? resolved.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) {
                let modifiedMs = Int64((values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0) * 1_000)
                let size = values.fileSize ?? 0
                return "file:\(modifiedMs):\(size):\(pixelWidth)x\(pixelHeight)"
            }
        }
        let updatedMs = Int64(updatedAt.timeIntervalSinceReferenceDate * 1_000)
        return "m:\(pixelWidth)x\(pixelHeight):\(updatedMs)"
    }

    /// What one pass did.
    struct Outcome: Equatable, Sendable {
        var checked = 0
        var hidden: [String] = []
    }

    /// What the rules and the classifier were when a photo was checked. A
    /// newer macOS may ship a different classifier; then photos are checked
    /// again.
    nonisolated static var rulesKey: String {
        "\(ScreenImageJudge.rulesVersion)-\(VNClassifyImageRequest.currentRevision)"
    }

    /// Photos to look at, by id, with what is needed to load them.
    nonisolated static func pending(container: ModelContainer, checks: ScreenImageChecks, decisions: any DecisionStore = TripAssignmentLocks.store) -> [PendingPhoto] {
        let context = ModelContext(container)
        let videoKind = MediaKind.video.rawValue
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { $0.isScreenshot == false && $0.deletedAt == nil && $0.kindRaw != videoKind },
            sortBy: [SortDescriptor(\.id)]
        )
        guard let items = try? context.fetch(descriptor) else { return [] }
        // The cheap checks first, so the relationships of the many photos
        // with a location are never read.
        let candidates = items.filter { (item: MediaItem) -> Bool in
            !checks.hasChecked(item.id) && ScreenImageJudge.shouldCheck(facts(of: item, handPlaced: false, readingRelationships: false))
        }
        guard !candidates.isEmpty else { return [] }
        let handPlaced = handPlacedIDs(context: context, decisions: decisions, among: nil)
        return candidates.compactMap { (item: MediaItem) -> PendingPhoto? in
            guard ScreenImageJudge.shouldCheck(facts(of: item, handPlaced: handPlaced.contains(item.id), readingRelationships: true)) else { return nil }
            return PendingPhoto(id: item.id, photosLocalIdentifier: item.photosLocalIdentifier, bookmark: item.originalBookmarkData, pixelWidth: item.width, pixelHeight: item.height, updatedAt: item.updatedAt)
        }
    }

    /// Photos the person placed or named by hand outside the photo's own
    /// record: put in or taken out of a trip, chosen as a trip cover, added
    /// to or taken out of a chapter or group, a face named, or brought back
    /// with "Not a Screenshot". `among` limits the group and face reads to
    /// those photos.
    nonisolated static func handPlacedIDs(context: ModelContext, decisions: any DecisionStore, among ids: [String]?) -> Set<String> {
        var result = TripAssignmentLocks.lockedIDs(defaults: decisions)
        result.formUnion(TripCoverChoice.decode(decisions.string(forKey: TripCoverChoice.defaultsKey) ?? "").values)
        result.formUnion(ScreenImageRecordStore.record(defaults: decisions).kept)
        let members: [UserGroupItem]
        let faces: [FaceObservation]
        if let ids {
            members = (try? context.fetch(FetchDescriptor<UserGroupItem>(predicate: #Predicate<UserGroupItem> { ids.contains($0.mediaID) }))) ?? []
            faces = (try? context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate<FaceObservation> { ids.contains($0.mediaID) && $0.personID != nil }))) ?? []
        } else {
            members = (try? context.fetch(FetchDescriptor<UserGroupItem>())) ?? []
            var named = FetchDescriptor<FaceObservation>(predicate: #Predicate<FaceObservation> { $0.personID != nil })
            named.propertiesToFetch = [\.mediaID]
            faces = (try? context.fetch(named)) ?? []
        }
        result.formUnion(members.map(\.mediaID))
        result.formUnion(faces.map(\.mediaID))
        return result
    }

    nonisolated static func facts(of item: MediaItem, handPlaced: Bool, readingRelationships: Bool) -> ScreenImageJudge.Facts {
        let touched: Bool = handPlaced
            || item.userCorrectedCaptureDateUTC != nil
            || (readingRelationships && (!item.memories.isEmpty || !item.favorites.isEmpty || !item.mediaTags.isEmpty))
        return ScreenImageJudge.Facts(
            isVideo: item.kind == .video,
            isScreenshot: item.isScreenshot,
            isDeleted: item.deletedAt != nil,
            latitude: item.latitude,
            longitude: item.longitude,
            hasPlace: readingRelationships && (item.place != nil || !item.placeOverrides.isEmpty),
            hasPersonalTouch: touched,
            isOwnedHere: RecentlyDeleted.canDelete(item),
            hasLocalImage: item.photosLocalIdentifier != nil || item.originalBookmarkData != nil
        )
    }

    /// Looks at every photo not checked yet and hides the screen images.
    /// Marks are saved every `batchSize` photos; the checks file at most once
    /// every `checksSaveInterval` seconds and at the end, so a quit loses at
    /// most that much checking (the photos are simply looked at again).
    /// `load` and `classify` are swapped out by tests.
    nonisolated static func run(
        container: ModelContainer,
        checks: ScreenImageChecks,
        decisions: any DecisionStore = TripAssignmentLocks.store,
        batchSize: Int = 25,
        checksSaveInterval: TimeInterval = 60,
        gate: BackgroundWorkGate = .alwaysOpen,
        classificationCache: VisionClassificationCache? = nil,
        load: @escaping @Sendable (PhotoStackAnalyzer.PendingPhoto) async -> CGImage? = { await PhotoStackAnalyzer.loadImage($0) },
        classify: @escaping @Sendable (CGImage) -> Observations? = { observations(for: $0) }
    ) async -> Outcome {
        // Photos hidden before the record existed are listed only in the
        // checks file; noting them again is harmless.
        let hiddenEarlier = checks.hiddenIDs
        if !hiddenEarlier.isEmpty {
            ScreenImageRecordStore.change(defaults: decisions) { $0.noteHidden(hiddenEarlier) }
        }
        let pending = pending(container: container, checks: checks, decisions: decisions)
        var outcome = Outcome()
        var batch: [String: Bool] = [:]
        var lastChecksSave = Date()
        func flush() {
            let hidden = apply(batch, container: container, checks: checks, decisions: decisions)
            if let hidden {
                outcome.hidden += hidden
                outcome.checked += batch.count
            }
            batch = [:]
            // The hidden list is the only record of what was hidden, so it
            // is written as soon as a batch hid something.
            if hidden?.isEmpty == false || Date().timeIntervalSince(lastChecksSave) >= checksSaveInterval {
                try? checks.save()
                lastChecksSave = Date()
            }
        }
        var failuresNoted = false
        for photo in pending {
            if Task.isCancelled { break }
            if gate.isPaused {
                if !batch.isEmpty { flush() }
                guard await gate.waitIfPaused() else { break }
            }
            let outcome: VisionClassificationOutcome
            if let classificationCache {
                let stackPhoto = photo.stackPhoto
                let version = contentVersion(
                    photosLocalIdentifier: photo.photosLocalIdentifier,
                    bookmark: photo.bookmark,
                    pixelWidth: photo.pixelWidth,
                    pixelHeight: photo.pixelHeight,
                    updatedAt: photo.updatedAt
                )
                outcome = await classificationCache.classifyImage(
                    mediaID: photo.id,
                    revision: VNClassifyImageRequest.currentRevision,
                    contentVersion: version,
                    load: { await load(stackPhoto) },
                    classify: classify
                )
            } else if let image = await load(photo.stackPhoto) {
                outcome = (await VisionLane.run { classify(image) }).map {
                    .classified($0.map { VisionClassificationObservation(identifier: $0.identifier, confidence: $0.confidence) })
                } ?? .failed
            } else {
                outcome = .imageUnavailable
            }
            switch outcome {
            case .imageUnavailable:
                continue
            case .classified(let cached):
                let observations = cached.map { (identifier: $0.identifier, confidence: $0.confidence) }
                batch[photo.id] = ScreenImageJudge.isScreenImage(observations, pixelWidth: photo.pixelWidth, pixelHeight: photo.pixelHeight)
            case .failed:
                // Vision returned an error: looked at again next time. Its
                // last try (`ScanRetry`) records it as checked, and it stays.
                failuresNoted = true
                if checks.noteFailure(photo.id) { batch[photo.id] = false }
            }
            if batch.count >= batchSize { flush() }
        }
        if !batch.isEmpty { flush() }
        if outcome.checked > 0 || failuresNoted { try? checks.save() }
        return outcome
    }

    /// Marks the screen images of one batch and records the whole batch as
    /// checked. Returns the ids hidden, or nil when the save failed (then
    /// nothing is recorded and the batch is looked at again next time).
    nonisolated static func apply(_ batch: [String: Bool], container: ModelContainer, checks: ScreenImageChecks, decisions: any DecisionStore) -> [String]? {
        let screenIDs = batch.filter(\.value).map(\.key).sorted()
        var hidden: [String] = []
        if !screenIDs.isEmpty {
            let context = ModelContext(container)
            let ids = screenIDs
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { ids.contains($0.id) })
            let items = (try? context.fetch(descriptor)) ?? []
            // Looked at again: the person may have written on a photo,
            // starred it or placed it while it was being classified.
            let handPlaced = handPlacedIDs(context: context, decisions: decisions, among: ids)
            let now = Date.now
            for item in items {
                guard ScreenImageJudge.shouldCheck(facts(of: item, handPlaced: handPlaced.contains(item.id), readingRelationships: true)) else { continue }
                item.isScreenshot = true
                item.updatedAt = now
                item.updatedBy = MomentsAccount.localID
                hidden.append(item.id)
            }
            if context.hasChanges {
                guard context.saveOrReport() else { return nil }
            }
            if !hidden.isEmpty {
                ScreenImageRecordStore.change(defaults: decisions) { $0.noteHidden(hidden) }
            }
        }
        checks.record(checked: Array(batch.keys), hidden: hidden)
        return hidden
    }

    /// Runs Vision's on-device classifier and returns its labels, or nil
    /// when Vision returned an error (which is not "no labels").
    nonisolated static func observations(for image: CGImage) -> Observations? {
        let request = VNClassifyImageRequest()
        // The revision the checks are keyed by (`rulesKey`).
        request.revision = VNClassifyImageRequest.currentRevision
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        return (request.results ?? []).map { (observation: VNClassificationObservation) -> (identifier: String, confidence: Float) in
            (identifier: observation.identifier, confidence: observation.confidence)
        }
    }
}

/// Which photos have been looked at, which of them were hidden, and how
/// many times Vision failed on a photo not checked yet (`ScanRetry`), in a
/// small file next to the other caches. Recently Deleted reads the hidden
/// photos from `ScreenImageRecordStore`, which takes this file's list over on
/// the next pass. Checks made under older rules are dropped, so those photos
/// are looked at again.
final class ScreenImageChecks: @unchecked Sendable {
    private struct Stored: Codable {
        var rules: String
        var checked: [String]
        var hidden: [String]
        /// Photos Vision failed on, with the failed tries so far.
        var failed: [String: Int]?
    }

    private let lock = NSLock()
    private var checked: Set<String>
    private var hidden: Set<String>
    private var failed: [String: Int]
    let fileURL: URL

    let rules: String

    /// Reads the file; call it off the main thread.
    init(fileURL: URL, rules: String = ScreenImageSweep.rulesKey) {
        self.fileURL = fileURL
        self.rules = rules
        let stored = Self.read(from: fileURL)
        if let stored, stored.rules == rules {
            checked = Set(stored.checked)
            failed = stored.failed ?? [:]
        } else {
            checked = []
            failed = [:]
        }
        // Hidden photos stay listed whatever the rules version.
        hidden = Set(stored?.hidden ?? [])
    }

    func hasChecked(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return checked.contains(id)
    }

    var hiddenIDs: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return hidden
    }

    func record(checked ids: [String], hidden newlyHidden: [String]) {
        lock.lock()
        checked.formUnion(ids)
        hidden.formUnion(newlyHidden)
        for id in ids { failed[id] = nil }
        lock.unlock()
    }

    /// Notes that Vision failed on a photo. True when that was its last try
    /// (`ScanRetry`): then it is to be recorded as checked like any other.
    func noteFailure(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let failures = ScanRetry.failuresToKeep(after: failed[id] ?? 0) else { return true }
        failed[id] = failures
        return false
    }

    /// The failed tries noted for a photo not checked yet.
    func failedTries(of id: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return failed[id] ?? 0
    }

    func save() throws {
        lock.lock()
        let stored = Stored(rules: rules, checked: checked.sorted(), hidden: hidden.sorted(), failed: failed.isEmpty ? nil : failed)
        lock.unlock()
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(stored).write(to: fileURL, options: .atomic)
    }

    private static func read(from url: URL) -> Stored? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Stored.self, from: data)
    }

    nonisolated static var defaultFileURL: URL {
        MomentsPersistence.appDataFolder
            .appending(path: "Analysis", directoryHint: .isDirectory)
            .appending(path: "screen-images-v1.json")
    }
}

/// Starts the sweep at launch and after each import, one pass at a time, in
/// the background at utility priority; never while "Also import
/// screenshots" is ticked (`ScreenshotImportChoice`).
@MainActor
final class ScreenImageSweeper {
    static let shared = ScreenImageSweeper()

    private var task: Task<Void, Never>?
    private var runAgain = false
    /// Read from disk by the first pass, off the main thread.
    private var checks: ScreenImageChecks?

    func start(container: ModelContainer) {
        #if DEBUG
        // Tests never classify the library or write into Application Support.
        let arguments = ProcessInfo.processInfo.arguments
        if UnitTestHostDelegate.isUnitTestHost
            || arguments.contains("-MomentsUITesting")
            || arguments.contains("-MomentsUITestStoreDirectory") {
            return
        }
        #endif
        // While "Also import screenshots" is ticked the person wants screen
        // images: none is hidden.
        guard !ScreenshotImportChoice.includesScreenshots() else { return }
        guard task == nil else {
            runAgain = true
            return
        }
        let known = self.checks
        task = Task { [weak self] in
            let detached = Task.detached(priority: .utility) { () -> ScreenImageChecks in
                let checks = known ?? ScreenImageChecks(fileURL: ScreenImageChecks.defaultFileURL)
                _ = await ScreenImageSweep.run(container: container, checks: checks, gate: .shared, classificationCache: .shared)
                return checks
            }
            let checks: ScreenImageChecks = await withTaskCancellationHandler(operation: {
                await detached.value
            }, onCancel: {
                detached.cancel()
            })
            guard let self else { return }
            self.checks = checks
            self.task = nil
            if self.runAgain, !Task.isCancelled {
                self.runAgain = false
                self.start(container: container)
            }
        }
    }
}
