import Foundation

/// Where the photos and words of one album page go. Each kind of page has a
/// few ways to be laid out; the first is the automatic one.
struct AlbumPageLayout {
    typealias Block = MemoryBookLayout.Block

    struct Draft {
        /// Pieces in the text column; x counts from the column's left edge.
        var column: [MemoryBookPiece] = []
        /// Pieces reaching the paper's edge, in page coordinates.
        var edge: [MemoryBookPiece] = []
        var fillsPage = false
        /// The photos shown or written about, and the page's other layouts.
        var photos: [String] = []
        var others: [Draft] = []
        var info: AlbumPageInfo?

        var largestPhoto: Double {
            (column + edge).reduce(0) { largest, piece in
                guard case .photo = piece.content else { return largest }
                return max(largest, piece.frame.width * piece.frame.height)
            }
        }
    }

    let input: MemoryBookLayout.Input
    let m: MemoryBookLayoutMetrics
    let measure: MemoryBookLayout.Measure

    init(input: MemoryBookLayout.Input, m: MemoryBookLayoutMetrics, measure: @escaping MemoryBookLayout.Measure) {
        self.input = input
        self.m = m
        self.measure = measure
    }

    private var width: Double { m.usableContentWidth }
    private var height: Double { m.contentHeight }
    /// The rules' distances are for A5; larger paper scales them.
    var unit: Double { width / 339.53 }
    let wordGap = 5.0

    // MARK: Words

    func ratio(_ photo: MemoryBookPhoto) -> Double { MemoryBookLayout.aspect(photo.id, input) }

    func block(_ text: MemoryBookText) -> Block { MemoryBookLayout.textBlock(text, x: 0, width: width, measure: measure) }

    /// A photo's day and place, then everything written about it.
    func wordBlocks(_ photo: MemoryBookPhoto, width: Double? = nil) -> [Block] {
        let width = width ?? self.width
        var label = MemoryBookLayout.caption(photo, input)
        label.style = .albumCaption
        let caption = label.string.isBlank ? [] : [MemoryBookLayout.textBlock(label, x: 0, width: width, measure: measure)]
        return caption + MemoryBookLayout.photoNotes(photo, input: input, metrics: m, width: width, measure: measure)
    }

    /// Measured once per width: a page tries the same rows many times.
    func words(_ photo: MemoryBookPhoto, width: Double? = nil) -> Block {
        let key = "\(width ?? self.width) \(photo.id)"
        if let known = measured.blocks[key], known.photo == photo { return known.block }
        let block = stack(wordBlocks(photo, width: width), gap: wordGap)
        measured.blocks[key] = (photo, block)
        return block
    }

    private final class Measured { var blocks: [String: (photo: MemoryBookPhoto, block: Block)] = [:] }
    private let measured = Measured()

    private func stack(_ blocks: [Block], gap: Double) -> Block {
        var result = Block(height: 0, pieces: [])
        for block in blocks where !block.pieces.isEmpty {
            if !result.pieces.isEmpty { result.height += gap }
            result.pieces += moved(block.pieces, y: result.height)
            result.height += block.height
        }
        return result
    }

    private func moved(_ pieces: [MemoryBookPiece], x: Double = 0, y: Double) -> [MemoryBookPiece] {
        pieces.map { MemoryBookPiece(content: $0.content, frame: $0.frame.offsetBy(dx: x, dy: y)) }
    }

    /// The text cut to `limit` with an ellipsis: only for headings, whose
    /// words are also in the app and in the captions.
    private func fitted(_ text: MemoryBookText, limit: Double) -> MemoryBookText {
        guard measure(text, width) > limit else { return text }
        let value = text.string
        var low = 0, high = value.count
        while low < high {
            let middle = (low + high + 1) / 2
            let short = MemoryBookText([.plain(String(value.prefix(middle)) + "…")], style: text.style)
            if measure(short, width) <= limit { low = middle } else { high = middle - 1 }
        }
        return MemoryBookText([.plain(String(value.prefix(low)) + "…")], style: text.style)
    }

