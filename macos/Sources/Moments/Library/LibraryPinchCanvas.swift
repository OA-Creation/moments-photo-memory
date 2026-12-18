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
    let visiblePeopleEntries: [PeopleStripEntry]
    let showsPeopleRelationFilter: Bool
    let peopleRelationFilter: PersonRelationFilter

    init(
        sections: [LibrarySection],
        itemByID: [String: MediaItem],
        stackCounts: [String: Int],
        sectionDayKeys: [String: Set<String>],
        sectionMemories: [String: [CollectionMemory]],
        showsPeopleStrip: Bool,
        visiblePeopleEntries: [PeopleStripEntry] = [],
        showsPeopleRelationFilter: Bool = false,
        peopleRelationFilter: PersonRelationFilter = .all
    ) {
        self.sections = sections
        self.itemByID = itemByID
        self.stackCounts = stackCounts
        self.sectionDayKeys = sectionDayKeys
        self.sectionMemories = sectionMemories
        self.showsPeopleStrip = showsPeopleStrip
        self.visiblePeopleEntries = visiblePeopleEntries
        self.showsPeopleRelationFilter = showsPeopleRelationFilter
        self.peopleRelationFilter = peopleRelationFilter
    }
}

/// Reminder metadata captured once at pinch start for items showing `AINotOrganizedLine`.
struct LibraryPinchAIReminder: Equatable {
    let fixesItself: Bool
    let shortReason: String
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
    let notOrganizedReminders: [String: LibraryPinchAIReminder]
    let floatingMemoryItemID: String?
    let floatingMemoryLayoutText: String?
    let peopleEntries: [PeopleStripEntry]
    let visiblePeopleEntries: [PeopleStripEntry]
    let showsPeopleRelationFilter: Bool
    let peopleRelationFilter: PersonRelationFilter
    let topContentHeight: Double
    let backingScale: CGFloat
    let gridWidth: Double
    let myName: String
    let partnerName: String
    /// Lightweight O(1) section specs carrying photo counts; actual header
    /// heights are measured lazily only for sections reached around the anchor.
    let sectionSpecs: [LibraryPinchSectionSpec]
    private var measuredHeaderHeights: [Int: Double] = [:]

    init(
        snapshot: LibraryPinchSnapshot,
        placeNotesByKey: [String: [PlaceNote]],
        commentCounts: [String: Int],
        memoryDrafts: [String: String],
        selectedIDs: Set<String>,
        aiPlaceFixIDs: Set<String>,
        notOrganizedReminders: [String: LibraryPinchAIReminder] = [:],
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
        self.notOrganizedReminders = notOrganizedReminders
        self.floatingMemoryItemID = floatingMemoryItemID
        self.floatingMemoryLayoutText = floatingMemoryLayoutText
        self.peopleEntries = peopleEntries
        let isUnfilteredPeople = !snapshot.showsPeopleRelationFilter || snapshot.peopleRelationFilter == .all
        self.visiblePeopleEntries = (isUnfilteredPeople && snapshot.visiblePeopleEntries.isEmpty)
            ? peopleEntries
            : snapshot.visiblePeopleEntries
        self.showsPeopleRelationFilter = snapshot.showsPeopleRelationFilter
        self.peopleRelationFilter = snapshot.peopleRelationFilter
        self.topContentHeight = topContentHeight
        self.backingScale = max(backingScale, 1)
        self.gridWidth = gridWidth
        self.myName = UserDefaults.standard.string(forKey: AuthorNames.myNameKey) ?? ""
        self.partnerName = UserDefaults.standard.string(forKey: AuthorNames.partnerNameKey) ?? ""

        let defaultHeaderH = Double(renderer.sectionTitleLineHeight) + 12
        var specs: [LibraryPinchSectionSpec] = []
        specs.reserveCapacity(snapshot.sections.count)
        for section in snapshot.sections {
            specs.append(LibraryPinchSectionSpec(photoCount: section.itemIDs.count, headerHeight: defaultHeaderH))
        }
        self.sectionSpecs = specs
    }

    func withGridWidth(_ newGridWidth: Double, renderer: LibraryPinchTextRenderer) -> LibraryPinchCanvasContext {
        LibraryPinchCanvasContext(
            snapshot: snapshot,
            placeNotesByKey: placeNotesByKey,
            commentCounts: commentCounts,
            memoryDrafts: memoryDrafts,
            selectedIDs: selectedIDs,
            aiPlaceFixIDs: aiPlaceFixIDs,
            notOrganizedReminders: notOrganizedReminders,
            floatingMemoryItemID: floatingMemoryItemID,
            floatingMemoryLayoutText: floatingMemoryLayoutText,
            peopleEntries: peopleEntries,
            topContentHeight: topContentHeight,
            backingScale: backingScale,
            gridWidth: newGridWidth,
            renderer: renderer
        )
    }

    /// Lazily measures and caches one section header's exact height only when
    /// the local-window outward walk actually visits that section.
    func headerHeight(for sectionIndex: Int, renderer: LibraryPinchTextRenderer) -> Double {
        if let cached = measuredHeaderHeights[sectionIndex] {
            return cached
        }
        guard snapshot.sections.indices.contains(sectionIndex) else {
            return Double(renderer.sectionTitleLineHeight) + 12
        }
        let section = snapshot.sections[sectionIndex]
        let memories = snapshot.sectionMemories[section.id] ?? []
        let h = renderer.measureSectionHeaderHeight(
            memories: memories,
            gridWidth: gridWidth,
            myName: myName,
            partnerName: partnerName
        )
        measuredHeaderHeights[sectionIndex] = h
        return h
    }

