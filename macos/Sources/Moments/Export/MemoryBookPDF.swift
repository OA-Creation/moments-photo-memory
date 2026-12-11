import AppKit
import CoreText
import ImageIO
import MomentsCore
import UniformTypeIdentifiers

/// Draws a memory book's pages (laid out by `MemoryBookLayout`) into an A4
/// PDF. Text is real text, so it can be searched and copied; photos are
/// redrawn pixels, so nothing of the original files goes in.
enum MemoryBookPDF {
    static let metrics = MemoryBookLayoutMetrics.a4

    // MARK: Look

    static let ink = Paper.cgColor(Paper.ink)
    static let muted = Paper.cgColor(Paper.muted)
    /// The person on this Mac: the app's accent.
    static let ownColor = Paper.cgColor(Paper.accent)
    /// The other person: the app's partner colour.
    static let partnerColor = Paper.cgColor(Paper.partner)
    static let rule = Paper.cgColor(Paper.rule)
    static let placeholder = Paper.cgColor(Paper.well)

    private static func font(_ style: MemoryBookTextStyle) -> NSFont {
        switch style {
        case .coverTitle: return serif(28, weight: .semibold)
        case .coverDetail: return .systemFont(ofSize: 10)
        case .coverNames: return serif(14)
        case .sectionLabel: return .systemFont(ofSize: 9, weight: .semibold)
        case .dayHeading: return serif(18, weight: .medium)
        case .body: return serif(10.5)
        case .caption: return .monospacedDigitSystemFont(ofSize: 8, weight: .regular)
        case .comment: return serif(9.5)
        case .footer: return .monospacedDigitSystemFont(ofSize: 7.5, weight: .regular)
        }
    }

    private static func color(_ style: MemoryBookTextStyle) -> CGColor {
        switch style {
        case .coverDetail, .sectionLabel, .caption, .footer: return muted
        default: return ink
        }
    }

    private static func lineSpacing(_ style: MemoryBookTextStyle) -> CGFloat {
        switch style {
        case .body, .comment: return 3
        case .coverDetail, .coverNames: return 2
        default: return 0
        }
    }

    private static func serif(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        // design-allow: font-size 画进 A4 PDF 的固定字号，不跟系统字号走
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        if let descriptor = base.fontDescriptor.withDesign(.serif), let font = NSFont(descriptor: descriptor, size: size) {
            return font
        }
        return base
    }

    /// CoreText's own colour key, which takes a CGColor.
    private static let foregroundColor = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