    func heading(_ title: String, subtitle: String?, places: [String]) -> Block {
        var lines = [block(fitted(MemoryBookText([.plain(title)], style: .coverTitle), limit: height / 5))]
        if let subtitle, !subtitle.isBlank {
            lines.append(block(fitted(MemoryBookText([.plain(subtitle)], style: .coverNames), limit: height / 10)))
        } else if !places.isEmpty {
            // The whole place stays in the caption.
            lines.append(block(fitted(MemoryBookText([.plain(places.prefix(5).joined(separator: " · "))], style: .coverDetail), limit: height / 10)))
        }
        return stack(lines, gap: 3)
    }

    /// A heading with words under it, as one block.
    func under(_ heading: Block, _ blocks: [Block]) -> Block {
        let words = stack(blocks, gap: m.blockSpacing), top = heading.height + 22 * unit
        return Block(height: top + words.height, pieces: heading.pieces + moved(words.pieces, y: top))
    }

    /// Text over as many pages as it needs. A block taller than what is left
    /// moves on; one taller than a page is cut, at a space when one is near,
    /// and keeps the writer's name on the side the name is on.
    func flow(_ blocks: [Block], first: Double, others: Double, gap: Double) -> [Block] {
        var pages: [Block] = [], page = Block(height: 0, pieces: [])
        var room: Double { pages.isEmpty ? first : others }
        for block in blocks {
            guard let piece = block.pieces.first, case let .text(text) = piece.content else { continue }
            func line(_ runs: [MemoryBookRun]) -> Block {
                MemoryBookLayout.textBlock(MemoryBookText(runs, style: text.style), x: piece.frame.x, width: piece.frame.width, measure: measure)
            }
            var pending = text.runs
            while !pending.isEmpty {
                let whole = line(pending)
                let used = page.pieces.isEmpty ? 0 : page.height + gap
                if used + whole.height <= room {
                    page = stack([page, whole], gap: gap)
                    break
                }
                // Words that would leave only their label behind are cut instead.
                let labelAlone = page.pieces.count == 1 && Self.isLabel(page.pieces[0])
                if whole.height <= others, !page.pieces.isEmpty, !labelAlone {
                    pages.append(page)
                    page = Block(height: 0, pieces: [])
                    continue
                }
                var low = page.pieces.isEmpty ? 1 : 0, high = pending.reduce(0) { $0 + $1.string.count }
                while low < high {
                    let middle = (low + high + 1) / 2
                    if used + line(Self.split(pending, at: middle).0).height <= room { low = middle } else { high = middle - 1 }
                }
                let (start, end) = Self.split(pending, at: Self.nearSpace(pending, before: low))
                if !start.isEmpty { page = stack([page, line(start)], gap: gap) }
                pages.append(page)
                page = Block(height: 0, pieces: [])
                pending = end
            }
        }
        return page.pieces.isEmpty ? pages : pages + [page]
    }

    /// One page of text as two: between blocks, else inside the only one.
    func halves(_ page: Block) -> [Block] {
        let pieces = page.pieces
        if let piece = pieces.last, pieces.count == 1 || (pieces.count == 2 && Self.isLabel(pieces[0])),
           case let .text(text) = piece.content, text.string.count > 1 {
            // One text, with or without its label: part of it stays with the label.
            let (start, end) = Self.split(text.runs, at: Self.nearSpace(text.runs, before: text.string.count / 2))
            let parts = [start, end].map {
                MemoryBookLayout.textBlock(MemoryBookText($0, style: text.style), x: piece.frame.x, width: piece.frame.width, measure: measure)
            }
            return [Block(height: piece.frame.y + parts[0].height, pieces: pieces.dropLast() + moved(parts[0].pieces, y: piece.frame.y)), parts[1]]
        }
        guard pieces.count > 1 else { return [page] }
        // A label never stands alone.
        let first = pieces.count > 2 ? 2 : 1
        let cut = (first..<pieces.count).min { abs(pieces[$0].frame.y - page.height / 2) < abs(pieces[$1].frame.y - page.height / 2) } ?? first
        let top = pieces[cut].frame.y
        return [Block(height: pieces[cut - 1].frame.maxY, pieces: Array(pieces[..<cut])),
                Block(height: page.height - top, pieces: moved(Array(pieces[cut...]), y: -top))]
    }

