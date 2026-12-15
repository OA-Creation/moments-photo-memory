// not-high-risk: rebuildable on-device face-embedding prototype cache for bound people; zero bytes leave the device and a lost cache rebuilds from local photos or avatars
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

/// One confirmed face observation belonging to a bound person, used to compute
/// that person's local 128-dimensional SFace prototype.
struct BoundPersonConfirmedSample: Sendable, Equatable {
    let observationID: String
    let mediaID: String
    let quality: Double
    /// Normalized Vision bounding box `(x, y, width, height)` in `[0, 1]`.
    let rect: CGRect
    /// Already-computed local 128-float embedding when available (e.g. on Mac).
    let localEmbedding: [Float]?
    /// Already-cropped face JPEG bytes when available locally.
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

/// Inputs available on this device to build one bound person's prototype:
/// up to 10 confirmed photos first, falling back to their synced <=256px avatar.
struct BoundPersonSampleSource: Sendable, Equatable {
    let personID: String
    /// Confirmed face samples sorted highest quality first (capped at 10).
    let confirmedSamples: [BoundPersonConfirmedSample]
    /// Synced <=256px avatar JPEG on disk (`PersonAvatarFiles`), used only when
    /// no confirmed sample yields a valid embedding.
    let avatarFileURL: URL?
    /// Lightweight fingerprint of sample IDs and avatar file metadata so
    /// unchanged bound people reuse their cached prototype without running Core ML.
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
        var parts: [String] = []
        parts.reserveCapacity(samples.count + 1)
        for sample in samples {
            let hasEmbed = sample.localEmbedding?.count == BoundPersonMatcherRules.embeddingDimension ? "e" : ""
            let hasCrop = (sample.cropData?.isEmpty == false) ? "c" : ""
            parts.append("\(sample.observationID):\(sample.mediaID):\(hasEmbed)\(hasCrop)")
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

/// On-device rebuildable cache of 128-dimensional SFace prototypes for ONLY
/// the currently bound people (typically 2–6 people).
///
/// Privacy guarantees:
/// - Lives under `Library/Caches/BoundPersonPrototypes/` with
///   `isExcludedFromBackup = true` so prototypes never enter iCloud/device backups.
/// - Raw embeddings and `personID` are never sent over CloudKit, never written
///   to logs or diagnostics, and unbound people are pruned immediately.
/// - Prefers averaging 5–10 local confirmed photos and falls back to the
///   person's synced `PersonAvatarFiles` avatar when no confirmed photo is available.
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

    static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appending(path: "BoundPersonPrototypes", directoryHint: .isDirectory)
            .appending(path: "prototypes-v\(cacheVersion).json")
    }