    static func attributed(_ text: MemoryBookText) -> NSAttributedString {
        let base = font(text.style)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing(text.style)
        paragraph.lineBreakMode = .byWordWrapping
        let result = NSMutableAttributedString()
        for run in text.runs {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: base,
                foregroundColor: color(text.style),
                .paragraphStyle: paragraph,
            ]
            switch run {
            case .plain:
                break
            case .bold:
                attributes[.font] = NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
            case let .author(_, isOwn):
                attributes[foregroundColor] = isOwn ? ownColor : partnerColor
            }
            result.append(NSAttributedString(string: run.string, attributes: attributes))
        }
        return result
    }

    /// How tall `text` is when wrapped at `width`, in points.
    static let measure: MemoryBookLayout.Measure = { text, width in
        let setter = CTFramesetterCreateWithAttributedString(attributed(text))
        let size = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(location: 0, length: 0), nil,
            CGSize(width: width, height: .greatestFiniteMagnitude), nil
        )
        return Double(ceil(size.height)) + 1
    }

    // MARK: Writing

    enum Failure: Error {
        case couldNotCreate
    }

    /// Writes the pages to `url`, one page at a time so a big chapter never
    /// holds all its photos at once. `image` gives the prepared photo for
    /// a photo piece (see `MemoryBookImages.forPDF`), keyed by its place on the page; `page` is called after each
    /// page and throws to stop.
    static func write(
        _ pages: [MemoryBookPage],
        title: String,
        to url: URL,
        coverFocus: CoverFocus? = nil,
        routeStops: [TripRouteStop] = [],
        image: (_ id: String, _ frame: MemoryBookRect, _ fills: Bool) async -> CGImage?,
        page: (Int) async throws -> Void
    ) async throws {
        var mediaBox = CGRect(x: 0, y: 0, width: metrics.pageWidth, height: metrics.pageHeight)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, [
            kCGPDFContextCreator: "Moments",
            kCGPDFContextTitle: title,
        ] as CFDictionary) else { throw Failure.couldNotCreate }
        var closed = false
        defer { if !closed { context.closePDF() } }
        for (index, content) in pages.enumerated() {
            var images: [Int: CGImage] = [:]
            for (position, piece) in content.pieces.enumerated() {
                if case let .photo(id, fills) = piece.content {
                    images[position] = await image(id, piece.frame, fills)
                }
            }
            context.beginPDFPage(nil)
            context.saveGState()
            // Top-left origin, as the layout measures.
            context.translateBy(x: 0, y: mediaBox.height)
            context.scaleBy(x: 1, y: -1)
            draw(content, images: images, coverFocus: coverFocus, routeStops: routeStops, in: context)
            context.restoreGState()
            context.endPDFPage()
            try await page(index)
        }
        context.closePDF()
        closed = true
    }

    /// One page into a context whose origin is the page's top left.
    static func draw(
        _ content: MemoryBookPage,
        images: [Int: CGImage],
        coverFocus: CoverFocus? = nil,
        routeStops: [TripRouteStop] = [],
        in context: CGContext
    ) {
        for (position, piece) in content.pieces.enumerated() {
            switch piece.content {
            case let .text(text):
                drawText(text, in: cgRect(piece.frame), context: context)
            case let .photo(_, fills):
                let frame = cgRect(piece.frame)
                if let image = images[position] {
                    drawImage(image, in: frame, fills: fills, focus: fills ? coverFocus : nil, context: context)
                } else {
                    context.setFillColor(placeholder)
                    context.fill(frame)
                }
            case .divider:
                drawDivider(in: cgRect(piece.frame), context: context)
            case .routeMap:
                drawRouteMap(stops: routeStops, in: cgRect(piece.frame), context: context)
            }
        }
        // The footer: a thin rule, the chapter's name and the page number, aligned
        // to the page's mirrored binding column.
        let y = metrics.pageHeight - metrics.margin + 6
        let left = CGFloat(content.contentX)
        let width = CGFloat(content.contentWidth)
        context.setStrokeColor(rule)
        context.setLineWidth(0.5)
        context.move(to: CGPoint(x: left, y: y))
        context.addLine(to: CGPoint(x: left + width, y: y))
        context.strokePath()
        let box = CGRect(x: left, y: y + 5, width: width, height: 14)
        drawText(MemoryBookText([.plain(content.footer.left)], style: .footer), in: box, alignment: .left, context: context)
        drawText(MemoryBookText([.plain(content.footer.right)], style: .footer), in: box, alignment: .right, context: context)
    }

    private static func drawDivider(in rect: CGRect, context: CGContext) {
        let lineWidth = rect.width * 0.36
        let startX = rect.midX - lineWidth / 2
        let y = rect.midY
        context.saveGState()
        context.setStrokeColor(rule)
        context.setLineWidth(0.6)
        context.move(to: CGPoint(x: startX, y: y))
        context.addLine(to: CGPoint(x: startX + lineWidth, y: y))
        context.strokePath()
        context.restoreGState()
    }

    /// Vector journal route-map frontispiece drawn directly in CoreGraphics
    /// (zero map tiles, zero raw coordinates emitted as text).
    private static func drawRouteMap(stops: [TripRouteStop], in rect: CGRect, context: CGContext) {
        guard !stops.isEmpty, rect.width > 20, rect.height > 20 else { return }
        context.saveGState()
        let clipPath = CGPath(roundedRect: rect, cornerWidth: PaperRadius.photo, cornerHeight: PaperRadius.photo, transform: nil)
        context.addPath(clipPath)
        context.clip()

        context.setFillColor(Paper.cgColor(Paper.well))
        context.fill(rect)

        let localSize = rect.size
        context.translateBy(x: rect.minX, y: rect.minY)
        let inset = CGSize(width: 28, height: 24)
        let box = CGRect(origin: .zero, size: localSize).insetBy(dx: inset.width, dy: inset.height)
        let projection = TripRouteMap.projection(stops, in: box)
        let points: [CGPoint]
        if let projection {
            points = stops.map { projection.point(longitude: $0.longitude, latitude: $0.latitude) }
            let view = CGRect(origin: .zero, size: localSize).insetBy(dx: -4, dy: -4)
            let bounds = projection.bounds(of: view)
            let land = CGMutablePath()
            for ring in WorldOutline.shared.rings(longitudes: bounds.longitudes, latitudes: bounds.latitudes) {
                guard let first = ring.points.first else { continue }
                land.move(to: projection.point(longitude: first.x, latitude: first.y))
                for pt in ring.points.dropFirst() {
                    land.addLine(to: projection.point(longitude: pt.x, latitude: pt.y))
                }
                land.closeSubpath()
            }
            if !land.isEmpty {
                context.addPath(land)
                context.setFillColor(Paper.cgColor(Paper.raised, opacity: 0.92))
                context.fillPath()
                context.addPath(land)
                context.setStrokeColor(Paper.cgColor(Paper.rule, opacity: 0.9))
                context.setLineWidth(0.75)
                context.setLineJoin(.round)
                context.strokePath()
            }
        } else {
            points = TripRouteMap.layout(stops, in: box)
        }

        // Subtle journal paper dot grid.
        context.setFillColor(Paper.cgColor(Paper.rule, opacity: 0.6))
        for gx in stride(from: 12.0, to: Double(localSize.width), by: 16.0) {
            for gy in stride(from: 12.0, to: Double(localSize.height), by: 16.0) {
                context.fillEllipse(in: CGRect(x: gx - 0.5, y: gy - 0.5, width: 1.0, height: 1.0))
            }
        }

        // North mark in top-right corner.
        let north = CGPoint(x: localSize.width - 14, y: 15)
        context.setFillColor(Paper.cgColor(Paper.muted, opacity: 0.55))
        context.move(to: CGPoint(x: north.x, y: north.y - 6))
        context.addLine(to: CGPoint(x: north.x + 3.5, y: north.y + 4))
        context.addLine(to: CGPoint(x: north.x, y: north.y + 2))
        context.addLine(to: CGPoint(x: north.x - 3.5, y: north.y + 4))
        context.closePath()
        context.fillPath()

        // Dashed, gently curved route path joining stops in visiting order.
        if points.count > 1 {
            let route = CGMutablePath()
            route.move(to: points[0])
            for index in 1..<points.count {
                let from = points[index - 1], to = points[index]
                let mid = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
                let dx = to.x - from.x, dy = to.y - from.y
                let bend: CGFloat = index.isMultiple(of: 2) ? 0.18 : -0.18
                route.addQuadCurve(to: to, control: CGPoint(x: mid.x - dy * bend, y: mid.y + dx * bend))
            }
            context.saveGState()
            context.addPath(route)
            context.setStrokeColor(Paper.cgColor(Paper.accent, opacity: 0.85))
            context.setLineWidth(1.5)
            context.setLineCap(.round)
            context.setLineDash(phase: 0, lengths: [4, 4.5])
            context.strokePath()
            context.restoreGState()
        }

        // Stop stamps (start filled dot, intermediate rings, end pin dot).
        for (index, point) in points.enumerated() {
            if index == 0 || index == points.count - 1 {
                context.setFillColor(Paper.cgColor(Paper.accent))
                context.fillEllipse(in: CGRect(x: point.x - 4.5, y: point.y - 4.5, width: 9, height: 9))
                context.setFillColor(Paper.cgColor(Paper.raised))
                context.fillEllipse(in: CGRect(x: point.x - 1.8, y: point.y - 1.8, width: 3.6, height: 3.6))
            } else {
                let ring = CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7)
                context.setFillColor(Paper.cgColor(Paper.raised))
                context.fillEllipse(in: ring)
                context.setStrokeColor(Paper.cgColor(Paper.accent))
                context.setLineWidth(1.3)
                context.strokeEllipse(in: ring)
            }
        }

        // Collision-free stop place name labels (never coordinates).
        let labelled: Set<Int> = points.count <= 6 ? Set(points.indices) : [0, points.count - 1]
        var placed: [CGRect] = points.map { CGRect(x: $0.x - 5, y: $0.y - 5, width: 10, height: 10) }
        let order = points.count > 1 ? [0, points.count - 1] + Array(1..<(points.count - 1)) : [0]
        let maxLabelWidth = max(20.0, Double(localSize.width) - 12.0)
        for index in order where labelled.contains(index) && index < stops.count {
            let name = stops[index].name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let labelText = MemoryBookText([.plain(name)], style: .sectionLabel)
            let attr = attributed(labelText)
            let setter = CTFramesetterCreateWithAttributedString(attr)
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                setter, CFRange(location: 0, length: 0), nil,
                CGSize(width: maxLabelWidth, height: 18), nil
            )
            let labelSize = CGSize(width: ceil(suggested.width) + 2, height: ceil(suggested.height) + 1)
            let point = points[index]
            let candidates = [
                CGRect(x: point.x - labelSize.width / 2, y: point.y + 8, width: labelSize.width, height: labelSize.height),
                CGRect(x: point.x - labelSize.width / 2, y: point.y - 9 - labelSize.height, width: labelSize.width, height: labelSize.height),
                CGRect(x: point.x + 8, y: point.y - labelSize.height / 2, width: labelSize.width, height: labelSize.height),
                CGRect(x: point.x - 8 - labelSize.width, y: point.y - labelSize.height / 2, width: labelSize.width, height: labelSize.height),
            ].map { rect in
                rect.offsetBy(
                    dx: min(max(0, 6 - rect.minX), localSize.width - 6 - rect.maxX),
                    dy: min(max(0, 6 - rect.minY), localSize.height - 6 - rect.maxY)
                )
            }
            let others = placed.enumerated().filter { $0.offset != index }.map(\.element)
            guard let spot = candidates.first(where: { candidate in !others.contains { $0.intersects(candidate.insetBy(dx: -2, dy: -1)) } }) else { continue }
            placed.append(spot)
            drawText(labelText, in: spot, alignment: .center, context: context)
        }
        context.restoreGState()
    }

    private static func cgRect(_ rect: MemoryBookRect) -> CGRect {
        CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    private static func drawText(_ text: MemoryBookText, in rect: CGRect, alignment: NSTextAlignment = .natural, context: CGContext) {
        guard !text.string.isEmpty, rect.width > 0, rect.height > 0 else { return }
        let string = NSMutableAttributedString(attributedString: attributed(text))
        if alignment != .natural {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = alignment
            paragraph.lineBreakMode = .byTruncatingTail
            string.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: string.length))
        }
        let setter = CTFramesetterCreateWithAttributedString(string)
        let path = CGPath(rect: CGRect(origin: .zero, size: rect.size), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        context.saveGState()
        // CoreText draws bottom-up: flip back for the text alone.
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func drawImage(_ image: CGImage, in rect: CGRect, fills: Bool, focus: CoverFocus? = nil, context: CGContext) {
        context.saveGState()
        context.clip(to: rect)
        var target = rect
        if fills, image.width > 0, image.height > 0 {
            let resolvedFocus = focus ?? CoverFocus(x: 0.5, y: 0.5)
            let drawn = CoverCrop.drawnRect(
                imageSize: CoverCrop.Size(width: Double(image.width), height: Double(image.height)),
                boxSize: CoverCrop.Size(width: Double(rect.width), height: Double(rect.height)),
                focus: resolvedFocus
            )
            target = CGRect(
                x: rect.minX + drawn.x,
                y: rect.minY + drawn.y,
                width: drawn.width,
                height: drawn.height
            )
        }
        context.translateBy(x: target.minX, y: target.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: target.size))
        context.restoreGState()
    }
}

