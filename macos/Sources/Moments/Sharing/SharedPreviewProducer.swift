// high-risk: sharing: makes the preview file for each shared photo
import CoreGraphics
import Foundation
import ImageIO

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
}