    init(
        fileURL: URL = BoundPersonPrototypeCache.defaultFileURL,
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

    /// Returns cached prototypes for the requested `boundPersonIDs` (0 ms read).
    func prototypes(for boundPersonIDs: Set<String>) -> [BoundPersonPrototype] {
        loadFromDiskIfNeeded()
        return boundPersonIDs
            .sorted()
            .compactMap { entries[$0]?.prototype }
    }

    /// Returns the cached prototype for one person if present.
    func prototype(for personID: String) -> BoundPersonPrototype? {
        loadFromDiskIfNeeded()
        return entries[personID]?.prototype
    }

    /// Rebuilds stale or missing prototypes for `boundPersonIDs` only, prunes
    /// any unbound person immediately, and persists the updated cache atomically.
    @discardableResult
    func refresh(
        boundPersonIDs: Set<String>,
        sources: [String: BoundPersonSampleSource],
        photoLoader: PhotoImageLoader = { _ in nil }
    ) async -> [BoundPersonPrototype] {
        loadFromDiskIfNeeded()

        var changed = false
        for cachedID in Array(entries.keys) where !boundPersonIDs.contains(cachedID) {
            entries.removeValue(forKey: cachedID)
            changed = true
        }

        let sortedIDs = boundPersonIDs.sorted()
        for personID in sortedIDs {
            if Task.isCancelled { break }
            guard let source = sources[personID] else {
                if entries.removeValue(forKey: personID) != nil { changed = true }
                continue
            }
            if let existing = entries[personID], existing.fingerprint == source.fingerprint {
                continue
            }
            if let computed = await computePrototype(for: source, photoLoader: photoLoader) {
                entries[personID] = CachedEntry(prototype: computed, fingerprint: source.fingerprint)
                changed = true
            } else if entries.removeValue(forKey: personID) != nil {
                changed = true
            }
        }

        if changed {
            persistToDisk()
        }

        return sortedIDs.compactMap { entries[$0]?.prototype }
    }

    /// Drops one person's cached prototype (e.g. after unbinding or merging).
    func invalidate(personID: String) {
        loadFromDiskIfNeeded()
        if entries.removeValue(forKey: personID) != nil {
            persistToDisk()
        }
    }

    /// Clears all in-memory and on-disk cached prototypes (e.g. account switch).
    func clear() {
        entries = [:]
        loadedFromDisk = true
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - SwiftData sample collection

    /// Collects up to 10 confirmed face observations and the synced avatar URL
    /// for each bound person from SwiftData. Runs locally and reads only bound people.
    static func collectSources(
        for boundPersonIDs: Set<String>,
        in context: ModelContext,
        avatars: PersonAvatarFiles? = PersonAvatarFiles.standard
    ) -> [String: BoundPersonSampleSource] {
        guard !boundPersonIDs.isEmpty else { return [:] }
        let allFaces: [FaceObservation] = (try? context.fetch(FetchDescriptor<FaceObservation>())) ?? []
        var facesByPerson: [String: [FaceObservation]] = [:]
        for face in allFaces {
            guard let personID = face.personID,
                  boundPersonIDs.contains(personID),
                  face.confirmed || face.assignmentSource == "user"
            else { continue }
            facesByPerson[personID, default: []].append(face)
        }

        let fileManager = FileManager.default
        var result: [String: BoundPersonSampleSource] = [:]
        for personID in boundPersonIDs.sorted() {
            let candidates = (facesByPerson[personID] ?? []).sorted { lhs, rhs in
                if lhs.quality != rhs.quality { return lhs.quality > rhs.quality }
                if lhs.updatedAt != rhs.updatedAt { return rhs.updatedAt < lhs.updatedAt }
                return lhs.id < rhs.id
            }

            // Prefer distinct photos so the centroid averages across varied lighting/angles.
            var seenMediaIDs = Set<String>()
            var samples: [BoundPersonConfirmedSample] = []
            for face in candidates {
                guard samples.count < BoundPersonMatcherRules.maxConfirmedSamples else { break }
                if !face.mediaID.isEmpty, !seenMediaIDs.insert(face.mediaID).inserted {
                    continue
                }
                let localVector = decodeEmbedding(face.embedding)
                let rect = CGRect(x: face.rectX, y: face.rectY, width: face.rectWidth, height: face.rectHeight)
                samples.append(BoundPersonConfirmedSample(
                    observationID: face.id,
                    mediaID: face.mediaID,
                    quality: face.quality,
                    rect: rect,
                    localEmbedding: localVector,
                    cropData: face.cropData.isEmpty ? nil : face.cropData
                ))
            }

            let avatarURL: URL? = avatars.flatMap { files in
                let candidate = files.url(personID: personID)
                return fileManager.fileExists(atPath: candidate.path) ? candidate : nil
            }

            result[personID] = BoundPersonSampleSource(
                personID: personID,
                confirmedSamples: samples,
                avatarFileURL: avatarURL
            )
        }
        return result
    }

    // MARK: - Prototype computation

    private func computePrototype(
        for source: BoundPersonSampleSource,
        photoLoader: PhotoImageLoader
    ) async -> BoundPersonPrototype? {
        var confirmedEmbeddings: [[Float]] = []
        confirmedEmbeddings.reserveCapacity(min(source.confirmedSamples.count, BoundPersonMatcherRules.maxConfirmedSamples))

        // Priority 1: sample up to 10 confirmed photos (preferring 5-10 when available).
        for sample in source.confirmedSamples.prefix(BoundPersonMatcherRules.maxConfirmedSamples) {
            if Task.isCancelled { return nil }
            if let local = sample.localEmbedding, local.count == BoundPersonMatcherRules.embeddingDimension {
                confirmedEmbeddings.append(local)
                continue
            }
            if let cropData = sample.cropData, !cropData.isEmpty {
                let embedder = resolveEmbedder()
                guard embedder.isAvailable else { continue }
                let detect = detectFaces
                if let vector = await extractEmbeddingFromCropData(cropData, embedder: embedder, detect: detect) {
                    confirmedEmbeddings.append(vector)
                    continue
                }
            }
            if !sample.mediaID.isEmpty, let photoImage = await photoLoader(sample.mediaID) {
                let embedder = resolveEmbedder()
                guard embedder.isAvailable else { continue }
                let detect = detectFaces
                let expectedRect = sample.rect
                if let vector = await extractEmbeddingFromPhoto(
                    photoImage,
                    expectedRect: expectedRect,
                    embedder: embedder,
                    detect: detect
                ) {
                    confirmedEmbeddings.append(vector)
                }
            }
        }

        if let prototype = BoundPersonMatcherRules.buildPrototype(
            personID: source.personID,
            embeddings: confirmedEmbeddings,
            source: .confirmedPhotos
        ) {
            return prototype
        }

        // Priority 2: fall back to the person's single synced avatar file on disk.
        guard let avatarURL = source.avatarFileURL else { return nil }
        let embedder = resolveEmbedder()
        guard embedder.isAvailable else { return nil }
        let detect = detectFaces
        guard let avatarVector = await extractEmbeddingFromAvatar(
            at: avatarURL,
            embedder: embedder,
            detect: detect
        ) else {
            return nil
        }

        return BoundPersonMatcherRules.buildPrototype(
            personID: source.personID,
            embeddings: [avatarVector],
            source: .avatarFallback
        )
    }

    private func resolveEmbedder() -> any FaceEmbedder {
        if let cachedEmbedder { return cachedEmbedder }
        let created = embedderFactory()
        cachedEmbedder = created
        return created
    }

    private func extractEmbeddingFromCropData(
        _ data: Data,
        embedder: any FaceEmbedder,
        detect: @escaping FaceDetectClosure
    ) async -> [Float]? {
        await VisionLane.run {
            autoreleasepool {
                guard let image = ImageDecoding.image(from: data) else { return nil }
                return Self.embedFaceImage(image, embedder: embedder, detect: detect, allowDirectFallback: true)
            }
        }
    }

    private func extractEmbeddingFromAvatar(
        at url: URL,
        embedder: any FaceEmbedder,
        detect: @escaping FaceDetectClosure
    ) async -> [Float]? {
        await VisionLane.run {
            autoreleasepool {
                guard let image = ImageDecoding.thumbnail(at: url, maxPixelSize: PersonAvatarFiles.maxPixelSize)
                    ?? ImageDecoding.image(at: url)
                else { return nil }
                return Self.embedFaceImage(image, embedder: embedder, detect: detect, allowDirectFallback: true)
            }
        }
    }

    private func extractEmbeddingFromPhoto(
        _ image: CGImage,
        expectedRect: CGRect,
        embedder: any FaceEmbedder,
        detect: @escaping FaceDetectClosure
    ) async -> [Float]? {
        await VisionLane.run {
            autoreleasepool {
                guard let candidates = try? detect(image), !candidates.isEmpty else { return nil }
                guard let matchedCandidate = Self.selectCandidate(candidates, matching: expectedRect),
                      let aligned = FaceAlignment.alignedCrop(image, points: matchedCandidate.points)
                else { return nil }
                return try? embedder.embedding(for: aligned)
            }
        }
    }

    /// Runs Vision alignment first when landmarks are detected; if a tight
    /// pre-cropped avatar/face fails landmark detection, optionally embeds it directly.
    private static func embedFaceImage(
        _ image: CGImage,
        embedder: any FaceEmbedder,
        detect: FaceDetectClosure,
        allowDirectFallback: Bool
    ) -> [Float]? {
        if let candidates = try? detect(image),
           let best = candidates.max(by: { lhs, rhs in
               let leftArea = lhs.rect.width * lhs.rect.height
               let rightArea = rhs.rect.width * rhs.rect.height
               if leftArea != rightArea { return leftArea < rightArea }
               return lhs.quality < rhs.quality
           }),
           let aligned = FaceAlignment.alignedCrop(image, points: best.points),
           let vector = try? embedder.embedding(for: aligned) {
            return vector
        }
        guard allowDirectFallback else { return nil }
        return try? embedder.embedding(for: image)
    }

    /// Picks the detected face overlapping `expectedRect` so group photos never
    /// bleed another person's face into a bound person's prototype.
    static func selectCandidate(_ candidates: [FaceCandidate], matching expectedRect: CGRect) -> FaceCandidate? {
        guard !candidates.isEmpty else { return nil }
        if expectedRect.width <= 0 || expectedRect.height <= 0 {
            return candidates.count == 1 ? candidates[0] : nil
        }
        var best: (candidate: FaceCandidate, iou: CGFloat)?
        for candidate in candidates {
            let overlap = iou(candidate.rect, expectedRect)
            if overlap >= 0.20, best == nil || overlap > best!.iou {
                best = (candidate, overlap)
            }
        }
        return best?.candidate
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        let interArea = intersection.width * intersection.height
        let unionArea = a.width * a.height + b.width * b.height - interArea
        guard unionArea > 0 else { return 0 }
        return interArea / unionArea
    }

    private static func decodeEmbedding(_ data: Data) -> [Float]? {
        let expectedBytes = BoundPersonMatcherRules.embeddingDimension * MemoryLayout<Float>.size
        guard data.count == expectedBytes else { return nil }
        let values: [Float] = data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
        guard values.allSatisfy(\.isFinite) else { return nil }
        return values
    }

    // MARK: - Disk persistence (rebuildable cache, excluded from backup)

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
        let folder = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            Self.excludeFromBackup(folder)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(DiskPayload(version: Self.cacheVersion, entries: entries))
            try data.write(to: fileURL, options: .atomic)
            Self.excludeFromBackup(fileURL)
        } catch {
            // Rebuildable cache: log error code only, never personID or embeddings.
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
