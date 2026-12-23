import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A chapter card opening into the chapter's page on the Mac, and closing
/// back into its place: where the paper, the photo and the page are at each
/// moment, all in window coordinates. `progress` is 0 on the shelf and 1
/// with the page open.
///
/// The paper grows from the card to the page. The photo grows from the
/// card's front print to the cover. The page hangs on the photo: as wide as
/// it and with the cover's lower edge on the photo's, so the name and dates
/// on the cover travel with it and the days follow right below.
public struct ChapterSheetPath: Equatable, Sendable {
    public let card: CGRect
    public let page: CGRect
    public let print: CGRect
    /// The cover as laid out on the page.
    public private(set) var cover: CGRect
    /// Where the photo was aimed at when it left.
    private let aimed: CGRect
    /// The cover was laid out elsewhere than aimed at, once the photo was
    /// already on its way: by how much, and how far along it was.
    private var corrections: [Correction] = []

    private struct Correction: Equatable, Sendable {
        let from: CGRect
        let to: CGRect
        let start: Double
    }

    /// The page has fully come in over the card's words by this progress.
    static let contentFade: Double = 0.35
    /// The paper has fully covered the card's own words by this progress.
    static let sheetFade: Double = 0.2

    /// Nil when there is nothing to grow from or to: a part without a size,
    /// or a card out of sight.
    public init?(card: CGRect, page: CGRect, print: CGRect, cover: CGRect) {
        for rect in [card, page, print, cover] where rect.width < 1 || rect.height < 1 { return nil }
        guard card.intersects(page), print.intersects(page) else { return nil }
        self.card = card
        self.page = page
        self.print = print
        self.cover = cover
        self.aimed = cover
    }

    public func sheet(at progress: Double) -> CGRect { Self.mix(card, page, progress) }
    public func photo(at progress: Double) -> CGRect {
        corrections.reduce(Self.mix(print, aimed, progress)) { rect, correction in
            let part = Self.mix(correction.from, correction.to, (progress - correction.start) / (1 - correction.start))
            return CGRect(
                x: rect.minX + (part.minX - correction.from.minX),
                y: rect.minY + (part.minY - correction.from.minY),
                width: rect.width + (part.width - correction.from.width),
                height: rect.height + (part.height - correction.from.height)
            )
        }
    }

    /// The cover turned out to lie at `landing`: from here on the photo makes
    /// up the difference little by little, without a jump.
    public mutating func settle(on landing: CGRect, at progress: Double) {
        guard landing != cover, landing.width >= 1, landing.height >= 1 else { return }
        corrections.append(Correction(from: cover, to: landing, start: min(max(progress, 0), 0.99)))
        cover = landing
    }

    /// The page's size, as a share of its size when open.
    public func scale(at progress: Double) -> CGFloat {
        photo(at: progress).width / cover.width
    }

    /// How far to move a page scaled around its own top left corner, which
    /// lies at `origin` when the page is open.
    public func shift(at progress: Double, origin: CGPoint) -> CGSize {
        let photo = photo(at: progress)
        let scale = scale(at: progress)
        return CGSize(
            width: photo.minX + scale * (origin.x - cover.minX) - origin.x,
            height: photo.maxY + scale * (origin.y - cover.maxY) - origin.y
        )
    }

    public func contentOpacity(at progress: Double) -> Double {
        min(max(progress / Self.contentFade, 0), 1)
    }

    public func sheetOpacity(at progress: Double) -> Double {
        min(max(progress / Self.sheetFade, 0), 1)
    }

    private static func mix(_ from: CGRect, _ to: CGRect, _ progress: Double) -> CGRect {
        let share = CGFloat(min(max(progress, 0), 1))
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * share }
        return CGRect(
            x: mix(from.minX, to.minX),
            y: mix(from.minY, to.minY),
            width: mix(from.width, to.width),
            height: mix(from.height, to.height)
        )
    }
}
