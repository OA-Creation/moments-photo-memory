#if os(macOS)
import AppKit
private typealias PlatformFont = NSFont
private typealias PlatformFontWeight = NSFont.Weight
#elseif os(iOS)
import UIKit
private typealias PlatformFont = UIFont
private typealias PlatformFontWeight = UIFont.Weight
#endif
import CoreText
import ImageIO
import MomentsCore
import UniformTypeIdentifiers

/// A memory-book image loader may receive the print pixel size for a placed
/// photo. A nil size is used when loading the cover for its focus point.
typealias MemoryBookPDFImageLoader = @Sendable (
    String,
    (width: Int, height: Int)?
) async -> (image: CGImage?, quality: MemoryBookImages.Quality)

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

    private static func font(_ style: MemoryBookTextStyle) -> PlatformFont {
        switch style {
        case .coverTitle: return serif(28, weight: .semibold)
        case .coverDetail: return .systemFont(ofSize: 10)
        case .coverNames: return serif(14)
        case .sectionLabel: return .systemFont(ofSize: 9, weight: .semibold)
        case .dayHeading: return serif(18, weight: .medium)
        case .body: return serif(10.5)
        case .albumCaption: return serif(9)
        case .caption: return .monospacedDigitSystemFont(ofSize: 8, weight: .regular)
        case .comment: return serif(9.5)
        case .footer: return .monospacedDigitSystemFont(ofSize: 7.5, weight: .regular)
        case .voiceQuote: return italicFont(serif(10))
        }
    }

    private static func color(_ style: MemoryBookTextStyle) -> CGColor {
        switch style {
        case .coverDetail, .sectionLabel, .albumCaption, .caption, .footer: return muted
        case .voiceQuote: return Paper.cgColor(Paper.ink, opacity: 0.84)
        default: return ink
        }
    }

    private static func lineSpacing(_ style: MemoryBookTextStyle) -> CGFloat {
        switch style {
        case .body, .comment, .voiceQuote: return 3
        case .coverDetail, .coverNames: return 2
        default: return 0
        }
    }

    private static func serif(_ size: CGFloat, weight: PlatformFontWeight = .regular) -> PlatformFont {
        // design-allow: font-size 画进 A4 PDF 的固定字号，不跟系统字号走
        let base = PlatformFont.systemFont(ofSize: size, weight: weight)
        if let descriptor = base.fontDescriptor.withDesign(.serif) {
            #if os(macOS)
            if let font = NSFont(descriptor: descriptor, size: size) { return font }
            #else
            return UIFont(descriptor: descriptor, size: size)
            #endif
        }
        return base
    }

    private static func boldFont(_ base: PlatformFont) -> PlatformFont {
        #if os(macOS)
        return NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
        #else
        if let descriptor = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitBold)) {
            return UIFont(descriptor: descriptor, size: base.pointSize)
        }
        return base
        #endif
    }

    private static func italicFont(_ base: PlatformFont) -> PlatformFont {
        #if os(macOS)
        return NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        #else
        if let descriptor = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            return UIFont(descriptor: descriptor, size: base.pointSize)
        }
        return base
        #endif
    }

    /// CoreText's own colour key, which takes a CGColor.
    private static let foregroundColor = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

    static func attributed(_ text: MemoryBookText) -> NSAttributedString {
        let base = font(text.style)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing(text.style)
        paragraph.lineBreakMode = .byWordWrapping
        if text.isTrailing { paragraph.alignment = .right }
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
                attributes[.font] = boldFont(base)
            case let .author(_, isOwn):
                attributes[foregroundColor] = isOwn ? ownColor : partnerColor
            }
            result.append(NSAttributedString(string: run.string, attributes: attributes))
        }
        return result
    }

    /// How tall `text` is when wrapped at `width`, in points.
    static let measure: MemoryBookLayout.Measure = { text, width in
        height(CTFramesetterCreateWithAttributedString(attributed(text)), width: width)
    }

    /// The same heights as `measure`, for planning one book: a text is set
    /// once, and each width its page is tried at is asked for once.
    static func planningMeasure() -> MemoryBookLayout.Measure {
        let texts = SetTexts()
        return { text, width in texts.height(text, width: width) }
    }

    private final class SetTexts: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [MemoryBookText: (setter: CTFramesetter, heights: [Double: Double])] = [:]

        func height(_ text: MemoryBookText, width: Double) -> Double {
            lock.withLock {
                // Words cut to many lengths are asked for once each.
                if texts.count >= 2_000 { texts.removeAll() }
                if let known = texts[text]?.heights[width] { return known }
                let setter = texts[text]?.setter ?? CTFramesetterCreateWithAttributedString(attributed(text))
                let height = MemoryBookPDF.height(setter, width: width)
                texts[text, default: (setter, [:])].heights[width] = height
                return height
            }
        }
    }

    private static func height(_ setter: CTFramesetter, width: Double) -> Double {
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

    /// Takes a PDF's bytes to the disk and remembers the first error. Core
    /// Graphics writing to a URL itself says nothing when the disk is full,
    /// and half a file would then replace the person's older one.
    final class PDFFile {
        /// Tests fail a write after this many bytes, as a full disk does.
        @TaskLocal static var byteLimit: Int?

        private(set) var failure: POSIXError?
        private var stream: UnsafeMutablePointer<FILE>?
        private var room: Int

        init(_ url: URL) throws {
            room = Self.byteLimit ?? .max
            stream = fopen(url.path(percentEncoded: false), "wb")
            if stream == nil { throw Self.lastError() }
        }

        deinit {
            if let stream { fclose(stream) }
        }

        func consumer() -> CGDataConsumer? {
            var callbacks = CGDataConsumerCallbacks(
                putBytes: { info, bytes, count in
                    guard let info else { return 0 }
                    Unmanaged<PDFFile>.fromOpaque(info).takeUnretainedValue().put(bytes, count)
                    return count
                },
                releaseConsumer: { info in
                    if let info { Unmanaged<PDFFile>.fromOpaque(info).release() }
                }
            )
            let info = Unmanaged.passRetained(self)
            guard let consumer = CGDataConsumer(info: info.toOpaque(), cbks: &callbacks) else {
                info.release()
                return nil
            }
            return consumer
        }

        private func put(_ bytes: UnsafeRawPointer, _ count: Int) {
            guard failure == nil, let stream else { return }
            guard count <= room else { return failure = POSIXError(.ENOSPC) }
            room -= count
            if fwrite(bytes, 1, count, stream) < count { failure = Self.lastError() }
        }

        /// Everything is on the disk, or this throws.
        func finish() throws {
            guard let stream else { return }
            if failure == nil, fflush(stream) != 0 { failure = Self.lastError() }
            // Some volumes have no fsync; that is not a failed write.
            if failure == nil, fsync(fileno(stream)) != 0, ![EINVAL, ENOTSUP, EOPNOTSUPP].contains(errno) { failure = Self.lastError() }
            self.stream = nil
            if fclose(stream) != 0, failure == nil { failure = Self.lastError() }
            if let failure { throw failure }
        }

        private static func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Writes the pages to `url`, one page at a time so a big chapter never
    /// holds all its photos at once. `image` gives the prepared photo for
    /// a photo piece (see `MemoryBookImages.forPDF`), keyed by its place on the page; `page` is called after each
    /// page and throws to stop. `coverFocus` anchors the cover's crop;
    /// each cropped photo after it is anchored on its faces, or by
    /// `insideFocus` when a test gives one (a nil answer means the middle).
    /// Only the crop uses these: they are not written anywhere.
    /// Throws when any byte did not reach the disk.
    static func write(
        _ pages: [MemoryBookPage],
        title: String,
        to url: URL,
        metrics: MemoryBookLayoutMetrics = MemoryBookPDF.metrics,
        coverFocus: CoverFocus? = nil,
        insideFocus: (@Sendable (CGImage, CGSize) -> CoverFocus?)? = nil,
        routeStops: [TripRouteStop] = [],
        image: (_ id: String, _ frame: MemoryBookRect, _ fills: Bool) async -> CGImage?,
        page: (Int) async throws -> Void
    ) async throws {
        var mediaBox = CGRect(x: 0, y: 0, width: metrics.pageWidth, height: metrics.pageHeight)
        let file = try PDFFile(url)
        guard let consumer = file.consumer(), let context = CGContext(consumer: consumer, mediaBox: &mediaBox, [
            kCGPDFContextCreator: "Moments",
            kCGPDFContextTitle: title,
        ] as CFDictionary) else { throw Failure.couldNotCreate }
        var closed = false
        defer { if !closed { context.closePDF() } }
        for (index, content) in pages.enumerated() {
            try Task.checkCancellation()
            var images: [Int: CGImage] = [:]
            var focuses: [Int: CoverFocus] = [:]
            for (position, piece) in content.pieces.enumerated() {
                if case let .photo(id, fills) = piece.content {
                    let picture = await image(id, piece.frame, fills)
                    images[position] = picture
                    guard fills, let picture else { continue }
                    if index == 0 {
                        focuses[position] = coverFocus
                    } else if hidesPart(of: picture, in: piece.frame) {
                        try Task.checkCancellation()
                        let box = cgRect(piece.frame).size
                        focuses[position] = await VisionLane.run { () -> CoverFocus? in
                            if let insideFocus { return insideFocus(picture, box) }
                            return ChapterCoverLooks.focus(of: picture, filling: box)
                        }
                        try Task.checkCancellation()
                    }
                }
            }
            autoreleasepool {
                context.beginPDFPage(nil)
                context.saveGState()
                // Top-left origin, as the layout measures.
                context.translateBy(x: 0, y: mediaBox.height)
                context.scaleBy(x: 1, y: -1)
                draw(content, images: images, focuses: focuses, metrics: metrics, routeStops: routeStops, in: context)
                context.restoreGState()
                context.endPDFPage()
            }
            if let failure = file.failure { throw failure }
            try await page(index)
        }
        context.closePDF()
        closed = true
        try file.finish()
    }

    /// One page into a context whose origin is the page's top left.
    static func draw(
        _ content: MemoryBookPage,
        images: [Int: CGImage],
        focuses: [Int: CoverFocus] = [:],
        metrics: MemoryBookLayoutMetrics = MemoryBookPDF.metrics,
        routeStops: [TripRouteStop] = [],
        in context: CGContext
    ) {
        for (position, piece) in content.pieces.enumerated() {
            switch piece.content {
            case let .text(text):
                let rect = cgRect(piece.frame)
                if text.style == .voiceQuote {
                    drawVoiceQuoteRule(beside: rect, contentX: CGFloat(content.contentX), context: context)
                }
                drawText(text, in: rect, context: context)
            case let .photo(_, fills):
                let frame = cgRect(piece.frame)
                if let image = images[position] {
                    drawImage(image, in: frame, fills: fills, focus: focuses[position], context: context)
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
        guard !content.footer.left.isEmpty || !content.footer.right.isEmpty else { return }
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

    private static func drawVoiceQuoteRule(beside rect: CGRect, contentX: CGFloat, context: CGContext) {
        guard rect.minX >= contentX + 2, rect.height > 4 else { return }
        context.saveGState()
        context.setStrokeColor(Paper.cgColor(Paper.muted, opacity: 0.40)); context.setLineWidth(1.5); context.setLineCap(.round)
        context.move(to: CGPoint(x: rect.minX - 5, y: rect.minY + 1.5))
        context.addLine(to: CGPoint(x: rect.minX - 5, y: rect.maxY - 1.5))
        context.strokePath()
        context.restoreGState()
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

    private static func hidesPart(of image: CGImage, in frame: MemoryBookRect) -> Bool {
        CoverCrop.hidesPart(
            imageSize: CoverCrop.Size(width: Double(image.width), height: Double(image.height)),
            boxSize: CoverCrop.Size(width: frame.width, height: frame.height)
        )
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
    static func load(
        _ source: Source,
        photoSource: (any PhotosAssetSource)? = nil
    ) async -> (image: CGImage?, quality: Quality) {
        #if os(macOS)
        if source.original.photosLocalIdentifier != nil || source.original.bookmarkData != nil,
           let image = await PeopleImageLoader.load(
               source.original, allowDownload: false, photoSource: photoSource ?? PhotoKitAssetSource.shared
           ) {
            return (image, .original)
        }
        #endif
        if let url = source.sharedPreview, let image = decoded(url: url, maxPixelSize: 2_000) {
            return (image, .sharedPreview)
        }
        let thumbnail = await ThumbnailCache.shared.image(for: source.thumbnail, width: 1_024, height: 1_024)
        #if os(macOS)
        if let image = thumbnail?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return (image, .thumbnail)
        }
        #else
        if let image = thumbnail?.cgImage {
            return (image, .thumbnail)
        }
        #endif
        return (nil, .missing)
    }

    /// A placed photo for a printed book: the full-quality copy at `pixels`
    /// (the frame's size at 300 dpi, see `MemoryBookPrintSize`), downloaded
    /// from iCloud Photos when only an optimized copy is on this Mac. Only
    /// PhotoKit is asked; nothing is sent anywhere. When that fails, the best
    /// copy already here (`load`), and whether it is too small for the frame.
    static func loadForPrint(
        _ source: Source,
        pixels: (width: Int, height: Int),
        photoSource: any PhotosAssetSource = PhotoKitAssetSource.shared,
        fallbackImage: (@Sendable () async -> CGImage?)? = nil
    ) async -> (image: CGImage?, outcome: MemoryBookPrintSize.Outcome) {
        let needed = max(pixels.width, pixels.height)
        var full: CGImage?
        if let localIdentifier = source.original.photosLocalIdentifier {
            full = await photoSource.thumbnailImage(
                forLocalIdentifier: localIdentifier,
                targetSize: CGSize(width: pixels.width, height: pixels.height),
                networkAccessAllowed: true
            )
        } else if let bookmark = source.original.bookmarkData,
                  let resolved = try? OriginalMediaBookmark.resolve(bookmark) {
            let scoped = resolved.url.startAccessingSecurityScopedResource()
            defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
            full = decoded(url: resolved.url, maxPixelSize: needed)
        }
        if let full {
            return (full, .full)
        }
        if Task.isCancelled { return (nil, .missing) }
        // A platform-specific fallback can resolve a photo through its own
        // cache or binding before the shared local-copy path is tried.
        let fallback: CGImage?
        if let provided = await fallbackImage?() {
            fallback = provided
        } else {
            fallback = await load(source, photoSource: photoSource).image
        }
        let outcome = MemoryBookPrintSize.outcome(
            fullCopyLongEdge: nil,
            fallbackLongEdge: fallback.map { max($0.width, $0.height) },
            neededLongEdge: needed
        )
        return (fallback, outcome)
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
        autoreleasepool {
            guard image.width > 0, image.height > 0 else { return nil }
            let width = Double(image.width), height = Double(image.height)
            let fit = fills ? max(frame.width / width, frame.height / height) : min(frame.width / width, frame.height / height)
            let pixels = Int((max(width, height) * fit / 72 * 300).rounded(.up))
            guard let data = jpeg(image, maxPixelSize: max(64, pixels)) else { return nil }
            return ImageDecoding.image(from: data, decodeImmediately: false)
        }
    }

    /// The Markdown folder's pictures: 1,600 pixels on the long side.
    static let markdownPixelSize = 1_600
}

// MARK: - Year Memory Book PDF (Batch 5 R3)

/// Print page sizes supported by `MemoryBookPDF`.
enum MemoryBookPageSize: String, CaseIterable, Identifiable, Sendable {
    case a5, a4, letter
    var id: String { rawValue }
    var aspectRatio: CGFloat { CGFloat(metrics.pageWidth / metrics.pageHeight) }
    var estimatedBytesPerPhoto: Int64 { self == .a5 ? 240_000 : 420_000 }

    var metrics: MemoryBookLayoutMetrics {
        switch self {
        case .a5:
            var m = MemoryBookLayoutMetrics()
            m.pageWidth = 419.53; m.pageHeight = 595.28; m.margin = 40; m.footerHeight = 20
            m.blockSpacing = 11; m.innerSpacing = 5; m.columnGap = 14; m.commentIndent = 12
            m.singlePhotoMaxHeight = 255; m.pairPhotoMaxHeight = 150; m.coverPhotoRatio = 0.72
            m.mirrorGutter = 8; m.routeMapHeight = 165; m.dayDividerSpace = 20
            return m
        case .a4: return .a4
        case .letter:
            var m = MemoryBookLayoutMetrics()
            m.pageWidth = 612; m.pageHeight = 792; m.margin = 54
            m.singlePhotoMaxHeight = 345; m.pairPhotoMaxHeight = 200; m.coverPhotoRatio = 0.78
            return m
        }
    }

    var labelKey: String {
        switch self {
        case .a5: "A5 Book (ideal for printing)"
        case .a4: "A4 Portrait (home printing)"
        case .letter: "US Letter"
        }
    }
}

/// Which photos and sections to include in a year memory book PDF.
enum YearRecapPDFContentScope: String, CaseIterable, Identifiable, Sendable {
    case monthlyAndCollections, monthlyOnly, allWithMemories
    var id: String { rawValue }
    var labelKey: String {
        switch self {
        case .monthlyAndCollections: "Monthly highlights & collections"
        case .monthlyOnly: "Monthly highlights only"
        case .allWithMemories: "All photos with memories"
        }
    }
}

/// Centralized defaults and limits so copy or scope adjustments stay one-line edits.
struct YearRecapPDFPolicy: Equatable, Sendable {
    static let `default` = YearRecapPDFPolicy()
    static let iOSDefault = YearRecapPDFPolicy(maxTotalPhotos: MemoryBookPlan.iOSMaxPhotos)
    var defaultScope: YearRecapPDFContentScope = .monthlyAndCollections
    var defaultIncludesPartnerWriting = true, defaultIncludesFootprintsSummary = true
    var defaultPageSize: MemoryBookPageSize = .a5
    var maxPhotosPerMonth = 5, maxPhotosPerCollection = 6, maxCoverPlaces = 5
    var maxTotalPhotos: Int? = nil
}

struct YearRecapPDFOptions: Equatable, Sendable {
    var edits = AnnualAlbumEdits()
    var monthlyLimit: Int?
    var scope = YearRecapPDFPolicy.default.defaultScope
    var includesPartnerWriting = YearRecapPDFPolicy.default.defaultIncludesPartnerWriting
    var includesFootprintsSummary = YearRecapPDFPolicy.default.defaultIncludesFootprintsSummary
    var pageSize = YearRecapPDFPolicy.default.defaultPageSize
}

struct YearRecapPDFData: Sendable {
    let year: Int
    let recap: YearRecap
    let moments: [RecapMomentInput]
    let collections: [SmartCollectionResult]
    let photosByID: [String: MemoryBookPhoto]
    let sources: [String: MemoryBookImages.Source]
    let photoTimeZoneOffsets: [String: Int]
    let routeStops: [TripRouteStop]
    let myName, partnerName: String
    var selection: AnnualAlbumSelection? = nil
    /// The faces already found on this device (normalized, top-left origin).
    /// Only used to decide whether a photo may fill its page.
    var faces: [String: [CoverCrop.Rect]] = [:]
}

struct YearRecapPDFPreviewLine: Equatable, Sendable {
    let author, text: String
    let isOwn: Bool
}

struct YearRecapPDFPlan: Sendable {
    let title: String
    let document: MemoryBookDocument
    let strings: MemoryBookStrings
    let metrics: MemoryBookLayoutMetrics
    let pages: [MemoryBookPage]
    let routeStops: [TripRouteStop]
    let automaticIDs: Set<String>
    let uniquePhotoCount, previewPageNumber: Int
    let omittedPhotoCount: Int
    let estimatedBytes: Int64
    let previewMonthHeading, previewDateCaption, previewPhotoID: String?
    let previewLines: [YearRecapPDFPreviewLine]
    /// Photos of each section that are not in the book, by section.
    var spares: [String: [String]] = [:]
    /// The photos printed in another one's place, with that one.
    var standIns: [String: String] = [:]
    var pageCount: Int { pages.count }
}

extension MemoryBookPDF {
    /// Index only unambiguous translations in the bundled gazetteer.
    private static let albumTownNames: [String: String] = {
        var names: [String: String] = [:]
        for town in OfflinePlaces.shipped?.towns.towns ?? [] {
            for alias in [town.englishName, town.germanName] where !alias.isEmpty {
                for key in [alias, town.countryCode + ":" + alias] {
                    if let previous = names[key], previous != town.chineseName { names[key] = "" }
                    else { names[key] = town.chineseName }
                }
            }
        }
        return names
    }()

    /// Only disambiguate matching town names. A nearby town with a
    /// different name must never replace a person's own place label.
    static func annualPlace(_ name: String?, country: String?, latitude: Double?, longitude: Double?) -> String? {
        guard let name, let country = country?.uppercased(),
              albumTownNames[country + ":" + name] == "",
              let latitude, let longitude,
              let town = OfflinePlaces.shipped?.towns.nearest(
                  to: GeoPoint(latitude: latitude, longitude: longitude), within: OfflinePlaces.nearbyMeters
              )?.town, town.countryCode == country,
              town.englishName == name || town.germanName == name else { return name }
        return AnnualAlbum.place(name, alternative: town.chineseName)
    }

    /// Plans a year memory book using `MemoryBookLayout` so cover, footprints frontispiece,
    /// non-empty months, optional smart collections, and mirrored pagination share one PDF engine.
    static func yearRecapPlan(
        data: YearRecapPDFData, options: YearRecapPDFOptions = YearRecapPDFOptions(),
        locale: Locale = .autoupdatingCurrent, calendar: Calendar = .autoupdatingCurrent,
        policy: YearRecapPDFPolicy = .default, measure: @escaping MemoryBookLayout.Measure = MemoryBookPDF.planningMeasure()
    ) -> YearRecapPDFPlan {
        let year = data.year
        let title = String(format: localizedReview("Our %lld", locale: locale), Int64(year))
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone; gregorian.locale = locale

        let eligibleMoments = data.moments.filter(\.isEligible)
        let momentByID = Dictionary(uniqueKeysWithValues: eligibleMoments.map { ($0.id, $0) })
        let byMonth = Dictionary(grouping: eligibleMoments) { resolvedYearMonth(of: $0, calendar: gregorian)?.month ?? 0 }
        var sectionTitles: [Int: String] = [:]
        var days: [MemoryBookDay] = []
        var usedPhotoIDs: Set<String> = []

        func printed(_ id: String) -> MemoryBookPhoto? {
            guard let source = data.photosByID[id] else { return nil }
            var photo = filteredPhoto(source, includePartner: options.includesPartnerWriting)
            let moment = momentByID[id]
            photo.placeName = AnnualAlbum.place(photo.placeName, alternative: moment?.cityName)
            if let name = photo.placeName {
                let key = (moment?.countryKey.map { $0.uppercased() + ":" } ?? "") + name
                photo.placeName = AnnualAlbum.place(name, alternative: albumTownNames[key])
            }
            return photo
        }
        func addSection(id: String, heading: String, date: Date?, photoIDs: [String]) {
            let photos = photoIDs.compactMap(printed)
            guard !photos.isEmpty else { return }
            let index = sectionTitles.count + 1
            sectionTitles[index] = heading
            days.append(MemoryBookDay(id: id, date: date, number: index, photos: photos))
        }
        func monthHeading(_ card: YearRecapMonthCard) -> String {
            let s = gregorian.standaloneMonthSymbols
            return (1...s.count).contains(card.month) ? s[card.month - 1] : "\(card.month)"
        }

        let selection = data.selection ?? AnnualAlbumSelection(eligibleMoments, calendar: gregorian)
        var omittedPhotoCount = 0
        for card in data.recap.months {
            let monthMoments = (byMonth[card.month] ?? []).sorted(by: chronological)
            var pickedIDs: [String] = options.scope == .allWithMemories
                ? monthMoments.compactMap { m in data.photosByID[m.id].flatMap { filteredPhoto($0, includePartner: options.includesPartnerWriting).hasMemory ? m.id : nil } }
                : selection.picks(month: card.month, limit: options.monthlyLimit ?? policy.maxPhotosPerMonth)
            if options.scope == .allWithMemories, let cap = policy.maxTotalPhotos {
                let remaining = max(0, cap - usedPhotoIDs.count)
                if pickedIDs.count > remaining { omittedPhotoCount += pickedIDs.count - remaining; pickedIDs = Array(pickedIDs.prefix(remaining)) }
            }
            guard !pickedIDs.isEmpty else { continue }
            usedPhotoIDs.formUnion(pickedIDs)
            addSection(id: "month-\(year)-\(card.month)", heading: monthHeading(card),
                       date: gregorian.date(from: DateComponents(year: year, month: card.month, day: 1, hour: 12)), photoIDs: pickedIDs)
        }
        if days.isEmpty, options.scope == .allWithMemories {
            for card in data.recap.months {
                usedPhotoIDs.insert(card.representativePhotoID)
                addSection(id: "month-\(year)-\(card.month)", heading: monthHeading(card),
                           date: gregorian.date(from: DateComponents(year: year, month: card.month, day: 1, hour: 12)), photoIDs: [card.representativePhotoID])
            }
        }
        if options.scope == .monthlyAndCollections {
            for collection in data.collections where !collection.photoIDs.isEmpty {
                let pool = collection.photoIDs.filter { id in
                    guard !usedPhotoIDs.contains(id), let photo = data.photosByID[id] else { return false }
                    if collection.kind == .fullOfStories, !options.includesPartnerWriting {
                        return filteredPhoto(photo, includePartner: false).hasMemory
                    }
                    return true
                }
                var picked = selection.collectionPicks(pool, limit: policy.maxPhotosPerCollection)
                picked.sort { lhs, rhs in
                    switch (momentByID[lhs], momentByID[rhs]) {
                    case let (lm?, rm?): return chronological(lm, rm)
                    default: return lhs < rhs
                    }
                }
                guard !picked.isEmpty else { continue }
                usedPhotoIDs.formUnion(picked)
                addSection(id: "collection-\(collection.kind.rawValue)", heading: localizedReview(collection.copy.titleKey, locale: locale),
                           date: nil, photoIDs: picked)
            }
        }

        // Apply overrides after ranking all sections. Removing a monthly pick
        // must not bring it back in a collection or promote a replacement.
        var automaticIDs = Set(days.flatMap { $0.photos.map(\.id) })
        let recapCover = data.sources[data.recap.coverPhotoID] == nil ? nil : data.recap.coverPhotoID
        let automaticCover = options.scope == .allWithMemories
            ? recapCover ?? days.first?.photos.first?.id
            : selection.automaticCover(recap: recapCover, selected: days.flatMap { $0.photos.map(\.id) })
        if let automaticCover { automaticIDs.insert(automaticCover) }
        let edits = options.edits.available(in: Set(momentByID.keys))
        if edits.changesSelection {
            let collections = days.filter { $0.id.hasPrefix("collection-") }
            let inCollections = Set(collections.flatMap { $0.photos.map(\.id) })
            var monthly = Set(days.flatMap { $0.photos.map(\.id) }).subtracting(inCollections).union(edits.added)
            // A cover that stands in for another photo is in the book already.
            let coverStandsIn = edits.swaps.contains { original, shown in
                guard shown == edits.cover, !edits.removed.contains(original) else { return false }
                if inCollections.contains(original) {
                    return data.collections.contains { $0.photoIDs.contains(shown) && $0.photoIDs.contains(original) }
                }
                return monthly.contains(original) && byMonth.values.contains { month in
                    month.contains { $0.id == shown } && month.contains { $0.id == original }
                }
            }
            if let cover = edits.cover, !inCollections.contains(cover), !coverStandsIn { monthly.insert(cover) }
            monthly.subtract(edits.removed)
            let oldTitles = sectionTitles
            days.removeAll()
            sectionTitles.removeAll()
            for card in data.recap.months {
                let ids = (byMonth[card.month] ?? []).filter { monthly.contains($0.id) }.sorted(by: chronological).map(\.id)
                addSection(id: "month-\(year)-\(card.month)", heading: monthHeading(card),
                           date: gregorian.date(from: DateComponents(year: year, month: card.month, day: 1, hour: 12)), photoIDs: ids)
            }
            for section in collections {
                let ids = section.photos.map(\.id).filter { !edits.removed.contains($0) && !monthly.contains($0) }
                addSection(id: section.id, heading: oldTitles[section.number ?? 0] ?? "", date: nil, photoIDs: ids)
            }
        }

        let picked = Set(days.flatMap { $0.photos.map(\.id) })
        var pools: [String: Set<String>] = [:]
        for section in days {
            pools[section.id] = section.id.hasPrefix("collection-")
                ? Set(data.collections.first { section.id == "collection-\($0.kind.rawValue)" }?.photoIDs ?? [])
                : Set((byMonth[section.date.map { gregorian.component(.month, from: $0) } ?? 0] ?? []).map(\.id))
        }
        let edited = edits.applied(to: days, pools: pools, printed: printed)
        let choices = edited.choices, standIns = edited.standIns
        days = edited.sections

        let summary: YearRecapSummary
        if options.includesPartnerWriting {
            summary = data.recap.summary
        } else {
            let ownMoments = data.moments.map { m -> RecapMomentInput in
                var copy = m
                copy.hasPartnerMemory = false
                copy.partnerReplyCount = 0
                return copy
            }
            summary = YearRecapBuilder.build(year: year, from: ownMoments, couple: RecapCouplePeople(), calendar: gregorian)?.summary ?? data.recap.summary
        }
        let metrics = options.pageSize.albumMetrics
        var chapterMemories: [MemoryBookNote] = []
        if options.includesFootprintsSummary {
            var sentence = yearRecapSummarySentence(summary, locale: locale)
            if measure(MemoryBookText([.plain(sentence)], style: .body), metrics.usableContentWidth) > metrics.contentHeight {
                sentence = yearRecapSummarySentence(summary, locale: locale, includeEndpoints: false)
            }
            var lines = [
                sentence,
                String(localized: LocalizedStringResource("Countries: \(summary.countryCount) · Cities: \(summary.cityCount) · Memories: \(summary.memoryCount) · Replies: \(summary.replyCount)", table: "Review", locale: locale)),
            ]
            if !summary.cities.isEmpty {
                let places = summary.cities.prefix(12).joined(separator: ", ")
                let list = String(localized: LocalizedStringResource("Places visited: \(places)", table: "Review", locale: locale))
                if measure(MemoryBookText([.plain(list)], style: .body), metrics.usableContentWidth) <= metrics.contentHeight {
                    lines.append(list)
                }
            }
            chapterMemories.append(MemoryBookNote(text: lines.joined(separator: "\n\n"), isOwn: true, showsAuthor: false))
        }

        let document = MemoryBookDocument(
            title: title,
            startDate: gregorian.date(from: DateComponents(year: year, month: 1, day: 1, hour: 12)),
            endDate: gregorian.date(from: DateComponents(year: year, month: 12, day: 31, hour: 12)),
            placeNames: Array(summary.cities.prefix(policy.maxCoverPlaces)),
            chapterMemories: chapterMemories, days: days
        )
        let modeZone = ChapterEvidenceBuilder.modeTimeZoneOffset(of: Array(data.photoTimeZoneOffsets.values))
            .flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? calendar.timeZone
        let trimmedMy = data.myName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPartner = options.includesPartnerWriting ? data.partnerName.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let mine = trimmedMy.isEmpty ? localizedReview("Me", locale: locale) : trimmedMy
        let theirs = trimmedPartner.isEmpty ? localizedReview("Partner", locale: locale) : trimmedPartner
        let showsPartnerLine = options.includesPartnerWriting && (!trimmedPartner.isEmpty || document.hasPartnerWriting)
        let memoriesOf = showsPartnerLine
            ? String(localized: LocalizedStringResource("Memories of \(mine) and \(theirs)", table: "Review", locale: locale))
            : mine
        var strings = MemoryBookExporter.strings(
            myName: data.myName, partnerName: options.includesPartnerWriting ? data.partnerName : "",
            timeZone: modeZone, hasPartnerWriting: options.includesPartnerWriting && document.hasPartnerWriting
        )
        strings.author = { $0 ? mine : theirs }
        strings.memoriesOf = memoriesOf
        strings.beforeWeBegin = localizedReview("Year Footprints", locale: locale)
        strings.dayHeading = { [sectionTitles] number, _ in sectionTitles[number] ?? "" }
        strings.dateRange = { _, _ in String(year) }
        strings.photoCaption = { date, place in
            Self.formattedYearBookPhotoCaption(date: date, timeZone: modeZone, placeName: place, locale: locale)
        }

        let coverID = edits.cover.flatMap { data.sources[$0] == nil ? nil : $0 }
            ?? automaticCover.flatMap { edits.removed.contains($0) ? nil : $0 }
            ?? document.photos.first?.id
        // The cover's photo is in the book too.
        let inBook = picked.union(standIns.keys).union([coverID].compactMap { $0 })
        let spares = pools.mapValues { pool in
            pool.subtracting(inBook).compactMap { momentByID[$0] }
                .filter { data.photosByID[$0.id] != nil }.sorted(by: chronological).map(\.id)
        }
        let includesRouteMap = options.includesFootprintsSummary && MemoryBookCollector.hasDistinctRoute(data.routeStops)
        let captionInZone: (@Sendable (Date?, Int?, String?) -> String)?
        if data.photoTimeZoneOffsets.isEmpty {
            captionInZone = nil
        } else {
            captionInZone = { date, offset, place in
                let zone = offset.flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? modeZone
                return Self.formattedYearBookPhotoCaption(date: date, timeZone: zone, placeName: place, locale: locale)
            }
        }
        let ranks = selection.ranks, aspectRatios = data.sources.compactMapValues(\.aspectRatio)
        var weights: [String: AlbumWeight] = [:]
        for id in Set(days.flatMap { $0.photos.map(\.id) }).union(choices.originals.values.map(\.id)) {
            var weight = AlbumWeight(rank: ranks[id] ?? .max)
            if let moment = momentByID[id] {
                weight.ownFavorite = moment.isOwnFavorite
                weight.partnerFavorite = moment.isPartnerFavorite
            }
            weight.keepsWhole = metrics.cutsFace(data.faces[id], aspectRatio: aspectRatios[id])
            weights[id] = weight
        }
        let pages = MemoryBookLayout.albumPages(
            MemoryBookLayout.Input(
                document: document, strings: strings, aspectRatios: aspectRatios,
                coverPhotoID: coverID, coverFooterRight: Date.now.formatted(.dateTime.year().month(.wide).locale(locale)),
                madeWith: localizedReview("Made with Moments", locale: locale),
                photoTimeZoneOffsets: data.photoTimeZoneOffsets, photoCaptionInZone: captionInZone, includesRouteMap: includesRouteMap
            ),
            weights: weights, choices: choices, metrics: metrics, measure: measure
        )
        let uniquePhotoIDs = Set(pages.flatMap(\.photoIDs))
        let previewDay = days.first { $0.photos.contains(where: \.hasMemory) } ?? days.first
        let previewPhoto = previewDay?.photos.first(where: \.hasMemory) ?? previewDay?.photos.first
        let previewPage = previewPhoto.flatMap { p in pages.enumerated().first { $0.offset > 0 && $0.element.photoIDs.contains(p.id) }.map { $0.offset + 1 } } ?? min(2, pages.count)

        return YearRecapPDFPlan(
            title: title, document: document, strings: strings, metrics: metrics, pages: pages,
            routeStops: includesRouteMap ? data.routeStops : [], automaticIDs: automaticIDs, uniquePhotoCount: uniquePhotoIDs.count,
            previewPageNumber: previewPage, omittedPhotoCount: omittedPhotoCount,
            estimatedBytes: 80_000 + Int64(uniquePhotoIDs.count) * options.pageSize.estimatedBytesPerPhoto,
            previewMonthHeading: previewDay?.number.flatMap { sectionTitles[$0] },
            previewDateCaption: previewPhoto?.date.map { $0.formatted(.dateTime.month(.abbreviated).day().locale(locale)) },
            previewPhotoID: previewPhoto?.id ?? coverID,
            previewLines: (previewPhoto?.memories ?? []).prefix(2).map { YearRecapPDFPreviewLine(author: strings.author($0.isOwn), text: $0.text, isOwn: $0.isOwn) },
            spares: spares, standIns: standIns
        )
    }

    /// Renders a planned year memory book off the main thread via `MemoryBookPDF.write`,
    /// writing atomically so cancelling never leaves a partial file behind.
    static func exportYearRecap(
        _ plan: YearRecapPDFPlan, sources: [String: MemoryBookImages.Source], to destination: URL,
        coverFocus: CoverFocus? = nil,
        insideFocus: (@Sendable (CGImage, CGSize) -> CoverFocus?)? = nil,
        imageLoader: MemoryBookPDFImageLoader? = nil,
        progress: @escaping @Sendable (MemoryBookProgress) -> Void
    ) async throws -> MemoryBookExporter.Result {
        try Task.checkCancellation()
        let fm = FileManager.default
        let workFolder = (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true))
            ?? fm.temporaryDirectory.appending(path: "YearRecapPDF-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: workFolder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workFolder) }

        let work = workFolder.appending(path: destination.lastPathComponent)
        let total = max(plan.pages.count, 1)
        progress(MemoryBookProgress(done: 0, total: total, dayLabel: plan.title))

        let loadImage: @Sendable (String) async -> (image: CGImage?, quality: MemoryBookImages.Quality) = { id in
            if let imageLoader { return await imageLoader(id, nil) }
            guard let source = sources[id] else { return (nil, .missing) }
            return await MemoryBookImages.load(source)
        }

        var focus = coverFocus
        if focus == nil, let coverID = plan.pages.first?.photoIDs.first,
           let img = await loadImage(coverID).image {
            focus = await VisionLane.run { ChapterCoverLooks.focus(of: img) }
            try Task.checkCancellation()
        }
        var counted: Set<String> = []
        var lowQualityIDs: Set<String> = []
        // With no loader given, photos are fetched at print size (some from
        // iCloud Photos), so progress counts photos instead of pages.
        let photoTotal = imageLoader == nil ? Set(plan.pages.flatMap(\.photoIDs)).count : 0
        if photoTotal > 0 {
            progress(MemoryBookProgress(done: 0, total: photoTotal, dayLabel: plan.title, isFetchingPhotos: true))
        }
        try await write(
            plan.pages, title: plan.title, to: work, metrics: plan.metrics, coverFocus: focus, insideFocus: insideFocus, routeStops: plan.routeStops,
            image: { id, frame, fills in
                let image: CGImage?
                let lowerQuality: Bool
                if let imageLoader, let source = sources[id] {
                    let pixels = MemoryBookPrintSize.targetPixels(
                        frameWidth: frame.width, frameHeight: frame.height, aspectRatio: source.aspectRatio, fills: fills
                    )
                    let loaded = await imageLoader(id, pixels)
                    image = loaded.image
                    lowerQuality = loaded.quality == .thumbnail || loaded.quality == .missing
                } else if imageLoader == nil, let source = sources[id] {
                    let pixels = MemoryBookPrintSize.targetPixels(
                        frameWidth: frame.width, frameHeight: frame.height, aspectRatio: source.aspectRatio, fills: fills
                    )
                    let loaded = await MemoryBookImages.loadForPrint(source, pixels: pixels)
                    image = loaded.image
                    lowerQuality = MemoryBookPrintSize.isLowerQuality(loaded.outcome)
                } else {
                    let loaded = await loadImage(id)
                    image = loaded.image
                    lowerQuality = loaded.quality == .thumbnail || loaded.quality == .missing
                }
                if lowerQuality { lowQualityIDs.insert(id) }
                if counted.insert(id).inserted {
                    if photoTotal > 0 {
                        progress(MemoryBookProgress(done: min(counted.count, photoTotal), total: photoTotal, dayLabel: plan.title, isFetchingPhotos: true))
                    }
                }
                return image.flatMap { MemoryBookImages.forPDF($0, frame: frame, fills: fills) }
            },
            page: { pageIndex in
                try Task.checkCancellation()
                if photoTotal == 0 {
                    progress(MemoryBookProgress(done: pageIndex + 1, total: total, dayLabel: plan.title))
                }
            }
        )
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) { _ = try fm.replaceItemAt(destination, withItemAt: work) }
        else { try fm.moveItem(at: work, to: destination) }
        return MemoryBookExporter.Result(url: destination, thumbnailsUsed: lowQualityIDs.count)
    }

    static func yearRecapSummarySentence(_ summary: YearRecapSummary, locale: Locale = .current) -> String {
        yearRecapSummarySentence(summary, locale: locale, includeEndpoints: true)
    }

    private static func yearRecapSummarySentence(_ summary: YearRecapSummary, locale: Locale, includeEndpoints: Bool) -> String {
        let moments = summary.photoCount + summary.videoCount
        let memories = summary.memoryCount
        let cities = summary.cityCount
        if includeEndpoints, let first = summary.firstHighlightCity, let last = summary.lastHighlightCity, first != last, cities > 0 {
            if memories > 0 {
                return String(localized: LocalizedStringResource("From \(first) to \(last), \(moments) moments and \(memories) memories across \(cities) cities.", table: "Review", locale: locale))
            }
            return String(localized: LocalizedStringResource("From \(first) to \(last), \(moments) moments across \(cities) cities.", table: "Review", locale: locale))
        }
        if cities > 0 {
            if memories > 0 {
                return String(localized: LocalizedStringResource("\(moments) moments and \(memories) memories across \(cities) cities this year.", table: "Review", locale: locale))
            }
            return String(localized: LocalizedStringResource("\(moments) moments across \(cities) cities this year.", table: "Review", locale: locale))
        }
        if memories > 0 {
            return String(localized: LocalizedStringResource("\(moments) moments and \(memories) memories this year.", table: "Review", locale: locale))
        }
        return String(localized: LocalizedStringResource("\(moments) moments this year.", table: "Review", locale: locale))
    }

    private static func filteredPhoto(_ photo: MemoryBookPhoto, includePartner: Bool) -> MemoryBookPhoto {
        var copy = photo
        copy.memories = photo.memories.compactMap { memory in
            guard !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, includePartner || memory.isOwn else { return nil }
            var kept = memory
            var filteredComments: [MemoryBookComment] = []
            var parentKept = false
            for c in memory.comments where !c.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let keep = includePartner || c.isOwn
                if c.depth == 0 {
                    parentKept = keep
                    if keep { filteredComments.append(c) }
                } else if keep {
                    var reply = c
                    if !parentKept { reply.depth = 0 }
                    filteredComments.append(reply)
                }
            }
            kept.comments = filteredComments
            return kept
        }
        return copy
    }

    private static func chronological(_ l: RecapMomentInput, _ r: RecapMomentInput) -> Bool {
        if let lk = l.localDayKey, let rk = r.localDayKey, lk != rk { return lk < rk }
        switch (l.captureDate, r.captureDate) {
        case let (a?, b?) where a != b: return a < b
        case (.some, .none): return true
        case (.none, .some): return false
        default: return l.id < r.id
        }
    }

    static func resolvedYear(of m: RecapMomentInput, calendar: Calendar) -> Int? {
        resolvedYearMonth(of: m, calendar: calendar)?.year
    }

    static func resolvedYearMonth(of m: RecapMomentInput, calendar: Calendar) -> (year: Int, month: Int)? {
        if let raw = m.localDayKey, let parsed = parseGregorianDayKey(raw) {
            return (parsed.year, parsed.month)
        }
        guard let date = m.captureDate else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month], from: date)
        guard let y = parts.year, let mo = parts.month else { return nil }
        return (y, mo)
    }

    private static func parseGregorianDayKey(_ raw: String) -> (year: Int, month: Int, day: Int)? {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-", omittingEmptySubsequences: false)
        guard p.count == 3, p[0].count == 4, p[1].count == 2, p[2].count == 2,
              p.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let y = Int(p[0]), let mo = Int(p[1]), let d = Int(p[2]), y >= 1 else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        guard let date = utc.date(from: DateComponents(year: y, month: mo, day: d)) else { return nil }
        let check = utc.dateComponents([.year, .month, .day], from: date)
        return (check.year == y && check.month == mo && check.day == d) ? (y, mo, d) : nil
    }

    /// The capture-zone date without a clock time.
    static func formattedYearBookPhotoCaption(date: Date?, timeZone: TimeZone, placeName: String?, locale: Locale) -> String {
        let caption = AnnualAlbum.caption(date: date, timeZone: timeZone, placeName: placeName, locale: locale)
        return caption.isEmpty ? localizedReview("Photo", locale: locale) : caption
    }

    static func localizedReview(_ key: String, locale: Locale) -> String {
        String(localized: LocalizedStringResource(String.LocalizationValue(key), table: "Review", locale: locale))
    }
}
