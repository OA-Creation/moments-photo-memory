import CoreGraphics
import CoreText
import Foundation
import ImageIO
import MomentsCore
import UniformTypeIdentifiers

/// Inputs for rendering an external warm-paper share card (WeChat / iMessage / AirDrop).
struct DailyShareCardContent: Equatable, Sendable {
    var remarkText: String
    var translatedText: String? = nil
    var translationLabel: String? = nil
    /// Coarse-grained place name only (never exact coordinates or GPS).
    var placeName: String? = nil
    var dateText: String? = nil
    var authorName: String? = nil
}

/// Renders a warm-paper print-style external share card (optionally bilingual) behind
/// ``DailyCirclesFlag`` and strips all non-whitelisted JPEG metadata segments fail-closed
/// via ``SharedPreview/stripMetadataSegments(from:)``.
enum DailyShareCardRenderer {
    static let canvasWidth: Int = 1080
    static let maxPixelHeight: Int = SharedPreview.maxPixelSize
    static let jpegQuality: Double = 0.88

    struct Rendered: Equatable, Sendable {
        let jpegData: Data, pixelWidth: Int, pixelHeight: Int
    }

    private struct Layout {
        let cardRect, photoRect, remarkRect, labelRect, translationRect, footerRect: CGRect
        let dividerY: CGFloat?, totalHeight: Int
    }

