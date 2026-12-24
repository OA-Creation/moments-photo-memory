import Foundation

/// Where everything goes on the pages of a memory book's PDF. The app
/// measures text with CoreText and draws what this lays out; the layout
/// itself is plain arithmetic, so Linux tests can check it.

public struct MemoryBookRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func offsetBy(dx: Double = 0, dy: Double) -> MemoryBookRect {
        MemoryBookRect(x: x + dx, y: y + dy, width: width, height: height)
    }

    public func intersects(_ other: MemoryBookRect) -> Bool {
        x < other.maxX && other.x < maxX && y < other.maxY && other.y < maxY
    }

    public func contains(_ other: MemoryBookRect) -> Bool {
        other.x >= x - 0.001 && other.maxX <= maxX + 0.001 && other.y >= y - 0.001 && other.maxY <= maxY + 0.001
    }
}

public enum MemoryBookTextStyle: String, Equatable, Sendable, CaseIterable {
    case coverTitle
    case coverDetail
    case coverNames
    case sectionLabel
    case dayHeading
    case body
    case albumCaption
    case caption
    case comment
    case footer
    case voiceQuote
}

/// A stretch of text in one look. An author run is drawn in that
/// person's colour.
public enum MemoryBookRun: Equatable, Sendable {
    case plain(String)
    case bold(String)
    case author(String, isOwn: Bool)

    public var string: String {
        switch self {
        case let .plain(text), let .bold(text), let .author(text, _): return text
        }
    }
}

public struct MemoryBookText: Equatable, Sendable {
    public var runs: [MemoryBookRun]
    public var style: MemoryBookTextStyle
    /// Lines end at the right edge, beside a photo on the right.
    public var isTrailing = false

    public init(_ runs: [MemoryBookRun], style: MemoryBookTextStyle) {
        self.runs = runs
        self.style = style
    }

    public var string: String { runs.map(\.string).joined() }
}

public struct MemoryBookPiece: Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case text(MemoryBookText)
        /// `fills`: the photo is cropped to fill its frame;
        /// otherwise the frame already has the photo's shape.
        case photo(id: String, fills: Bool)
        /// A subtle centered hairline divider when light days share a page.
        case divider
        /// A vector route-map frontispiece drawn for multi-stop chapters.
        case routeMap
    }

    public var content: Content
    public var frame: MemoryBookRect
}

public struct MemoryBookPage: Equatable, Sendable {
    public var pieces: [MemoryBookPiece]
    /// Left and right of the footer line: the chapter's name and the page
    /// number, or "Made with Moments" and the month on the cover.
    public var footer: (left: String, right: String)
    /// Horizontal origin and width of this page's text column (mirrored for
    /// odd/even bookbinding inner gutters).
    public var contentX: Double
    public var contentWidth: Double
    /// What can be changed on this page; nil on the cover and the map pages.
    public var album: AlbumPageInfo?

    public init(
        pieces: [MemoryBookPiece],
        footer: (left: String, right: String),
        contentX: Double = MemoryBookLayoutMetrics.a4.margin,
        contentWidth: Double = MemoryBookLayoutMetrics.a4.usableContentWidth
    ) {
        self.pieces = pieces
        self.footer = footer
        self.contentX = contentX
        self.contentWidth = contentWidth
    }

    public static func == (lhs: MemoryBookPage, rhs: MemoryBookPage) -> Bool {
        lhs.pieces == rhs.pieces
            && lhs.footer.left == rhs.footer.left
            && lhs.footer.right == rhs.footer.right
            && lhs.contentX == rhs.contentX
            && lhs.contentWidth == rhs.contentWidth
    }

    public var photoIDs: [String] {
        pieces.compactMap { piece in
            if case let .photo(id, _) = piece.content { return id }
            return nil
        }
    }

    public var text: String {
        pieces.compactMap { piece in
            if case let .text(text) = piece.content { return text.string }
            return nil
        }.joined(separator: "\n")
    }
}

