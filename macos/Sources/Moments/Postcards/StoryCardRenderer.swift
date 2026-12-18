import CoreGraphics
import CoreText
import Foundation
import ImageIO
import MomentsCore
import UniformTypeIdentifiers

/// Renders a warm-paper editorial chapter story card (9:16 or 4:5) via Core Graphics and
/// strips all non-whitelisted JPEG metadata fail-closed via `SharedPreview.stripMetadataSegments`.
enum StoryCardRenderer {
    static let jpegQuality: Double = 0.88

    static func renderImage(_ model: StoryCardModel, coverImage: CGImage?, coverFocus: CoverFocus? = nil, pixelWidth: Int? = nil) -> CGImage? {
        let fullW = CGFloat(model.aspect.pixelWidth), fullH = CGFloat(model.aspect.pixelHeight)
        let outW = max(120, pixelWidth ?? model.aspect.pixelWidth)
        let scale = CGFloat(outW) / fullW
        let outH = max(120, Int((fullH * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true); ctx.setShouldAntialias(true); ctx.setShouldSmoothFonts(true)
        ctx.translateBy(x: 0, y: CGFloat(outH)); ctx.scaleBy(x: scale, y: -scale)

        ctx.setFillColor(Paper.cgColor(Paper.canvas)); ctx.fill(CGRect(x: 0, y: 0, width: fullW, height: fullH))
        let outer: CGFloat = 48, inset: CGFloat = 42
        let cardRect = CGRect(x: outer, y: outer, width: fullW - outer * 2, height: fullH - outer * 2)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 32, cornerHeight: 32, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: Paper.cgColor(Paper.shadow, opacity: 0.13))
        ctx.setFillColor(Paper.cgColor(Paper.printPaper)); ctx.addPath(cardPath); ctx.fillPath()
        ctx.restoreGState()

        let contentW = cardRect.width - inset * 2
        let hasQuote = model.quote?.isEmpty == false
        let frac: CGFloat = model.aspect == .story9x16 ? (hasQuote ? 0.62 : 0.72) : (hasQuote ? 0.54 : 0.66)
        let photoRect = CGRect(x: cardRect.minX + inset, y: cardRect.minY + inset, width: contentW, height: (cardRect.height * frac).rounded())
        drawCover(coverImage, focus: coverFocus, in: photoRect, cornerRadius: 22, in: ctx) // design-allow: corner-radius 故事卡按 1080px 固定画布排版

        var y = photoRect.maxY + 38
        y += drawText(model.title, font: serifFont(size: 52, bold: true), color: Paper.cgColor(Paper.ink), lineHeight: 62, in: CGRect(x: photoRect.minX, y: y, width: contentW, height: 132), in: ctx) + 14
        if !model.subtitle.isEmpty {
            y += drawText(model.subtitle, font: sansFont(size: 25, emphasized: false), color: Paper.cgColor(Paper.muted), lineHeight: 34, singleLine: true, in: CGRect(x: photoRect.minX, y: y, width: contentW, height: 38), in: ctx) + 28
        } else { y += 16 }

        let footerH: CGFloat = 34, footerY = cardRect.maxY - inset - footerH
        if let quote = model.quote, !quote.isEmpty, footerY - y - 24 >= 60 {
            let text = model.quoteAuthor.map { "\(quote)\n— \($0)" } ?? quote
            let used = drawText(text, font: serifFont(size: 30, bold: false), color: Paper.cgColor(Paper.ink), lineHeight: 46, in: CGRect(x: photoRect.minX + 22, y: y, width: contentW - 22, height: footerY - y - 24), in: ctx)
            ctx.setFillColor(Paper.cgColor(model.quoteIsOwn ? Paper.accent : Paper.partner))
            ctx.fill(CGRect(x: photoRect.minX, y: y + 6, width: 4, height: max(36, used - 10)))
        }
        let markRect = CGRect(x: photoRect.maxX - 170, y: footerY, width: 170, height: footerH)
        if !model.footerMeta.isEmpty {
            drawText(model.footerMeta, font: sansFont(size: 22, emphasized: false), color: Paper.cgColor(Paper.muted), singleLine: true, in: CGRect(x: photoRect.minX, y: footerY, width: max(0, markRect.minX - photoRect.minX - 16), height: footerH), in: ctx)
        }
        drawText("MOMENTS", font: sansFont(size: 20, emphasized: true), color: Paper.cgColor(Paper.muted, opacity: 0.72), alignment: .right, singleLine: true, kern: 2.8, in: markRect, in: ctx)
        return ctx.makeImage()
    }

    static func renderJPEG(_ model: StoryCardModel, coverImage: CGImage?, coverFocus: CoverFocus? = nil) -> Data? {
        guard let image = renderImage(model, coverImage: coverImage, coverFocus: coverFocus) else { return nil }
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return SharedPreview.stripMetadataSegments(from: output as Data)
    }

    private static func drawCover(_ image: CGImage?, focus: CoverFocus?, in rect: CGRect, cornerRadius: CGFloat, in ctx: CGContext) {
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)); ctx.clip()
        if let image, image.width > 0, image.height > 0 {
            let drawn = CoverCrop.drawnRect(imageSize: CoverCrop.Size(width: Double(image.width), height: Double(image.height)), boxSize: CoverCrop.Size(width: Double(rect.width), height: Double(rect.height)), focus: focus ?? CoverFocus(x: 0.5, y: 0.5))
            let target = CGRect(x: rect.minX + drawn.x, y: rect.minY + drawn.y, width: drawn.width, height: drawn.height)
            ctx.translateBy(x: target.minX, y: target.maxY); ctx.scaleBy(x: 1, y: -1); ctx.draw(image, in: CGRect(origin: .zero, size: target.size))
        } else { ctx.setFillColor(Paper.cgColor(Paper.well)); ctx.fill(rect) }
        ctx.restoreGState()
    }

    private static let installedFamilies = Set((CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? [])

    private static func serifFont(size: CGFloat, bold: Bool) -> CTFont {
        let name = installedFamilies.contains("Georgia") ? (bold ? "Georgia-Bold" : "Georgia") : "Times New Roman"
        let base = CTFontCreateWithName(name as CFString, size, nil)
        let cjk = installedFamilies.contains("Songti SC") ? "Songti SC" : (installedFamilies.contains("STSong") ? "STSong" : nil)
        guard let cjk else { return base }
        let desc = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(base), [kCTFontCascadeListAttribute: [CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: cjk] as CFDictionary)]] as CFDictionary)
        return CTFontCreateWithFontDescriptor(desc, size, nil)
    }

    private static func sansFont(size: CGFloat, emphasized: Bool) -> CTFont {
        CTFontCreateUIFontForLanguage(emphasized ? .emphasizedSystem : .system, size, nil) ?? CTFontCreateWithName("Helvetica Neue" as CFString, size, nil)
    }

    @discardableResult
    private static func drawText(_ text: String, font: CTFont, color: CGColor, lineHeight: CGFloat? = nil, alignment: CTTextAlignment = .left, singleLine: Bool = false, kern: CGFloat = 0, in rect: CGRect, in ctx: CGContext) -> CGFloat {
        guard !text.isEmpty, rect.width > 0, rect.height > 0 else { return 0 }
        var align = alignment, mode: CTLineBreakMode = singleLine ? .byTruncatingTail : .byWordWrapping, lh = lineHeight ?? 0
        let paragraph: CTParagraphStyle = withUnsafePointer(to: &align) { alignPtr in
            withUnsafePointer(to: &mode) { modePtr in
                withUnsafePointer(to: &lh) { lhPtr in
                    var settings = [CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPtr), CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: modePtr)]
                    if lineHeight != nil {
                        settings.append(CTParagraphStyleSetting(spec: .minimumLineHeight, valueSize: MemoryLayout<CGFloat>.size, value: lhPtr))
                        settings.append(CTParagraphStyleSetting(spec: .maximumLineHeight, valueSize: MemoryLayout<CGFloat>.size, value: lhPtr))
                    }
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
        }
        var attrs: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color, NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph]
        if kern != 0 { attrs[NSAttributedString.Key(kCTKernAttributeName as String)] = NSNumber(value: Double(kern)) }
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let usedH = min(rect.height, ceil(CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil, rect.size, nil).height))
        let box = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: usedH)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: CGRect(origin: .zero, size: box.size), transform: nil), nil)
        ctx.saveGState(); ctx.translateBy(x: box.minX, y: box.maxY); ctx.scaleBy(x: 1, y: -1); ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx); ctx.restoreGState()
        return usedH
    }
}
