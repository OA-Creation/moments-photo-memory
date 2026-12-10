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

    private static func decoded(_ source: CGImageSource) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }
}