public struct MemoryBookLayoutMetrics: Equatable, Sendable {
    /// A4 portrait in points.
    public var pageWidth = 595.28
    public var pageHeight = 841.89
    public var margin = 56.0
    public var horizontalMargin: Double?
    /// Room kept at the bottom for the footer line.
    public var footerHeight = 22.0
    public var blockSpacing = 14.0
    /// Between a photo and its caption, and between lines of one block.
    public var innerSpacing = 6.0
    public var columnGap = 18.0
    public var commentIndent = 16.0
    /// The tallest a photo on its own may be.
    public var singlePhotoMaxHeight = 380.0
    /// The tallest a photo in a pair may be.
    public var pairPhotoMaxHeight = 220.0
    /// The cover photo's height as a share of the text width.
    public var coverPhotoRatio = 0.85
    /// Subtle bookbinding inner margin mirrored across recto/verso pages.
    public var mirrorGutter = 10.0
    /// Height of the vector route-map frontispiece on multi-stop chapters.
    public var routeMapHeight = 220.0
    /// Generous vertical gap (including hairline rule) between light days sharing a page.
    public var dayDividerSpace = 26.0
    /// Minimum share of page height remaining to allow a light day to share a page.
    public var sharedDayMinimumRemainingShare = 0.45

    public init() {}

    public static let a4 = MemoryBookLayoutMetrics()

    public var contentWidth: Double { pageWidth - (horizontalMargin ?? margin) * 2 }
    public var usableContentWidth: Double { max(1, contentWidth - mirrorGutter) }
    public var contentHeight: Double { pageHeight - margin * 2 - footerHeight }

    /// Horizontal origin of the text column on 0-based `pageIndex`.
    /// Recto (1-based odd page, even index) shifts inward from the left spine;
    /// verso (1-based even page, odd index) starts at `margin`, leaving the spine on the right.
    public func pageOriginX(forPageIndex pageIndex: Int) -> Double {
        (horizontalMargin ?? margin) + (pageIndex.isMultiple(of: 2) ? mirrorGutter : 0)
    }
}

public enum MemoryBookLayout {
    /// The height `text` takes when wrapped at `width`.
    public typealias Measure = @Sendable (_ text: MemoryBookText, _ width: Double) -> Double

    public struct Input: Sendable {
        /// A prepared book (see ``MemoryBookPlan/prepared(_:options:calendar:)``).
        public var document: MemoryBookDocument
        public var strings: MemoryBookStrings
        /// Width over height of each photo; 4:3 when unknown.
        public var aspectRatios: [String: Double]
        /// The photo on the cover, if any.
        public var coverPhotoID: String?
        /// The right side of the cover's footer, such as the month of export.
        public var coverFooterRight: String
        /// "Made with Moments".
        public var madeWith: String
        /// Per-photo capture time zone offsets (minutes from UTC), so captions
        /// show the time where each photo was taken rather than the Mac's clock.
        public var photoTimeZoneOffsets: [String: Int]
        /// Optional zone-aware photo caption formatter.
        public var photoCaptionInZone: (@Sendable (_ date: Date?, _ timeZoneOffsetMinutes: Int?, _ placeName: String?) -> String)?
        /// True when the chapter has >= 2 distinct route stops and should include
        /// a vector route-map frontispiece before the first day.
        public var includesRouteMap: Bool

        public init(
            document: MemoryBookDocument,
            strings: MemoryBookStrings,
            aspectRatios: [String: Double] = [:],
            coverPhotoID: String? = nil,
            coverFooterRight: String = "",
            madeWith: String,
            photoTimeZoneOffsets: [String: Int] = [:],
            photoCaptionInZone: (@Sendable (_ date: Date?, _ timeZoneOffsetMinutes: Int?, _ placeName: String?) -> String)? = nil,
            includesRouteMap: Bool = false
        ) {
            self.document = document
            self.strings = strings
            self.aspectRatios = aspectRatios
            self.coverPhotoID = coverPhotoID
            self.coverFooterRight = coverFooterRight
            self.madeWith = madeWith
            self.photoTimeZoneOffsets = photoTimeZoneOffsets
            self.photoCaptionInZone = photoCaptionInZone
            self.includesRouteMap = includesRouteMap
        }
    }

