// high-risk: sharing: makes the preview file for each shared photo
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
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

    /// Returns true if an existing on-disk preview JPEG is 0-byte, unreadable/
    /// corrupt, or a degraded micro-thumbnail for a higher-resolution photo.
    static func isDegradedPreviewFile(at url: URL, originalWidth: Int, originalHeight: Int) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let byteSize = (attributes[.size] as? NSNumber)?.intValue,
              byteSize > 0 else {
            return true
        }
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil), // design-allow: image-decode 仅读取已有预览尺寸元数据，识别并替换过往写入的低清或损坏缩略图
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return true
        }
        guard byteSize < 24_000 else {
            return false
        }
        return !isUsablePreview(
            pixelWidth: width,
            pixelHeight: height,
            originalWidth: originalWidth,
            originalHeight: originalHeight
        )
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
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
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
        let wrote: Bool = await withCheckedContinuation { continuation in
            PHAssetResourceManager.default().writeData(for: pairedVideo, toFile: tempRawURL, options: options) { error in
                continuation.resume(returning: error == nil)
            }
        }
        guard wrote else { return nil }
        return await exportCompressedMotionClip(
            fromFileURL: tempRawURL,
            to: destinationURL,
            maxByteCount: maxByteCount
        )
    }

    private static func requestLocalVideoAsset(for asset: PHAsset) async -> AVAsset? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                continuation.resume(returning: avAsset)
            }
        }
    }
}
