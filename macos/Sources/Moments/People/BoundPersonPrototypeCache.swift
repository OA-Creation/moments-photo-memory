// not-high-risk: rebuildable on-device face-embedding prototype cache for bound people; zero bytes leave device and lost cache rebuilds locally
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

/// One confirmed face observation for a bound person used to compute a local 128-d prototype.
struct BoundPersonConfirmedSample: Sendable, Equatable {
    let observationID: String
    let mediaID: String
    let quality: Double
    let rect: CGRect
    let localEmbedding: [Float]?
    let cropData: Data?

    init(
        observationID: String,
        mediaID: String,
        quality: Double,
        rect: CGRect,
        localEmbedding: [Float]? = nil,
        cropData: Data? = nil
    ) {
        self.observationID = observationID
        self.mediaID = mediaID
        self.quality = quality
        self.rect = rect
        self.localEmbedding = localEmbedding
        self.cropData = cropData
    }
}

/// On-device inputs for one bound person's prototype: up to 10 confirmed photos
/// first, falling back to their synced <=256px avatar (`PersonAvatarFiles`).
struct BoundPersonSampleSource: Sendable, Equatable {
    let personID: String
    let confirmedSamples: [BoundPersonConfirmedSample]
    let avatarFileURL: URL?
    let fingerprint: String

    init(
        personID: String,
        confirmedSamples: [BoundPersonConfirmedSample],
        avatarFileURL: URL?,
        fingerprint: String? = nil
    ) {
        self.personID = personID
        let capped = Array(confirmedSamples.prefix(BoundPersonMatcherRules.maxConfirmedSamples))
        self.confirmedSamples = capped
        self.avatarFileURL = avatarFileURL
        self.fingerprint = fingerprint ?? Self.makeFingerprint(samples: capped, avatarFileURL: avatarFileURL)
    }

    static func makeFingerprint(samples: [BoundPersonConfirmedSample], avatarFileURL: URL?) -> String {
        var parts = samples.map { s in
            let e = s.localEmbedding?.count == BoundPersonMatcherRules.embeddingDimension ? "e" : ""
            let c = (s.cropData?.isEmpty == false) ? "c" : ""
            return "\(s.observationID):\(s.mediaID):\(e)\(c)"
        }
        if let avatarFileURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: avatarFileURL.path) {
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            parts.append("avatar:\(size):\(Int64(mtime))")
        } else if avatarFileURL != nil {
            parts.append("avatar:present")
        }
        return parts.joined(separator: "|")
    }
}