    /// A photo's day and place, or the line above the summary.
    private static func isLabel(_ piece: MemoryBookPiece) -> Bool {
        guard case let .text(text) = piece.content else { return false }
        return text.style == .albumCaption || text.style == .sectionLabel
    }

    private static func nearSpace(_ runs: [MemoryBookRun], before limit: Int) -> Int {
        let start = Array(runs.map(\.string).joined().prefix(limit))
        guard let space = start.lastIndex(where: \.isWhitespace), start.count - space <= 24, space > 0 else { return limit }
        return space + 1
    }

    private static func split(_ runs: [MemoryBookRun], at limit: Int) -> ([MemoryBookRun], [MemoryBookRun]) {
        var left: [MemoryBookRun] = [], right: [MemoryBookRun] = [], n = limit
        for run in runs {
            func part(_ text: Substring) -> MemoryBookRun {
                switch run {
                case .plain: return .plain(String(text))
                case .bold: return .bold(String(text))
                case let .author(_, isOwn): return .author(String(text), isOwn: isOwn)
                }
            }
            let count = run.string.count
            if n > 0 { left.append(part(run.string.prefix(n))) }
            if n < count { right.append(part(run.string.dropFirst(n))) }
            n = max(0, n - count)
        }
        return (left, right)
    }

    // MARK: Pages without choices

    private func photo(_ id: String, x: Double, y: Double, width: Double, height: Double, fills: Bool = false) -> MemoryBookPiece {
        MemoryBookPiece(content: .photo(id: id, fills: fills), frame: MemoryBookRect(x: x, y: y, width: width, height: height))
    }

    func cover() -> Draft {
        let document = input.document
        var blocks: [Block] = []
        if let id = input.coverPhotoID {
            let h = min(height * 0.6, (width * 0.72).rounded())
            blocks.append(Block(height: h + 10, pieces: [photo(id, x: 0, y: 0, width: width, height: h, fills: true)]))
        }
        var details = document.startDate == nil && document.endDate == nil ? [] : [input.strings.dateRange(document.startDate, document.endDate)]
        if !document.placeNames.isEmpty { details.append(document.placeNames.joined(separator: ", ")) }
        for (value, style, share) in [(document.title, MemoryBookTextStyle.coverTitle, 0.16), (details.joined(separator: " · "), .coverDetail, 0.08),
                                      (input.strings.memoriesOf, .coverNames, 0.08)] where !value.isBlank {
            blocks.append(block(fitted(MemoryBookText([.plain(value)], style: style), limit: height * share)))
        }
        return text(stack(blocks, gap: m.innerSpacing), y: m.margin)
    }

    func map() -> Draft {
        let frame = MemoryBookRect(x: 0, y: m.margin + 30 * unit, width: width, height: min(300 * unit, height - 30 * unit))
        return Draft(column: [MemoryBookPiece(content: .routeMap, frame: frame)])
    }

    func text(_ page: Block, y: Double) -> Draft { Draft(column: moved(page.pieces, y: y)) }

    /// Words at the top of the page; `atFoot`, at its foot.
    func words(_ page: Block, heading: Block?, atFoot: Bool = false) -> Draft {
        let lead = heading.map { $0.height + 22 * unit } ?? 0
        let y = m.margin + (atFoot ? max(lead, height - page.height) : lead)
        return Draft(column: moved(heading?.pieces ?? [], y: m.margin) + moved(page.pieces, y: y))
    }

    /// Words with one or two small photos at the foot of the page.
    func words(_ page: Block, heading: Block?, above photos: [MemoryBookPhoto]) -> [Draft] {
        let words = words(page, heading: heading).column
        let top = (words.last?.frame.maxY ?? m.margin) + 26 * unit
        return rows(photos, available: m.margin + height - top).prefix(4).map { rows in
            Draft(column: words + moved(rows.pieces, y: m.margin + height - rows.height))
        }
    }

