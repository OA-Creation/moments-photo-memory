// high-risk: sharing: makes the preview file for each shared photo
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os
@preconcurrency import Photos

/// Makes the preview file for each shared photo this Mac owns. Only what is
/// on this Mac is used: nothing is downloaded from iCloud Photos, and a photo
/// whose original (or a sharp local copy) can't be read yet simply goes without
/// a preview until a later sync — tiny degraded micro-thumbnails from Apple
/// Photos' `.fastFormat` fallback are rejected rather than uploaded forever.
/// Videos travel as a still for now.
enum SharedPreviewProducer {
    /// Minimum long edge (in pixels) required for a generated preview when the
    /// original photo is at least this large. Rejects Apple Photos' 32–120 px
    /// degraded cloud micro-thumbnails while keeping sharp local optimized
    /// derivatives and genuinely small originals.
    static let minimumUsableLongEdge = 320

    struct Source: Sendable {
        let mediaID: String
        let photosLocalIdentifier: String?
        let bookmark: Data?
        let pixelWidth: Int
        let pixelHeight: Int

        init(
            mediaID: String,
            photosLocalIdentifier: String?,
            bookmark: Data?,
            pixelWidth: Int = 0,
            pixelHeight: Int = 0
        ) {
            self.mediaID = mediaID
            self.photosLocalIdentifier = photosLocalIdentifier
            self.bookmark = bookmark
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
        }
    }

    /// True when a decoded candidate image is sharp enough to store and upload
    /// as a preview for a photo whose original dimensions are
    /// `originalWidth × originalHeight` (0 when unknown).
    static func isUsablePreview(
        pixelWidth: Int,
        pixelHeight: Int,
        originalWidth: Int = 0,
        originalHeight: Int = 0
    ) -> Bool {
        let candidateLongEdge = max(pixelWidth, pixelHeight)
        guard candidateLongEdge > 0 else { return false }
        let originalLongEdge = max(originalWidth, originalHeight)
        let requiredLongEdge = originalLongEdge > 0
            ? min(originalLongEdge, minimumUsableLongEdge)
            : minimumUsableLongEdge
        return candidateLongEdge >= requiredLongEdge
    }

    static let defaultParallelism = 4
    static let defaultStreamBatchSize = 20

    /// Writes the missing (or previously degraded) previews and returns how
    /// many were made.
    static func produce(_ sources: [Source], into files: SharedPreviewFiles) async -> Int {
        var made = 0
        for source in sources {
            if Task.isCancelled { break }
            let destination = files.url(mediaID: source.mediaID)
            if FileManager.default.fileExists(atPath: destination.path),
               !isDegradedPreviewFile(at: destination, originalWidth: source.pixelWidth, originalHeight: source.pixelHeight) {
                continue
            }
            guard let image = await loadImage(source),
                  isUsablePreview(
                    pixelWidth: image.width,
                    pixelHeight: image.height,
                    originalWidth: source.pixelWidth,
                    originalHeight: source.pixelHeight
                  ),
                  let rendered = SharedPreview.render(image),
                  (try? files.write(rendered.data, mediaID: source.mediaID)) != nil else { continue }
            made += 1
        }
        return made
    }

    /// For photos that are new here: a file already lying under one of their
    /// IDs came with somebody else's photo of the same file. The picture made
    /// from this person's original takes its place; only when none can be made
    /// the file goes. Returns the photos that had one.
    @discardableResult
    static func replaceFilesOfOthers(under sources: [Source], in files: SharedPreviewFiles) async -> Set<String> {
        var replaced = Set<String>()
        for source in sources where FileManager.default.fileExists(atPath: files.url(mediaID: source.mediaID).path) {
            replaced.insert(source.mediaID)
            if let image = await loadImage(source),
               isUsablePreview(pixelWidth: image.width, pixelHeight: image.height,
                               originalWidth: source.pixelWidth, originalHeight: source.pixelHeight),
               let rendered = SharedPreview.render(image),
               (try? files.write(rendered.data, mediaID: source.mediaID)) != nil { continue }
            files.remove(mediaID: source.mediaID)
        }
        return replaced
    }

