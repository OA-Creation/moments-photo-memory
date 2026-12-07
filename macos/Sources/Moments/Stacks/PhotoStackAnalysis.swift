// not-high-risk: a cache of burst measurements; lost, the photos are measured again
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import ImageIO
import MomentsCore
import Observation
import SwiftData
import Vision

/// What Vision measured on one photo for stacking: how it looks (feature
/// print) and how good a shot it is. Derived on this Mac only; never synced.
struct PhotoStackAnalysis: Codable, Equatable, Sendable {
    var featurePrint: [Float]?
    var quality: StackQuality?
    /// Set while Vision keeps returning an error on this photo: the failed
    /// tries so far. Such an entry holds no measurement, and the photo is
    /// measured again (`ScanRetry`).
    var failedTries: Int?

    private enum CodingKeys: String, CodingKey { case featurePrint, quality, failedTries }

    init(featurePrint: [Float]?, quality: StackQuality?, failedTries: Int? = nil) {
        self.featurePrint = featurePrint
        self.quality = quality
        self.failedTries = failedTries
    }

    // The print is kept as raw bytes: a few KB a photo instead of a list of numbers.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let data = try container.decodeIfPresent(Data.self, forKey: .featurePrint)
        featurePrint = data.map { bytes in
            bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        quality = try container.decodeIfPresent(StackQuality.self, forKey: .quality)
        failedTries = try container.decodeIfPresent(Int.self, forKey: .failedTries)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let featurePrint {
            try container.encode(featurePrint.withUnsafeBufferPointer { Data(buffer: $0) }, forKey: .featurePrint)
        }
        try container.encodeIfPresent(quality, forKey: .quality)
        try container.encodeIfPresent(failedTries, forKey: .failedTries)
    }
}

/// The analysis results, kept in a file next to the thumbnails. It is
/// read in the background at launch and written when a run ends.
/// `revision` changes when new results are shown, so stacks are detected again.
@MainActor
@Observable
final class PhotoStackAnalysisStore {
    static let shared = PhotoStackAnalysisStore(fileURL: PhotoStackAnalysisStore.defaultFileURL)

    private(set) var entries: [String: PhotoStackAnalysis] = [:]
    private(set) var revision = 0
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let writer = Writer()
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// The file has been read (or there is none).
    @ObservationIgnored private(set) var isLoaded = true
    @ObservationIgnored private var hasUnpublished = false
    @ObservationIgnored private var hasUnsaved = false
    @ObservationIgnored private var lastPublished = Date.distantPast
    @ObservationIgnored private var lastSaved = Date()
    @ObservationIgnored private var generation = 0

