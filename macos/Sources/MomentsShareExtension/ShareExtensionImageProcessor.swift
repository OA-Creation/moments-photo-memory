// high-risk: sharing: memory-bounded iOS Share Extension image downsampling, EXIF/GPS stripping and offline coarse place extraction
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import MomentsCore
import UIKit
import UniformTypeIdentifiers

/// Loads and normalizes shared images within the iOS Share Extension's ~120 MB
/// memory budget: streams from temporary file representations first, downscales
/// with `kCGImageSourceShouldCache: false` inside `autoreleasepool`, redraws
/// into opaque sRGB (`noneSkipLast` + white matte), strips all non-whitelisted
/// JPEG metadata segments fail-closed, and extracts timezone-aware capture dates
/// plus offline coarse city/town names strictly in memory.
enum ShareExtensionImageProcessor {
    struct LoadedImage: Sendable {
        let staged: ShareExtensionStagedImage
        let previewJPEG: Data?
    }

    static let maxStagedPixelSize = 2048
    static let maxPreviewPixelSize = 240
    static let stagedJPEGQuality = 0.82
    static let previewJPEGQuality = 0.75

    /// Loads `OfflineTowns.bin` from `bundle` or the containing `.app` bundle
    /// (`MomentsPhone.app/PlugIns/MomentsShareExtension.appex` -> `../../OfflineTowns.bin`).
    static func loadShippedOfflineTowns(bundle: Bundle = .main) -> OfflineTowns? {
        let candidates: [URL] = [
            bundle.url(forResource: "OfflineTowns", withExtension: "bin"),
            bundle.bundleURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("OfflineTowns.bin", isDirectory: false),
        ].compactMap { $0 }
        for url in candidates {
            if let data = try? Data(contentsOf: url), let towns = OfflineTowns(data: data) {
                return towns
            }
        }
        return nil
    }

    /// Loads a single `NSItemProvider` off the main actor. Prefers
    /// `loadFileRepresentation` (streaming a temporary file URL without pulling
    /// full raw bytes into heap RAM), falling back to `loadItem` (handling
    /// security-scoped `URL`, `Data`, and `UIImage`) and finally
    /// `loadDataRepresentation`.
    static func load(
        provider: NSItemProvider,
        needsPreview: Bool,
        towns: OfflineTowns?,
        preferredLanguage: String = Locale.preferredLanguages.first ?? "en"
    ) async -> LoadedImage? {
        if let loaded = await loadViaFileRepresentation(
            provider: provider,
            needsPreview: needsPreview,
            towns: towns,
            preferredLanguage: preferredLanguage
        ) {
            return loaded
        }
        if let loaded = await loadViaItem(
            provider: provider,
            needsPreview: needsPreview,
            towns: towns,
            preferredLanguage: preferredLanguage
        ) {
            return loaded
        }
        return await loadViaDataRepresentation(
            provider: provider,
            needsPreview: needsPreview,
            towns: towns,
            preferredLanguage: preferredLanguage
        )
    }