    static func render(imageData: Data, content: DailyShareCardContent, dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled) -> Rendered? {
        guard dailyCirclesEnabled else { MomentsLog.notice(.sharing, "daily-share-card-refused-flag-off"); return nil }
        guard !imageData.isEmpty,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil), // design-allow: image-decode 离主线程解码照片用于重绘无 EXIF 暖纸分享卡
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              max(w, h) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixelHeight, max(w, h))
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return render(image: decoded, content: content, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    static func render(image: CGImage, content: DailyShareCardContent, dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled) -> Rendered? {
        guard dailyCirclesEnabled else { MomentsLog.notice(.sharing, "daily-share-card-refused-flag-off"); return nil }
        guard image.width > 0, image.height > 0 else { return nil }

        let remark = content.remarkText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTrans = content.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = (rawTrans?.isEmpty == false && rawTrans != remark) ? rawTrans : nil
        let label = translation != nil ? content.translationLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil
        let metaLine = [content.authorName, content.placeName, content.dateText]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }.joined(separator: " · ")

        let remarkFont = serifFont(size: 34), transFont = serifFont(size: 28)
        let labelFont = sansFont(size: 19, emphasized: true), footerFont = sansFont(size: 21, emphasized: false), markFont = sansFont(size: 19, emphasized: true)
        let layout = computeLayout(
            imageWidth: image.width, imageHeight: image.height, remark: remark, translation: translation,
            label: label, remarkFont: remarkFont, transFont: transFont, labelFont: labelFont
        )

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: canvasWidth, height: layout.totalHeight, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true); ctx.setShouldAntialias(true); ctx.setShouldSmoothFonts(true)
        ctx.translateBy(x: 0, y: CGFloat(layout.totalHeight)); ctx.scaleBy(x: 1, y: -1)

        // Warm-paper canvas (#FBF1EA) + elevated warm-white print card (#FEFEFD).
        ctx.setFillColor(Paper.cgColor(Paper.canvas))
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(canvasWidth), height: CGFloat(layout.totalHeight)))
        let cardPath = CGPath(roundedRect: layout.cardRect, cornerWidth: 28, cornerHeight: 28, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 24, color: Paper.cgColor(Paper.shadow, opacity: 0.12))
        ctx.setFillColor(Paper.cgColor(Paper.printPaper)); ctx.addPath(cardPath); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.setStrokeColor(Paper.cgColor(Paper.line, opacity: 0.55)); ctx.setLineWidth(1); ctx.addPath(cardPath); ctx.strokePath()
        ctx.restoreGState()

        drawAspectFillPhoto(image, in: layout.photoRect, cornerRadius: 20, in: ctx) // design-allow: corner-radius 分享卡按 1080px 固定画布像素排版
        if !remark.isEmpty, layout.remarkRect.height > 0 {
            drawText(remark, font: remarkFont, color: Paper.cgColor(Paper.ink), lineHeight: 52, in: layout.remarkRect, in: ctx)
        }
        if let dividerY = layout.dividerY {
            ctx.setFillColor(Paper.cgColor(Paper.line))
            ctx.fill(CGRect(x: layout.photoRect.minX, y: dividerY, width: layout.photoRect.width, height: 1.5))
        }
        if let label, layout.labelRect.height > 0 {
            drawText(label, font: labelFont, color: Paper.cgColor(Paper.muted, opacity: 0.78), singleLine: true, kern: 0.4, in: layout.labelRect, in: ctx)
        }
        if let translation, layout.translationRect.height > 0 {
            drawText(translation, font: transFont, color: Paper.cgColor(Paper.muted), lineHeight: 43, in: layout.translationRect, in: ctx)
        }

        let markRect = CGRect(x: layout.footerRect.maxX - 152, y: layout.footerRect.minY, width: 152, height: layout.footerRect.height)
        if !metaLine.isEmpty {
            let dot = CGRect(x: layout.footerRect.minX, y: layout.footerRect.midY - 4, width: 8, height: 8)
            ctx.setFillColor(Paper.cgColor(Paper.accent, opacity: 0.82)); ctx.fillEllipse(in: dot)
            let metaRect = CGRect(x: dot.maxX + 10, y: layout.footerRect.minY, width: max(0, markRect.minX - dot.maxX - 24), height: layout.footerRect.height)
            drawText(metaLine, font: footerFont, color: Paper.cgColor(Paper.muted), singleLine: true, in: metaRect, in: ctx)
        }
        drawText("MOMENTS", font: markFont, color: Paper.cgColor(Paper.muted, opacity: 0.72), alignment: .right, singleLine: true, kern: 2.6, in: markRect, in: ctx)

        guard let cardImage = ctx.makeImage(), let scrubbed = encodeMetadataFreeJPEG(cardImage) else { return nil }
        return Rendered(jpegData: scrubbed, pixelWidth: canvasWidth, pixelHeight: layout.totalHeight)
    }

    // MARK: - Layout, Encoding & Drawing

    private static func computeLayout(
        imageWidth: Int, imageHeight: Int, remark: String, translation: String?, label: String?,
        remarkFont: CTFont, transFont: CTFont, labelFont: CTFont
    ) -> Layout {
        let width = CGFloat(canvasWidth), outer: CGFloat = 44, inset: CGFloat = 36, bottomInset: CGFloat = 42
        let contentW = width - (outer + inset) * 2
        let remarkH = remark.isEmpty ? 0 : min(360, measure(remark, font: remarkFont, lineHeight: 52, width: contentW))
        let labelH: CGFloat = label != nil ? ceil(CTFontGetAscent(labelFont) + CTFontGetDescent(labelFont) + 6) : 0
        let transH = translation.map { min(260, measure($0, font: transFont, lineHeight: 43, width: contentW)) } ?? 0
        let hasText = remarkH > 0 || transH > 0, hasBoth = remarkH > 0 && transH > 0, footerH: CGFloat = 28
        let textBlockH = (hasText ? 32 + remarkH + (hasBoth ? 41.5 : 0) + (labelH > 0 ? labelH + 8 : 0) + transH + 30 : 28) + footerH
        let ratio = min(1.22, max(0.62, CGFloat(imageHeight) / CGFloat(max(1, imageWidth))))
        let photoH = min((contentW * ratio).rounded(), max(360, CGFloat(maxPixelHeight) - (outer * 2 + inset + bottomInset + textBlockH)))
        let totalHeight = min(maxPixelHeight, Int((outer * 2 + inset + photoH + textBlockH + bottomInset).rounded()))
        let cardRect = CGRect(x: outer, y: outer, width: width - outer * 2, height: CGFloat(totalHeight) - outer * 2)
        let photoRect = CGRect(x: cardRect.minX + inset, y: cardRect.minY + inset, width: contentW, height: photoH)

        var y = photoRect.maxY + (hasText ? 32 : 28)
        let remarkRect = CGRect(x: photoRect.minX, y: y, width: contentW, height: remarkH); y += remarkH
        var dividerY: CGFloat?
        if hasBoth { y += 22; dividerY = y; y += 19.5 }
        let labelRect = CGRect(x: photoRect.minX, y: y, width: contentW, height: labelH)
        if labelH > 0 { y += labelH + 8 }
        let transRect = CGRect(x: photoRect.minX, y: y, width: contentW, height: transH)
        y += transH + (hasText ? 30 : 0)
        return Layout(
            cardRect: cardRect, photoRect: photoRect, remarkRect: remarkRect, labelRect: labelRect,
            translationRect: transRect, footerRect: CGRect(x: photoRect.minX, y: y, width: contentW, height: footerH),
            dividerY: dividerY, totalHeight: totalHeight
        )
    }

    private static func encodeMetadataFreeJPEG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return SharedPreview.stripMetadataSegments(from: output as Data)
    }

    private static func drawAspectFillPhoto(_ image: CGImage, in rect: CGRect, cornerRadius: CGFloat, in ctx: CGContext) {
        let scale = max(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
        let drawW = CGFloat(image.width) * scale, drawH = CGFloat(image.height) * scale
        let drawRect = CGRect(x: rect.midX - drawW / 2, y: rect.midY - drawH / 2, width: drawW, height: drawH)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)); ctx.clip()
        ctx.translateBy(x: 0, y: drawRect.minY + drawRect.maxY); ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: drawRect)
        ctx.restoreGState()
    }

    private static let installedFamilies = Set((CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? [])

    private static func serifFont(size: CGFloat) -> CTFont {
        let base = CTFontCreateWithName((installedFamilies.contains("Georgia") ? "Georgia" : "Times New Roman") as CFString, size, nil)
        let cjk = installedFamilies.contains("Songti SC") ? "Songti SC" : (installedFamilies.contains("STSong") ? "STSong" : nil)
        guard let cjk else { return base }
        let desc = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(base),
            [kCTFontCascadeListAttribute: [CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: cjk] as CFDictionary)]] as CFDictionary
        )
        return CTFontCreateWithFontDescriptor(desc, size, nil)
    }

    private static func sansFont(size: CGFloat, emphasized: Bool) -> CTFont {
        CTFontCreateUIFontForLanguage(emphasized ? .emphasizedSystem : .system, size, nil) ?? CTFontCreateWithName("Helvetica Neue" as CFString, size, nil)
    }

    private static func attributed(
        _ text: String, font: CTFont, color: CGColor, lineHeight: CGFloat? = nil,
        alignment: CTTextAlignment = .left, singleLine: Bool = false, kern: CGFloat = 0
    ) -> NSAttributedString {
        var align = alignment, mode: CTLineBreakMode = singleLine ? .byTruncatingTail : .byWordWrapping
        var settings = [
            CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: &align),
            CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: &mode)
        ]
        var lh = lineHeight ?? 0
        if lineHeight != nil {
            settings.append(CTParagraphStyleSetting(spec: .minimumLineHeight, valueSize: MemoryLayout<CGFloat>.size, value: &lh))
            settings.append(CTParagraphStyleSetting(spec: .maximumLineHeight, valueSize: MemoryLayout<CGFloat>.size, value: &lh))
        }
        var attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): CTParagraphStyleCreate(settings, settings.count)
        ]
        if kern != 0 { attrs[NSAttributedString.Key(kCTKernAttributeName as String)] = NSNumber(value: Double(kern)) }
        return NSAttributedString(string: text, attributes: attrs)
    }

    private static func measure(_ text: String, font: CTFont, lineHeight: CGFloat, width: CGFloat) -> CGFloat {
        let setter = CTFramesetterCreateWithAttributedString(attributed(text, font: font, color: Paper.cgColor(Paper.ink), lineHeight: lineHeight))
        return ceil(CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil, CGSize(width: width, height: 2000), nil).height)
    }

    private static func drawText(
        _ text: String, font: CTFont, color: CGColor, lineHeight: CGFloat? = nil,
        alignment: CTTextAlignment = .left, singleLine: Bool = false, kern: CGFloat = 0, in rect: CGRect, in ctx: CGContext
    ) {
        guard !text.isEmpty, rect.width > 0, rect.height > 0 else { return }
        let setter = CTFramesetterCreateWithAttributedString(attributed(text, font: font, color: color, lineHeight: lineHeight, alignment: alignment, singleLine: singleLine, kern: kern))
        let box: CGRect
        if singleLine {
            let h = min(rect.height, ceil(CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil, rect.size, nil).height))
            box = CGRect(x: rect.minX, y: rect.minY + (rect.height - h) / 2, width: rect.width, height: h)
        } else {
            box = rect
        }
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: CGRect(origin: .zero, size: box.size), transform: nil), nil)
        ctx.saveGState()
        ctx.translateBy(x: box.minX, y: box.maxY); ctx.scaleBy(x: 1, y: -1); ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