    /// A photo alone: over the whole page, across the whole width, or whole
    /// within the margins.
    func solo(_ photo: MemoryBookPhoto, fills: Bool, isLarge: Bool) -> [Draft] {
        let ratio = ratio(photo)
        var drafts = [1, 0.74].map { share in
            let w = min(width, height * ratio) * share, h = w / ratio
            return Draft(column: [self.photo(photo.id, x: (width - w) / 2, y: m.margin + (height - h) * 0.42, width: w, height: h)])
        }
        if fills {
            drafts.insert(Draft(edge: [self.photo(photo.id, x: 0, y: 0, width: m.pageWidth, height: m.pageHeight, fills: true)], fillsPage: true), at: 0)
        } else if ratio > 1 {
            let h = m.pageWidth / ratio
            drafts.insert(Draft(edge: [self.photo(photo.id, x: 0, y: (m.pageHeight - h) * 0.4, width: m.pageWidth, height: h)]), at: isLarge ? 0 : 1)
        }
        return drafts
    }

    // MARK: Pages with a few ways

    /// The main photo with its words under, above or beside it.
    func hero(_ photo: MemoryBookPhoto, heading: Block?, isLarge: Bool) -> [Draft] {
        let ratio = ratio(photo), under = words(photo), bottom = m.margin + height
        let head = heading ?? Block(height: 0, pieces: [])
        let top = m.margin + (heading == nil ? 0 : head.height + 16 * unit)
        let title = moved(head.pieces, y: m.margin)
        guard ratio > 1 else {
            var drafts: [Draft] = []
            let h = min(bottom - top - under.height - 8, width / ratio)
            if h > 150 * unit {
                drafts.append(Draft(column: title + [self.photo(photo.id, x: 0, y: top, width: h * ratio, height: h)] + moved(under.pieces, y: top + h + 8)))
            }
            let w = min(width * 0.6, (bottom - top) * ratio), tall = w / ratio
            let beside = words(photo, width: width - w - m.columnGap)
            if beside.height <= bottom - top {
                drafts.append(Draft(column: title + [self.photo(photo.id, x: 0, y: top, width: w, height: tall)]
                    + moved(beside.pieces, x: w + m.columnGap, y: top + max(0, tall - beside.height))))
            }
            return drafts
        }
        var across: [Draft] = [], within: [Draft] = []
        let edge = m.pageWidth / ratio, low = edge + 20 * unit
        let textTop = low + (heading == nil ? 0 : head.height + 14 * unit)
        if textTop + under.height <= bottom {
            across.append(Draft(column: moved(head.pieces, y: low) + moved(under.pieces, y: textTop),
                                edge: [self.photo(photo.id, x: 0, y: 0, width: m.pageWidth, height: edge)]))
        }
        let h = width / ratio, total = h + 8 + under.height
        if top + total <= bottom {
            let dy = heading == nil ? (height - total) * 0.42 : 0
            within.append(Draft(column: title + [self.photo(photo.id, x: 0, y: top + dy, width: width, height: h)] + moved(under.pieces, y: top + dy + h + 8)))
        }
        var drafts = isLarge ? across + within : within + across
        if top + under.height + 16 * unit + h <= bottom {
            drafts.append(Draft(column: title + moved(under.pieces, y: top) + [self.photo(photo.id, x: 0, y: bottom - h, width: width, height: h)]))
        }
        return drafts
    }

    /// One to four small photos, none larger than `limit`. Empty when their
    /// words leave no room for them.
    func side(_ photos: [MemoryBookPhoto], heading: Block? = nil, isLight: Bool = false, limit: Double = .infinity) -> [Draft] {
        let title = moved(heading?.pieces ?? [], y: m.margin)
        let top = m.margin + (heading.map { $0.height + 20 * unit } ?? 0), available = m.margin + height - top
        func placed(_ block: Block) -> Draft {
            let dy = heading == nil ? (available - block.height) * 0.42 : 0
            return Draft(column: title + moved(block.pieces, y: top + dy))
        }
        var drafts: [Draft] = []
        if photos.count == 1, let only = photos.first {
            let ratio = ratio(only)
            let shares = isLight ? (ratio > 1 ? [1, 0.72] : [0.72, 0.5]) : [ratio > 1 ? 0.84 : 0.66]
            for share in shares {
                let w = min(width * share, (limit * ratio).squareRoot()), h = w / ratio
                let x = heading == nil ? (width - w) / 2 : 0
                let under = words(only, width: w)
                let total = h + (under.pieces.isEmpty ? 0 : 8 + under.height)
                guard total <= available else { continue }
                drafts.append(placed(Block(height: total, pieces: [photo(only.id, x: x, y: 0, width: w, height: h)] + moved(under.pieces, x: x, y: h + 8))))
            }
        }
        return Array((drafts + rows(photos, available: available, limit: limit).map(placed)).prefix(4))
    }

