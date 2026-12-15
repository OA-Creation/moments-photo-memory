import AppKit
import CoreGraphics
import CoreText
import Foundation
import MomentsCore
import QuartzCore
import SwiftUI

/// Lightweight reference snapshot of the Library's displayed sections, items,
/// bursts and section memories, published by `LibraryView` onto
/// `LibraryViewState` so the pinch canvas reads it in O(1) without copying.
@MainActor
final class LibraryPinchSnapshot {
    let sections: [LibrarySection]
    let itemByID: [String: MediaItem]
    let stackCounts: [String: Int]
    let sectionDayKeys: [String: Set<String>]
    let sectionMemories: [String: [CollectionMemory]]
    let showsPeopleStrip: Bool

    init(
        sections: [LibrarySection],
        itemByID: [String: MediaItem],
        stackCounts: [String: Int],
        sectionDayKeys: [String: Set<String>],
        sectionMemories: [String: [CollectionMemory]],
        showsPeopleStrip: Bool
    ) {
        self.sections = sections
        self.itemByID = itemByID
        self.stackCounts = stackCounts
        self.sectionDayKeys = sectionDayKeys
        self.sectionMemories = sectionMemories
        self.showsPeopleStrip = showsPeopleStrip
    }
}

/// Immutable per-pinch rendering inputs captured once when the fingers land.
@MainActor
final class LibraryPinchCanvasContext {
    let snapshot: LibraryPinchSnapshot
    let placeNotesByKey: [String: [PlaceNote]]
    let commentCounts: [String: Int]
    let memoryDrafts: [String: String]
    let selectedIDs: Set<String>
    let aiPlaceFixIDs: Set<String>
    let floatingMemoryItemID: String?
    let floatingMemoryLayoutText: String?
    let peopleEntries: [PeopleStripEntry]
    let topContentHeight: Double
    let backingScale: CGFloat
    let myName: String
    let partnerName: String
    let sectionSpecs: [LibraryPinchSectionSpec]
    let sectionDateSpans: [String: String]

    init(
        snapshot: LibraryPinchSnapshot,
        placeNotesByKey: [String: [PlaceNote]],
        commentCounts: [String: Int],
        memoryDrafts: [String: String],
        selectedIDs: Set<String>,
        aiPlaceFixIDs: Set<String>,
        floatingMemoryItemID: String?,
        floatingMemoryLayoutText: String?,
        peopleEntries: [PeopleStripEntry],
        topContentHeight: Double,
        backingScale: CGFloat,
        gridWidth: Double,
        renderer: LibraryPinchTextRenderer
    ) {
        self.snapshot = snapshot
        self.placeNotesByKey = placeNotesByKey
        self.commentCounts = commentCounts
        self.memoryDrafts = memoryDrafts
        self.selectedIDs = selectedIDs
        self.aiPlaceFixIDs = aiPlaceFixIDs
        self.floatingMemoryItemID = floatingMemoryItemID
        self.floatingMemoryLayoutText = floatingMemoryLayoutText
        self.peopleEntries = peopleEntries
        self.topContentHeight = topContentHeight
        self.backingScale = max(backingScale, 1)
        self.myName = UserDefaults.standard.string(forKey: AuthorNames.myNameKey) ?? ""
        self.partnerName = UserDefaults.standard.string(forKey: AuthorNames.partnerNameKey) ?? ""

        let calendar: Calendar = .current
        let locale: Locale = .autoupdatingCurrent
        var specs: [LibraryPinchSectionSpec] = []
        specs.reserveCapacity(snapshot.sections.count)
        var spans: [String: String] = [:]
        spans.reserveCapacity(snapshot.sections.count)

        for section in snapshot.sections {
            let memories = snapshot.sectionMemories[section.id] ?? []
            let headerHeight = renderer.measureSectionHeaderHeight(
                memories: memories,
                gridWidth: gridWidth,
                myName: self.myName,
                partnerName: self.partnerName
            )
            specs.append(LibraryPinchSectionSpec(photoCount: section.itemIDs.count, headerHeight: headerHeight))
        }
        self.sectionSpecs = specs
        // Date spans are computed lazily only for headers actually placed in
        // the local window; keep the map ready for caching.
        _ = calendar
        _ = locale
        self.sectionDateSpans = spans
    }

    func item(section: Int, index: Int) -> MediaItem? {
        guard snapshot.sections.indices.contains(section) else { return nil }
        let ids = snapshot.sections[section].itemIDs
        guard ids.indices.contains(index) else { return nil }
        return snapshot.itemByID[ids[index]]
    }

    func dateSpan(for section: LibrarySection) -> String {
        let calendar: Calendar = .current
        let dayKeys = snapshot.sectionDayKeys[section.id] ?? []
        let photoDays: [Date] = [dayKeys.min(), dayKeys.max()].compactMap { key in
            key.flatMap { TripEdits.dayStart($0, calendar: calendar) }
        }
        if let days = ChapterDays(start: nil, end: nil, photoDays: photoDays, calendar: calendar) {
            return ChapterDateRange.text(days, locale: .autoupdatingCurrent)
        }
        guard let start = section.startDate else { return String(localized: "Undated") }
        return ChapterDateRange.text(from: start, to: section.endDate ?? start, locale: .autoupdatingCurrent, calendar: calendar)
    }
}

/// Renders and caches crisp Retina Core Graphics textures for print footers,
/// section headers, badges, and selection marks so the CALayer pinch canvas
/// matches `LibraryPhotoCell` and `LibrarySectionView` with zero SwiftUI cost.
@MainActor
final class LibraryPinchTextRenderer {
    private static let maxFooterCacheEntries = 160
    private static let maxHeaderCacheEntries = 32

    let sectionTitleFont: NSFont
    let serifBodyFont: NSFont
    let captionFont: NSFont
    let badgeFont: NSFont

    let sectionTitleLineHeight: CGFloat
    let serifBodyLineHeight: CGFloat
    let captionLineHeight: CGFloat

    private let inkColor: NSColor
    private let mutedColor: NSColor
    private let placeholderColor: NSColor
    private let accentColor: NSColor
    private let printPaperColor: NSColor
    private let wellCGColor: CGColor
    private let ruleCGColor: CGColor
    private let shadowBadgeCGColor: CGColor
    private let truncatingParagraph: NSParagraphStyle
    private let placeholderMemoryText: NSAttributedString

    private var symbolScale: CGFloat = 0
    private var selectCirclePrint: CGImage?
    private var selectCheckPrint: CGImage?
    private var selectCheckCompact: CGImage?
    private var videoBadgeImage: CGImage?
    private var liveBadgeImage: CGImage?
    private var bookIconImage: NSImage?
    private var quoteIconImage: NSImage?
    private var sparklesIconImage: NSImage?

    private var footerCache: [FooterCacheKey: CGImage] = [:]
    private var headerCache: [HeaderCacheKey: CGImage] = [:]
    private var stackBadgeCache: [StackBadgeKey: CGImage] = [:]

    private struct FooterCacheKey: Hashable {
        let itemID: String
        let widthBucket: Int
        let scaleBucket: Int
    }

    private struct HeaderCacheKey: Hashable {
        let sectionID: String
        let widthBucket: Int
        let scaleBucket: Int
    }

    private struct StackBadgeKey: Hashable {
        let count: Int
        let isCompact: Bool
        let scaleBucket: Int
    }