    struct Block {
        var height: Double
        var pieces: [MemoryBookPiece]
        var keepsWithNext = false
        var startsPage = false
        var sharedDayMinimumRemainingShare: Double? = nil
        var sharedPageLeadingSpace = 0.0
    }

    /// The pages, in order. Positions are in points from the page's top-left.
    public static func pages(_ input: Input, metrics: MemoryBookLayoutMetrics = .a4, measure: Measure) -> [MemoryBookPage] {
        let laidOut = blocks(input, metrics: metrics, measure: measure)
        let indexes = MemoryBookPagination.pages(
            laidOut.map {
                MemoryBookPagination.Block(
                    height: $0.height,
                    keepsWithNext: $0.keepsWithNext,
                    startsPage: $0.startsPage,
                    sharedDayMinimumRemainingShare: $0.sharedDayMinimumRemainingShare,
                    sharedPageLeadingSpace: $0.sharedPageLeadingSpace
                )
            },
            pageHeight: metrics.contentHeight,
            spacing: metrics.blockSpacing
        )
        let columnWidth = metrics.usableContentWidth
        return indexes.enumerated().map { (pageIndex: Int, blockIndexes: [Int]) -> MemoryBookPage in
            let originX = metrics.pageOriginX(forPageIndex: pageIndex)
            var y = metrics.margin
            var pieces: [MemoryBookPiece] = []
            for (position, index) in blockIndexes.enumerated() {
                let block = laidOut[index]
                if position > 0 {
                    y += metrics.blockSpacing
                    if block.sharedPageLeadingSpace > 0 {
                        let dividerY = y + (block.sharedPageLeadingSpace / 2).rounded(.down)
                        pieces.append(MemoryBookPiece(
                            content: .divider,
                            frame: MemoryBookRect(x: originX, y: dividerY, width: columnWidth, height: 1)
                        ))
                        y += block.sharedPageLeadingSpace
                    }
                }
                pieces.append(contentsOf: block.pieces.map {
                    MemoryBookPiece(content: $0.content, frame: $0.frame.offsetBy(dx: originX, dy: y))
                })
                y += block.height
            }
            let footer = pageIndex == 0
                ? (left: input.madeWith, right: input.coverFooterRight)
                : (left: input.document.title, right: String(pageIndex + 1))
            return MemoryBookPage(pieces: pieces, footer: footer, contentX: originX, contentWidth: columnWidth)
        }
    }

    /// True when a day has at most 2 photos, all short without comments, and
    /// brief day/place notes so it can share a page cleanly with a light neighbour.
    static func isLightDay(_ day: MemoryBookDay) -> Bool {
        guard day.photos.count <= 2 else { return false }
        guard day.photos.allSatisfy(MemoryBookPlan.isShort) else { return false }
        let noteLength = day.memories.reduce(0) { $0 + $1.text.count }
            + day.placeNotes.reduce(0) { $0 + $1.text.count }
        return noteLength <= 120
    }