/// Reading photos for an export and writing them out again without any of
/// the original file's metadata (`MemoryBookImages.Source` is in
/// MemoryBookImageSource.swift, shared with the iPhone).
extension MemoryBookImages {
    enum Quality: Equatable, Sendable {
        case original
        case sharedPreview
        case thumbnail
        case missing
    }

    /// The photo at up to about 2,000 pixels, never downloading from iCloud:
    /// the original or Photos' copy, else the shared preview, else the
    /// thumbnail the app keeps.
    static func load(_ source: Source) async -> (image: CGImage?, quality: Quality) {
        if source.original.photosLocalIdentifier != nil || source.original.bookmarkData != nil,
           let image = await PeopleImageLoader.load(source.original, allowDownload: false) {
            return (image, .original)
        }
        if let url = source.sharedPreview, let image = decoded(url: url, maxPixelSize: 2_000) {
            return (image, .sharedPreview)
        }
        let thumbnail = await ThumbnailCache.shared.image(for: source.thumbnail, width: 1_024, height: 1_024)
        if let image = thumbnail?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return (image, .thumbnail)
        }
        return (nil, .missing)
    }

    static func decoded(url: URL, maxPixelSize: Int) -> CGImage? {
        ImageDecoding.thumbnail(at: url, maxPixelSize: maxPixelSize)
    }

    /// Redraws the pixels at no more than `maxPixelSize` on the long side
    /// (never larger than they are) and encodes a JPEG with no metadata:
    /// no location, camera, dates or original name.
    static func jpeg(_ image: CGImage, maxPixelSize: Int, quality: Double = 0.85) -> Data? {
        let longEdge = max(image.width, image.height)
        guard longEdge > 0 else { return nil }
        let scale = min(1, Double(maxPixelSize) / Double(longEdge))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// A photo for one frame of the PDF: at most 300 dpi for the frame,
    /// re-encoded as JPEG so the PDF stays small and carries no metadata.
    /// `fills`: the photo is cropped to fill the frame (the cover).
    static func forPDF(_ image: CGImage, frame: MemoryBookRect, fills: Bool = false) -> CGImage? {
        guard image.width > 0, image.height > 0 else { return nil }
        let width = Double(image.width), height = Double(image.height)
        let fit = fills ? max(frame.width / width, frame.height / height) : min(frame.width / width, frame.height / height)
        let pixels = Int((max(width, height) * fit / 72 * 300).rounded(.up))
        guard let data = jpeg(image, maxPixelSize: max(64, pixels)) else { return nil }
        return ImageDecoding.image(from: data, decodeImmediately: false)
    }

    /// The Markdown folder's pictures: 1,600 pixels on the long side.
    static let markdownPixelSize = 1_600
}