    init() {
        let bodyBase = NSFont.preferredFont(forTextStyle: .body)
        let serifBodyDesc = bodyBase.fontDescriptor.withDesign(.serif) ?? bodyBase.fontDescriptor
        self.serifBodyFont = NSFont(descriptor: serifBodyDesc, size: bodyBase.pointSize) ?? bodyBase

        let titleBase = NSFont.preferredFont(forTextStyle: .title2)
        let titleWeighted = titleBase.fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.medium]
        ])
        let titleSerif = titleWeighted.withDesign(.serif) ?? titleWeighted
        // Matches PaperType.title on macOS (21 pt medium serif).
        self.sectionTitleFont = NSFont(descriptor: titleSerif, size: 21) ?? titleBase

        self.captionFont = NSFont.preferredFont(forTextStyle: .caption1)

        let caption2 = NSFont.preferredFont(forTextStyle: .caption2)
        let badgeWeighted = caption2.fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold],
            .featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector
            ]]
        ])
        self.badgeFont = NSFont(descriptor: badgeWeighted, size: caption2.pointSize) ?? caption2

        self.sectionTitleLineHeight = Self.lineHeight(of: sectionTitleFont)
        self.serifBodyLineHeight = Self.lineHeight(of: serifBodyFont)
        self.captionLineHeight = Self.lineHeight(of: captionFont)

        self.inkColor = NSColor(cgColor: Paper.cgColor(Paper.ink)) ?? NSColor(Paper.ink)
        self.mutedColor = NSColor(cgColor: Paper.cgColor(Paper.muted)) ?? NSColor(Paper.muted)
        self.placeholderColor = NSColor(cgColor: Paper.cgColor(Paper.muted, opacity: 0.65)) ?? NSColor(Paper.muted)
        self.accentColor = NSColor(cgColor: Paper.cgColor(Paper.accent)) ?? NSColor(Paper.accent)
        self.printPaperColor = NSColor(cgColor: Paper.cgColor(Paper.printPaper)) ?? NSColor(Paper.printPaper)
        self.wellCGColor = Paper.cgColor(Paper.well)
        self.ruleCGColor = Paper.cgColor(Paper.rule)
        self.shadowBadgeCGColor = Paper.cgColor(Paper.shadow, opacity: 0.58)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        self.truncatingParagraph = para
        self.placeholderMemoryText = NSAttributedString(
            string: String(localized: "Write a memory…"),
            attributes: [
                .font: self.serifBodyFont,
                .foregroundColor: self.placeholderColor,
                .paragraphStyle: para
            ]
        )
    }

    /// Pre-warms shared SF Symbol bitmaps at the window's backing scale so the
    /// first pinch starts with zero cold symbol/font initialization lag.
    func warmUp(scale: CGFloat) {
        ensureSymbols(for: scale)
    }

    func clearSessionCaches() {
        footerCache.removeAll(keepingCapacity: false)
        headerCache.removeAll(keepingCapacity: false)
    }

    // MARK: Shared symbol bitmaps

    func selectMarkImage(isSelected: Bool, isCompact: Bool, scale: CGFloat) -> CGImage? {
        ensureSymbols(for: scale)
        if isCompact {
            return isSelected ? selectCheckCompact : nil
        }
        return isSelected ? selectCheckPrint : selectCirclePrint
    }

    func mediaKindImage(kind: MediaKind, scale: CGFloat) -> CGImage? {
        ensureSymbols(for: scale)
        switch kind {
        case .video: return videoBadgeImage
        case .live: return liveBadgeImage
        case .photo: return nil
        }
    }

    func stackBadgeImage(count: Int, isCompact: Bool, scale: CGFloat) -> (image: CGImage, size: CGSize)? {
        let key = StackBadgeKey(count: count, isCompact: isCompact, scaleBucket: Int((scale * 2).rounded()))
        let hPad: CGFloat = isCompact ? 5 : 7
        let vPad: CGFloat = 2
        let text = NSAttributedString(string: "\(count)", attributes: [
            .font: badgeFont,
            .foregroundColor: printPaperColor
        ])
        let textSize = text.size()
        let iconSide: CGFloat = isCompact ? 0 : ceil(badgeFont.pointSize) + 2
        let iconGap: CGFloat = isCompact ? 0 : 3
        let width = ceil(hPad * 2 + iconSide + iconGap + textSize.width)
        let height = ceil(vPad * 2 + max(textSize.height, iconSide))
        let size = CGSize(width: width, height: height)
        if let cached = stackBadgeCache[key] {
            return (cached, size)
        }
        guard let image = renderBitmap(size: size, scale: scale, draw: { ctx in
            let rect = CGRect(origin: .zero, size: size)
            let radius = height / 2
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(shadowBadgeCGColor)
            ctx.fillPath()

            var cursorX = hPad
            if !isCompact, let symbol = NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(textStyle: .caption2)
                    .applying(.init(paletteColors: [printPaperColor]))) {
                let iconRect = CGRect(x: cursorX, y: (height - iconSide) / 2, width: iconSide, height: iconSide)
                symbol.draw(in: iconRect)
                cursorX += iconSide + iconGap
            }
            let textY = (height - textSize.height) / 2
            text.draw(at: CGPoint(x: cursorX, y: textY))
        }) else { return nil }
        if stackBadgeCache.count >= 64 { stackBadgeCache.removeAll() }
        stackBadgeCache[key] = image
        return (image, size)
    }

    private func ensureSymbols(for scale: CGFloat) {
        let resolved = max(scale, 1)
        guard abs(resolved - symbolScale) > 0.01 else { return }
        symbolScale = resolved
        let shadowPalette = NSColor(cgColor: Paper.cgColor(Paper.shadow, opacity: 0.45)) ?? mutedColor
        let dropColor = NSColor(cgColor: Paper.cgColor(Paper.shadow, opacity: 0.35)) ?? mutedColor
        let mediaDrop = NSColor(cgColor: Paper.cgColor(Paper.shadow, opacity: 0.40)) ?? mutedColor

        selectCirclePrint = renderSymbol(
            name: "circle",
            textStyle: .title3,
            palette: [printPaperColor, shadowPalette],
            shadowColor: dropColor,
            shadowRadius: 2,
            box: CGSize(width: 22, height: 22),
            scale: resolved
        )
        selectCheckPrint = renderSymbol(
            name: "checkmark.circle.fill",
            textStyle: .title3,
            palette: [printPaperColor, shadowPalette],
            shadowColor: dropColor,
            shadowRadius: 2,
            box: CGSize(width: 22, height: 22),
            scale: resolved
        )
        selectCheckCompact = renderSymbol(
            name: "checkmark.circle.fill",
            textStyle: .body,
            palette: [printPaperColor, shadowPalette],
            shadowColor: dropColor,
            shadowRadius: 2,
            box: CGSize(width: 18, height: 18),
            scale: resolved
        )
        videoBadgeImage = renderSymbol(
            name: "video.fill",
            textStyle: .caption1,
            palette: [printPaperColor],
            shadowColor: mediaDrop,
            shadowRadius: 2,
            box: CGSize(width: 18, height: 14),
            scale: resolved
        )
        liveBadgeImage = renderSymbol(
            name: "livephoto",
            textStyle: .caption1,
            palette: [printPaperColor],
            shadowColor: mediaDrop,
            shadowRadius: 2,
            box: CGSize(width: 16, height: 16),
            scale: resolved
        )
        bookIconImage = NSImage(systemSymbolName: "book.pages", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(textStyle: .caption1)
                .applying(.init(paletteColors: [mutedColor])))
        quoteIconImage = NSImage(systemSymbolName: "text.quote", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(textStyle: .caption1)
                .applying(.init(paletteColors: [accentColor])))
        sparklesIconImage = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(textStyle: .caption1)
                .applying(.init(paletteColors: [mutedColor])))
    }

    private func renderSymbol(
        name: String,
        textStyle: NSFont.TextStyle,
        palette: [NSColor],
        shadowColor: NSColor,
        shadowRadius: CGFloat,
        box: CGSize,
        scale: CGFloat
    ) -> CGImage? {
        let config = NSImage.SymbolConfiguration(textStyle: textStyle)
            .applying(NSImage.SymbolConfiguration(paletteColors: palette))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        let drawSize = symbol.size
        let total = CGSize(width: max(box.width, drawSize.width + 6), height: max(box.height, drawSize.height + 6))
        return renderBitmap(size: total, scale: scale) { ctx in
            ctx.setShadow(offset: .zero, blur: shadowRadius, color: shadowColor.cgColor)
            let rect = CGRect(
                x: (total.width - drawSize.width) / 2,
                y: (total.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            symbol.draw(in: rect)
        }
    }

    // MARK: Section header measurement & drawing

    func measureSectionHeaderHeight(
        memories: [CollectionMemory],
        gridWidth: Double,
        myName: String,
        partnerName: String
    ) -> Double {
        let titleHeight = Double(sectionTitleLineHeight)
        let bottomPad: Double = 12
        guard !memories.isEmpty else {
            return titleHeight + bottomPad
        }
        var total = titleHeight + 12 // VStack(spacing: 12)
        let maxW = max(CGFloat(gridWidth) - 80, 120)
        for (index, memory) in memories.enumerated() {
            if index > 0 { total += 4 } // VStack(spacing: 4)
            let h = measuredWrappedHeight(
                text: memory.text,
                font: serifBodyFont,
                width: maxW,
                maxLines: nil
            )
            total += Double(max(h, serifBodyLineHeight))
        }
        return total + bottomPad
    }

    func renderSectionHeader(
        section: LibrarySection,
        width: Double,
        height: Double,
        context: LibraryPinchCanvasContext
    ) -> CGImage? {
        let w = max(ceil(width), 1)
        let h = max(ceil(height), 1)
        let key = HeaderCacheKey(
            sectionID: section.id,
            widthBucket: Int(w),
            scaleBucket: Int((context.backingScale * 2).rounded())
        )
        if let cached = headerCache[key] { return cached }
        ensureSymbols(for: context.backingScale)

        let titleAttr = NSAttributedString(string: section.title, attributes: [
            .font: sectionTitleFont,
            .foregroundColor: inkColor
        ])
        let spanText = context.dateSpan(for: section)
        let spanAttr = NSAttributedString(string: spanText, attributes: [
            .font: captionFont,
            .foregroundColor: mutedColor
        ])
        let countsText = TripText.counts(section.media)
        let countsAttr = NSAttributedString(string: countsText, attributes: [
            .font: captionFont,
            .foregroundColor: mutedColor
        ])
        let isChapter = section.id.hasPrefix("trip:") && section.id != "trip:unassigned"
        let memories = context.snapshot.sectionMemories[section.id] ?? []

        guard let image = renderBitmap(size: CGSize(width: w, height: h), scale: context.backingScale, draw: { _ in
            let titleSize = titleAttr.size()
            let spanSize = spanAttr.size()
            let countsSize = countsAttr.size()
            let countsX = max(0, w - countsSize.width)
            let maxTitleWidth = max(40, countsX - 16)

            let titleRect = CGRect(x: 0, y: 0, width: min(ceil(titleSize.width), maxTitleWidth), height: sectionTitleLineHeight)
            titleAttr.draw(with: titleRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])

            // Baseline align caption items with the 21 pt serif title.
            let baselineY = sectionTitleFont.ascender
            let captionY = max(0, baselineY - captionFont.ascender)
            var cursorX = titleRect.maxX + 10
            if cursorX + 20 < countsX {
                let availSpan = max(0, countsX - cursorX - (isChapter ? 36 : 12))
                if availSpan > 12 {
                    let spanRect = CGRect(x: cursorX, y: captionY, width: min(ceil(spanSize.width), availSpan), height: captionLineHeight)
                    spanAttr.draw(with: spanRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                    cursorX = spanRect.maxX + 10
                }
            }
            if isChapter, let book = bookIconImage, cursorX + 18 < countsX {
                let iconSize = book.size
                let iconRect = CGRect(
                    x: cursorX,
                    y: captionY + (captionLineHeight - iconSize.height) / 2,
                    width: iconSize.width,
                    height: iconSize.height
                )
                book.draw(in: iconRect)
            }
            countsAttr.draw(at: CGPoint(x: countsX, y: captionY))

            if !memories.isEmpty {
                var y = sectionTitleLineHeight + 12
                for memory in memories {
                    let author = AuthorNames.label(
                        isOwn: AuthorNames.isLocal(memory.authorAccountID),
                        myName: context.myName,
                        partnerName: context.partnerName
                    )
                    let scopeLabel: String = switch memory.scope {
                    case .trip: "\(author) · \(String(localized: "Whole trip"))"
                    case .day, .photo: "\(author) · \(memory.scopeKey)"
                    }
                    let combined = NSMutableAttributedString(string: memory.text, attributes: [
                        .font: serifBodyFont,
                        .foregroundColor: inkColor
                    ])
                    combined.append(NSAttributedString(string: "  — \(scopeLabel)", attributes: [
                        .font: captionFont,
                        .foregroundColor: accentColor
                    ]))
                    let lineRect = CGRect(x: 0, y: y, width: w, height: max(0, h - 12 - y))
                    let used = combined.boundingRect(with: CGSize(width: w, height: 400), options: [.usesLineFragmentOrigin, .usesFontLeading])
                    combined.draw(with: lineRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                    y += ceil(max(used.height, serifBodyLineHeight)) + 4
                }
            }
        }) else { return nil }

        if headerCache.count >= Self.maxHeaderCacheEntries { headerCache.removeAll() }
        headerCache[key] = image
        return image
    }

    // MARK: Print footer measurement & drawing

    private struct FooterParts {
        let placeName: String?
        let timeText: String?
        let originalPlace: String?
        let hasAIPlaceFix: Bool
        let hasPlaceQuote: Bool
        let ownMemory: Memory?
        let ownDraft: String
        let ownHasRevisions: Bool
        let ownCommentCount: Int
        let isFloatingOwn: Bool
        let floatingLayoutText: String?
        let others: [Memory]
        let showsNames: Bool
    }

    private func footerParts(for item: MediaItem, context: LibraryPinchCanvasContext) -> FooterParts {
        let name = item.namedPlace
        let captureDate = item.effectiveCaptureDate
        let timeText = captureDate.map { PhotoDateEditor.timeText($0, in: item.captureTimeZone) }

        let overrideName = item.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let originalPlace: String? = if let overrideName, !overrideName.isEmpty,
            let original = item.place.flatMap(PlaceDisplayName.resolvedName(of:)),
            original != overrideName {
            original
        } else {
            nil
        }
        let hasAIPlaceFix = originalPlace != nil && !context.aiPlaceFixIDs.isEmpty && context.aiPlaceFixIDs.contains(item.id)
        let hasPlaceQuote: Bool = if let name, !context.placeNotesByKey.isEmpty {
            !(context.placeNotesByKey[PlaceNote.key(for: name)] ?? []).isEmpty
        } else {
            false
        }

        let allMemories = item.memories
        let own: Memory? = if allMemories.isEmpty {
            nil
        } else if allMemories.count == 1, allMemories[0].isOwn {
            allMemories[0]
        } else {
            allMemories.filter(\.isOwn).max { $0.updatedAt < $1.updatedAt }
        }
        let ownID = own?.id
        let others: [Memory] = if allMemories.isEmpty || (allMemories.count == 1 && allMemories[0].isOwn) {
            []
        } else {
            allMemories
                .filter { $0.id != ownID && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        }
        let ownDraft = GridMemoryLine.displayedText(itemID: item.id, storedText: own?.text, drafts: context.memoryDrafts)
        let ownHasRevisions = own.map { !$0.revisions.isEmpty } ?? false
        let ownCommentCount = own.flatMap { context.commentCounts[$0.id] } ?? 0
        let isFloating = context.floatingMemoryItemID == item.id
        let showsNames = others.contains { !$0.isOwn }

        return FooterParts(
            placeName: name,
            timeText: timeText,
            originalPlace: originalPlace,
            hasAIPlaceFix: hasAIPlaceFix,
            hasPlaceQuote: hasPlaceQuote,
            ownMemory: own,
            ownDraft: ownDraft,
            ownHasRevisions: ownHasRevisions,
            ownCommentCount: ownCommentCount,
            isFloatingOwn: isFloating,
            floatingLayoutText: isFloating ? context.floatingMemoryLayoutText : nil,
            others: others,
            showsNames: showsNames
        )
    }

    /// Measures the exact print footer height below the mat (`PhotoPlaceLine`
    /// + `10 pt` spacing + `PhotoMemories` / `PinchPrintFooter`), using an O(1)
    /// math fast path whenever there is no multiline memory text.
    func measureFooterHeight(item: MediaItem, width: Double, context: LibraryPinchCanvasContext) -> Double {
        let parts = footerParts(for: item, context: context)
        let cardWidth = max(CGFloat(width), 20)
        let hasPlaceLine = parts.placeName != nil || parts.timeText != nil
        var height: CGFloat = 0

        if hasPlaceLine {
            let placeH = parts.originalPlace != nil ? (captionLineHeight + 2) : captionLineHeight
            height += placeH + 10 // outer VStack(spacing: 10)
        }

        let ownSizedText = parts.isFloatingOwn ? (parts.floatingLayoutText ?? parts.ownDraft) : parts.ownDraft
        let ownTextHeight: CGFloat
        if ownSizedText.isEmpty {
            ownTextHeight = serifBodyLineHeight
        } else {
            ownTextHeight = measuredWrappedHeight(
                text: ownSizedText,
                font: serifBodyFont,
                width: cardWidth,
                maxLines: MemoryEditor.gridLines
            )
        }
        let ownLineTotal = ownTextHeight + 8 // .padding(.vertical, 4)

        if parts.others.isEmpty {
            if parts.ownHasRevisions { height += captionLineHeight + 2 }
            height += ownLineTotal
            if parts.ownCommentCount > 0 { height += 2 + captionLineHeight }
        } else {
            for memory in parts.others {
                let hasByline = parts.showsNames || !memory.revisions.isEmpty
                if hasByline { height += captionLineHeight + 2 }
                let textH = measuredWrappedHeight(
                    text: memory.text,
                    font: serifBodyFont,
                    width: cardWidth,
                    maxLines: MemoryEditor.gridLines
                )
                height += textH
                if let count = context.commentCounts[memory.id], count > 0 {
                    height += 2 + captionLineHeight
                }
                height += 8 // VStack(spacing: 8) between blocks
            }
            if parts.showsNames || parts.ownHasRevisions { height += captionLineHeight + 2 }
            height += ownLineTotal
            if parts.ownCommentCount > 0 { height += 2 + captionLineHeight }
        }

        return Double(ceil(height))
    }

    /// Renders a print card's footer to a Retina `CGImage`, cached per pinch.
    func renderFooter(item: MediaItem, width: Double, height: Double, context: LibraryPinchCanvasContext) -> CGImage? {
        let w = max(ceil(width), 1)
        let h = max(ceil(height), 1)
        let key = FooterCacheKey(
            itemID: item.id,
            widthBucket: Int(w),
            scaleBucket: Int((context.backingScale * 2).rounded())
        )
        if let cached = footerCache[key] { return cached }
        ensureSymbols(for: context.backingScale)

        let parts = footerParts(for: item, context: context)
        guard let image = renderBitmap(size: CGSize(width: w, height: h), scale: context.backingScale, draw: { ctx in
            var y: CGFloat = 0

            // 1. Place + Time + optional correction badge + quote icon
            if parts.placeName != nil || parts.timeText != nil {
                let lineH = parts.originalPlace != nil ? (captionLineHeight + 2) : captionLineHeight
                drawPlaceLine(parts: parts, y: y, width: w, lineHeight: lineH, ctx: ctx)
                y += lineH + 10
            }

            // 2. Partner memories (rare)
            if !parts.others.isEmpty {
                for memory in parts.others {
                    let hasByline = parts.showsNames || !memory.revisions.isEmpty
                    if hasByline {
                        let author = parts.showsNames
                            ? AuthorNames.label(isOwn: memory.isOwn, myName: context.myName, partnerName: context.partnerName)
                            : ""
                        drawByline(
                            showsName: parts.showsNames,
                            name: author,
                            hasRevisions: !memory.revisions.isEmpty,
                            y: y,
                            width: w
                        )
                        y += captionLineHeight + 2
                    }
                    let textH = measuredWrappedHeight(
                        text: memory.text,
                        font: serifBodyFont,
                        width: w,
                        maxLines: MemoryEditor.gridLines
                    )
                    drawSerifText(memory.text, color: inkColor, rect: CGRect(x: 0, y: y, width: w, height: textH))
                    y += textH
                    if let count = context.commentCounts[memory.id], count > 0 {
                        y += 2
                        drawReplyCount(count, y: y, width: w)
                        y += captionLineHeight
                    }
                    y += 8
                }
            }

            // 3. Own memory section
            let hasOwnByline = parts.showsNames || parts.ownHasRevisions
            if hasOwnByline {
                let myLabel = parts.showsNames
                    ? AuthorNames.label(isOwn: true, myName: context.myName, partnerName: context.partnerName)
                    : ""
                drawByline(
                    showsName: parts.showsNames,
                    name: myLabel,
                    hasRevisions: parts.ownHasRevisions,
                    y: y,
                    width: w
                )
                y += captionLineHeight + 2
            }

            let ownSized = parts.isFloatingOwn ? (parts.floatingLayoutText ?? parts.ownDraft) : parts.ownDraft
            let ownTextH: CGFloat = ownSized.isEmpty
                ? serifBodyLineHeight
                : measuredWrappedHeight(text: ownSized, font: serifBodyFont, width: w, maxLines: MemoryEditor.gridLines)
            let ownBlockH = ownTextH + 8

            if !parts.isFloatingOwn {
                if parts.ownDraft.isEmpty {
                    placeholderMemoryText.draw(
                        with: CGRect(x: 0, y: y + 4, width: w, height: serifBodyLineHeight),
                        options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
                    )
                } else {
                    drawSerifText(
                        parts.ownDraft,
                        color: inkColor,
                        rect: CGRect(x: 0, y: y + 4, width: w, height: ownTextH)
                    )
                }
                ctx.setFillColor(ruleCGColor)
                ctx.fill(CGRect(x: 0, y: y + ownBlockH - 1, width: w, height: 1))
            }
            y += ownBlockH

            if parts.ownCommentCount > 0 {
                y += 2
                drawReplyCount(parts.ownCommentCount, y: y, width: w)
            }
        }) else { return nil }

        if footerCache.count >= Self.maxFooterCacheEntries { footerCache.removeAll() }
        footerCache[key] = image
        return image
    }

    private func drawPlaceLine(parts: FooterParts, y: CGFloat, width: CGFloat, lineHeight: CGFloat, ctx: CGContext) {
        var cursorX: CGFloat = 0
        let textY = y + (lineHeight - captionLineHeight) / 2

        let timeAttr: NSAttributedString? = parts.timeText.map {
            NSAttributedString(string: $0, attributes: [.font: captionFont, .foregroundColor: mutedColor])
        }
        let timeWidth = timeAttr.map { ceil($0.size().width) } ?? 0
        let quoteWidth: CGFloat = parts.hasPlaceQuote ? 16 : 0
        let trailingReserve = (timeWidth > 0 ? timeWidth + 6 : 0) + (quoteWidth > 0 ? quoteWidth + 6 : 0)

        if let name = parts.placeName {
            let maxNameW = max(24, width - trailingReserve)
            let nameAttr = NSAttributedString(string: name, attributes: [
                .font: captionFont,
                .foregroundColor: inkColor
            ])
            let measuredW = min(ceil(nameAttr.size().width), maxNameW)
            nameAttr.draw(
                with: CGRect(x: cursorX, y: textY, width: measuredW, height: captionLineHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
            cursorX += measuredW + 6
        }

        if let timeAttr, cursorX + 12 < width {
            let avail = min(timeWidth, max(0, width - cursorX))
            timeAttr.draw(
                with: CGRect(x: cursorX, y: textY, width: avail, height: captionLineHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
            cursorX += avail + 6
        }

        if let original = parts.originalPlace, cursorX + 24 < width {
            let badgeText = parts.hasAIPlaceFix
                ? String(localized: "AI · was \(original)")
                : String(localized: "Corrected, was \(original)")
            let badgeAttr = NSAttributedString(string: badgeText, attributes: [
                .font: captionFont,
                .foregroundColor: mutedColor
            ])
            let maxBadgeW = max(0, width - cursorX - (parts.hasPlaceQuote ? quoteWidth + 6 : 0))
            let pillW = min(ceil(badgeAttr.size().width) + 12, maxBadgeW)
            if pillW > 18 {
                let pillRect = CGRect(x: cursorX, y: y, width: pillW, height: lineHeight)
                let radius = lineHeight / 2
                ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.setFillColor(wellCGColor)
                ctx.fillPath()
                badgeAttr.draw(
                    with: CGRect(x: cursorX + 6, y: textY, width: pillW - 12, height: captionLineHeight),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
                )
                cursorX += pillW + 6
            }
        }

        if parts.hasPlaceQuote, let quote = quoteIconImage, cursorX + 10 <= width {
            let sz = quote.size
            quote.draw(in: CGRect(x: cursorX, y: y + (lineHeight - sz.height) / 2, width: sz.width, height: sz.height))
        }
    }

    private func drawByline(showsName: Bool, name: String, hasRevisions: Bool, y: CGFloat, width: CGFloat) {
        var cursorX: CGFloat = 0
        if showsName, !name.isEmpty {
            let attr = NSAttributedString(string: name, attributes: [
                .font: captionFont,
                .foregroundColor: accentColor
            ])
            let w = min(ceil(attr.size().width), width)
            attr.draw(with: CGRect(x: cursorX, y: y, width: w, height: captionLineHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            cursorX += w + 8
        }
        if hasRevisions, cursorX < width {
            let attr = NSAttributedString(string: String(localized: "Earlier versions"), attributes: [
                .font: captionFont,
                .foregroundColor: accentColor
            ])
            attr.draw(with: CGRect(x: cursorX, y: y, width: width - cursorX, height: captionLineHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    private func drawReplyCount(_ count: Int, y: CGFloat, width: CGFloat) {
        let attr = NSAttributedString(string: String(localized: "\(count) replies"), attributes: [
            .font: captionFont,
            .foregroundColor: accentColor
        ])
        attr.draw(with: CGRect(x: 0, y: y, width: width, height: captionLineHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawSerifText(_ text: String, color: NSColor, rect: CGRect) {
        let attr = NSAttributedString(string: text, attributes: [
            .font: serifBodyFont,
            .foregroundColor: color,
            .paragraphStyle: truncatingParagraph
        ])
        attr.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
    }

    // MARK: People strip texture (only rendered when reachedTop == true)

    func renderPeopleStrip(
        entries: [PeopleStripEntry],
        width: Double,
        height: Double,
        scale: CGFloat
    ) -> CGImage? {
        guard !entries.isEmpty, width > 10, height > 10 else { return nil }
        let w = ceil(width)
        let h = ceil(height)
        return renderBitmap(size: CGSize(width: w, height: h), scale: scale) { ctx in
            let itemWidth: CGFloat = 64
            let spacing: CGFloat = 16
            let faceSize: CGFloat = 48
            let topOffset: CGFloat = max(2, h - 76)
            var x: CGFloat = 2
            let firstUnnamedIndex = entries.firstIndex(where: { $0.personID == nil })

            for (index, entry) in entries.enumerated() {
                if index == firstUnnamedIndex, index > 0 {
                    ctx.setFillColor(ruleCGColor)
                    ctx.fill(CGRect(x: x, y: topOffset + 6, width: 1, height: faceSize - 12))
                    x += 1 + spacing
                }
                guard x < w else { break }
                let circleRect = CGRect(x: x + (itemWidth - faceSize) / 2, y: topOffset, width: faceSize, height: faceSize)
                ctx.saveGState()
                ctx.addEllipse(in: circleRect)
                ctx.clip()
                if let faceID = entry.cover?.id,
                   let faceImage = FaceCropView.cachedImage(for: faceID) {
                    faceImage.draw(in: circleRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                } else {
                    ctx.setFillColor(wellCGColor)
                    ctx.fill(circleRect)
                }
                ctx.restoreGState()

                ctx.setStrokeColor(Paper.cgColor(Paper.printPaper, opacity: 0.7))
                ctx.setLineWidth(1)
                ctx.strokeEllipse(in: circleRect.insetBy(dx: 0.5, dy: 0.5))

                let label = entry.name ?? String(localized: "Who is this?")
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineBreakMode = .byTruncatingTail
                let nameAttr = NSAttributedString(string: label, attributes: [
                    .font: captionFont,
                    .foregroundColor: entry.name != nil ? inkColor : mutedColor,
                    .paragraphStyle: paragraph
                ])
                nameAttr.draw(
                    with: CGRect(x: x, y: circleRect.maxY + 6, width: itemWidth, height: captionLineHeight),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
                )
                x += itemWidth + spacing
            }
        }
    }

    // MARK: Bitmap & text metrics helpers

    private func measuredWrappedHeight(text: String, font: NSFont, width: CGFloat, maxLines: Int?) -> CGFloat {
        let single = Self.lineHeight(of: font)
        guard !text.isEmpty else { return single }
        // Fast path: short single-line text without newlines skips CoreText measurement.
        if !text.contains("\n"), text.count <= 12 {
            return single
        }
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let maxHeight = maxLines.map { CGFloat($0) * single + 2 } ?? 2_000
        let rect = attr.boundingRect(
            with: CGSize(width: max(width, 20), height: maxHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let clamped = min(ceil(rect.height), maxLines.map { CGFloat($0) * single } ?? ceil(rect.height))
        return max(single, clamped)
    }

    private static func lineHeight(of font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    private func renderBitmap(size: CGSize, scale: CGFloat, draw: (CGContext) -> Void) -> CGImage? {
        let safeScale = max(scale, 1)
        let pixelW = max(1, Int(ceil(size.width * safeScale)))
        let pixelH = max(1, Int(ceil(size.height * safeScale)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pixelH))
        ctx.scaleBy(x: safeScale, y: -safeScale)

        let nsContext = NSGraphicsContext(cgContext: ctx, flipped: true)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = nsContext
        defer { NSGraphicsContext.current = previous }

        draw(ctx)
        return ctx.makeImage()
    }
}

/// Pooled CALayer tree for one photo tile in either compact (square photo) or
/// print (white mat, two-layer warm shadow, 4:3 rounded photo, footer) mode.
@MainActor
private final class LibraryPinchTileLayer {
    private static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "transform": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull(),
        "contents": NSNull(),
        "cornerRadius": NSNull(),
        "borderWidth": NSNull(),
        "borderColor": NSNull(),
        "shadowPath": NSNull(),
        "shadowOpacity": NSNull(),
        "backgroundColor": NSNull()
    ]

    let rootLayer = CALayer()
    private let ambientShadowLayer = CALayer()
    private let matLayer = CALayer()
    private let photoLayer = CALayer()
    private let selectionFrameLayer = CALayer()
    private let selectMarkLayer = CALayer()
    private let mediaBadgeLayer = CALayer()
    private let stackBadgeLayer = CALayer()
    private let footerLayer = CALayer()
    private var stackBack2: CALayer?
    private var stackBack1: CALayer?

    var placement: LibraryPinchTilePlacement?
    var itemID: String = ""
    var needsFooterRender = false

    init() {
        rootLayer.isGeometryFlipped = true
        rootLayer.actions = Self.disabledActions

        ambientShadowLayer.actions = Self.disabledActions
        ambientShadowLayer.shadowColor = Paper.cgColor(Paper.shadow)
        ambientShadowLayer.shadowOpacity = 0.10
        ambientShadowLayer.shadowRadius = 8
        // Quartz bottom-up Y on macOS: negative height casts downward.
        ambientShadowLayer.shadowOffset = CGSize(width: 0, height: -5)
        ambientShadowLayer.isHidden = true
        rootLayer.addSublayer(ambientShadowLayer)

        matLayer.isGeometryFlipped = true
        matLayer.actions = Self.disabledActions
        matLayer.shadowColor = Paper.cgColor(Paper.shadow)
        matLayer.shadowRadius = 1
        matLayer.shadowOffset = CGSize(width: 0, height: -1)
        rootLayer.addSublayer(matLayer)

        photoLayer.actions = Self.disabledActions
        photoLayer.cornerRadius = PaperRadius.photo
        photoLayer.cornerCurve = .continuous
        photoLayer.masksToBounds = true
        photoLayer.contentsGravity = .resizeAspectFill
        photoLayer.backgroundColor = Paper.cgColor(Paper.well)
        matLayer.addSublayer(photoLayer)

        selectionFrameLayer.actions = Self.disabledActions
        selectionFrameLayer.borderColor = Paper.cgColor(Paper.accent)
        selectionFrameLayer.borderWidth = 3
        selectionFrameLayer.cornerCurve = .continuous
        selectionFrameLayer.isHidden = true
        matLayer.addSublayer(selectionFrameLayer)

        selectMarkLayer.actions = Self.disabledActions
        selectMarkLayer.contentsGravity = .center
        selectMarkLayer.isHidden = true
        matLayer.addSublayer(selectMarkLayer)

        mediaBadgeLayer.actions = Self.disabledActions
        mediaBadgeLayer.contentsGravity = .center
        mediaBadgeLayer.isHidden = true
        matLayer.addSublayer(mediaBadgeLayer)

        stackBadgeLayer.actions = Self.disabledActions
        stackBadgeLayer.contentsGravity = .center
        stackBadgeLayer.isHidden = true
        matLayer.addSublayer(stackBadgeLayer)

        footerLayer.actions = Self.disabledActions
        footerLayer.contentsGravity = .topLeft
        footerLayer.isHidden = true
        rootLayer.addSublayer(footerLayer)
    }

    func configure(
        placement: LibraryPinchTilePlacement,
        item: MediaItem,
        isCompact: Bool,
        isSelected: Bool,
        stackCount: Int,
        context: LibraryPinchCanvasContext,
        renderer: LibraryPinchTextRenderer,
        renderFooterImmediately: Bool
    ) {
        self.placement = placement
        self.itemID = item.id

        let thumb = placement.thumbnailFrame
        let fullHeight = placement.footerFrame.isEmpty
            ? thumb.height
            : (placement.footerFrame.maxY - thumb.minY)
        rootLayer.frame = CGRect(x: thumb.minX, y: thumb.minY, width: thumb.width, height: fullHeight)
        rootLayer.isHidden = false

        let matBounds = CGRect(origin: .zero, size: thumb.size)
        matLayer.frame = matBounds

        if isCompact {
            ambientShadowLayer.isHidden = true
            matLayer.backgroundColor = nil
            matLayer.shadowOpacity = 0
            matLayer.shadowPath = nil
            photoLayer.frame = matBounds
            selectionFrameLayer.cornerRadius = PaperRadius.photo
        } else {
            let shadowPath = CGPath(rect: matBounds, transform: nil)
            ambientShadowLayer.frame = matBounds
            ambientShadowLayer.shadowPath = shadowPath
            ambientShadowLayer.isHidden = false

            matLayer.backgroundColor = Paper.cgColor(Paper.printPaper)
            matLayer.shadowOpacity = 0.08
            matLayer.shadowPath = shadowPath
            let mat = CGFloat(LibraryPinchWindowLayout.printMat)
            photoLayer.frame = matBounds.insetBy(dx: mat, dy: mat)
            selectionFrameLayer.cornerRadius = 0
        }

        // Pull highest-resolution thumbnail already in RAM (zero disk I/O / decode).
        if let image = ThumbnailCache.shared.bestCachedImage(for: item.id)
            ?? ThumbnailCache.shared.cachedImage(for: item.id, width: isCompact ? 280 : 560, height: isCompact ? 280 : 420) {
            photoLayer.contents = Self.cgImage(from: image)
        } else {
            photoLayer.contents = nil
        }

        configureStackedPaper(stackCount: stackCount, isCompact: isCompact, matBounds: matBounds)

        if isSelected {
            selectionFrameLayer.frame = matBounds
            selectionFrameLayer.isHidden = false
        } else {
            selectionFrameLayer.isHidden = true
        }

        if let mark = renderer.selectMarkImage(isSelected: isSelected, isCompact: isCompact, scale: context.backingScale) {
            let pad: CGFloat = isCompact ? 6 : 11
            let side: CGFloat = isCompact ? 18 : 22
            selectMarkLayer.frame = CGRect(x: pad, y: pad, width: side, height: side)
            selectMarkLayer.contentsScale = context.backingScale
            selectMarkLayer.contents = mark
            selectMarkLayer.isHidden = false
        } else {
            selectMarkLayer.isHidden = true
        }

        if item.kind != .photo, let badge = renderer.mediaKindImage(kind: item.kind, scale: context.backingScale) {
            let pad: CGFloat = isCompact ? 7 : 12
            let w: CGFloat = item.kind == .video ? 18 : 16
            let h: CGFloat = item.kind == .video ? 14 : 16
            mediaBadgeLayer.frame = CGRect(x: pad, y: matBounds.height - pad - h, width: w, height: h)
            mediaBadgeLayer.contentsScale = context.backingScale
            mediaBadgeLayer.contents = badge
            mediaBadgeLayer.isHidden = false
        } else {
            mediaBadgeLayer.isHidden = true
        }

        if stackCount > 1, let badge = renderer.stackBadgeImage(count: stackCount, isCompact: isCompact, scale: context.backingScale) {
            let pad: CGFloat = isCompact ? 5 : 13
            stackBadgeLayer.frame = CGRect(
                x: matBounds.width - pad - badge.size.width,
                y: matBounds.height - pad - badge.size.height,
                width: badge.size.width,
                height: badge.size.height
            )
            stackBadgeLayer.contentsScale = context.backingScale
            stackBadgeLayer.contents = badge.image
            stackBadgeLayer.isHidden = false
        } else {
            stackBadgeLayer.isHidden = true
        }

        if !isCompact, !placement.footerFrame.isEmpty {
            let localFooter = CGRect(
                x: 0,
                y: placement.footerFrame.minY - thumb.minY,
                width: placement.footerFrame.width,
                height: placement.footerFrame.height
            )
            footerLayer.frame = localFooter
            footerLayer.contentsScale = context.backingScale
            footerLayer.isHidden = false
            if renderFooterImmediately {
                footerLayer.contents = renderer.renderFooter(
                    item: item,
                    width: Double(localFooter.width),
                    height: Double(localFooter.height),
                    context: context
                )
                needsFooterRender = false
            } else {
                footerLayer.contents = nil
                needsFooterRender = true
            }
        } else {
            footerLayer.isHidden = true
            footerLayer.contents = nil
            needsFooterRender = false
        }
    }

    func renderDeferredFooterIfNeeded(context: LibraryPinchCanvasContext, renderer: LibraryPinchTextRenderer) {
        guard needsFooterRender,
              let placement,
              let item = context.snapshot.itemByID[itemID] else { return }
        footerLayer.contents = renderer.renderFooter(
            item: item,
            width: Double(placement.footerFrame.width),
            height: Double(placement.footerFrame.height),
            context: context
        )
        needsFooterRender = false
    }

    func hide() {
        rootLayer.isHidden = true
        needsFooterRender = false
    }

    func releaseBitmaps() {
        photoLayer.contents = nil
        footerLayer.contents = nil
        needsFooterRender = false
        placement = nil
        itemID = ""
    }

    private func configureStackedPaper(stackCount: Int, isCompact: Bool, matBounds: CGRect) {
        guard stackCount > 1 else {
            stackBack2?.isHidden = true
            stackBack1?.isHidden = true
            return
        }
        let back2 = stackBack2 ?? makeStackSheetLayer(tone: Paper.well)
        let back1 = stackBack1 ?? makeStackSheetLayer(tone: Paper.raised)
        if stackBack2 == nil {
            stackBack2 = back2
            rootLayer.insertSublayer(back2, at: 0)
        }
        if stackBack1 == nil {
            stackBack1 = back1
            rootLayer.insertSublayer(back1, above: back2)
        }
        applyStackSheet(back2, level: 2, isCompact: isCompact, matBounds: matBounds)
        applyStackSheet(back1, level: 1, isCompact: isCompact, matBounds: matBounds)
    }

    private func makeStackSheetLayer(tone: Color) -> CALayer {
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.backgroundColor = Paper.cgColor(tone)
        layer.borderColor = Paper.cgColor(Paper.shadow, opacity: 0.13)
        layer.borderWidth = 0.75
        layer.cornerCurve = .continuous
        layer.shadowColor = Paper.cgColor(Paper.shadow)
        layer.shadowOpacity = 0.14
        layer.shadowOffset = CGSize(width: 0, height: -0.5)
        return layer
    }

    private func applyStackSheet(_ layer: CALayer, level: CGFloat, isCompact: Bool, matBounds: CGRect) {
        let inset = (isCompact ? 5 : 9) * level
        let lift = (isCompact ? 3 : 5) * level
        let rect = CGRect(
            x: inset,
            y: -lift,
            width: max(2, matBounds.width - inset * 2),
            height: matBounds.height
        )
        let radius: CGFloat = isCompact ? PaperRadius.photo : PaperRadius.mark
        layer.frame = rect
        layer.cornerRadius = radius
        layer.shadowRadius = isCompact ? 1 : 2
        layer.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: rect.size), cornerWidth: radius, cornerHeight: radius, transform: nil)
        layer.isHidden = false
    }

    private static func cgImage(from image: NSImage) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}

/// One column tier's pure CALayer canvas sheet (active or outgoing crossfade).
@MainActor
private final class LibraryPinchTierSheet {
    private static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "transform": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull(),
        "contents": NSNull()
    ]

    /// Wrapper holding group opacity so print mats never bleed through photos
    /// while crossfading between tiers.
    let wrapperLayer = CALayer()
    private let contentLayer = CALayer()
    private var activeTiles: [LibraryPinchTileLayer] = []
    private var spareTiles: [LibraryPinchTileLayer] = []
    private var activeHeaders: [CALayer] = []
    private var spareHeaders: [CALayer] = []
    private let topStripLayer = CALayer()

    private(set) var layout: LibraryPinchWindowLayout?
    var tileCount: Int { activeTiles.count }

    init() {
        wrapperLayer.isGeometryFlipped = true
        wrapperLayer.allowsGroupOpacity = true
        wrapperLayer.actions = Self.disabledActions
        wrapperLayer.isHidden = true

        contentLayer.isGeometryFlipped = true
        contentLayer.anchorPoint = .zero
        contentLayer.actions = Self.disabledActions
        wrapperLayer.addSublayer(contentLayer)

        topStripLayer.actions = Self.disabledActions
        topStripLayer.contentsGravity = .topLeft
        topStripLayer.isHidden = true
        contentLayer.addSublayer(topStripLayer)
    }

    func resize(to bounds: CGRect) {
        wrapperLayer.frame = bounds
    }

    func configure(
        layout: LibraryPinchWindowLayout,
        scale: Double,
        pointer: CGPoint,
        viewport: CGSize,
        context: LibraryPinchCanvasContext,
        renderer: LibraryPinchTextRenderer
    ) {
        recycleAll()
        self.layout = layout

        let origin = layout.layerOrigin(scale: scale, pointer: pointer, viewportWidth: Double(viewport.width))
        let safeScale = max(scale, 0.01)
        let visibleMinY = (0 - Double(origin.y)) / safeScale - 80
        let visibleMaxY = (Double(viewport.height) - Double(origin.y)) / safeScale + 80

        // Optional people strip when the window reaches section 0.
        if layout.reachedTop,
           context.snapshot.showsPeopleStrip,
           context.topContentHeight > 10,
           let contentTopY = layout.contentTopY,
           let stripImage = renderer.renderPeopleStrip(
               entries: context.peopleEntries,
               width: layout.gridWidth,
               height: context.topContentHeight,
               scale: context.backingScale
           ) {
            topStripLayer.frame = CGRect(
                x: layout.horizontalInset,
                y: contentTopY + LibraryPinchWindowLayout.defaultVerticalPadding,
                width: layout.gridWidth,
                height: context.topContentHeight
            )
            topStripLayer.contentsScale = context.backingScale
            topStripLayer.contents = stripImage
            topStripLayer.isHidden = false
        } else {
            topStripLayer.isHidden = true
            topStripLayer.contents = nil
        }

        // Section headers in the local window.
        for placement in layout.headers {
            guard context.snapshot.sections.indices.contains(placement.section) else { continue }
            let section = context.snapshot.sections[placement.section]
            let layer = spareHeaders.popLast() ?? makeHeaderLayer()
            layer.frame = placement.frame
            layer.contentsScale = context.backingScale
            layer.contents = renderer.renderSectionHeader(
                section: section,
                width: Double(placement.frame.width),
                height: Double(placement.frame.height),
                context: context
            )
            layer.isHidden = false
            activeHeaders.append(layer)
        }

        // Photo tiles in the local window (visible + ~1 screen above/below).
        // Budget synchronous print footer rendering to at most 4 tiles closest
        // to the anchor on a crossfade frame (where the outgoing sheet is still
        // at ~100% opacity), then finish the remaining visible footers 4 per
        // display tick so crossing 6->5 stays <= 5 ms even in a VM.
        var renderedFootersThisFrame = 0
        let maxImmediateFooters = 4
        let anchorY = Double(layout.anchorPoint.y)
        let footerPriorityIndices: Set<Int>
        if !layout.isCompact {
            let visibleIndices = layout.tiles.indices.filter { idx in
                let p = layout.tiles[idx]
                let b = p.footerFrame.isEmpty ? p.thumbnailFrame.maxY : p.footerFrame.maxY
                return Double(b) >= visibleMinY && Double(p.thumbnailFrame.minY) <= visibleMaxY
            }.sorted {
                abs(Double(layout.tiles[$0].thumbnailFrame.midY) - anchorY) < abs(Double(layout.tiles[$1].thumbnailFrame.midY) - anchorY)
            }
            footerPriorityIndices = Set(visibleIndices.prefix(maxImmediateFooters))
        } else {
            footerPriorityIndices = []
        }

        for (index, placement) in layout.tiles.enumerated() {
            guard let item = context.item(section: placement.section, index: placement.item) else { continue }
            let tile = spareTiles.popLast() ?? makeTileLayer()
            let stackCount = context.snapshot.stackCounts[item.id] ?? 1
            let isSelected = context.selectedIDs.contains(item.id)
            let renderNow = footerPriorityIndices.contains(index) && renderedFootersThisFrame < maxImmediateFooters
            if renderNow { renderedFootersThisFrame += 1 }
            tile.configure(
                placement: placement,
                item: item,
                isCompact: layout.isCompact,
                isSelected: isSelected,
                stackCount: stackCount,
                context: context,
                renderer: renderer,
                renderFooterImmediately: renderNow
            )
            activeTiles.append(tile)
        }

        contentLayer.position = origin
        contentLayer.transform = CATransform3DMakeScale(safeScale, safeScale, 1)
        wrapperLayer.opacity = 1
        wrapperLayer.isHidden = false
    }

    func updateTransform(
        scale: Double,
        pointer: CGPoint,
        viewport: CGSize,
        opacity: Float,
        context: LibraryPinchCanvasContext?,
        renderer: LibraryPinchTextRenderer
    ) {
        guard let layout else { return }
        let safeScale = max(scale, 0.01)
        let origin = layout.layerOrigin(scale: safeScale, pointer: pointer, viewportWidth: Double(viewport.width))
        contentLayer.position = origin
        contentLayer.transform = CATransform3DMakeScale(safeScale, safeScale, 1)
        wrapperLayer.opacity = opacity

        if !layout.isCompact, let context {
            let visibleMinY = (0 - Double(origin.y)) / safeScale - 80
            let visibleMaxY = (Double(viewport.height) - Double(origin.y)) / safeScale + 80
            var renderedBudget = 4
            for tile in activeTiles where tile.needsFooterRender {
                guard renderedBudget > 0, let placement = tile.placement else { continue }
                let bottom = placement.footerFrame.isEmpty ? placement.thumbnailFrame.maxY : placement.footerFrame.maxY
                if Double(bottom) >= visibleMinY && Double(placement.thumbnailFrame.minY) <= visibleMaxY {
                    tile.renderDeferredFooterIfNeeded(context: context, renderer: renderer)
                    renderedBudget -= 1
                }
            }
        }
    }

    func hide() {
        wrapperLayer.isHidden = true
    }

    func end() {
        recycleAll()
        for tile in spareTiles {
            tile.releaseBitmaps()
        }
        for header in spareHeaders {
            header.contents = nil
        }
        topStripLayer.contents = nil
        topStripLayer.isHidden = true
        layout = nil
        wrapperLayer.isHidden = true
    }

    private func makeTileLayer() -> LibraryPinchTileLayer {
        let tile = LibraryPinchTileLayer()
        contentLayer.addSublayer(tile.rootLayer)
        return tile
    }

    private func makeHeaderLayer() -> CALayer {
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.contentsGravity = .topLeft
        contentLayer.addSublayer(layer)
        return layer
    }

    private func recycleAll() {
        for tile in activeTiles {
            tile.hide()
            spareTiles.append(tile)
        }
        activeTiles.removeAll(keepingCapacity: true)
        for header in activeHeaders {
            header.isHidden = true
            spareHeaders.append(header)
        }
        activeHeaders.removeAll(keepingCapacity: true)
    }
}

/// Pure-CALayer canvas overlaid strictly over the Library `ScrollView` during
/// a trackpad pinch. Scales smoothly on the GPU and crossfades two tier sheets
/// without ever asking SwiftUI's `LazyVGrid` to reflow while fingers are down.
@MainActor
final class LibraryPinchCanvasView: NSView {
    private static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "backgroundColor": NSNull()
    ]

    let renderer = LibraryPinchTextRenderer()
    private var activeSheet = LibraryPinchTierSheet()
    private var outgoingSheet = LibraryPinchTierSheet()

    var activeLayout: LibraryPinchWindowLayout? { activeSheet.layout }
    var outgoingLayout: LibraryPinchWindowLayout? { outgoingSheet.layout }
    var activeTileCount: Int { activeSheet.tileCount }
    var outgoingTileCount: Int { outgoingSheet.tileCount }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        ensureSheetOrder()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        let root = CALayer()
        root.isGeometryFlipped = true
        root.backgroundColor = Paper.cgColor(Paper.canvas)
        root.isOpaque = true
        root.masksToBounds = true
        root.actions = Self.disabledActions
        return root
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeSheet.resize(to: bounds)
        outgoingSheet.resize(to: bounds)
        CATransaction.commit()
    }

    func begin(
        layout: LibraryPinchWindowLayout,
        scale: Double,
        pointer: CGPoint,
        context: LibraryPinchCanvasContext
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeSheet.resize(to: bounds)
        outgoingSheet.resize(to: bounds)
        outgoingSheet.hide()
        activeSheet.configure(
            layout: layout,
            scale: scale,
            pointer: pointer,
            viewport: bounds.size,
            context: context,
            renderer: renderer
        )
        ensureSheetOrder()
        isHidden = false
        CATransaction.commit()
    }

    /// Promotes the current active tier sheet to `outgoing` on top and mounts
    /// `newLayout` underneath for a smooth Core Animation crossfade.
    func crossfade(
        to newLayout: LibraryPinchWindowLayout,
        activeScale: Double,
        outgoingScale: Double,
        pointer: CGPoint,
        context: LibraryPinchCanvasContext
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        swap(&activeSheet, &outgoingSheet)
        ensureSheetOrder()
        activeSheet.resize(to: bounds)
        outgoingSheet.resize(to: bounds)
        outgoingSheet.updateTransform(
            scale: outgoingScale,
            pointer: pointer,
            viewport: bounds.size,
            opacity: 1,
            context: context,
            renderer: renderer
        )
        activeSheet.configure(
            layout: newLayout,
            scale: activeScale,
            pointer: pointer,
            viewport: bounds.size,
            context: context,
            renderer: renderer
        )
        CATransaction.commit()
    }

    func update(
        activeScale: Double,
        outgoingScale: Double?,
        pointer: CGPoint,
        outgoingOpacity: Float,
        context: LibraryPinchCanvasContext?
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeSheet.updateTransform(
            scale: activeScale,
            pointer: pointer,
            viewport: bounds.size,
            opacity: 1,
            context: context,
            renderer: renderer
        )
        if let outgoingScale, outgoingOpacity > 0.001 {
            outgoingSheet.updateTransform(
                scale: outgoingScale,
                pointer: pointer,
                viewport: bounds.size,
                opacity: outgoingOpacity,
                context: context,
                renderer: renderer
            )
        } else {
            outgoingSheet.hide()
        }
        CATransaction.commit()
    }

    func clearOutgoing() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outgoingSheet.hide()
        CATransaction.commit()
    }

    func end() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isHidden = true
        activeSheet.end()
        outgoingSheet.end()
        renderer.clearSessionCaches()
        CATransaction.commit()
    }

    /// Keeps `activeSheet` underneath and `outgoingSheet` on top so the old
    /// tier dissolves smoothly over the new tier.
    private func ensureSheetOrder() {
        guard let root = layer else { return }
        outgoingSheet.wrapperLayer.removeFromSuperlayer()
        activeSheet.wrapperLayer.removeFromSuperlayer()
        root.addSublayer(activeSheet.wrapperLayer)
        root.addSublayer(outgoingSheet.wrapperLayer)
    }
}