    static func blocks(_ input: Input, metrics: MemoryBookLayoutMetrics, measure: Measure) -> [Block] {
        let document = input.document
        let strings = input.strings
        let width = metrics.usableContentWidth
        var blocks: [Block] = []

        // The cover: photo, title, dates and places, whose memories these are.
        var cover = Stack(x: 0, width: width, spacing: metrics.innerSpacing)
        if let id = input.coverPhotoID {
            cover.photo(id, width: width, height: (width * metrics.coverPhotoRatio).rounded(), fills: true)
            cover.space(10)
        }
        cover.text(MemoryBookText([.plain(document.title)], style: .coverTitle), measure)
        var details: [String] = []
        if document.startDate != nil || document.endDate != nil {
            details.append(strings.dateRange(document.startDate, document.endDate))
        }
        if !document.placeNames.isEmpty { details.append(document.placeNames.joined(separator: ", ")) }
        if !details.isEmpty { cover.text(MemoryBookText([.plain(details.joined(separator: " · "))], style: .coverDetail), measure) }
        cover.text(MemoryBookText([.plain(strings.memoriesOf)], style: .coverNames), measure)
        blocks.append(cover.block(startsPage: true, keepsWithNext: !input.includesRouteMap && !document.chapterMemories.isEmpty))

        if input.includesRouteMap {
            let mapFrame = MemoryBookRect(x: 0, y: 0, width: width, height: metrics.routeMapHeight)
            blocks.append(Block(
                height: metrics.routeMapHeight,
                pieces: [MemoryBookPiece(content: .routeMap, frame: mapFrame)],
                keepsWithNext: !document.chapterMemories.isEmpty,
                startsPage: true
            ))
        }

        if !document.chapterMemories.isEmpty {
            blocks.append(textBlock(MemoryBookText([.plain(strings.beforeWeBegin)], style: .sectionLabel), x: 0, width: width, measure: measure, keepsWithNext: true))
            for note in document.chapterMemories {
                blocks.append(contentsOf: noteBlocks(note.text, author: note.showsAuthor ? strings.author(note.isOwn) : "", isOwn: note.isOwn, style: .body, x: 0, width: width, measure: measure))
            }
        }

        for (dayIndex, day) in document.days.enumerated() {
            let sharesWhenLight = dayIndex > 0 && isLightDay(day)
            var heading = textBlock(
                MemoryBookText([.plain(strings.heading(for: day))], style: .dayHeading),
                x: 0,
                width: width,
                measure: measure,
                keepsWithNext: true,
                startsPage: !sharesWhenLight
            )
            if sharesWhenLight {
                heading.sharedDayMinimumRemainingShare = metrics.sharedDayMinimumRemainingShare
                heading.sharedPageLeadingSpace = metrics.dayDividerSpace
            }
            blocks.append(heading)

            var leadNotes: [Block] = []
            for note in day.memories {
                leadNotes.append(contentsOf: noteBlocks(note.text, author: note.showsAuthor ? strings.author(note.isOwn) : "", isOwn: note.isOwn, style: .body, x: 0, width: width, measure: measure))
            }
            for note in day.placeNotes {
                leadNotes.append(contentsOf: noteBlocks(note.text, lead: note.placeName, author: strings.author(note.isOwn), isOwn: note.isOwn, style: .body, x: 0, width: width, measure: measure))
            }
            if sharesWhenLight, !day.photos.isEmpty, !leadNotes.isEmpty {
                for index in leadNotes.indices {
                    leadNotes[index].keepsWithNext = true
                }
            }
            blocks.append(contentsOf: leadNotes)

            for row in MemoryBookPlan.rows(day.photos) {
                if row.count == 2 {
                    blocks.append(contentsOf: pairBlocks(row, input: input, metrics: metrics, measure: measure))
                } else if let photo = row.first {
                    blocks.append(contentsOf: singleBlocks(photo, input: input, metrics: metrics, measure: measure))
                }
            }
        }
        return blocks
    }