    init(fileURL: URL?) {
        self.fileURL = fileURL
        guard let fileURL else { return }
        isLoaded = false
        loading = Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { Self.read(from: fileURL) }.value
            // `forgetAll` cancelled this read: what it found is no longer wanted.
            guard !Task.isCancelled else { return }
            self?.isLoaded = true
            guard let self, let loaded, !loaded.isEmpty else { return }
            // Results that arrived while the file was read win.
            self.entries = loaded.merging(self.entries) { _, current in current }
            self.revision += 1
        }
    }

    /// Waits for the file read at launch, so a run doesn't measure again what is known.
    func loaded() async {
        await loading?.value
    }

    nonisolated static func read(from fileURL: URL) -> [String: PhotoStackAnalysis]? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? PropertyListDecoder().decode([String: PhotoStackAnalysis].self, from: data)
    }

    private static var defaultFileURL: URL? {
        #if DEBUG
        // UI and unit tests never write into the user's Application Support.
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-MomentsUITesting") || arguments.contains("-MomentsUITestStoreDirectory") || UnitTestHostDelegate.isUnitTestHost {
            return nil
        }
        #endif
        return MomentsPersistence.appDataFolder
            .appending(path: "Analysis", directoryHint: .isDirectory)
            .appending(path: "photo-stacks-v1.plist")
    }

    /// Photos measured, so a run does not measure them again: every entry
    /// except those of photos whose measurement failed and is to be tried
    /// again.
    var measuredIDs: Set<String> {
        Set(entries.compactMap { (id: String, entry: PhotoStackAnalysis) -> String? in entry.failedTries == nil ? id : nil })
    }

    /// Notes photos whose measurement failed, with what that try measured
    /// (Vision returned an error). A photo is measured again on later runs;
    /// its last try (`ScanRetry`) keeps what was measured, as a photo
    /// without a feature print.
    func recordFailures(_ failed: [String: PhotoStackAnalysis], interval: TimeInterval = 0) {
        guard !failed.isEmpty else { return }
        var kept: [String: PhotoStackAnalysis] = [:]
        for (id, measured) in failed {
            if let failures = ScanRetry.failuresToKeep(after: entries[id]?.failedTries ?? 0) {
                // Nothing to show yet, so the stacks are not detected again.
                entries[id] = PhotoStackAnalysis(featurePrint: nil, quality: nil, failedTries: failures)
                hasUnsaved = true
            } else {
                kept[id] = PhotoStackAnalysis(featurePrint: measured.featurePrint, quality: measured.quality)
            }
        }
        merge(kept, interval: interval)
    }

    /// Adds results. During a long run they are shown at most every
    /// `interval`; `finish(keeping:)` shows the rest and writes the file.
    func merge(_ results: [String: PhotoStackAnalysis], interval: TimeInterval = 0) {
        guard !results.isEmpty else { return }
        entries.merge(results) { _, new in new }
        hasUnpublished = true
        hasUnsaved = true
        if Date().timeIntervalSince(lastPublished) >= interval {
            hasUnpublished = false
            lastPublished = Date()
            revision += 1
        }
        // A long first run keeps its progress if the app quits.
        if Date().timeIntervalSince(lastSaved) >= 300 { save() }
    }

    /// The end of a run: drops results for photos no longer in the library,
    /// shows what is new and writes the file once.
    func finish(keeping itemIDs: Set<String>? = nil) {
        var changed = hasUnpublished
        if let itemIDs {
            let gone = entries.keys.filter { !itemIDs.contains($0) }
            for id in gone { entries[id] = nil }
            changed = changed || !gone.isEmpty
            hasUnsaved = hasUnsaved || !gone.isEmpty
        }
        if changed {
            hasUnpublished = false
            lastPublished = Date()
            revision += 1
        }
        if hasUnsaved { save() }
    }

    /// Drops every stored result, in memory and in the file, and moves
    /// `revision` so stacks are detected again. The next pass measures every
    /// photo afresh; the stack decisions this person made live elsewhere and
    /// are not touched.
    func forgetAll() {
        // Nothing is known any more, so a run must not wait for (or trust) a
        // file read still in flight from launch.
        loading?.cancel()
        loading = nil
        isLoaded = true
        entries.removeAll()
        hasUnpublished = false
        // The existing save path, so the file on disk is emptied too and a
        // later launch does not read the old results back.
        revision += 1
        save()
    }

    func save() {
        guard let fileURL else { return }
        hasUnsaved = false
        lastSaved = Date()
        generation += 1
        let snapshot = entries
        let generation = generation
        Task { await writer.write(snapshot, generation: generation, to: fileURL) }
    }

    /// Writes one file at a time; an older snapshot never replaces a newer one.
    private actor Writer {
        private var written = 0

        func write(_ snapshot: [String: PhotoStackAnalysis], generation: Int, to fileURL: URL) {
            guard generation > written else { return }
            written = generation
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// Measures, in the background, only the photos that could be part of a
/// burst: those with another photo a few seconds before or after them.
@MainActor
@Observable
final class PhotoStackAnalyzer {
    private(set) var isRunning = false
    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runAgain = false
    @ObservationIgnored private let store: PhotoStackAnalysisStore
    @ObservationIgnored private let maximumGap: TimeInterval

    init(store: PhotoStackAnalysisStore = .shared, maximumGap: TimeInterval = PhotoStackDetector().maximumGap) {
        self.store = store
        self.maximumGap = maximumGap
    }

    func configure(container: ModelContainer) {
        self.container = container
    }

    func analyzeIfNeeded() {
        guard let container else { return }
        guard task == nil else {
            runAgain = true
            return
        }
        isRunning = true
        let store = store
        let gap = maximumGap
        task = Task { @MainActor [weak self] in
            await store.loaded()
            let known = store.measuredIDs
            let (pending, allIDs) = await Task.detached(priority: .utility) {
                Self.pendingPhotos(container: container, known: known, maximumGap: gap)
            }.value
            for batch in stride(from: 0, to: pending.count, by: 12) {
                guard !Task.isCancelled else { break }
                let slice = Array(pending[batch..<min(batch + 12, pending.count)])
                let (results, failed) = await Task.detached(priority: .utility) { () async -> ([String: PhotoStackAnalysis], [String: PhotoStackAnalysis]) in
                    var results: [String: PhotoStackAnalysis] = [:]
                    var failed: [String: PhotoStackAnalysis] = [:]
                    for photo in slice {
                        guard !Task.isCancelled else { break }
                        if let image = await Self.loadImage(photo) {
                            // Vision on its lane: the wait holds no task's thread.
                            let measured = await VisionLane.run { PhotoStackAnalyzer.measure(image) }
                            if measured.failed {
                                failed[photo.id] = measured.analysis
                            } else {
                                results[photo.id] = measured.analysis
                            }
                        }
                    }
                    return (results, failed)
                }.value
                // A `forgetAll` while this batch ran means its results are
                // exactly what was thrown away; the fresh pass measures them.
                guard !Task.isCancelled else { break }
                store.merge(results, interval: 30)
                store.recordFailures(failed, interval: 30)
            }
            store.finish(keeping: Task.isCancelled ? nil : allIDs)
            guard let self else { return }
            self.task = nil
            self.isRunning = false
            if self.runAgain {
                self.runAgain = false
                self.analyzeIfNeeded()
            }
        }
    }

    /// "Reorganize everything": throws the measurements away and measures
    /// every photo again. A pass in flight stops at its next batch, so it does
    /// not keep the old results; `analyzeIfNeeded` below starts the fresh pass
    /// once that one has ended, so two passes never measure at the same time.
    /// Stacks the person changed are `UserGroup` records, not analysis, and
    /// stay as they are.
    func reanalyzeAll() {
        task?.cancel()
        store.forgetAll()
        analyzeIfNeeded()
    }

    struct PendingPhoto: Sendable {
        let id: String
        let photosLocalIdentifier: String?
        let bookmark: Data?
    }

    /// Photos with a real image behind them, not yet measured, that have a
    /// neighbour within the burst gap.
    /// Also returns every photo's id, so results for deleted ones can go.
    nonisolated static func pendingPhotos(container: ModelContainer, known: Set<String>, maximumGap: TimeInterval) -> ([PendingPhoto], Set<String>?) {
        let context = ModelContext(container)
        // Live Photos stack too; only videos never do.
        let videoKind = MediaKind.video.rawValue
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.isScreenshot == false && $0.kindRaw != videoKind })
        guard let items = try? context.fetch(descriptor) else { return ([], nil) }
        let dated = items
            .compactMap { item -> (MediaItem, Date)? in item.effectiveCaptureDate.map { (item, $0) } }
            .sorted { $0.1 < $1.1 }
        var result: [PendingPhoto] = []
        for (index, entry) in dated.enumerated() {
            let item = entry.0
            guard !known.contains(item.id), item.photosLocalIdentifier != nil || item.originalBookmarkData != nil else { continue }
            let before = index > 0 && entry.1.timeIntervalSince(dated[index - 1].1) <= maximumGap
            let after = index + 1 < dated.count && dated[index + 1].1.timeIntervalSince(entry.1) <= maximumGap
            guard before || after else { continue }
            result.append(PendingPhoto(id: item.id, photosLocalIdentifier: item.photosLocalIdentifier, bookmark: item.originalBookmarkData))
        }
        return (result, Set(items.map(\.id)))
    }

    /// A copy about 1,000 pixels across: enough for faces and sharpness.
    /// Only what is on this Mac: analysis never downloads from iCloud.
    nonisolated static func loadImage(_ photo: PendingPhoto) async -> CGImage? {
        if let localIdentifier = photo.photosLocalIdentifier,
           let image = await PhotoKitAssetSource.shared.thumbnailImage(
            forLocalIdentifier: localIdentifier,
            targetSize: CGSize(width: 1_024, height: 1_024),
            networkAccessAllowed: false
           ) {
            return image
        }
        guard let bookmark = photo.bookmark, let resolved = try? OriginalMediaBookmark.resolve(bookmark) else { return nil }
        let scoped = resolved.url.startAccessingSecurityScopedResource()
        defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(resolved.url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_024,
            kCGImageSourceShouldCache: false
        ] as CFDictionary)
    }

    /// Feature print, faces (capture quality, eyes) and sharpness, and
    /// whether Vision returned an error: then the measurement lacks what
    /// Vision would have added, and the photo is measured again
    /// (`PhotoStackAnalysisStore.recordFailures`).
    nonisolated static func measure(_ image: CGImage) -> (analysis: PhotoStackAnalysis, failed: Bool) {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let printRequest = VNGenerateImageFeaturePrintRequest()
        let faceRequest = VNDetectFaceLandmarksRequest()
        var failed = false
        do {
            try handler.perform([printRequest, faceRequest])
        } catch {
            failed = true
        }

        var featurePrint: [Float]?
        if let observation = printRequest.results?.first {
            featurePrint = floats(of: observation)
        }

        // Faces too small to matter in the picture are left out.
        let faces = (faceRequest.results ?? []).filter { $0.boundingBox.width >= 0.05 }
        var faceQuality = 0.0
        var eyesOpen = 0.0
        if !faces.isEmpty {
            let qualityRequest = VNDetectFaceCaptureQualityRequest()
            qualityRequest.inputFaceObservations = faces
            do {
                try handler.perform([qualityRequest])
            } catch {
                failed = true
            }
            let scores = (qualityRequest.results ?? []).compactMap { $0.faceCaptureQuality.map(Double.init) }
            faceQuality = scores.isEmpty ? 0 : scores.reduce(0, +) / Double(scores.count)
            let open = faces.filter(hasOpenEyes).count
            eyesOpen = Double(open) / Double(faces.count)
        }
        let quality = StackQuality(sharpness: sharpness(of: image), faceCount: faces.count, faceQuality: faceQuality, eyesOpen: eyesOpen)
        return (PhotoStackAnalysis(featurePrint: featurePrint, quality: quality), failed)
    }

    nonisolated private static func floats(of observation: VNFeaturePrintObservation) -> [Float]? {
        let data = observation.data
        switch observation.elementType {
        case .float:
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        case .double:
            return data.withUnsafeBytes { $0.bindMemory(to: Double.self).map { Float($0) } }
        default:
            return nil
        }
    }

    /// Both eye outlines are clearly taller than a slit.
    nonisolated private static func hasOpenEyes(_ face: VNFaceObservation) -> Bool {
        guard let left = face.landmarks?.leftEye, let right = face.landmarks?.rightEye else { return false }
        return openness(left) >= 0.18 && openness(right) >= 0.18
    }

    nonisolated private static func openness(_ region: VNFaceLandmarkRegion2D) -> Double {
        let points = region.normalizedPoints
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max(), maxX > minX else { return 0 }
        return Double((maxY - minY) / (maxX - minX))
    }

    /// Variance of the Laplacian on a grey copy 512 pixels across.
    nonisolated static func sharpness(of image: CGImage) -> Double {
        ImageSharpness.laplacianVariance(of: image)
    }
}