    /// Every way to set the photos in rows of one (words beside it) or two
    /// (words under each), as large as fits, the best first.
    private func rows(_ photos: [MemoryBookPhoto], available: Double, limit: Double = .infinity) -> [Block] {
        func parts(_ n: Int) -> [[Int]] { n == 0 ? [[]] : [1, 2].flatMap { k in k > n ? [] : parts(n - k).map { [k] + $0 } } }
        let options = parts(photos.count).compactMap { part -> (block: Block, score: Double)? in
            for step in 0...12 {
                if let result = rows(photos, part: part, scale: 1 - Double(step) * 0.04, available: available, limit: limit) { return result }
            }
            return nil
        }
        return options.sorted { $0.score > $1.score }.map(\.block)
    }

    private func rows(_ photos: [MemoryBookPhoto], part: [Int], scale: Double, available: Double, limit: Double) -> (block: Block, score: Double)? {
        let area = unit * unit, gap = m.columnGap
        var pieces: [MemoryBookPiece] = [], y = 0.0, i = 0, onRight = false
        var total = 0.0, smallest = Double.infinity, penalty = (1 - scale) * 30_000 * area
        func count(_ size: Double) -> Bool {
            total += size
            smallest = min(smallest, size)
            return size <= limit
        }
        for size in part {
            let row = Array(photos[i..<(i + size)])
            i += size
            if y > 0 { y += 16 * unit }
            if size == 2 {
                let ratios = row.map(ratio), sum = ratios[0] + ratios[1]
                let h = min(215 * unit, (width - gap) / sum) * scale, all = h * sum + gap
                guard y + h <= available else { return nil }
                var x = (width - all) / 2, below = 0.0
                // One line for two photos of the same day and place.
                let shared = !row.contains(where: \.hasMemory) && MemoryBookLayout.caption(row[0], input) == MemoryBookLayout.caption(row[1], input)
                for (photo, ratio) in zip(row, ratios) {
                    let w = h * ratio
                    guard count(w * h) else { return nil }
                    pieces.append(self.photo(photo.id, x: x, y: y, width: w, height: h))
                    if w < 100 { penalty += 20_000 * area }
                    if !shared {
                        let under = words(photo, width: w)
                        pieces += moved(under.pieces, x: x, y: y + h + 6)
                        below = max(below, under.height)
                        if under.height > 95 * unit { penalty += 9_000 * area }
                    }
                    x += w + gap
                }
                if shared {
                    let under = words(row[0], width: all)
                    pieces += moved(under.pieces, x: (width - all) / 2, y: y + h + 6)
                    below = under.height
                }
                y += h + (below > 0 ? 6 + below : 0)
            } else {
                let photo = row[0], ratio = ratio(photo)
                let w = width * (ratio > 1.05 ? 0.6 : ratio > 0.95 ? 0.5 : 0.43) * scale, h = w / ratio
                guard count(w * h), y + h <= available else { return nil }
                var beside = words(photo, width: width - w - gap)
                // Short words lean towards a photo on their right.
                if onRight, photo.memories.reduce(0, { $0 + $1.text.count }) <= 40 {
                    beside.pieces = beside.pieces.map { piece in
                        guard case var .text(text) = piece.content else { return piece }
                        text.isTrailing = true
                        return MemoryBookPiece(content: .text(text), frame: piece.frame)
                    }
                }
                pieces.append(self.photo(photo.id, x: onRight ? width - w : 0, y: y, width: w, height: h))
                pieces += moved(beside.pieces, x: onRight ? 0 : w + gap, y: y + max(0, h - beside.height))
                if !photo.hasMemory { penalty += 2_500 * area }
                y += max(h, beside.height)
                onRight.toggle()
            }
        }
        guard y <= available else { return nil }
        return (Block(height: y, pieces: pieces), total + smallest * 1.4 - penalty)
    }
}