    /// Process-wide concurrency gate shared across `CloudSyncEngine` and
    /// `OwnPreviewTransport` so overlapping preview streams never exceed 4
    /// concurrent decode/render workers machine-wide.
    private final class StreamingConcurrencyGate: @unchecked Sendable {
        private struct Waiter {
            let id: UUID
            let continuation: CheckedContinuation<Bool, Never>
        }

        private struct State {
            var available: Int
            var waiters: [Waiter] = []
        }

        private let state: OSAllocatedUnfairLock<State>

        init(limit: Int) {
            self.state = OSAllocatedUnfairLock(initialState: State(available: max(1, limit)))
        }

        func acquire() async -> Bool {
            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let outcome: Int = state.withLock { box in
                        if Task.isCancelled { return -1 }
                        if box.available > 0 {
                            box.available -= 1
                            return 1
                        }
                        box.waiters.append(Waiter(id: waiterID, continuation: continuation))
                        return 0
                    }
                    if outcome == 1 {
                        continuation.resume(returning: true)
                    } else if outcome == -1 {
                        continuation.resume(returning: false)
                    }
                }
            } onCancel: {
                let cancelled = state.withLock { box -> CheckedContinuation<Bool, Never>? in
                    guard let idx = box.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    return box.waiters.remove(at: idx).continuation
                }
                cancelled?.resume(returning: false)
            }
        }

        func release() {
            let next = state.withLock { box -> CheckedContinuation<Bool, Never>? in
                if !box.waiters.isEmpty {
                    return box.waiters.removeFirst().continuation
                }
                box.available += 1
                return nil
            }
            next?.resume(returning: true)
        }
    }

    private enum ProduceOneOutcome: Sendable {
        case produced(String)
        case alreadyValid(String)
        case failed
    }

    private static let sharedStreamingGate = StreamingConcurrencyGate(limit: defaultParallelism)

    /// Generates missing or degraded previews with bounded concurrency and streams
    /// completed `mediaID`s in batches of `batchSize` (plus the tail batch).
    /// When `reportExistingValid` is `true`, items that became valid on disk
    /// concurrently before this worker ran are still reported to `onBatch`
    /// without re-rendering them (and without inflating the returned `made` count).
    static func produceStreaming(
        _ sources: [Source],
        into files: SharedPreviewFiles,
        maxConcurrency: Int = defaultParallelism,
        batchSize: Int = defaultStreamBatchSize,
        reportExistingValid: Bool = false,
        onBatch: @escaping @Sendable ([String]) async -> Bool
    ) async -> Int {
        await produceStreamingCore(
            sources,
            into: files,
            maxConcurrency: maxConcurrency,
            batchSize: batchSize,
            reportExistingValid: reportExistingValid,
            imageLoader: { await loadImage($0) },
            onBatch: onBatch
        )
    }

    #if DEBUG
    static func produceStreamingForTesting(
        _ sources: [Source],
        into files: SharedPreviewFiles,
        maxConcurrency: Int = defaultParallelism,
        batchSize: Int = defaultStreamBatchSize,
        reportExistingValid: Bool = false,
        loadImage: @escaping @Sendable (Source) async -> CGImage?,
        onBatch: @escaping @Sendable ([String]) async -> Bool
    ) async -> Int {
        await produceStreamingCore(
            sources,
            into: files,
            maxConcurrency: maxConcurrency,
            batchSize: batchSize,
            reportExistingValid: reportExistingValid,
            imageLoader: loadImage,
            onBatch: onBatch
        )
    }
    #endif

    private static func produceStreamingCore(
        _ sources: [Source],
        into files: SharedPreviewFiles,
        maxConcurrency: Int,
        batchSize: Int,
        reportExistingValid: Bool,
        imageLoader: @escaping @Sendable (Source) async -> CGImage?,
        onBatch: @escaping @Sendable ([String]) async -> Bool
    ) async -> Int {
        let limit = max(1, maxConcurrency)
        let flushSize = max(1, batchSize)
        var seen = Set<String>(minimumCapacity: sources.count)
        let uniqueSources = sources.filter { seen.insert($0.mediaID).inserted }
        guard !uniqueSources.isEmpty, !Task.isCancelled else { return 0 }

        var made = 0
        var stopped = false
        var nextIndex = 0
        var pendingBatch: [String] = []
        pendingBatch.reserveCapacity(flushSize)

        await withTaskGroup(of: ProduceOneOutcome.self) { group in
            func enqueueNext() {
                guard !stopped, !Task.isCancelled, nextIndex < uniqueSources.count else { return }
                let source = uniqueSources[nextIndex]
                nextIndex += 1
                group.addTask {
                    await produceOne(source, into: files, imageLoader: imageLoader)
                }
            }
            for _ in 0..<min(limit, uniqueSources.count) {
                enqueueNext()
            }
            while let outcome = await group.next() {
                switch outcome {
                case .produced(let mediaID):
                    made += 1
                    pendingBatch.append(mediaID)
                case .alreadyValid(let mediaID):
                    if reportExistingValid {
                        pendingBatch.append(mediaID)
                    }
                case .failed:
                    break
                }
                if stopped || Task.isCancelled {
                    stopped = true
                    group.cancelAll()
                    continue
                }
                if pendingBatch.count >= flushSize {
                    let batch = pendingBatch
                    pendingBatch.removeAll(keepingCapacity: true)
                    let shouldContinue = await onBatch(batch)
                    if !shouldContinue || Task.isCancelled {
                        stopped = true
                        group.cancelAll()
                        continue
                    }
                }
                enqueueNext()
            }
        }
        if !stopped, !Task.isCancelled, !pendingBatch.isEmpty {
            _ = await onBatch(pendingBatch)
        }
        return made
    }

    private static func produceOne(
        _ source: Source,
        into files: SharedPreviewFiles,
        imageLoader: @Sendable (Source) async -> CGImage?
    ) async -> ProduceOneOutcome {
        guard !Task.isCancelled else { return .failed }
        guard await sharedStreamingGate.acquire() else { return .failed }
        defer { sharedStreamingGate.release() }
        guard !Task.isCancelled else { return .failed }

        let destination = files.url(mediaID: source.mediaID)
        if FileManager.default.fileExists(atPath: destination.path),
           !isDegradedPreviewFile(at: destination, originalWidth: source.pixelWidth, originalHeight: source.pixelHeight) {
            return .alreadyValid(source.mediaID)
        }
        guard let image = await imageLoader(source),
              !Task.isCancelled,
              isUsablePreview(
                pixelWidth: image.width,
                pixelHeight: image.height,
                originalWidth: source.pixelWidth,
                originalHeight: source.pixelHeight
              ),
              let rendered = SharedPreview.render(image),
              !Task.isCancelled,
              (try? files.write(rendered.data, mediaID: source.mediaID)) != nil else {
            return .failed
        }
        return .produced(source.mediaID)
    }

    /// Result of inspecting an on-disk preview JPEG in a single stat pass.
    enum PreviewFileStatus: Equatable, Sendable {
        case missing
        case valid
        case degraded
    }

    private struct DegradedCacheEntry: Sendable {
        let byteSize: Int
        let modified: Date?
        let isDegraded: Bool
        /// Original dimensions checked when `byteSize < fastValidByteThreshold`;
        /// unused for larger files whose validity does not depend on originals.
        let originalWidth: Int
        let originalHeight: Int
    }

    private static let fastValidByteThreshold = 24_000
    private static let maxDegradedCacheEntries = 60_000
    private static let degradedFileCache = OSAllocatedUnfairLock(initialState: [String: DegradedCacheEntry]())

    /// Drops any cached inspection entry for `url` when the preview file is
    /// overwritten or deleted.
    static func forgetDegradedCache(at url: URL) {
        let path = url.standardizedFileURL.path
        degradedFileCache.withLock { $0.removeValue(forKey: path) }
    }

    /// Releases cached preview-file inspection entries (called under memory pressure).
    static func clearDegradedFileCache() {
        degradedFileCache.withLock { $0.removeAll(keepingCapacity: false) }
    }

    /// Returns true if an existing on-disk preview JPEG is 0-byte, unreadable/
    /// corrupt, or a degraded micro-thumbnail for a higher-resolution photo.
    static func isDegradedPreviewFile(at url: URL, originalWidth: Int, originalHeight: Int) -> Bool {
        previewFileStatus(at: url, originalWidth: originalWidth, originalHeight: originalHeight) == .degraded
    }

    /// Inspects an on-disk preview file using a single `stat`, an in-memory
    /// `(size, mtime)` cache, and a 5-byte JPEG SOI/EOI fast path for files
    /// `>= 24 KB` before ever invoking ImageIO.
    static func previewFileStatus(at url: URL, originalWidth: Int, originalHeight: Int) -> PreviewFileStatus {
        let path = url.standardizedFileURL.path
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: path)
        } catch {
            if !FileManager.default.fileExists(atPath: path) {
                degradedFileCache.withLock { $0.removeValue(forKey: path) }
                return .missing
            }
            return .degraded
        }
        guard let byteSize = (attributes[.size] as? NSNumber)?.intValue, byteSize > 0 else {
            return .degraded
        }
        let modified = attributes[.modificationDate] as? Date
        let isLargeFile = byteSize >= fastValidByteThreshold

        if let cached = degradedFileCache.withLock({ $0[path] }),
           cached.byteSize == byteSize,
           cached.modified == modified,
           isLargeFile || (cached.originalWidth == originalWidth && cached.originalHeight == originalHeight) {
            return cached.isDegraded ? .degraded : .valid
        }

        // Fast path for >= 24 KB files: verify JPEG SOI (`FF D8 FF`) and EOI
        // (`FF D9`) with two tiny pread() calls instead of opening ImageIO.
        // Non-JPEG or corrupt files (e.g. 32 KB of 0x5A) fall through to ImageIO
        // so corrupt payloads are still rejected accurately.
        if isLargeFile, hasValidJPEGSignature(path: path, byteSize: byteSize) {
            storeDegradedCache(
                path: path,
                entry: DegradedCacheEntry(
                    byteSize: byteSize,
                    modified: modified,
                    isDegraded: false,
                    originalWidth: 0,
                    originalHeight: 0
                )
            )
            return .valid
        }

        let isDegraded: Bool
        if let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil), // design-allow: image-decode 仅读取已有预览尺寸元数据，识别并替换过往写入的低清或损坏缩略图
           let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int,
           width > 0, height > 0 {
            if isLargeFile {
                isDegraded = false
            } else {
                isDegraded = !isUsablePreview(
                    pixelWidth: width,
                    pixelHeight: height,
                    originalWidth: originalWidth,
                    originalHeight: originalHeight
                )
            }
        } else {
            isDegraded = true
        }

        storeDegradedCache(
            path: path,
            entry: DegradedCacheEntry(
                byteSize: byteSize,
                modified: modified,
                isDegraded: isDegraded,
                originalWidth: isLargeFile ? 0 : originalWidth,
                originalHeight: isLargeFile ? 0 : originalHeight
            )
        )
        return isDegraded ? .degraded : .valid
    }

    private static func storeDegradedCache(path: String, entry: DegradedCacheEntry) {
        degradedFileCache.withLock { cache in
            if cache.count >= maxDegradedCacheEntries, cache[path] == nil {
                cache.removeAll(keepingCapacity: true)
            }
            cache[path] = entry
        }
    }

    private static func hasValidJPEGSignature(path: String, byteSize: Int) -> Bool {
        guard byteSize >= 5 else { return false }
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var header: (UInt8, UInt8, UInt8) = (0, 0, 0)
        let headerRead = withUnsafeMutableBytes(of: &header) { buf in
            Darwin.pread(fd, buf.baseAddress, 3, 0)
        }
        guard headerRead == 3, header.0 == 0xFF, header.1 == 0xD8, header.2 == 0xFF else {
            return false
        }
        var trailer: (UInt8, UInt8) = (0, 0)
        let trailerRead = withUnsafeMutableBytes(of: &trailer) { buf in
            Darwin.pread(fd, buf.baseAddress, 2, off_t(byteSize - 2))
        }
        return trailerRead == 2 && trailer.0 == 0xFF && trailer.1 == 0xD9
    }

    private static func loadImage(_ source: Source) async -> CGImage? {
        let size = SharedPreview.maxPixelSize
        if let identifier = source.photosLocalIdentifier,
           let image = await PhotoKitAssetSource.shared.thumbnailImage(
            forLocalIdentifier: identifier,
            targetSize: CGSize(width: size, height: size),
            networkAccessAllowed: false
           ) {
            return image
        }
        guard let bookmark = source.bookmark, let resolved = try? OriginalMediaBookmark.resolve(bookmark) else { return nil }
        let scoped = resolved.url.startAccessingSecurityScopedResource()
        defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
        if let image = ImageDecoding.thumbnail(at: resolved.url, maxPixelSize: size) {
            return image
        }
        // Folder-imported videos cannot be decoded by ImageIO; extract an
        // orientation-corrected poster frame so synced devices show a crisp still.
        return await ThumbnailCache.videoFrame(url: resolved.url, maxPixelSize: size)
    }

    // MARK: - On-Demand 720p Video & Live Photo Motion Clips (C-05)

    /// Upper byte cap for an uploaded shared 720p motion clip so 4K or
    /// multi-hundred-MB originals are never uploaded to CloudKit.
    static let maxMotionClipByteCount: Int64 = 50 * 1_024 * 1_024

    /// Local source descriptor for producing a compressed 720p motion clip from
    /// a shared chapter's video or Live Photo paired video component.
    struct MotionSource: Sendable {
        let mediaID: String
        let photosLocalIdentifier: String?
        let bookmark: Data?
        let isLivePhoto: Bool

        init(
            mediaID: String,
            photosLocalIdentifier: String?,
            bookmark: Data?,
            isLivePhoto: Bool = false
        ) {
            self.mediaID = mediaID
            self.photosLocalIdentifier = photosLocalIdentifier
            self.bookmark = bookmark
            self.isLivePhoto = isLivePhoto
        }
    }

    /// Produces a compressed, metadata-stripped 720p motion clip for `source`
    /// at `destinationURL` using only locally present media (never downloading
    /// from iCloud Photos). Returns `destinationURL` on success.
    static func produceMotionClip(
        _ source: MotionSource,
        to destinationURL: URL,
        maxByteCount: Int64 = maxMotionClipByteCount
    ) async -> URL? {
        if let identifier = source.photosLocalIdentifier {
            if let exported = await exportPhotosMotionClip(
                localIdentifier: identifier,
                isLivePhoto: source.isLivePhoto,
                to: destinationURL,
                maxByteCount: maxByteCount
            ) {
                return exported
            }
        }
        guard let bookmark = source.bookmark,
              let resolved = try? OriginalMediaBookmark.resolve(bookmark) else {
            return nil
        }
        let scoped = resolved.url.startAccessingSecurityScopedResource()
        defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
        return await exportCompressedMotionClip(
            fromFileURL: resolved.url,
            to: destinationURL,
            maxByteCount: maxByteCount
        )
    }

    /// Transcodes a local video or Live Photo paired video file into a compact
    /// 720p clip (`AVAssetExportPreset1280x720`, audio preserved, metadata
    /// stripped via `AVMetadataItemFilter.forSharing()`, capped at
    /// `maxByteCount`).
    static func exportCompressedMotionClip(
        fromFileURL sourceURL: URL,
        to destinationURL: URL,
        maxByteCount: Int64 = maxMotionClipByteCount
    ) async -> URL? {
        let asset = AVURLAsset(url: sourceURL)
        return await exportCompressedMotionClip(
            from: asset,
            to: destinationURL,
            maxByteCount: maxByteCount
        )
    }

    /// Transcodes an `AVAsset` into a compact 720p `.mp4` (or `.mov` fallback)
    /// clip, preserving audio and stripping GPS/camera metadata.
    static func exportCompressedMotionClip(
        from asset: AVAsset,
        to destinationURL: URL,
        maxByteCount: Int64 = maxMotionClipByteCount
    ) async -> URL? {
        let preferredPreset = AVAssetExportPreset1280x720
        let preset: String
        let outputFileType: AVFileType
        if await AVAssetExportSession.compatibility(ofExportPreset: preferredPreset, with: asset, outputFileType: .mp4) {
            preset = preferredPreset
            outputFileType = .mp4
        } else if await AVAssetExportSession.compatibility(ofExportPreset: preferredPreset, with: asset, outputFileType: .mov) {
            preset = preferredPreset
            outputFileType = .mov
        } else if await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPresetMediumQuality, with: asset, outputFileType: .mp4) {
            preset = AVAssetExportPresetMediumQuality
            outputFileType = .mp4
        } else {
            preset = AVAssetExportPresetMediumQuality
            outputFileType = .mov
        }

        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            return nil
        }
        session.shouldOptimizeForNetworkUse = true
        session.metadata = []
        session.metadataItemFilter = .forSharing()
        if maxByteCount > 0 {
            session.fileLengthLimit = maxByteCount
        }

        let manager = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            SharedPreviewFiles.excludeFromBackup(parent)
        } catch {
            return nil
        }

        let ext = outputFileType == .mp4 ? "mp4" : "mov"
        let tempURL = parent.appending(path: ".motion-export-\(UUID().uuidString).\(ext)")
        defer { try? manager.removeItem(at: tempURL) }

        do {
            try await session.export(to: tempURL, as: outputFileType)
            guard let attrs = try? manager.attributesOfItem(atPath: tempURL.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size > 0,
                  maxByteCount <= 0 || size <= maxByteCount else {
                return nil
            }
            if manager.fileExists(atPath: destinationURL.path) {
                _ = try manager.replaceItemAt(destinationURL, withItemAt: tempURL)
            } else {
                try manager.moveItem(at: tempURL, to: destinationURL)
            }
            SharedPreviewFiles.excludeFromBackup(destinationURL)
            return destinationURL
        } catch {
            MomentsLog.error(.sharing, "shared-motion-export-failed", error: error)
            return nil
        }
    }

    private static func exportPhotosMotionClip(
        localIdentifier: String,
        isLivePhoto: Bool,
        to destinationURL: URL,
        maxByteCount: Int64
    ) async -> URL? {
        guard PhotoKitAssetSource.shared.authorizationStatus.canRead else { return nil }
        guard let asset = PhotoKitAccess.asset(for: localIdentifier) else {
            return nil
        }
        if isLivePhoto || asset.mediaSubtypes.contains(.photoLive) {
            return await exportLivePhotoPairedVideo(asset: asset, to: destinationURL, maxByteCount: maxByteCount)
        }
        guard asset.mediaType == .video else { return nil }
        guard let avAsset = await requestLocalVideoAsset(for: asset) else { return nil }
        return await exportCompressedMotionClip(from: avAsset, to: destinationURL, maxByteCount: maxByteCount)
    }

    private static func exportLivePhotoPairedVideo(
        asset: PHAsset,
        to destinationURL: URL,
        maxByteCount: Int64
    ) async -> URL? {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferredTypes: [PHAssetResourceType] = [.fullSizePairedVideo, .pairedVideo]
        guard let pairedVideo = preferredTypes.compactMap({ wanted in
            resources.first { $0.type == wanted }
        }).first else {
            return nil
        }
        let tempRawURL = FileManager.default.temporaryDirectory
            .appending(path: "moments-live-paired-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: tempRawURL) }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        guard FileManager.default.createFile(atPath: tempRawURL.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: tempRawURL) else {
            return nil
        }
        let writer = PairedVideoChunkWriter(handle: handle)
        defer { writer.close() }
        let wrote: Bool = await awaitCancellablePhotoKitRequest(
            fallback: false,
            start: { complete in
                PHAssetResourceManager.default().requestData(
                    for: pairedVideo,
                    options: options,
                    dataReceivedHandler: { chunk in
                        writer.append(chunk)
                    },
                    completionHandler: { error in
                        let ok = writer.finish() && error == nil
                        complete(ok)
                    }
                )
            },
            cancel: { requestID in
                PHAssetResourceManager.default().cancelDataRequest(requestID)
                writer.close()
            }
        )
        guard wrote else { return nil }
        return await exportCompressedMotionClip(
            fromFileURL: tempRawURL,
            to: destinationURL,
            maxByteCount: maxByteCount
        )
    }

    private final class PairedVideoChunkWriter: @unchecked Sendable {
        private struct State {
            var handle: FileHandle?
            var writing = false
            var closeRequested = false
            var failed = false
            var wroteAny = false
        }

        private let state: OSAllocatedUnfairLock<State>

        init(handle: FileHandle) {
            self.state = OSAllocatedUnfairLock(initialState: State(handle: handle))
        }

        func append(_ data: Data) {
            let handle: FileHandle? = state.withLock { box in
                guard !box.failed, !box.closeRequested, let h = box.handle else { return nil }
                box.writing = true
                return h
            }
            guard let handle else { return }
            var writeFailed = false
            do {
                try handle.write(contentsOf: data)
            } catch {
                writeFailed = true
            }
            let handleToClose: FileHandle? = state.withLock { box in
                box.writing = false
                if writeFailed {
                    box.failed = true
                } else if !data.isEmpty {
                    box.wroteAny = true
                }
                if box.closeRequested, let pending = box.handle {
                    box.handle = nil
                    return pending
                }
                return nil
            }
            try? handleToClose?.close()
        }

        func finish() -> Bool {
            let (handleToClose, ok): (FileHandle?, Bool) = state.withLock { box in
                box.closeRequested = true
                let toClose: FileHandle?
                if !box.writing, let pending = box.handle {
                    box.handle = nil
                    toClose = pending
                } else {
                    toClose = nil
                }
                return (toClose, !box.failed && box.wroteAny)
            }
            try? handleToClose?.close()
            return ok
        }

        func close() {
            let handleToClose: FileHandle? = state.withLock { box in
                box.closeRequested = true
                guard !box.writing, let pending = box.handle else { return nil }
                box.handle = nil
                return pending
            }
            try? handleToClose?.close()
        }
    }

    private struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct CancellablePhotoKitRequestState<RequestID, Value> {
        var continuation: CheckedContinuation<Value, Never>?
        var requestID: RequestID?
        var cancelled = false
        var completed = false
        var finished = false
    }

    private static func requestLocalVideoAsset(for asset: PHAsset) async -> AVAsset? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        let boxed: UncheckedSendableBox<AVAsset?> = await awaitCancellablePhotoKitRequest(
            fallback: UncheckedSendableBox(value: nil),
            start: { complete in
                PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                    complete(UncheckedSendableBox(value: avAsset))
                }
            },
            cancel: { requestID in
                PHImageManager.default().cancelImageRequest(requestID)
            }
        )
        return boxed.value
    }

    /// Guards a PhotoKit callback-based request so the continuation resumes at
    /// most once (even if PhotoKit fires its completion handler twice) and task
    /// cancellation immediately cancels the underlying PhotoKit request ID.
    static func awaitCancellablePhotoKitRequest<RequestID: Sendable, Value: Sendable>(
        fallback: Value,
        start: @escaping @Sendable (@escaping @Sendable (Value) -> Void) -> RequestID,
        cancel: @escaping @Sendable (RequestID) -> Void
    ) async -> Value {
        let state = OSAllocatedUnfairLock(initialState: CancellablePhotoKitRequestState<RequestID, Value>())

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldCancelImmediately = state.withLock { box -> Bool in
                    if box.cancelled {
                        box.finished = true
                        return true
                    }
                    box.continuation = continuation
                    return false
                }
                if shouldCancelImmediately {
                    continuation.resume(returning: fallback)
                    return
                }
                let id = start { value in
                    let pending = state.withLock { box -> CheckedContinuation<Value, Never>? in
                        guard !box.finished else { return nil }
                        box.finished = true
                        box.completed = true
                        let cont = box.continuation
                        box.continuation = nil
                        return cont
                    }
                    pending?.resume(returning: value)
                }
                let cancelNow: (RequestID, CheckedContinuation<Value, Never>?)? = state.withLock { box in
                    box.requestID = id
                    guard box.cancelled, !box.completed else { return nil }
                    if !box.finished {
                        box.finished = true
                        let pending = box.continuation
                        box.continuation = nil
                        return (id, pending)
                    }
                    return (id, nil)
                }
                if let (cancelID, pending) = cancelNow {
                    cancel(cancelID)
                    pending?.resume(returning: fallback)
                }
            }
        } onCancel: {
            let action: (RequestID?, CheckedContinuation<Value, Never>?) = state.withLock { box in
                box.cancelled = true
                guard !box.finished else { return (nil, nil) }
                box.finished = true
                let pending = box.continuation
                box.continuation = nil
                return (box.requestID, pending)
            }
            if let id = action.0 {
                cancel(id)
            }
            action.1?.resume(returning: fallback)
        }
    }
}