    /// A photo on its own: portrait photos with written memories use a classic
    /// two-column editorial spread (photo left, serif text right); long overflow
    /// paragraphs flow full-width beneath so nothing is clipped across pages.
    static func singleBlocks(_ photo: MemoryBookPhoto, input: Input, metrics: MemoryBookLayoutMetrics, measure: Measure) -> [Block] {
        let width = metrics.usableContentWidth
        let ratio = aspect(photo.id, input)
        if ratio < 0.95, !photo.memories.isEmpty {
            if let editorial = portraitEditorialBlocks(photo, ratio: ratio, input: input, metrics: metrics, measure: measure) {
                return editorial
            }
        }
        var height = width / ratio
        var photoWidth = width
        if height > metrics.singlePhotoMaxHeight {
            height = metrics.singlePhotoMaxHeight
            photoWidth = height * ratio
        }
        photoWidth = photoWidth.rounded(.down)
        height = height.rounded(.down)
        let photoX = ((width - photoWidth) / 2).rounded(.down)
        let captionX = photoWidth < 160 ? 0.0 : photoX
        let captionWidth = photoWidth < 160 ? width : photoWidth
        var pieces = [
            MemoryBookPiece(content: .photo(id: photo.id, fills: false), frame: MemoryBookRect(x: photoX, y: 0, width: photoWidth, height: height)),
        ]
        let captionText = caption(photo, input)
        let captionHeight = measure(captionText, captionWidth).rounded(.up)
        let captionY = height + metrics.innerSpacing
        pieces.append(MemoryBookPiece(content: .text(captionText), frame: MemoryBookRect(x: captionX, y: captionY, width: captionWidth, height: captionHeight)))
        var blocks = [Block(height: captionY + captionHeight, pieces: pieces, keepsWithNext: !photo.memories.isEmpty)]
        blocks += photoNotes(photo, input: input, metrics: metrics, width: width, measure: measure)
        return blocks
    }

    static func photoNotes(_ photo: MemoryBookPhoto, input: Input, metrics: MemoryBookLayoutMetrics, width: Double, measure: Measure) -> [Block] {
        var blocks: [Block] = []
        for memory in photo.memories {
            let indent = memory.isVoiceTranscript ? (metrics.commentIndent * 0.75).rounded(.down) : 0
            let style: MemoryBookTextStyle = memory.isVoiceTranscript ? .voiceQuote : .body
            blocks.append(contentsOf: noteBlocks(
                memory.text, author: input.strings.author(memory.isOwn), isOwn: memory.isOwn,
                style: style, quote: memory.isVoiceTranscript, x: indent, width: width - indent, measure: measure
            ))
            for comment in memory.comments {
                let indent = metrics.commentIndent * Double(1 + min(max(comment.depth, 0), 1))
                let name = input.strings.author(comment.isOwn)
                let text = MemoryBookText([.author(name + nameSeparator(name), isOwn: comment.isOwn), .plain(comment.text)], style: .comment)
                blocks.append(textBlock(text, x: indent, width: width - indent, measure: measure))
            }
        }
        return blocks
    }

    private struct EditorialLine {
        let text: MemoryBookText
        let indent: Double
        let spacingBefore: Double
    }