    /// Up to 4 named people appearing in `section`, matching `LibrarySectionFaces`.
    func sectionFaces(for section: LibrarySection) -> [PeopleStripEntry] {
        guard !peopleEntries.isEmpty else { return [] }
        var found: [PeopleStripEntry] = []
        found.reserveCapacity(LibrarySectionFaces.limit)
        for entry in peopleEntries where entry.name != nil {
            if section.itemIDs.contains(where: { entry.mediaIDs.contains($0) }) {
                found.append(entry)
                if found.count == LibrarySectionFaces.limit { break }
            }
        }
        return found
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
    let captionMonospacedFont: NSFont
    let caption2MonospacedFont: NSFont
    let badgeFont: NSFont

    let sectionTitleLineHeight: CGFloat
    let serifBodyLineHeight: CGFloat
    let captionLineHeight: CGFloat
    let caption2LineHeight: CGFloat

    private let inkColor: NSColor
    private let mutedColor: NSColor
    private let placeholderColor: NSColor
    private let accentColor: NSColor
    private let partnerColor: NSColor
    private let printPaperColor: NSColor
    private let canvasCGColor: CGColor
    private let wellCGColor: CGColor
    private let accentPillCGColor: CGColor
    private let ruleCGColor: CGColor
    private let shadowBadgeCGColor: CGColor
    private let truncatingParagraph: NSParagraphStyle
    private let wrappingParagraph: NSParagraphStyle
    private let placeholderMemoryText: NSAttributedString

    private var symbolScale: CGFloat = 0
    private var selectCheckPrint: CGImage?
    private var selectCheckCompact: CGImage?
    private var videoBadgeImage: CGImage?
    private var liveBadgeImage: CGImage?
    private var bookIconImage: NSImage?
    private var quoteIconImage: NSImage?
    private var sparklesIconImage: NSImage?
    private var problemIconImage: NSImage?
    private var waitingIconImage: NSImage?
    private var personFillLargeImage: NSImage?
    private var personFillSmallImage: NSImage?

    private var footerCache: [FooterCacheKey: CGImage] = [:]
    private var headerCache: [HeaderCacheKey: CGImage] = [:]
    private var stackBadgeCache: [StackBadgeKey: CGImage] = [:]
    private var videoDurationCache: [VideoDurationBadgeKey: (image: CGImage, size: CGSize)] = [:]

    private struct VideoDurationBadgeKey: Hashable {
        let text: String
        let scaleBucket: Int
    }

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
        let monoFeatures: [[NSFontDescriptor.FeatureKey: Any]] = [[
            .typeIdentifier: kNumberSpacingType,
            .selectorIdentifier: kMonospacedNumbersSelector
        ]]
        let captionMonoDesc = self.captionFont.fontDescriptor.addingAttributes([
            .featureSettings: monoFeatures
        ])
        self.captionMonospacedFont = NSFont(descriptor: captionMonoDesc, size: self.captionFont.pointSize) ?? self.captionFont

        let caption2 = NSFont.preferredFont(forTextStyle: .caption2)
        let caption2MonoDesc = caption2.fontDescriptor.addingAttributes([
            .featureSettings: monoFeatures
        ])
        self.caption2MonospacedFont = NSFont(descriptor: caption2MonoDesc, size: caption2.pointSize) ?? caption2

        let badgeWeighted = caption2.fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold],
            .featureSettings: monoFeatures
        ])
        self.badgeFont = NSFont(descriptor: badgeWeighted, size: caption2.pointSize) ?? caption2

        self.sectionTitleLineHeight = Self.lineHeight(of: sectionTitleFont)
        self.serifBodyLineHeight = Self.lineHeight(of: serifBodyFont)
        self.captionLineHeight = Self.lineHeight(of: captionFont)
        self.caption2LineHeight = Self.lineHeight(of: caption2MonospacedFont)

        self.inkColor = NSColor(cgColor: Paper.cgColor(Paper.ink)) ?? NSColor(Paper.ink)
        self.mutedColor = NSColor(cgColor: Paper.cgColor(Paper.muted)) ?? NSColor(Paper.muted)
        self.placeholderColor = NSColor(cgColor: Paper.cgColor(Paper.muted, opacity: 0.65)) ?? NSColor(Paper.muted)
        self.accentColor = NSColor(cgColor: Paper.cgColor(Paper.accent)) ?? NSColor(Paper.accent)
        self.partnerColor = NSColor(cgColor: Paper.cgColor(Paper.partner)) ?? NSColor(Paper.partner)
        self.printPaperColor = NSColor(cgColor: Paper.cgColor(Paper.printPaper)) ?? NSColor(Paper.printPaper)
        self.canvasCGColor = Paper.cgColor(Paper.canvas)
        self.wellCGColor = Paper.cgColor(Paper.well)
        self.accentPillCGColor = Paper.cgColor(Paper.accent, opacity: 0.10)
        self.ruleCGColor = Paper.cgColor(Paper.rule)
        self.shadowBadgeCGColor = Paper.cgColor(Paper.shadow, opacity: 0.58)
        let truncPara = NSMutableParagraphStyle()
        truncPara.lineBreakMode = .byTruncatingTail
        self.truncatingParagraph = truncPara
        let wrapPara = NSMutableParagraphStyle()
        wrapPara.lineBreakMode = .byWordWrapping
        self.wrappingParagraph = wrapPara
        self.placeholderMemoryText = NSAttributedString(
            string: String(localized: "Write a memory…"),
            attributes: [
                .font: self.serifBodyFont,
                .foregroundColor: self.placeholderColor,
                .paragraphStyle: truncPara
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
        guard isSelected else { return nil }
        ensureSymbols(for: scale)
        return isCompact ? selectCheckCompact : selectCheckPrint
    }

    func mediaKindBadge(kind: MediaKind, duration: Double?, scale: CGFloat) -> (image: CGImage, size: CGSize)? {
        ensureSymbols(for: scale)
        switch kind {
        case .video:
            if let text = LibraryMediaDurationFormat.text(for: duration),
               let pill = videoDurationBadgeImage(text: text, scale: scale) {
                return pill
            }
            return videoBadgeImage.map { ($0, CGSize(width: 18, height: 14)) }
        case .live:
            return liveBadgeImage.map { ($0, CGSize(width: 16, height: 16)) }
        case .photo:
            return nil
        }
    }

    private func videoDurationBadgeImage(text: String, scale: CGFloat) -> (image: CGImage, size: CGSize)? {
        let key = VideoDurationBadgeKey(text: text, scaleBucket: Int((scale * 2).rounded()))
        if let cached = videoDurationCache[key] { return cached }
        let hPad: CGFloat = 6
        let vPad: CGFloat = 3
        let iconGap: CGFloat = 3
        let attr = NSAttributedString(string: text, attributes: [
            .font: badgeFont,
            .foregroundColor: printPaperColor
        ])
        let textSize = attr.size()
        let iconSide: CGFloat = ceil(badgeFont.pointSize)
        let width = ceil(hPad * 2 + iconSide + iconGap + textSize.width)
        let height = ceil(vPad * 2 + max(textSize.height, iconSide))
        let size = CGSize(width: width, height: height)
        guard let image = renderBitmap(size: size, scale: scale, draw: { ctx in
            let rect = CGRect(origin: .zero, size: size)
            let radius = height / 2
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(shadowBadgeCGColor)
            ctx.fillPath()

            var cursorX = hPad
            if let symbol = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(textStyle: .caption2)
                    .applying(.init(paletteColors: [printPaperColor]))) {
                let iconRect = CGRect(x: cursorX, y: (height - iconSide) / 2, width: iconSide, height: iconSide)
                symbol.draw(in: iconRect)
                cursorX += iconSide + iconGap
            }
            attr.draw(at: CGPoint(x: cursorX, y: (height - textSize.height) / 2))
        }) else { return nil }
        if videoDurationCache.count >= 128 { videoDurationCache.removeAll() }
        let entry = (image, size)
        videoDurationCache[key] = entry
        return entry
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
        let dropColor = NSColor(cgColor: Paper.cgColor(Paper.shadow, opacity: 0.35)) ?? mutedColor
        let mediaDrop = NSColor(cgColor: Paper.cgColor(Paper.shadow, opacity: 0.40)) ?? mutedColor

        selectCheckPrint = renderSymbol(
            name: "checkmark.circle.fill",
            textStyle: .title3,
            palette: [printPaperColor, accentColor],
            shadowColor: dropColor,
            shadowRadius: 2,
            box: CGSize(width: 22, height: 22),
            scale: resolved
        )
        selectCheckCompact = renderSymbol(
            name: "checkmark.circle.fill",
            textStyle: .body,
            palette: [printPaperColor, accentColor],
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
        problemIconImage = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(textStyle: .caption1)
                .applying(.init(paletteColors: [accentColor])))
        waitingIconImage = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(textStyle: .caption1)
                .applying(.init(paletteColors: [mutedColor])))
        personFillLargeImage = NSImage(systemSymbolName: "person.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 48 * 0.45, weight: .regular)
                .applying(.init(paletteColors: [mutedColor])))
        personFillSmallImage = NSImage(systemSymbolName: "person.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 20 * 0.45, weight: .regular)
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
        let fullW = max(CGFloat(gridWidth), 120)
        for (index, memory) in memories.enumerated() {
            if index > 0 { total += 4 } // VStack(spacing: 4)
            let scopeText = "— \(Self.collectionMemoryLabel(for: memory, myName: myName, partnerName: partnerName))"
            let scopeW = ceil(NSAttributedString(string: scopeText, attributes: [.font: captionFont]).size().width)
            let hasAIMark = memory.sourceNoteID != nil && AuthorNames.isLocal(memory.authorAccountID)
            let aiMarkW: CGFloat = hasAIMark ? (measureAIAddedMarkWidth(text: nil) + 8) : 0
            let textAvailW = max(80, fullW - scopeW - 8 - aiMarkW)
            let h = measuredWrappedHeight(
                text: memory.text,
                font: serifBodyFont,
                width: textAvailW,
                maxLines: nil
            )
            total += Double(max(h, serifBodyLineHeight))
        }
        return total + bottomPad
    }

    private static func collectionMemoryLabel(for memory: CollectionMemory, myName: String, partnerName: String) -> String {
        let author = AuthorNames.label(
            isOwn: AuthorNames.isLocal(memory.authorAccountID),
            myName: myName,
            partnerName: partnerName
        )
        switch memory.scope {
        case .trip:
            return "\(author) · \(String(localized: "Whole trip"))"
        case .day, .photo:
            return "\(author) · \(memory.scopeKey)"
        }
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
            .font: captionMonospacedFont,
            .foregroundColor: mutedColor
        ])
        let isChapter = section.id.hasPrefix("trip:") && section.id != "trip:unassigned"
        let faces = context.sectionFaces(for: section)
        let memories = context.snapshot.sectionMemories[section.id] ?? []

        guard let image = renderBitmap(size: CGSize(width: w, height: h), scale: context.backingScale, draw: { ctx in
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
            let facesReserve: CGFloat = faces.isEmpty ? 0 : CGFloat(20 + max(0, faces.count - 1) * 16 + 10)
            let chapterReserve: CGFloat = isChapter ? 32 : 0
            var cursorX = titleRect.maxX + 10
            if cursorX + 20 < countsX {
                let availSpan = max(0, countsX - cursorX - chapterReserve - facesReserve - 10)
                if availSpan > 12 {
                    let spanRect = CGRect(x: cursorX, y: captionY, width: min(ceil(spanSize.width), availSpan), height: captionLineHeight)
                    spanAttr.draw(with: spanRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                    cursorX = spanRect.maxX + 10
                }
            }
            if isChapter, let book = bookIconImage, cursorX + 22 < countsX {
                let iconSize = book.size
                let bookBox = CGRect(x: cursorX, y: captionY + (captionLineHeight - 18) / 2, width: 22, height: 18)
                let iconRect = CGRect(
                    x: bookBox.minX + (bookBox.width - iconSize.width) / 2,
                    y: bookBox.minY + (bookBox.height - iconSize.height) / 2,
                    width: iconSize.width,
                    height: iconSize.height
                )
                book.draw(in: iconRect)
                cursorX += 22 + 10
            }
            if !faces.isEmpty, cursorX + 20 < countsX {
                let faceSize: CGFloat = 20
                let faceY = max(0, baselineY - faceSize + 3)
                var fx = cursorX
                for entry in faces {
                    guard fx + faceSize <= countsX - 8 else { break }
                    let circleRect = CGRect(x: fx, y: faceY, width: faceSize, height: faceSize)
                    drawPersonFace(entry.cover, in: circleRect, small: true, ctx: ctx)
                    ctx.setStrokeColor(canvasCGColor)
                    ctx.setLineWidth(1.5)
                    ctx.strokeEllipse(in: circleRect)
                    fx += faceSize - 4 // HStack(spacing: -4)
                }
            }
            countsAttr.draw(at: CGPoint(x: countsX, y: captionY))

            if !memories.isEmpty {
                var y = sectionTitleLineHeight + 12
                for memory in memories {
                    let scopeLabel = Self.collectionMemoryLabel(for: memory, myName: context.myName, partnerName: context.partnerName)
                    let isOwnAuthor = AuthorNames.isLocal(memory.authorAccountID)
                    let scopeAttr = NSAttributedString(string: "— \(scopeLabel)", attributes: [
                        .font: captionFont,
                        .foregroundColor: isOwnAuthor ? accentColor : partnerColor
                    ])
                    let scopeW = ceil(scopeAttr.size().width)
                    let hasAIMark = memory.sourceNoteID != nil && AuthorNames.isLocal(memory.authorAccountID)
                    let aiMarkW: CGFloat = hasAIMark ? (measureAIAddedMarkWidth(text: nil) + 8) : 0
                    let textAvailW = max(80, w - scopeW - 8 - aiMarkW)
                    let textH = measuredWrappedHeight(text: memory.text, font: serifBodyFont, width: textAvailW, maxLines: nil)
                    let textAttr = NSAttributedString(string: memory.text, attributes: [
                        .font: serifBodyFont,
                        .foregroundColor: inkColor,
                        .paragraphStyle: wrappingParagraph
                    ])
                    let singleLineW = ceil(textAttr.size().width)
                    let drawnTextW = min(singleLineW, textAvailW)
                    textAttr.draw(
                        with: CGRect(x: 0, y: y, width: textAvailW, height: max(textH, serifBodyLineHeight)),
                        options: [.usesLineFragmentOrigin, .usesFontLeading]
                    )
                    let scopeX = drawnTextW + 8
                    let memCaptionY = y + max(0, serifBodyFont.ascender - captionFont.ascender)
                    if scopeX < w {
                        scopeAttr.draw(
                            with: CGRect(x: scopeX, y: memCaptionY, width: min(scopeW, max(0, w - scopeX)), height: captionLineHeight),
                            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
                        )
                    }
                    if hasAIMark {
                        let markX = scopeX + scopeW + 8
                        let markH = captionLineHeight + 2
                        if markX + 24 < w {
                            _ = drawAIAddedMark(
                                text: nil,
                                x: markX,
                                y: max(y, memCaptionY - 1),
                                maxWidth: w - markX,
                                height: markH,
                                ctx: ctx
                            )
                        }
                    }
                    y += max(textH, serifBodyLineHeight) + 4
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
        let aiReminder: LibraryPinchAIReminder?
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
        let aiReminder = context.notOrganizedReminders[item.id]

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
            aiReminder: aiReminder,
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

    struct PinchOtherMemoryDisplay: Equatable {
        let isMasked: Bool
        let text: String
        let showsRevisions: Bool
        let showsComments: Bool
    }

    static func otherMemoryDisplay(
        for memory: Memory,
        own: Memory?,
        ritualsEnabled: Bool = MacCoupleRitualPolicy.isEnabled
    ) -> PinchOtherMemoryDisplay {
        if MacCoupleRitualPolicy.shouldMaskPartner(memory, own: own, surface: .gridPreview, enabled: ritualsEnabled) {
            return PinchOtherMemoryDisplay(
                isMasked: true,
                text: MacCoupleRitualPolicy.blindBoxMaskText(for: .blindBoxWaitingForViewer),
                showsRevisions: false,
                showsComments: false
            )
        }
        return PinchOtherMemoryDisplay(
            isMasked: false,
            text: memory.text,
            showsRevisions: !memory.revisions.isEmpty,
            showsComments: true
        )
    }

    /// Measures the exact print footer height below the mat (`PhotoPlaceLine`
    /// + `10 pt` spacing + `PhotoMemories`), matching SwiftUI within ~1 pt.
    func measureFooterHeight(item: MediaItem, width: Double, context: LibraryPinchCanvasContext) -> Double {
        let parts = footerParts(for: item, context: context)
        let cardWidth = max(CGFloat(width), 20)
        let hasPlaceLine = parts.placeName != nil || parts.timeText != nil
        var height: CGFloat = 0

        if hasPlaceLine {
            let placeH: CGFloat = if parts.hasAIPlaceFix {
                captionLineHeight + 3
            } else if parts.originalPlace != nil {
                captionLineHeight + 2
            } else {
                captionLineHeight
            }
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
        let reminderHeight: CGFloat = parts.aiReminder.map { measureAINotOrganizedHeight($0, width: cardWidth) } ?? 0

        if parts.others.isEmpty {
            if parts.ownHasRevisions { height += captionLineHeight + 2 }
            height += ownLineTotal
            if reminderHeight > 0 { height += 2 + reminderHeight }
            if parts.ownCommentCount > 0 { height += 2 + captionLineHeight }
        } else {
            for memory in parts.others {
                let display = Self.otherMemoryDisplay(for: memory, own: parts.ownMemory)
                let hasByline = parts.showsNames || display.showsRevisions
                if hasByline { height += captionLineHeight + 2 }
                if display.isMasked {
                    let previewTextH = measuredWrappedHeight(
                        text: display.text,
                        font: captionFont,
                        width: max(cardWidth - 16, 24),
                        maxLines: MemoryEditor.gridLines
                    )
                    height += max(previewTextH, captionLineHeight) + 12
                } else {
                    let textH = measuredWrappedHeight(
                        text: display.text,
                        font: serifBodyFont,
                        width: cardWidth,
                        maxLines: MemoryEditor.gridLines
                    )
                    height += textH
                    if display.showsComments, let count = context.commentCounts[memory.id], count > 0 {
                        height += 2 + captionLineHeight
                    }
                }
                height += 8 // VStack(spacing: 8) between blocks
            }
            if parts.showsNames || parts.ownHasRevisions { height += captionLineHeight + 2 }
            height += ownLineTotal
            if reminderHeight > 0 { height += 2 + reminderHeight }
            if parts.ownCommentCount > 0 { height += 2 + captionLineHeight }
        }

        return Double(ceil(height))
    }

    func cachedFooter(itemID: String, width: Double, scale: CGFloat) -> CGImage? {
        let key = FooterCacheKey(
            itemID: itemID,
            widthBucket: Int(max(ceil(width), 1)),
            scaleBucket: Int((scale * 2).rounded())
        )
        return footerCache[key]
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
                let lineH: CGFloat = if parts.hasAIPlaceFix {
                    captionLineHeight + 3
                } else if parts.originalPlace != nil {
                    captionLineHeight + 2
                } else {
                    captionLineHeight
                }
                drawPlaceLine(parts: parts, y: y, width: w, lineHeight: lineH, ctx: ctx)
                y += lineH + 10
            }

            // 2. Partner memories (rare)
            if !parts.others.isEmpty {
                for memory in parts.others {
                    let display = Self.otherMemoryDisplay(for: memory, own: parts.ownMemory)
                    let hasByline = parts.showsNames || display.showsRevisions
                    if hasByline {
                        let author = parts.showsNames
                            ? AuthorNames.label(isOwn: memory.isOwn, myName: context.myName, partnerName: context.partnerName)
                            : ""
                        drawByline(
                            showsName: parts.showsNames,
                            name: author,
                            isOwn: memory.isOwn,
                            hasRevisions: display.showsRevisions,
                            y: y,
                            width: w
                        )
                        y += captionLineHeight + 2
                    }
                    if display.isMasked {
                        let innerW = max(w - 16, 24)
                        let previewTextH = measuredWrappedHeight(
                            text: display.text,
                            font: captionFont,
                            width: innerW,
                            maxLines: MemoryEditor.gridLines
                        )
                        let cardH = max(previewTextH, captionLineHeight) + 12
                        let cardRect = CGRect(x: 0, y: y, width: w, height: cardH)
                        let radius = PaperRadius.control
                        ctx.addPath(CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                        ctx.setFillColor(wellCGColor)
                        ctx.fillPath()
                        let previewAttr = NSAttributedString(string: display.text, attributes: [
                            .font: captionFont,
                            .foregroundColor: mutedColor,
                            .paragraphStyle: wrappingParagraph
                        ])
                        previewAttr.draw(
                            with: CGRect(x: 8, y: y + 6, width: innerW, height: max(previewTextH, captionLineHeight)),
                            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
                        )
                        y += cardH
                    } else {
                        let textH = measuredWrappedHeight(
                            text: display.text,
                            font: serifBodyFont,
                            width: w,
                            maxLines: MemoryEditor.gridLines
                        )
                        drawSerifText(display.text, color: inkColor, rect: CGRect(x: 0, y: y, width: w, height: textH))
                        y += textH
                        if display.showsComments, let count = context.commentCounts[memory.id], count > 0 {
                            y += 2
                            drawReplyCount(count, y: y, width: w)
                            y += captionLineHeight
                        }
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
                    isOwn: true,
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

            if let reminder = parts.aiReminder {
                y += 2
                let remH = drawAINotOrganizedLine(reminder, y: y, width: w)
                y += remH
            }

            if parts.ownCommentCount > 0 {
                y += 2
                drawReplyCount(parts.ownCommentCount, y: y, width: w)
            }
        }) else { return nil }

        if footerCache.count >= Self.maxFooterCacheEntries { footerCache.removeAll() }
        footerCache[key] = image
        return image
    }

    private func measureAIAddedMarkWidth(text: String?) -> CGFloat {
        let sparkW: CGFloat = sparklesIconImage?.size.width ?? 11
        let undoAttr = NSAttributedString(string: String(localized: "Undo"), attributes: [.font: captionFont])
        let undoW = ceil(undoAttr.size().width)
        let textW: CGFloat = text.map { ceil(NSAttributedString(string: $0, attributes: [.font: captionFont]).size().width) + 4 } ?? 0
        return 12 + sparkW + 4 + textW + undoW
    }

    @discardableResult
    private func drawAIAddedMark(
        text: String?,
        x: CGFloat,
        y: CGFloat,
        maxWidth: CGFloat,
        height: CGFloat,
        ctx: CGContext
    ) -> CGFloat {
        let sparkW: CGFloat = sparklesIconImage?.size.width ?? 11
        let sparkH: CGFloat = sparklesIconImage?.size.height ?? 11
        let undoAttr = NSAttributedString(string: String(localized: "Undo"), attributes: [
            .font: captionFont,
            .foregroundColor: mutedColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ])
        let undoW = ceil(undoAttr.size().width)
        let textAttr = text.map {
            NSAttributedString(string: $0, attributes: [
                .font: captionFont,
                .foregroundColor: mutedColor,
                .paragraphStyle: truncatingParagraph
            ])
        }
        let fullTextW = textAttr.map { ceil($0.size().width) } ?? 0
        let wantedW = 12 + sparkW + 4 + (textAttr != nil ? fullTextW + 4 : 0) + undoW
        let pillW = min(wantedW, maxWidth)
        guard pillW >= 18 else { return 0 }

        let pillRect = CGRect(x: x, y: y, width: pillW, height: height)
        let radius = height / 2
        ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.setFillColor(wellCGColor)
        ctx.fillPath()

        var cx = x + 6
        let textY = y + (height - captionLineHeight) / 2
        if let spark = sparklesIconImage, cx + sparkW <= x + pillW - 6 {
            spark.draw(in: CGRect(x: cx, y: y + (height - sparkH) / 2, width: sparkW, height: sparkH))
            cx += sparkW + 4
        }
        let innerRight = x + pillW - 6
        let reserveUndo = (innerRight - cx >= undoW) ? undoW : 0
        if let textAttr {
            let availTextW = max(0, innerRight - cx - (reserveUndo > 0 ? reserveUndo + 4 : 0))
            if availTextW > 6 {
                let drawW = min(fullTextW, availTextW)
                textAttr.draw(
                    with: CGRect(x: cx, y: textY, width: drawW, height: captionLineHeight),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
                )
                cx += drawW + 4
            }
        }
        if reserveUndo > 0, cx + undoW <= innerRight + 1 {
            undoAttr.draw(
                with: CGRect(x: cx, y: textY, width: undoW, height: captionLineHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
        }
        return pillW
    }

    private func drawPlaceLine(parts: FooterParts, y: CGFloat, width: CGFloat, lineHeight: CGFloat, ctx: CGContext) {
        var cursorX: CGFloat = 0
        let textY = y + (lineHeight - captionLineHeight) / 2

        let timeAttr: NSAttributedString? = parts.timeText.map {
            NSAttributedString(string: $0, attributes: [.font: captionFont, .foregroundColor: mutedColor])
        }
        let timeWidth = timeAttr.map { ceil($0.size().width) } ?? 0
        let quoteWidth: CGFloat = parts.hasPlaceQuote ? 16 : 0
        let badgeMinReserve: CGFloat = parts.originalPlace != nil ? 44 : 0
        let trailingReserve = (timeWidth > 0 ? timeWidth + 6 : 0) + badgeMinReserve + (quoteWidth > 0 ? quoteWidth + 6 : 0)

        if let name = parts.placeName {
            let maxNameW = max(24, width - trailingReserve)
            let nameAttr = NSAttributedString(string: name, attributes: [
                .font: captionFont,
                .foregroundColor: inkColor,
                .paragraphStyle: truncatingParagraph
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
            let maxBadgeW = max(0, width - cursorX - (parts.hasPlaceQuote ? quoteWidth + 6 : 0))
            if parts.hasAIPlaceFix {
                let drawnW = drawAIAddedMark(
                    text: String(localized: "AI · was \(original)"),
                    x: cursorX,
                    y: y,
                    maxWidth: maxBadgeW,
                    height: lineHeight,
                    ctx: ctx
                )
                if drawnW > 0 { cursorX += drawnW + 6 }
            } else {
                let badgeAttr = NSAttributedString(string: String(localized: "Corrected, was \(original)"), attributes: [
                    .font: captionFont,
                    .foregroundColor: mutedColor,
                    .paragraphStyle: truncatingParagraph
                ])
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
        }

        if parts.hasPlaceQuote, let quote = quoteIconImage, cursorX + 10 <= width {
            let sz = quote.size
            quote.draw(in: CGRect(x: cursorX, y: y + (lineHeight - sz.height) / 2, width: sz.width, height: sz.height))
        }
    }

    private func measureAINotOrganizedHeight(_ reminder: LibraryPinchAIReminder, width: CGFloat) -> CGFloat {
        let statusText = String(localized: "AI couldn't organize this: \(reminder.shortReason)")
        let settingsText = String(localized: "Go to Settings")
        let iconW: CGFloat = (reminder.fixesItself ? waitingIconImage?.size.width : problemIconImage?.size.width) ?? 12
        let statusSingleW = ceil(NSAttributedString(string: statusText, attributes: [.font: captionFont]).size().width)
        let settingsW = ceil(NSAttributedString(string: settingsText, attributes: [.font: captionFont]).size().width)
        let oneLineTotal = iconW + 4 + statusSingleW + 8 + settingsW
        if oneLineTotal <= width {
            return captionLineHeight
        }
        let wrappedH = measuredWrappedHeight(
            text: statusText,
            font: captionFont,
            width: max(20, width - iconW - 4),
            maxLines: 2
        )
        return wrappedH + 2 + captionLineHeight
    }

    private func drawAINotOrganizedLine(_ reminder: LibraryPinchAIReminder, y: CGFloat, width: CGFloat) -> CGFloat {
        let statusText = String(localized: "AI couldn't organize this: \(reminder.shortReason)")
        let settingsText = String(localized: "Go to Settings")
        let icon = reminder.fixesItself ? waitingIconImage : problemIconImage
        let iconW = icon?.size.width ?? 12
        let iconH = icon?.size.height ?? 12
        let statusAttrOne = NSAttributedString(string: statusText, attributes: [
            .font: captionFont,
            .foregroundColor: inkColor,
            .paragraphStyle: truncatingParagraph
        ])
        let settingsAttr = NSAttributedString(string: settingsText, attributes: [
            .font: captionFont,
            .foregroundColor: accentColor,
            .paragraphStyle: truncatingParagraph
        ])
        let statusSingleW = ceil(statusAttrOne.size().width)
        let settingsW = ceil(settingsAttr.size().width)
        let oneLineTotal = iconW + 4 + statusSingleW + 8 + settingsW

        if let icon {
            icon.draw(in: CGRect(x: 0, y: y + (captionLineHeight - iconH) / 2, width: iconW, height: iconH))
        }
        let textX = iconW + 4
        if oneLineTotal <= width {
            statusAttrOne.draw(
                with: CGRect(x: textX, y: y, width: statusSingleW, height: captionLineHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
            settingsAttr.draw(
                with: CGRect(x: textX + statusSingleW + 8, y: y, width: settingsW, height: captionLineHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
            return captionLineHeight
        }

        let availW = max(20, width - textX)
        let wrappedH = measuredWrappedHeight(text: statusText, font: captionFont, width: availW, maxLines: 2)
        let statusAttrWrap = NSAttributedString(string: statusText, attributes: [
            .font: captionFont,
            .foregroundColor: inkColor,
            .paragraphStyle: wrappingParagraph
        ])
        statusAttrWrap.draw(
            with: CGRect(x: textX, y: y, width: availW, height: wrappedH),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        )
        let linkY = y + wrappedH + 2
        settingsAttr.draw(
            with: CGRect(x: 0, y: linkY, width: min(settingsW, width), height: captionLineHeight),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )
        return wrappedH + 2 + captionLineHeight
    }

    private func drawByline(showsName: Bool, name: String, isOwn: Bool, hasRevisions: Bool, y: CGFloat, width: CGFloat) {
        var cursorX: CGFloat = 0
        if showsName, !name.isEmpty {
            let attr = NSAttributedString(string: name, attributes: [
                .font: captionFont,
                .foregroundColor: isOwn ? accentColor : partnerColor,
                .paragraphStyle: truncatingParagraph
            ])
            let w = min(ceil(attr.size().width), width)
            attr.draw(with: CGRect(x: cursorX, y: y, width: w, height: captionLineHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            cursorX += w + 8
        }
        if hasRevisions, cursorX < width {
            let attr = NSAttributedString(string: String(localized: "Earlier versions"), attributes: [
                .font: captionFont,
                .foregroundColor: accentColor,
                .paragraphStyle: truncatingParagraph
            ])
            attr.draw(with: CGRect(x: cursorX, y: y, width: width - cursorX, height: captionLineHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    private func drawReplyCount(_ count: Int, y: CGFloat, width: CGFloat) {
        let attr = NSAttributedString(string: String(localized: "\(count) replies"), attributes: [
            .font: captionFont,
            .foregroundColor: accentColor,
            .paragraphStyle: truncatingParagraph
        ])
        attr.draw(with: CGRect(x: 0, y: y, width: width, height: captionLineHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawSerifText(_ text: String, color: NSColor, rect: CGRect) {
        let attr = NSAttributedString(string: text, attributes: [
            .font: serifBodyFont,
            .foregroundColor: color,
            .paragraphStyle: wrappingParagraph
        ])
        attr.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
    }

    // MARK: People strip texture (only rendered when reachedTop == true)

    private func drawPersonFace(_ face: FaceObservation?, in circleRect: CGRect, small: Bool, ctx: CGContext) {
        ctx.saveGState()
        ctx.addEllipse(in: circleRect)
        ctx.clip()
        if let face {
            if let faceImage = FaceCropView.cachedImage(for: face.id) {
                faceImage.draw(in: circleRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                ctx.setFillColor(wellCGColor)
                ctx.fill(circleRect)
            }
            ctx.restoreGState()
            ctx.setStrokeColor(Paper.cgColor(Paper.printPaper, opacity: 0.7))
            ctx.setLineWidth(1)
            ctx.strokeEllipse(in: circleRect.insetBy(dx: 0.5, dy: 0.5))
        } else {
            ctx.setFillColor(wellCGColor)
            ctx.fill(circleRect)
            if let icon = small ? personFillSmallImage : personFillLargeImage {
                let sz = icon.size
                let iconRect = CGRect(
                    x: circleRect.midX - sz.width / 2,
                    y: circleRect.midY - sz.height / 2,
                    width: sz.width,
                    height: sz.height
                )
                icon.draw(in: iconRect)
            }
            ctx.restoreGState()
        }
    }

    private static func relationFilterTitle(_ filter: PersonRelationFilter) -> String {
        switch filter {
        case .all: return String(localized: "All")
        case .meAndPartner: return String(localized: "Me & Sweetheart")
        case .family: return String(localized: "Family")
        case .friends: return String(localized: "Friends")
        }
    }

    func renderPeopleStrip(
        entries: [PeopleStripEntry],
        showsRelationFilter: Bool = false,
        selectedRelationFilter: PersonRelationFilter = .all,
        width: Double,
        height: Double,
        scale: CGFloat
    ) -> CGImage? {
        guard !entries.isEmpty || showsRelationFilter, width > 10, height > 10 else { return nil }
        ensureSymbols(for: scale)
        let w = ceil(width)
        let h = ceil(height)
        return renderBitmap(size: CGSize(width: w, height: h), scale: scale) { ctx in
            var topY: CGFloat = 0

            if showsRelationFilter {
                var px: CGFloat = 0
                let pillH = ceil(captionLineHeight + 10)
                for filter in PersonRelationFilter.allCases {
                    let isSelected = filter == selectedRelationFilter
                    let titleAttr = NSAttributedString(string: Self.relationFilterTitle(filter), attributes: [
                        .font: captionFont,
                        .foregroundColor: isSelected ? accentColor : inkColor
                    ])
                    let titleSize = titleAttr.size()
                    let pillW = ceil(titleSize.width) + 20
                    guard px + pillW <= w + 1 else { break }
                    let pillRect = CGRect(x: px, y: topY, width: pillW, height: pillH)
                    let radius = pillH / 2
                    ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                    ctx.setFillColor(isSelected ? accentPillCGColor : wellCGColor)
                    ctx.fillPath()
                    titleAttr.draw(
                        with: CGRect(x: px + 10, y: topY + (pillH - captionLineHeight) / 2, width: ceil(titleSize.width), height: captionLineHeight),
                        options: [.usesLineFragmentOrigin]
                    )
                    px += pillW + 8
                }
                topY += pillH + 10
            }

            guard !entries.isEmpty else { return }
            let itemWidth: CGFloat = 64
            let spacing: CGFloat = 16
            let faceSize: CGFloat = 48
            let rowTop: CGFloat = topY + 2
            var x: CGFloat = 2
            let firstUnnamedIndex = entries.firstIndex(where: { $0.personID == nil })

            let centerPara = NSMutableParagraphStyle()
            centerPara.alignment = .center
            centerPara.lineBreakMode = .byTruncatingTail

            for (index, entry) in entries.enumerated() {
                if index == firstUnnamedIndex, index > 0 {
                    ctx.setFillColor(ruleCGColor)
                    ctx.fill(CGRect(x: x, y: rowTop + 6, width: 1, height: faceSize - 12))
                    x += 1 + spacing
                }
                guard x < w else { break }
                let circleRect = CGRect(x: x + (itemWidth - faceSize) / 2, y: rowTop, width: faceSize, height: faceSize)
                drawPersonFace(entry.cover, in: circleRect, small: false, ctx: ctx)

                let nameAttr = NSAttributedString(string: entry.name ?? "?", attributes: [
                    .font: captionFont,
                    .foregroundColor: entry.name != nil ? inkColor : mutedColor,
                    .paragraphStyle: centerPara
                ])
                let nameY = circleRect.maxY + 4
                nameAttr.draw(
                    with: CGRect(x: x, y: nameY, width: itemWidth, height: captionLineHeight),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
                )

                let countAttr = NSAttributedString(string: "\(entry.photoCount)", attributes: [
                    .font: caption2MonospacedFont,
                    .foregroundColor: mutedColor,
                    .paragraphStyle: centerPara
                ])
                let countY = nameY + captionLineHeight + 4
                countAttr.draw(
                    with: CGRect(x: x, y: countY, width: itemWidth, height: caption2LineHeight),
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
        let attr = NSAttributedString(string: text, attributes: [
            .font: font,
            .paragraphStyle: wrappingParagraph
        ])
        let maxHeight = maxLines.map { CGFloat($0) * single + 2 } ?? 2_000
        let rect = attr.boundingRect(
            with: CGSize(width: max(width, 20), height: maxHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let rawH = rect.height
        let clamped = maxLines.map { min(rawH, CGFloat($0) * single) } ?? rawH
        return max(single, clamped)
    }

    private static func lineHeight(of font: NSFont) -> CGFloat {
        font.ascender - font.descender + font.leading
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
    private var ambientShadowLayer: CALayer?
    private let matLayer = CALayer()
    private let photoLayer = CALayer()
    private var selectionFrameLayer: CALayer?
    private var selectMarkLayer: CALayer?
    private var mediaBadgeLayer: CALayer?
    private var stackBadgeLayer: CALayer?
    private var footerLayer: CALayer?
    private var stackBack2: CALayer?
    private var stackBack1: CALayer?

    var placement: LibraryPinchTilePlacement?
    var itemID: String = ""
    var needsFooterRender = false
    private var hasExactTierThumbnail = false

    init() {
        // Never flip child layers: `LibraryPinchCanvasView`'s backing root layer
        // already flips geometry once into top-down view coordinates; toggling
        // `isGeometryFlipped` again on descendants would invert sublayers back
        // to bottom-up.
        rootLayer.actions = Self.disabledActions

        matLayer.actions = Self.disabledActions
        matLayer.shadowColor = Paper.cgColor(Paper.shadow)
        matLayer.shadowRadius = 1
        matLayer.shadowOffset = CGSize(width: 0, height: 1)
        rootLayer.addSublayer(matLayer)

        photoLayer.actions = Self.disabledActions
        photoLayer.cornerRadius = 0
        photoLayer.cornerCurve = .continuous
        photoLayer.masksToBounds = true
        photoLayer.contentsGravity = .resizeAspectFill
        photoLayer.backgroundColor = Paper.cgColor(Paper.well)
        matLayer.addSublayer(photoLayer)
    }

    private func ensureAmbientShadowLayer() -> CALayer {
        if let existing = ambientShadowLayer { return existing }
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.shadowColor = Paper.cgColor(Paper.shadow)
        layer.shadowOpacity = 0.10
        layer.shadowRadius = 8
        // Inside a top-down flipped layer hierarchy on macOS, positive height
        // casts downward below the white print mat (matching SwiftUI `.shadow(..., y: 5)`).
        layer.shadowOffset = CGSize(width: 0, height: 5)
        rootLayer.insertSublayer(layer, below: matLayer)
        ambientShadowLayer = layer
        return layer
    }

    private func ensureSelectionFrameLayer() -> CALayer {
        if let existing = selectionFrameLayer { return existing }
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.borderColor = Paper.cgColor(Paper.accent)
        layer.borderWidth = 3
        layer.cornerCurve = .continuous
        matLayer.insertSublayer(layer, above: photoLayer)
        selectionFrameLayer = layer
        return layer
    }

    private func ensureSelectMarkLayer() -> CALayer {
        if let existing = selectMarkLayer { return existing }
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.contentsGravity = .center
        matLayer.addSublayer(layer)
        selectMarkLayer = layer
        return layer
    }

    private func ensureMediaBadgeLayer() -> CALayer {
        if let existing = mediaBadgeLayer { return existing }
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.contentsGravity = .center
        matLayer.addSublayer(layer)
        mediaBadgeLayer = layer
        return layer
    }

    private func ensureStackBadgeLayer() -> CALayer {
        if let existing = stackBadgeLayer { return existing }
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.contentsGravity = .center
        matLayer.addSublayer(layer)
        stackBadgeLayer = layer
        return layer
    }

    private func ensureFooterLayer() -> CALayer {
        if let existing = footerLayer { return existing }
        let layer = CALayer()
        layer.actions = Self.disabledActions
        layer.contentsGravity = .topLeft
        rootLayer.addSublayer(layer)
        footerLayer = layer
        return layer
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
            ambientShadowLayer?.isHidden = true
            matLayer.backgroundColor = nil
            matLayer.shadowOpacity = 0
            matLayer.shadowPath = nil
            photoLayer.frame = matBounds
        } else {
            let shadowPath = CGPath(rect: matBounds, transform: nil)
            let ambient = ensureAmbientShadowLayer()
            ambient.frame = matBounds
            ambient.shadowPath = shadowPath
            ambient.isHidden = false

            matLayer.backgroundColor = Paper.cgColor(Paper.printPaper)
            matLayer.shadowOpacity = 0.08
            matLayer.shadowPath = shadowPath
            let mat = CGFloat(LibraryPinchWindowLayout.printMat)
            photoLayer.frame = matBounds.insetBy(dx: mat, dy: mat)
        }

        // Match `ThumbnailView`'s exact lookup order: exact tier cache first
        // (280×280 square for compact, 560×420 4:3 for print), falling back to
        // any cached size in RAM. Loaded photos render with square corners
        // (matching `ThumbnailView`'s `.overlay { Image... }.clipped()`); only
        // the unloaded placeholder tint rounds to `PaperRadius.photo`.
        let reqW = isCompact ? 280 : 560
        let reqH = isCompact ? 280 : 420
        if let exact = ThumbnailCache.shared.cachedImage(for: item.id, width: reqW, height: reqH) {
            photoLayer.contents = Self.cgImage(from: exact)
            photoLayer.cornerRadius = 0
            hasExactTierThumbnail = photoLayer.contents != nil
        } else if let fallback = ThumbnailCache.shared.bestCachedImage(for: item.id) {
            photoLayer.contents = Self.cgImage(from: fallback)
            photoLayer.cornerRadius = 0
            hasExactTierThumbnail = false
        } else {
            photoLayer.contents = nil
            photoLayer.cornerRadius = PaperRadius.photo
            hasExactTierThumbnail = false
        }

        configureStackedPaper(stackCount: stackCount, isCompact: isCompact, matBounds: matBounds)

        if isSelected {
            let frameLayer = ensureSelectionFrameLayer()
            frameLayer.cornerRadius = isCompact ? PaperRadius.photo : 0
            frameLayer.frame = matBounds
            frameLayer.isHidden = false
        } else {
            selectionFrameLayer?.isHidden = true
        }

        if let mark = renderer.selectMarkImage(isSelected: isSelected, isCompact: isCompact, scale: context.backingScale) {
            let pad: CGFloat = isCompact ? 6 : 11
            let side: CGFloat = isCompact ? 18 : 22
            let markLayer = ensureSelectMarkLayer()
            markLayer.frame = CGRect(x: pad, y: pad, width: side, height: side)
            markLayer.contentsScale = context.backingScale
            markLayer.contents = mark
            markLayer.isHidden = false
        } else {
            selectMarkLayer?.isHidden = true
        }

        if item.kind != .photo, let badge = renderer.mediaKindBadge(kind: item.kind, duration: item.duration, scale: context.backingScale) {
            let pad: CGFloat = isCompact ? 7 : 12
            let badgeLayer = ensureMediaBadgeLayer()
            badgeLayer.frame = CGRect(
                x: pad,
                y: matBounds.height - pad - badge.size.height,
                width: badge.size.width,
                height: badge.size.height
            )
            badgeLayer.contentsScale = context.backingScale
            badgeLayer.contents = badge.image
            badgeLayer.isHidden = false
        } else {
            mediaBadgeLayer?.isHidden = true
        }

        if stackCount > 1, let badge = renderer.stackBadgeImage(count: stackCount, isCompact: isCompact, scale: context.backingScale) {
            let pad: CGFloat = isCompact ? 5 : 13
            let badgeLayer = ensureStackBadgeLayer()
            badgeLayer.frame = CGRect(
                x: matBounds.width - pad - badge.size.width,
                y: matBounds.height - pad - badge.size.height,
                width: badge.size.width,
                height: badge.size.height
            )
            badgeLayer.contentsScale = context.backingScale
            badgeLayer.contents = badge.image
            badgeLayer.isHidden = false
        } else {
            stackBadgeLayer?.isHidden = true
        }

        if !isCompact, !placement.footerFrame.isEmpty {
            let localFooter = CGRect(
                x: 0,
                y: placement.footerFrame.minY - thumb.minY,
                width: placement.footerFrame.width,
                height: placement.footerFrame.height
            )
            let fLayer = ensureFooterLayer()
            fLayer.frame = localFooter
            fLayer.contentsScale = context.backingScale
            fLayer.isHidden = false
            if renderFooterImmediately {
                fLayer.contents = renderer.renderFooter(
                    item: item,
                    width: Double(localFooter.width),
                    height: Double(localFooter.height),
                    context: context
                )
                needsFooterRender = false
            } else if let cached = renderer.cachedFooter(
                itemID: item.id,
                width: Double(localFooter.width),
                scale: context.backingScale
            ) {
                fLayer.contents = cached
                needsFooterRender = false
            } else {
                fLayer.contents = nil
                needsFooterRender = true
            }
        } else {
            footerLayer?.isHidden = true
            footerLayer?.contents = nil
            needsFooterRender = false
        }
    }

    func renderDeferredFooterIfNeeded(context: LibraryPinchCanvasContext, renderer: LibraryPinchTextRenderer) {
        guard needsFooterRender,
              let placement,
              let item = context.snapshot.itemByID[itemID] else { return }
        ensureFooterLayer().contents = renderer.renderFooter(
            item: item,
            width: Double(placement.footerFrame.width),
            height: Double(placement.footerFrame.height),
            context: context
        )
        needsFooterRender = false
    }

    func needsThumbnailRefresh(isCompactImage: Bool, tileIsCompact: Bool) -> Bool {
        if hasExactTierThumbnail { return false }
        return tileIsCompact == isCompactImage || photoLayer.contents == nil
    }

    func updateThumbnail(_ image: NSImage, isCompactImage: Bool, tileIsCompact: Bool) {
        // Never overwrite an already-sharp matching-tier tile or replace a
        // loaded tile with a thumbnail decoded for the opposite tier.
        guard needsThumbnailRefresh(isCompactImage: isCompactImage, tileIsCompact: tileIsCompact) else { return }
        guard let cg = Self.cgImage(from: image) else { return }
        photoLayer.contents = cg
        photoLayer.cornerRadius = 0
        if tileIsCompact == isCompactImage {
            hasExactTierThumbnail = true
        }
    }

    func hide() {
        rootLayer.isHidden = true
        needsFooterRender = false
    }

    func releaseBitmaps() {
        photoLayer.contents = nil
        footerLayer?.contents = nil
        selectMarkLayer?.contents = nil
        mediaBadgeLayer?.contents = nil
        stackBadgeLayer?.contents = nil
        needsFooterRender = false
        hasExactTierThumbnail = false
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
        layer.shadowOffset = CGSize(width: 0, height: 0.5)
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
    private var tilesByID: [String: LibraryPinchTileLayer] = [:]
    private var spareTiles: [LibraryPinchTileLayer] = []
    private var activeHeaders: [CALayer] = []
    private var spareHeaders: [CALayer] = []
    private let topStripLayer = CALayer()

    private(set) var layout: LibraryPinchWindowLayout?
    var tileCount: Int { activeTiles.count }
    var pooledTileCount: Int { activeTiles.count + spareTiles.count }
    var renderedScale: Double { Double(contentLayer.transform.m11) }
    private(set) var hasPendingVisibleFooters = false

    init() {
        // Inherit the single top-down flip from `LibraryPinchCanvasView`'s
        // backing root layer; never set `isGeometryFlipped = true` on child
        // layers or Core Animation toggles back to bottom-up coordinates.
        wrapperLayer.allowsGroupOpacity = true
        wrapperLayer.actions = Self.disabledActions
        wrapperLayer.isHidden = true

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
        renderer: LibraryPinchTextRenderer,
        renderAllVisibleFooters: Bool
    ) {
        recycleAll()
        self.layout = layout

        let origin = layout.layerOrigin(scale: scale, pointer: pointer, viewportWidth: layout.viewportWidth)
        let safeScale = max(scale, 0.01)
        let visibleMinY = (0 - Double(origin.y)) / safeScale - 80
        let visibleMaxY = (Double(viewport.height) - Double(origin.y)) / safeScale + 80

        // Optional people strip when the window reaches section 0.
        if layout.reachedTop,
           context.snapshot.showsPeopleStrip,
           context.topContentHeight > 10,
           let contentTopY = layout.contentTopY,
           let stripImage = renderer.renderPeopleStrip(
               entries: context.visiblePeopleEntries,
               showsRelationFilter: context.showsPeopleRelationFilter,
               selectedRelationFilter: context.peopleRelationFilter,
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
        // On `begin()` render ALL visible print footers immediately so frame 0
        // matches the settled grid with zero blank footers. On a `crossfade()`
        // frame (where the outgoing sheet is still at ~100% opacity), budget
        // synchronous rendering to 4 tiles closest to the anchor and finish
        // remaining visible footers 4 per display tick.
        let anchorY = Double(layout.anchorPoint.y)
        let visibleFooterIndices: [Int]
        let footerPriorityIndices: Set<Int>
        if !layout.isCompact {
            visibleFooterIndices = layout.tiles.indices.filter { idx in
                let p = layout.tiles[idx]
                let b = p.footerFrame.isEmpty ? p.thumbnailFrame.maxY : p.footerFrame.maxY
                return Double(b) >= visibleMinY && Double(p.thumbnailFrame.minY) <= visibleMaxY
            }.sorted {
                abs(Double(layout.tiles[$0].thumbnailFrame.midY) - anchorY) < abs(Double(layout.tiles[$1].thumbnailFrame.midY) - anchorY)
            }
            footerPriorityIndices = renderAllVisibleFooters
                ? Set(visibleFooterIndices)
                : Set(visibleFooterIndices.prefix(2))
        } else {
            visibleFooterIndices = []
            footerPriorityIndices = []
        }

        for (index, placement) in layout.tiles.enumerated() {
            guard let item = context.item(section: placement.section, index: placement.item) else { continue }
            let tile = spareTiles.popLast() ?? makeTileLayer()
            let stackCount = context.snapshot.stackCounts[item.id] ?? 1
            let isSelected = context.selectedIDs.contains(item.id)
            let renderNow = footerPriorityIndices.contains(index)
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
            tilesByID[item.id] = tile
        }

        hasPendingVisibleFooters = !layout.isCompact && visibleFooterIndices.contains { idx in
            activeTiles.indices.contains(idx) && activeTiles[idx].needsFooterRender
        }

        contentLayer.position = origin
        contentLayer.transform = CATransform3DMakeScale(safeScale, safeScale, 1)
        wrapperLayer.opacity = 1
        wrapperLayer.isHidden = false
    }

    @discardableResult
    func updateTransform(
        scale: Double,
        pointer: CGPoint,
        viewport: CGSize,
        opacity: Float,
        context: LibraryPinchCanvasContext?,
        renderer: LibraryPinchTextRenderer,
        renderDeferredFooters: Bool = true
    ) -> Bool {
        guard let layout else { return false }
        let safeScale = max(scale, 0.01)
        let origin = layout.layerOrigin(scale: safeScale, pointer: pointer, viewportWidth: layout.viewportWidth)
        contentLayer.position = origin
        contentLayer.transform = CATransform3DMakeScale(safeScale, safeScale, 1)
        wrapperLayer.opacity = opacity

        if layout.isCompact {
            hasPendingVisibleFooters = false
            return false
        }
        guard renderDeferredFooters else {
            return false
        }
        if let context {
            let visibleMinY = (0 - Double(origin.y)) / safeScale - 80
            let visibleMaxY = (Double(viewport.height) - Double(origin.y)) / safeScale + 80
            var renderedBudget = 2
            var didRender = false
            var stillPending = false
            for tile in activeTiles where tile.needsFooterRender {
                guard let placement = tile.placement else { continue }
                let bottom = placement.footerFrame.isEmpty ? placement.thumbnailFrame.maxY : placement.footerFrame.maxY
                if Double(bottom) >= visibleMinY && Double(placement.thumbnailFrame.minY) <= visibleMaxY {
                    if renderedBudget > 0 {
                        tile.renderDeferredFooterIfNeeded(context: context, renderer: renderer)
                        renderedBudget -= 1
                        didRender = true
                    } else {
                        stillPending = true
                    }
                }
            }
            hasPendingVisibleFooters = stillPending
            return didRender
        } else {
            hasPendingVisibleFooters = false
            return false
        }
    }

    func clearPendingFooters() {
        hasPendingVisibleFooters = false
    }

    func needsThumbnailRefresh(itemID: String, isCompactImage: Bool) -> Bool {
        guard let layout, let tile = tilesByID[itemID] else { return false }
        return tile.needsThumbnailRefresh(isCompactImage: isCompactImage, tileIsCompact: layout.isCompact)
    }

    func refreshThumbnail(itemID: String, image: NSImage, isCompactImage: Bool) {
        guard let layout, let tile = tilesByID[itemID] else { return }
        tile.updateThumbnail(image, isCompactImage: isCompactImage, tileIsCompact: layout.isCompact)
    }

    func hide() {
        wrapperLayer.isHidden = true
    }

    func end() {
        recycleAll()
        for tile in spareTiles {
            tile.releaseBitmaps()
            tile.rootLayer.removeFromSuperlayer()
        }
        spareTiles.removeAll(keepingCapacity: false)
        for header in spareHeaders {
            header.contents = nil
            header.removeFromSuperlayer()
        }
        spareHeaders.removeAll(keepingCapacity: false)
        topStripLayer.contents = nil
        topStripLayer.isHidden = true
        layout = nil
        hasPendingVisibleFooters = false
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
        tilesByID.removeAll(keepingCapacity: true)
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
    var activeTileCount: Int { activeSheet.tileCount }
    var outgoingTileCount: Int { outgoingSheet.tileCount }
    var pooledTileCount: Int { activeSheet.pooledTileCount + outgoingSheet.pooledTileCount }
    var activeRenderedScale: Double { activeSheet.renderedScale }
    var hasPendingVisibleFooters: Bool { activeSheet.hasPendingVisibleFooters }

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
            renderer: renderer,
            renderAllVisibleFooters: true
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
        outgoingPointer: CGPoint? = nil,
        context: LibraryPinchCanvasContext
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        swap(&activeSheet, &outgoingSheet)
        ensureSheetOrder()
        activeSheet.resize(to: bounds)
        outgoingSheet.resize(to: bounds)
        outgoingSheet.clearPendingFooters()
        outgoingSheet.updateTransform(
            scale: outgoingScale,
            pointer: outgoingPointer ?? pointer,
            viewport: bounds.size,
            opacity: 1,
            context: nil,
            renderer: renderer,
            renderDeferredFooters: false
        )
        activeSheet.configure(
            layout: newLayout,
            scale: activeScale,
            pointer: pointer,
            viewport: bounds.size,
            context: context,
            renderer: renderer,
            renderAllVisibleFooters: false
        )
        CATransaction.commit()
    }

    @discardableResult
    func update(
        activeScale: Double,
        outgoingScale: Double?,
        pointer: CGPoint,
        outgoingPointer: CGPoint? = nil,
        outgoingOpacity: Float,
        context: LibraryPinchCanvasContext?,
        renderDeferredFooters: Bool = true
    ) -> Bool {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let didRenderFooter = activeSheet.updateTransform(
            scale: activeScale,
            pointer: pointer,
            viewport: bounds.size,
            opacity: 1,
            context: context,
            renderer: renderer,
            renderDeferredFooters: renderDeferredFooters
        )
        if let outgoingScale, outgoingOpacity > 0.001 {
            outgoingSheet.updateTransform(
                scale: outgoingScale,
                pointer: outgoingPointer ?? pointer,
                viewport: bounds.size,
                opacity: outgoingOpacity,
                context: nil,
                renderer: renderer,
                renderDeferredFooters: false
            )
        } else {
            outgoingSheet.hide()
        }
        CATransaction.commit()
        return didRenderFooter
    }

    func refreshThumbnail(itemID: String, image: NSImage, isCompactImage: Bool) {
        guard !isHidden else { return }
        let needsActive = activeSheet.needsThumbnailRefresh(itemID: itemID, isCompactImage: isCompactImage)
        let needsOutgoing = outgoingSheet.needsThumbnailRefresh(itemID: itemID, isCompactImage: isCompactImage)
        guard needsActive || needsOutgoing else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if needsActive {
            activeSheet.refreshThumbnail(itemID: itemID, image: image, isCompactImage: isCompactImage)
        }
        if needsOutgoing {
            outgoingSheet.refreshThumbnail(itemID: itemID, image: image, isCompactImage: isCompactImage)
        }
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
