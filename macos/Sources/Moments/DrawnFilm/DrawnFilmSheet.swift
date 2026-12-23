// not-high-risk: lays out stills of drawn code; no photo is in them
import CoreGraphics
import Foundation
import MomentsCore

/// Contact sheets of a film's stills, in the order they play: left to right,
/// then down. Each is small enough to be sent.
enum DrawnFilmSheet {
    static let cellWidth = 256
    static let cellHeight = 144
    static let columns = 2
    static let rows = 3
    /// Sheets for one look.
    static let most = 8
    static var cells: Int { columns * rows }

    static func sheets(of stills: [Data]) -> [DrawnFilmPicture] {
        let images: [CGImage] = stills.compactMap { ImageDecoding.image(from: $0) }
        return stride(from: 0, to: images.count, by: cells).prefix(most).compactMap { start in
            sheet(Array(images[start..<min(images.count, start + cells)]))
        }
    }

    private static func sheet(_ images: [CGImage]) -> DrawnFilmPicture? {
        let width: Int = columns * cellWidth
        let height: Int = (images.count + columns - 1) / columns * cellHeight
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (index, image) in images.enumerated() {
            // The context counts from the bottom.
            let y: Int = height - (index / columns + 1) * cellHeight
            context.draw(image, in: CGRect(x: index % columns * cellWidth, y: y, width: cellWidth, height: cellHeight))
        }
        guard let whole = context.makeImage(), let jpeg = ChapterCoverLooks.jpeg(whole, maximumPixels: DrawnFilmPacket.maximumPixels) else { return nil }
        return DrawnFilmPicture(cleaning: jpeg)
    }
}
