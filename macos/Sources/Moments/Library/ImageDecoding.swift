import CoreGraphics
import Foundation
import ImageIO

/// Images decoded where they are read, off the main thread, so that the
/// first time SwiftUI draws one there is nothing left to decode.
enum ImageDecoding {
    static func image(at url: URL) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(decoded)
    }

    static func image(from data: Data, decodeImmediately: Bool = true) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decodeImmediately ? decoded(source) : CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Decodes a photo from `url`, scaled so its longer side is at most
    /// `maxPixelSize` pixels with its EXIF orientation applied, without
    /// caching the full-size image.
    static func thumbnail(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCache: false,
        ] as CFDictionary)
    }

    /// Reads image metadata and, when the image has positive pixel dimensions,
    /// decodes a small transformed thumbnail from the same image source.
    static func propertiesAndThumbnail(
        at url: URL,
        maxPixelSize: Int
    ) -> (properties: [CFString: Any], pixelWidth: Int, pixelHeight: Int, thumbnail: CGImage)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return propertiesAndThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    /// Reads image metadata and decodes a small transformed thumbnail from
    /// already-loaded bytes, avoiding a second disk read when the caller also
    /// hashes the file's contents.
    static func propertiesAndThumbnail(
        from data: Data,
        maxPixelSize: Int
    ) -> (properties: [CFString: Any], pixelWidth: Int, pixelHeight: Int, thumbnail: CGImage)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return propertiesAndThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private static func propertiesAndThumbnail(
        from source: CGImageSource,
        maxPixelSize: Int
    ) -> (properties: [CFString: Any], pixelWidth: Int, pixelHeight: Int, thumbnail: CGImage)? {
        let properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard pixelWidth > 0, pixelHeight > 0,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCache: false,
              ] as CFDictionary) else {
            return nil
        }
        return (properties, pixelWidth, pixelHeight, thumbnail)
    }

    private static func decoded(_ source: CGImageSource) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }
}