    private static func portraitEditorialBlocks(
        _ photo: MemoryBookPhoto,
        ratio: Double,
        input: Input,
        metrics: MemoryBookLayoutMetrics,
        measure: Measure
    ) -> [Block]? {
        let width = metrics.usableContentWidth
        let maxLeftWidth = ((width - metrics.columnGap) * 0.48).rounded(.down)
        guard maxLeftWidth >= 120 else { return nil }
        var photoHeight = maxLeftWidth / ratio
        var photoWidth = maxLeftWidth
        if photoHeight > metrics.singlePhotoMaxHeight {
            photoHeight = metrics.singlePhotoMaxHeight
            photoWidth = photoHeight * ratio
        }
        photoWidth = photoWidth.rounded(.down)
        photoHeight = photoHeight.rounded(.down)
        let rightX = photoWidth + metrics.columnGap
        let rightWidth = width - rightX
        guard rightWidth >= 160 else { return nil }

        var leftStack = Stack(x: 0, width: photoWidth, spacing: metrics.innerSpacing)
        leftStack.photo(photo.id, width: photoWidth, height: photoHeight, fills: false)
        leftStack.text(caption(photo, input), measure)

        var lines: [EditorialLine] = []
        for (memoryIndex, memory) in photo.memories.enumerated() {
            let paragraphs = MemoryBookPlan.paragraphs(memory.text)
            let author = input.strings.author(memory.isOwn)
            let style: MemoryBookTextStyle = memory.isVoiceTranscript ? .voiceQuote : .body
            let indent = memory.isVoiceTranscript ? min((metrics.commentIndent * 0.75).rounded(.down), rightWidth * 0.15) : 0
            for (index, paragraph) in paragraphs.enumerated() {
                let text = memory.isVoiceTranscript
                    ? voiceQuoteParagraph(paragraph, isFirst: index == 0, isLast: index == paragraphs.count - 1)
                    : paragraph
                var runs: [MemoryBookRun] = [.plain(text)]
                if index == paragraphs.count - 1 {
                    runs.append(.author(" — " + author, isOwn: memory.isOwn))
                }
                let gap = (memoryIndex == 0 && index == 0) ? 0.0 : (index == 0 ? metrics.blockSpacing : metrics.innerSpacing)
                lines.append(EditorialLine(text: MemoryBookText(runs, style: style), indent: indent, spacingBefore: gap))
            }
            for comment in memory.comments {
                let indent = metrics.commentIndent * Double(1 + min(max(comment.depth, 0), 1))
                let name = input.strings.author(comment.isOwn)
                let text = MemoryBookText([.author(name + nameSeparator(name), isOwn: comment.isOwn), .plain(comment.text)], style: .comment)
                lines.append(EditorialLine(text: text, indent: min(indent, rightWidth * 0.25), spacingBefore: metrics.innerSpacing))
            }
        }
        guard !lines.isEmpty else { return nil }

        let sideBudget = min(metrics.contentHeight, max(leftStack.height + 100, metrics.singlePhotoMaxHeight))
        var rightPieces: [MemoryBookPiece] = []
        var rightY = 0.0
        var consumed = 0
        for line in lines {
            let lineWidth = max(40, rightWidth - line.indent)
            let lineHeight = measure(line.text, lineWidth).rounded(.up)
            let gap = rightPieces.isEmpty ? 0.0 : line.spacingBefore
            if rightY + gap + lineHeight > sideBudget {
                break
            }
            rightY += gap
            rightPieces.append(MemoryBookPiece(
                content: .text(line.text),
                frame: MemoryBookRect(x: rightX + line.indent, y: rightY, width: lineWidth, height: lineHeight)
            ))
            rightY += lineHeight
            consumed += 1
        }
        // If even the opening paragraph is too tall for the side column, fall back
        // to full-width stacked layout so prose stays comfortable to read.
        guard consumed > 0 else { return nil }

        let remaining = lines.dropFirst(consumed)
        var blocks = [Block(
            height: max(leftStack.height, rightY),
            pieces: leftStack.pieces + rightPieces,
            keepsWithNext: !remaining.isEmpty
        )]
        for line in remaining {
            let indent = line.indent
            blocks.append(textBlock(line.text, x: indent, width: width - indent, measure: measure))
        }
        return blocks
    }