/// On-device rebuildable cache of 128-d SFace prototypes for bound people only
/// (typically 2-6 people). Gated behind `DailyCirclesFlag` (off by default).
///
/// Privacy: stored under `Library/Caches/BoundPersonPrototypes/` with
/// `isExcludedFromBackup = true`; zero bytes leave the device, unbound people
/// are pruned immediately, and `personID`/embeddings are never logged.
actor BoundPersonPrototypeCache {
    static let cacheVersion = 1

    typealias PhotoImageLoader = @Sendable (String) async -> CGImage?
    typealias FaceDetectClosure = @Sendable (CGImage) throws -> [FaceCandidate]

    private struct CachedEntry: Codable, Equatable, Sendable {
        let prototype: BoundPersonPrototype
        let fingerprint: String
    }

    private struct DiskPayload: Codable, Equatable, Sendable {
        let version: Int
        let entries: [String: CachedEntry]
    }

    private let fileURL: URL
    private let embedderFactory: @Sendable () -> any FaceEmbedder
    private let detectFaces: FaceDetectClosure
    private var cachedEmbedder: (any FaceEmbedder)?
    private var entries: [String: CachedEntry] = [:]
    private var loadedFromDisk = false
    /// Monotonically incremented on every `refresh`, `invalidate`, or `clear`
    /// so an in-flight `refresh` that suspends across an `await` can never
    /// resurrect an invalidated or cleared prototype into memory or disk.
    private var mutationEpoch: UInt64 = 0

    static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appending(path: "BoundPersonPrototypes", directoryHint: .isDirectory)
            .appending(path: "prototypes-v\(cacheVersion).json")
    }

    static var liveFileURL: URL {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess {
            return TestDataIsolationGuard.testTempURL("MomentsTestBoundPersonPrototypes.json", isDirectory: false)
        }
        #endif
        return defaultFileURL
    }

    init(
        fileURL: URL = BoundPersonPrototypeCache.liveFileURL,
        embedder: (any FaceEmbedder)? = nil,
        embedderFactory: (@Sendable () -> any FaceEmbedder)? = nil,
        detectFaces: @escaping FaceDetectClosure = { image in try FaceDetector.detect(in: image) }
    ) {
        self.fileURL = fileURL
        self.cachedEmbedder = embedder
        if let embedder {
            self.embedderFactory = { embedder }
        } else if let embedderFactory {
            self.embedderFactory = embedderFactory
        } else {
            self.embedderFactory = { SFaceCoreMLEmbedder() }
        }
        self.detectFaces = detectFaces
    }

    func prototypes(
        for boundPersonIDs: Set<String>,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) -> [BoundPersonPrototype] {
        guard dailyCirclesEnabled else { return [] }
        loadFromDiskIfNeeded()
        return boundPersonIDs.sorted().compactMap { entries[$0]?.prototype }
    }

    func prototype(
        for personID: String,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) -> BoundPersonPrototype? {
        guard dailyCirclesEnabled else { return nil }
        loadFromDiskIfNeeded()
        return entries[personID]?.prototype
    }

    @discardableResult
    func refresh(
        boundPersonIDs: Set<String>,
        sources: [String: BoundPersonSampleSource],
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        photoLoader: PhotoImageLoader = { _ in nil }
    ) async -> [BoundPersonPrototype] {
        guard dailyCirclesEnabled, !Task.isCancelled else { return [] }
        loadFromDiskIfNeeded()

        mutationEpoch &+= 1
        let runEpoch = mutationEpoch

        var pruned = false
        for cachedID in Array(entries.keys) where !boundPersonIDs.contains(cachedID) {
            entries.removeValue(forKey: cachedID)
            pruned = true
        }
        // Flush unbound removals to disk immediately before any `await` so a
        // concurrent `invalidate` or superseding `refresh` can never leave an
        // unbound person's 128-d vector orphaned in `prototypes-v1.json`.
        if pruned { persistToDisk() }

        let sortedIDs = boundPersonIDs.sorted()
        for personID in sortedIDs {
            if Task.isCancelled || mutationEpoch != runEpoch { break }
            guard let source = sources[personID] else {
                if entries.removeValue(forKey: personID) != nil { persistToDisk() }
                continue
            }
            if entries[personID]?.fingerprint == source.fingerprint { continue }
            let computed = await computePrototype(for: source, photoLoader: photoLoader)
            // Cancellation must exit early without deleting any existing cached prototype.
            if Task.isCancelled { break }
            // A concurrent `invalidate`, `clear`, or newer `refresh` superseded this run:
            // discard stale computed vectors and do not touch memory or disk.
            guard mutationEpoch == runEpoch else {
                return sortedIDs.compactMap { entries[$0]?.prototype }
            }
            if let computed {
                entries[personID] = CachedEntry(prototype: computed, fingerprint: source.fingerprint)
                persistToDisk()
            } else if entries.removeValue(forKey: personID) != nil {
                persistToDisk()
            }
        }
        return sortedIDs.compactMap { entries[$0]?.prototype }
    }

    func invalidate(
        personID: String,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) {
        guard dailyCirclesEnabled else { return }
        mutationEpoch &+= 1
        loadFromDiskIfNeeded()
        if entries.removeValue(forKey: personID) != nil { persistToDisk() }
    }

    /// Unconditionally wipes in-memory prototypes and deletes any on-disk cache
    /// file (never reads or writes) so account switches and library restores
    /// always leave zero residual face vectors on disk.
    func clear() {
        mutationEpoch &+= 1
        entries = [:]
        loadedFromDisk = true
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// Collects up to 10 confirmed face observations (distinct photos) and synced
    /// avatar URLs for bound people only on a dedicated background `ModelContext`,
    /// querying each bound person through the `FaceObservation.personID` index.
    /// Returns empty while `DailyCirclesFlag` is off.
    static func collectSources(
        for boundPersonIDs: Set<String>,
        in container: ModelContainer,
        avatars: PersonAvatarFiles? = PersonAvatarFiles.standard,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) async -> [String: BoundPersonSampleSource] {
        guard dailyCirclesEnabled, !boundPersonIDs.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            return Self.collectSources(
                for: boundPersonIDs,
                in: context,
                avatars: avatars,
                dailyCirclesEnabled: dailyCirclesEnabled
            )
        }.value
    }

    /// Synchronous helper for a caller-owned background `ModelContext`.
    /// Queries only the requested bound people via the indexed `personID`
    /// predicate (never scans the full `FaceObservation` table).
    static func collectSources(
        for boundPersonIDs: Set<String>,
        in context: ModelContext,
        avatars: PersonAvatarFiles? = PersonAvatarFiles.standard,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) -> [String: BoundPersonSampleSource] {
        guard dailyCirclesEnabled, !boundPersonIDs.isEmpty else { return [:] }
        let fm = FileManager.default
        var result: [String: BoundPersonSampleSource] = [:]
        for id in boundPersonIDs.sorted() {
            let targetID: String? = id
            let descriptor = FetchDescriptor<FaceObservation>(
                predicate: #Predicate<FaceObservation> {
                    $0.personID == targetID && ($0.confirmed || $0.assignmentSource == "user")
                },
                sortBy: [
                    SortDescriptor(\.quality, order: .reverse),
                    SortDescriptor(\.updatedAt, order: .reverse),
                    SortDescriptor(\.id, order: .forward)
                ]
            )
            let matchedFaces: [FaceObservation] = (try? context.fetch(descriptor)) ?? []
            var seenMedia = Set<String>()
            var samples: [BoundPersonConfirmedSample] = []
            for face in matchedFaces {
                guard samples.count < BoundPersonMatcherRules.maxConfirmedSamples else { break }
                if !face.mediaID.isEmpty, !seenMedia.insert(face.mediaID).inserted { continue }
                samples.append(BoundPersonConfirmedSample(
                    observationID: face.id,
                    mediaID: face.mediaID,
                    quality: face.quality,
                    rect: CGRect(x: face.rectX, y: face.rectY, width: face.rectWidth, height: face.rectHeight),
                    localEmbedding: decodeEmbedding(face.embedding),
                    cropData: face.cropData.isEmpty ? nil : face.cropData
                ))
            }
            let avatarURL = avatars.flatMap { files -> URL? in
                let candidate = files.url(personID: id)
                return fm.fileExists(atPath: candidate.path) ? candidate : nil
            }
            result[id] = BoundPersonSampleSource(personID: id, confirmedSamples: samples, avatarFileURL: avatarURL)
        }
        return result
    }

    // MARK: - Prototype computation

    private func computePrototype(
        for source: BoundPersonSampleSource,
        photoLoader: PhotoImageLoader
    ) async -> BoundPersonPrototype? {
        var vectors: [[Float]] = []
        for sample in source.confirmedSamples.prefix(BoundPersonMatcherRules.maxConfirmedSamples) {
            if Task.isCancelled { return nil }
            if let local = sample.localEmbedding, local.count == BoundPersonMatcherRules.embeddingDimension {
                vectors.append(local)
                continue
            }
            if let crop = sample.cropData, !crop.isEmpty {
                let embedder = resolveEmbedder()
                guard embedder.isAvailable else { continue }
                let detect = detectFaces
                if let v = await VisionLane.run({ autoreleasepool {
                    ImageDecoding.image(from: crop).flatMap { Self.embedFaceImage($0, embedder: embedder, detect: detect) }
                } }) {
                    vectors.append(v)
                    continue
                }
            }
            if !sample.mediaID.isEmpty, let photo = await photoLoader(sample.mediaID) {
                let embedder = resolveEmbedder()
                guard embedder.isAvailable else { continue }
                let detect = detectFaces
                let expectedRect = sample.rect
                if let v = await VisionLane.run({ autoreleasepool {
                    guard let faces = try? detect(photo),
                          let chosen = Self.selectCandidate(faces, matching: expectedRect),
                          let aligned = FaceAlignment.alignedCrop(photo, points: chosen.points)
                    else { return nil as [Float]? }
                    return try? embedder.embedding(for: aligned)
                } }) {
                    vectors.append(v)
                }
            }
        }
        if Task.isCancelled { return nil }
        if let proto = BoundPersonMatcherRules.buildPrototype(personID: source.personID, embeddings: vectors, source: .confirmedPhotos) {
            return proto
        }
        guard !Task.isCancelled, let avatarURL = source.avatarFileURL else { return nil }
        let embedder = resolveEmbedder()
        guard embedder.isAvailable else { return nil }
        let detect = detectFaces
        guard let avatarVec = await VisionLane.run({ autoreleasepool {
            let img = ImageDecoding.thumbnail(at: avatarURL, maxPixelSize: PersonAvatarFiles.maxPixelSize)
                ?? ImageDecoding.image(at: avatarURL)
            return img.flatMap { Self.embedFaceImage($0, embedder: embedder, detect: detect) }
        } }), !Task.isCancelled else { return nil }
        return BoundPersonMatcherRules.buildPrototype(personID: source.personID, embeddings: [avatarVec], source: .avatarFallback)
    }

    private func resolveEmbedder() -> any FaceEmbedder {
        if let cachedEmbedder { return cachedEmbedder }
        let created = embedderFactory()
        cachedEmbedder = created
        return created
    }

    private static func embedFaceImage(_ image: CGImage, embedder: any FaceEmbedder, detect: FaceDetectClosure) -> [Float]? {
        if let faces = try? detect(image),
           let best = faces.max(by: { a, b in
               let la = a.rect.width * a.rect.height, ra = b.rect.width * b.rect.height
               return la != ra ? la < ra : a.quality < b.quality
           }),
           let aligned = FaceAlignment.alignedCrop(image, points: best.points),
           let v = try? embedder.embedding(for: aligned) {
            return v
        }
        return try? embedder.embedding(for: image)
    }

    static func selectCandidate(_ candidates: [FaceCandidate], matching expectedRect: CGRect) -> FaceCandidate? {
        guard !candidates.isEmpty else { return nil }
        if expectedRect.width <= 0 || expectedRect.height <= 0 {
            return candidates.count == 1 ? candidates[0] : nil
        }
        return candidates
            .map { (candidate: $0, overlap: iou($0.rect, expectedRect)) }
            .filter { $0.overlap >= 0.20 }
            .max(by: { $0.overlap < $1.overlap })?.candidate
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, !inter.isEmpty else { return 0 }
        let ia = inter.width * inter.height
        let ua = a.width * a.height + b.width * b.height - ia
        return ua > 0 ? ia / ua : 0
    }

    private static func decodeEmbedding(_ data: Data) -> [Float]? {
        guard data.count == BoundPersonMatcherRules.embeddingDimension * MemoryLayout<Float>.size else { return nil }
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return values.allSatisfy(\.isFinite) ? values : nil
    }

    // MARK: - Rebuildable disk cache (excluded from backup)

    private func loadFromDiskIfNeeded() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(DiskPayload.self, from: data),
              payload.version == Self.cacheVersion
        else { return }
        entries = payload.entries
    }

    private func persistToDisk() {
        TestDataIsolationGuard.assertSafeFileURL(fileURL, purpose: "BoundPersonPrototypeCache")
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        let folder = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            Self.excludeFromBackup(folder)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(DiskPayload(version: Self.cacheVersion, entries: entries)).write(to: fileURL, options: .atomic)
            Self.excludeFromBackup(fileURL)
        } catch {
            MomentsLog.error(.people, "bound-prototype-cache-save-failed", error: error)
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }
}