    private static func loadViaFileRepresentation(
        provider: NSItemProvider,
        needsPreview: Bool,
        towns: OfflineTowns?,
        preferredLanguage: String
    ) async -> LoadedImage? {
        await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                // Process synchronously inside the callback before the system
                // deletes the temporary representation file.
                let result = autoreleasepool {
                    process(fileURL: url, needsPreview: needsPreview, towns: towns, preferredLanguage: preferredLanguage)
                }
                continuation.resume(returning: result)
            }
        }
    }

    private static func loadViaItem(
        provider: NSItemProvider,
        needsPreview: Bool,
        towns: OfflineTowns?,
        preferredLanguage: String
    ) async -> LoadedImage? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
                let result: LoadedImage? = autoreleasepool {
                    if let url = item as? URL {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                        return process(fileURL: url, needsPreview: needsPreview, towns: towns, preferredLanguage: preferredLanguage)
                    }
                    if let data = item as? Data {
                        return process(data: data, needsPreview: needsPreview, towns: towns, preferredLanguage: preferredLanguage)
                    }
                    if let uiImage = item as? UIImage {
                        return process(uiImage: uiImage, needsPreview: needsPreview)
                    }
                    return nil
                }
                continuation.resume(returning: result)
            }
        }
    }

    private static func loadViaDataRepresentation(
        provider: NSItemProvider,
        needsPreview: Bool,
        towns: OfflineTowns?,
        preferredLanguage: String
    ) async -> LoadedImage? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                let result: LoadedImage? = autoreleasepool {
                    guard let data, !data.isEmpty else { return nil }
                    return process(data: data, needsPreview: needsPreview, towns: towns, preferredLanguage: preferredLanguage)
                }
                continuation.resume(returning: result)
            }
        }
    }

    static func process(
        fileURL: URL,
        needsPreview: Bool,
        towns: OfflineTowns? = nil,
        preferredLanguage: String = Locale.preferredLanguages.first ?? "en",
        fallbackTimeZone: TimeZone = .current
    ) -> LoadedImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        return process(
            source: source,
            needsPreview: needsPreview,
            towns: towns,
            preferredLanguage: preferredLanguage,
            fallbackTimeZone: fallbackTimeZone
        )
    }

    static func process(
        data: Data,
        needsPreview: Bool,
        towns: OfflineTowns? = nil,
        preferredLanguage: String = Locale.preferredLanguages.first ?? "en",
        fallbackTimeZone: TimeZone = .current
    ) -> LoadedImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        return process(
            source: source,
            needsPreview: needsPreview,
            towns: towns,
            preferredLanguage: preferredLanguage,
            fallbackTimeZone: fallbackTimeZone
        )
    }

    static func process(uiImage: UIImage, needsPreview: Bool) -> LoadedImage? {
        let stagedResult: (jpeg: Data, width: Int, height: Int)? = autoreleasepool {
            guard let normalized = renderOrientedOpaqueSRGB(uiImage: uiImage, maxPixelSize: maxStagedPixelSize),
                  let jpeg = encodeOpaqueSRGBJPEG(normalized, quality: stagedJPEGQuality) else {
                return nil
            }
            return (jpeg, normalized.width, normalized.height)
        }
        guard let stagedResult else { return nil }
        let previewJPEG: Data? = needsPreview ? autoreleasepool {
            guard let thumb = renderOrientedOpaqueSRGB(uiImage: uiImage, maxPixelSize: maxPreviewPixelSize) else {
                return nil
            }
            return encodeOpaqueSRGBJPEG(thumb, quality: previewJPEGQuality)
        } : nil
        let hash = sha256Hex(stagedResult.jpeg)
        return LoadedImage(
            staged: ShareExtensionStagedImage(
                jpegData: stagedResult.jpeg,
                captureDate: nil,
                placeName: nil,
                contentHash: hash,
                pixelWidth: stagedResult.width,
                pixelHeight: stagedResult.height
            ),
            previewJPEG: previewJPEG
        )
    }

    private static func process(
        source: CGImageSource,
        needsPreview: Bool,
        towns: OfflineTowns?,
        preferredLanguage: String,
        fallbackTimeZone: TimeZone
    ) -> LoadedImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let captureDate = extractCaptureDate(from: props, fallbackTimeZone: fallbackTimeZone)
        let placeName = extractCoarsePlaceName(from: props, towns: towns, preferredLanguage: preferredLanguage)

        // Decode, opaque-matte redraw, encode, and release the 2048px CGImage
        // inside its own autoreleasepool before allocating any preview thumbnail.
        let stagedResult: (jpeg: Data, width: Int, height: Int)? = autoreleasepool {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: maxStagedPixelSize,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let jpeg = encodeOpaqueSRGBJPEG(cg, quality: stagedJPEGQuality) else {
                return nil
            }
            return (jpeg, cg.width, cg.height)
        }
        guard let stagedResult else { return nil }

        let previewJPEG: Data? = needsPreview ? autoreleasepool {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: maxPreviewPixelSize,
            ]
            guard let thumbCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            return encodeOpaqueSRGBJPEG(thumbCG, quality: previewJPEGQuality)
        } : nil

        let hash = sha256Hex(stagedResult.jpeg)
        return LoadedImage(
            staged: ShareExtensionStagedImage(
                jpegData: stagedResult.jpeg,
                captureDate: captureDate,
                placeName: placeName,
                contentHash: hash,
                pixelWidth: stagedResult.width,
                pixelHeight: stagedResult.height
            ),
            previewJPEG: previewJPEG
        )
    }

    private static func extractCaptureDate(
        from props: [CFString: Any]?,
        fallbackTimeZone: TimeZone
    ) -> Date? {
        guard let props else { return nil }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]

        if let original = exif?[kCGImagePropertyExifDateTimeOriginal] as? String {
            let offset = exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String
                ?? exif?[kCGImagePropertyExifOffsetTime] as? String
            if let date = ShareExtensionMetadataParser.parseEXIFDate(
                dateString: original,
                offsetString: offset,
                fallbackTimeZone: fallbackTimeZone
            ) {
                return date
            }
        }
        if let digitized = exif?[kCGImagePropertyExifDateTimeDigitized] as? String {
            let offset = exif?[kCGImagePropertyExifOffsetTimeDigitized] as? String
                ?? exif?[kCGImagePropertyExifOffsetTime] as? String
            if let date = ShareExtensionMetadataParser.parseEXIFDate(
                dateString: digitized,
                offsetString: offset,
                fallbackTimeZone: fallbackTimeZone
            ) {
                return date
            }
        }
        if let tiffDate = tiff?[kCGImagePropertyTIFFDateTime] as? String {
            let offset = exif?[kCGImagePropertyExifOffsetTime] as? String
            return ShareExtensionMetadataParser.parseEXIFDate(
                dateString: tiffDate,
                offsetString: offset,
                fallbackTimeZone: fallbackTimeZone
            )
        }
        return nil
    }

    private static func extractCoarsePlaceName(
        from props: [CFString: Any]?,
        towns: OfflineTowns?,
        preferredLanguage: String
    ) -> String? {
        guard let props else { return nil }
        if let towns, let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
            let lat = (gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue
            let lon = (gps[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue
            let latRef = gps[kCGImagePropertyGPSLatitudeRef] as? String
            let lonRef = gps[kCGImagePropertyGPSLongitudeRef] as? String
            if let point = ShareExtensionMetadataParser.parseGPSCoordinate(
                latitude: lat,
                latitudeRef: latRef,
                longitude: lon,
                longitudeRef: lonRef
            ), let resolved = ShareExtensionMetadataParser.resolveCoarsePlaceName(
                point: point,
                towns: towns,
                preferredLanguage: preferredLanguage
            ) {
                return resolved
            }
        }
        if let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            for key in [kCGImagePropertyIPTCCity, kCGImagePropertyIPTCProvinceState, kCGImagePropertyIPTCCountryPrimaryLocationName] {
                if let raw = iptc[key] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
    }

    private static func renderOrientedOpaqueSRGB(uiImage: UIImage, maxPixelSize: Int) -> CGImage? {
        let size = uiImage.size
        guard size.width > 0, size.height > 0, maxPixelSize > 0 else { return nil }
        let pixelWidth = size.width * uiImage.scale
        let pixelHeight = size.height * uiImage.scale
        let longEdge = max(pixelWidth, pixelHeight)
        let scale = longEdge > CGFloat(maxPixelSize) ? CGFloat(maxPixelSize) / longEdge : 1.0
        let targetWidth = max(1, Int((pixelWidth * scale).rounded()))
        let targetHeight = max(1, Int((pixelHeight * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetWidth, height: targetHeight), format: format)
        let rendered = renderer.image { ctx in
            ctx.cgContext.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            uiImage.draw(in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        }
        return rendered.cgImage
    }

    /// Always redraws into an opaque sRGB bitmap (`noneSkipLast` + white matte)
    /// so transparent PNGs/screenshots never turn black and source ICC/EXIF/GPS
    /// metadata is stripped fail-closed.
    static func encodeOpaqueSRGBJPEG(_ image: CGImage, quality: Double) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return nil
        }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let opaqueImage = ctx.makeImage() else { return nil }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(
            dest,
            opaqueImage,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        guard CGImageDestinationFinalize(dest) else { return nil }
        return ShareExtensionJPEGScrubber.stripMetadataSegments(from: out as Data)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