    /// Two photos with short memories side by side at equal photo height,
    /// dividing width in proportion to `w1/h1 : w2/h2` so mixed landscape and
    /// portrait pairs align cleanly top and bottom.
    static func pairBlocks(_ photos: [MemoryBookPhoto], input: Input, metrics: MemoryBookLayoutMetrics, measure: Measure) -> [Block] {
        guard photos.count == 2 else {
            return photos.flatMap { singleBlocks($0, input: input, metrics: metrics, measure: measure) }
        }
        let width = metrics.usableContentWidth
        let r1 = aspect(photos[0].id, input)
        let r2 = aspect(photos[1].id, input)
        let availableWidth = width - metrics.columnGap
        var sharedHeight = min(metrics.pairPhotoMaxHeight, availableWidth / (r1 + r2)).rounded(.down)
        var w1 = (sharedHeight * r1).rounded(.down)
        var w2 = (sharedHeight * r2).rounded(.down)
        while w1 + metrics.columnGap + w2 > width, sharedHeight > 1 {
            sharedHeight -= 1
            w1 = (sharedHeight * r1).rounded(.down)
            w2 = (sharedHeight * r2).rounded(.down)
        }
        if min(w1, w2) < 85 {
            return photos.flatMap { singleBlocks($0, input: input, metrics: metrics, measure: measure) }
        }

        let widths = [w1, w2]
        let totalWidth = w1 + metrics.columnGap + w2
        let startX = ((width - totalWidth) / 2).rounded(.down)
        let origins = [startX, startX + w1 + metrics.columnGap]

        var pieces: [MemoryBookPiece] = []
        var height = 0.0
        for (index, photo) in photos.enumerated() {
            let columnWidth = widths[index]
            var stack = Stack(x: origins[index], width: columnWidth, spacing: metrics.innerSpacing)
            stack.photo(photo.id, width: columnWidth, height: sharedHeight, fills: false)
            stack.text(caption(photo, input), measure)
            for memory in photo.memories {
                let text = memory.isVoiceTranscript
                    ? authored(voiceQuoteText(memory.text), author: input.strings.author(memory.isOwn), isOwn: memory.isOwn, style: .voiceQuote)
                    : authored(memory.text, author: input.strings.author(memory.isOwn), isOwn: memory.isOwn, style: .body)
                stack.text(text, indent: memory.isVoiceTranscript ? 8 : 0, measure)
            }
            pieces.append(contentsOf: stack.pieces)
            height = max(height, stack.height)
        }
        return [Block(height: height, pieces: pieces)]
    }

    /// Backwards-compatible single-block wrapper for two-photo rows.
    static func pairBlock(_ photos: [MemoryBookPhoto], input: Input, metrics: MemoryBookLayoutMetrics, measure: Measure) -> Block {
        let laidOut = pairBlocks(photos, input: input, metrics: metrics, measure: measure)
        if laidOut.count == 1, let first = laidOut.first { return first }
        var pieces: [MemoryBookPiece] = []
        var y = 0.0
        for (index, block) in laidOut.enumerated() {
            if index > 0 { y += metrics.blockSpacing }
            pieces.append(contentsOf: block.pieces.map { MemoryBookPiece(content: $0.content, frame: $0.frame.offsetBy(dy: y)) })
            y += block.height
        }
        return Block(height: y, pieces: pieces)
    }

    /// A note split at its paragraphs, the name after the last one, so a
    /// long note doesn't need a page to itself.
    static func noteBlocks(
        _ text: String,
        lead: String? = nil,
        author: String,
        isOwn: Bool,
        style: MemoryBookTextStyle,
        quote: Bool = false,
        x: Double,
        width: Double,
        measure: Measure
    ) -> [Block] {
        let paragraphs = MemoryBookPlan.paragraphs(text)
        return paragraphs.enumerated().map { (index: Int, paragraph: String) -> Block in
            var runs: [MemoryBookRun] = []
            if index == 0, let lead { runs.append(.bold(lead + "  ")) }
            let body = quote ? voiceQuoteParagraph(paragraph, isFirst: index == 0, isLast: index == paragraphs.count - 1) : paragraph
            runs.append(.plain(body))
            if index == paragraphs.count - 1, !author.isEmpty { runs.append(.author(" — " + author, isOwn: isOwn)) }
            return textBlock(MemoryBookText(runs, style: style), x: x, width: width, measure: measure, keepsWithNext: index < paragraphs.count - 1)
        }
    }

    static func authored(_ text: String, author: String, isOwn: Bool, style: MemoryBookTextStyle) -> MemoryBookText {
        MemoryBookText([.plain(MemoryBookPlan.paragraphs(text).joined(separator: "\n")), .author(" — " + author, isOwn: isOwn)], style: style)
    }

