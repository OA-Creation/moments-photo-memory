import MomentsCore
import SwiftUI

extension MemoryBookPageSize {
    /// The paper's name without what it suits, which has no room in the
    /// right column.
    var shortLabel: String {
        L10nTable.review.localized(labelKey).prefix { $0 != "(" && $0 != "（" }.trimmingCharacters(in: .whitespaces)
    }
}

/// A laid-out book and what its pages are drawn from.
struct AlbumBook {
    let pages: [MemoryBookPage]
    let metrics: MemoryBookLayoutMetrics
    let routeStops: [TripRouteStop]
    let sources: [String: MemoryBookImages.Source]
    /// The headings of its sections, by `AlbumPageInfo.sectionID`.
    let headings: [String: String]
    /// What the pages between the cover and the first section are called.
    let frontTitle: String
    /// A photo's day and place, for VoiceOver.
    let caption: (String) -> String
    /// The cover's crop when the person set one; nil finds it as the file does.
    var coverFocus: CoverFocus?
    /// Where the pages on screen get their photos.
    var loader: AlbumPagePainter.Loader = AlbumPagePainter.thumbnail
}

extension AlbumBook {
    func name(of spread: AlbumSpread) -> String {
        var names: [String] = []
        for index in spread.pages {
            let name = index == 0 ? String(localized: "Cover", table: "Review")
                : pages[index].album.flatMap { headings[$0.sectionID] } ?? frontTitle
            if !names.contains(name) { names.append(name) }
        }
        return names.joined(separator: " · ")
    }

    /// A page's number and words, for VoiceOver.
    func spokenPage(_ index: Int) -> String {
        let words = pages[index].text
        return words.isEmpty ? Self.pageName(index) : Self.pageName(index) + "\n" + words
    }

    static func pageName(_ index: Int) -> String { String(localized: "Page \(index + 1)", table: "Review") }

    static func numbers(of spread: AlbumSpread) -> String {
        guard let first = spread.pages.first, let last = spread.pages.last, first != last else { return pageName(spread.pages.first ?? 0) }
        return String(localized: "Pages \(first + 1)–\(last + 1)", table: "Review")
    }
}

/// Draws one page with the code that writes the PDF, from the thumbnails
/// already on this device: nothing is downloaded to look through the book.
enum AlbumPagePainter {
    typealias Loader = @Sendable (_ source: MemoryBookImages.Source, _ pixels: Int) async -> CGImage?

    static let thumbnail: Loader = { source, pixels in
        // Two sizes only, so the thumbnail cache is not filled with others.
        let edge = pixels > 320 ? 1_024 : 320
        let image = await ThumbnailCache.shared.image(for: source.thumbnail, width: edge, height: edge)
        #if os(macOS)
        return image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        return image?.cgImage
        #endif
    }

    /// Nil when cancelled.
    nonisolated static func paint(
        _ page: MemoryBookPage, isCover: Bool, metrics: MemoryBookLayoutMetrics, routeStops: [TripRouteStop],
        sources: [String: MemoryBookImages.Source], coverFocus: CoverFocus? = nil, pixelWidth: Int, loader: Loader = AlbumPagePainter.thumbnail
    ) async -> CGImage? {
        let scale = Double(pixelWidth) / metrics.pageWidth
        var images: [Int: CGImage] = [:], focuses: [Int: CoverFocus] = [:]
        for (position, piece) in page.pieces.enumerated() {
            guard case let .photo(id, fills) = piece.content, let source = sources[id] else { continue }
            let pixels = Int((max(piece.frame.width, piece.frame.height) * scale).rounded(.up))
            guard let image = await loader(source, pixels) else { continue }
            if Task.isCancelled { return nil }
            images[position] = image
            guard fills else { continue }
            if isCover, let coverFocus {
                focuses[position] = coverFocus
                continue
            }
            // The same crop as in the file.
            let box = CGSize(width: piece.frame.width, height: piece.frame.height)
            focuses[position] = await VisionLane.run { () -> CoverFocus? in
                isCover ? ChapterCoverLooks.focus(of: image) : ChapterCoverLooks.focus(of: image, filling: box)
            }
        }
        let pixelHeight = Int((metrics.pageHeight * scale).rounded())
        guard !Task.isCancelled, pixelWidth > 0, pixelHeight > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(Paper.cgColor(Paper.printPaper))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.interpolationQuality = .high
        // Top-left origin, as the layout measures.
        context.translateBy(x: 0, y: CGFloat(pixelHeight))
        context.scaleBy(x: scale, y: -scale)
        MemoryBookPDF.draw(page, images: images, focuses: focuses, metrics: metrics, routeStops: routeStops, in: context)
        return context.makeImage()
    }
}

/// One page as it will be printed. The page before stays until the new one
/// is drawn, so changing an option does not blink.
struct AlbumPageView: View {
    let book: AlbumBook
    let page: MemoryBookPage
    let isCover: Bool
    let width: CGFloat

    private struct Request: Equatable {
        let page: MemoryBookPage
        let metrics: MemoryBookLayoutMetrics
        let pixelWidth: Int
    }

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    var body: some View {
        let request = Request(page: page, metrics: book.metrics, pixelWidth: Int((width * displayScale).rounded()))
        ZStack {
            Paper.printPaper
            if let image { Image(decorative: image, scale: displayScale).resizable() }
        }
        .frame(width: width, height: width * book.metrics.pageHeight / book.metrics.pageWidth)
        .task(id: request) {
            let painted = await AlbumPagePainter.paint(
                request.page, isCover: isCover, metrics: request.metrics, routeStops: book.routeStops,
                sources: book.sources, coverFocus: book.coverFocus, pixelWidth: request.pixelWidth, loader: book.loader
            )
            if let painted, !Task.isCancelled { image = painted }
        }
    }
}

/// The shade where the two pages of a spread meet.
struct AlbumFold: View {
    let towardsRight: Bool

    var body: some View {
        LinearGradient(colors: [Paper.shadow.opacity(0.1), Paper.shadow.opacity(0)],
                       startPoint: towardsRight ? .trailing : .leading, endPoint: towardsRight ? .leading : .trailing)
            .allowsHitTesting(false)
    }
}

extension AlbumPageInfo {
    /// What can stand in for a photo of this page: the one that was here
    /// first, then the ones not in the book.
    func choices(for shown: String, spares: [String]) -> [String] {
        let first = originals[shown].map { [$0] } ?? []
        return first + spares.filter { !first.contains($0) }
    }
}