    /// Wraps a voice transcript in typographic quotation marks unless already quoted.
    public static func voiceQuoteText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if (trimmed.hasPrefix("“") && trimmed.hasSuffix("”")) || (trimmed.hasPrefix("「") && trimmed.hasSuffix("」")) {
            return trimmed
        }
        return "“" + trimmed + "”"
    }

    private static func voiceQuoteParagraph(_ paragraph: String, isFirst: Bool, isLast: Bool) -> String {
        if isFirst && isLast { return voiceQuoteText(paragraph) }
        let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        let lead = (isFirst && !trimmed.hasPrefix("“") && !trimmed.hasPrefix("「")) ? "“" : ""
        let tail = (isLast && !trimmed.hasSuffix("”") && !trimmed.hasSuffix("」")) ? "”" : ""
        return lead + trimmed + tail
    }

    static func caption(_ photo: MemoryBookPhoto, _ input: Input) -> MemoryBookText {
        if let formatter = input.photoCaptionInZone, let offset = input.photoTimeZoneOffsets[photo.id] {
            return MemoryBookText([.plain(formatter(photo.date, offset, photo.placeName))], style: .caption)
        }
        return caption(photo, input.strings)
    }

    static func caption(_ photo: MemoryBookPhoto, _ strings: MemoryBookStrings) -> MemoryBookText {
        MemoryBookText([.plain(strings.photoCaption(photo.date, photo.placeName))], style: .caption)
    }

    static func textBlock(
        _ text: MemoryBookText,
        x: Double,
        width: Double,
        measure: Measure,
        keepsWithNext: Bool = false,
        startsPage: Bool = false
    ) -> Block {
        let height = measure(text, width).rounded(.up)
        return Block(
            height: height,
            pieces: [MemoryBookPiece(content: .text(text), frame: MemoryBookRect(x: x, y: 0, width: width, height: height))],
            keepsWithNext: keepsWithNext,
            startsPage: startsPage
        )
    }

    /// "A: " in Latin text, "A：" in Chinese or Japanese.
    static func nameSeparator(_ name: String) -> String {
        name.unicodeScalars.contains { (0x3040...0x9FFF).contains($0.value) } ? "：" : ": "
    }

    static func aspect(_ id: String, _ input: Input) -> Double {
        guard let ratio = input.aspectRatios[id], ratio.isFinite, ratio > 0.05, ratio < 20 else { return 4.0 / 3.0 }
        return ratio
    }

    /// Pieces stacked top to bottom in one column.
    struct Stack {
        let x: Double
        let width: Double
        let spacing: Double
        var pieces: [MemoryBookPiece] = []
        var height = 0.0
        private var needsSpacing = false

        init(x: Double, width: Double, spacing: Double) {
            self.x = x
            self.width = width
            self.spacing = spacing
        }

        mutating func photo(_ id: String, width photoWidth: Double, height photoHeight: Double, fills: Bool) {
            if needsSpacing { height += spacing }
            pieces.append(MemoryBookPiece(content: .photo(id: id, fills: fills), frame: MemoryBookRect(x: x, y: height, width: photoWidth, height: photoHeight)))
            height += photoHeight
            needsSpacing = true
        }

        mutating func text(_ text: MemoryBookText, indent: Double = 0, _ measure: Measure) {
            if needsSpacing { height += spacing }
            let boxWidth = max(20, width - indent)
            let textHeight = measure(text, boxWidth).rounded(.up)
            pieces.append(MemoryBookPiece(content: .text(text), frame: MemoryBookRect(x: x + indent, y: height, width: boxWidth, height: textHeight)))
            height += textHeight
            needsSpacing = true
        }

        mutating func space(_ amount: Double) {
            height += amount
            needsSpacing = false
        }

        func block(startsPage: Bool = false, keepsWithNext: Bool = false) -> Block {
            Block(height: height, pieces: pieces, keepsWithNext: keepsWithNext, startsPage: startsPage)
        }
    }
}

extension MemoryBookPlan {
    /// A note's paragraphs, trimmed, blank ones dropped.
    public static func paragraphs(_ text: String) -> [String] {
        let parts = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? [text.trimmingCharacters(in: .whitespacesAndNewlines)] : parts
    }
}
