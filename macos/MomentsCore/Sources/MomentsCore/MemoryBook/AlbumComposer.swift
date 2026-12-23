import Foundation

/// What decides how large a photo is printed, beyond its own words.
public struct AlbumWeight: Equatable, Sendable {
    public var ownFavorite, partnerFavorite: Bool
    /// Its place in the automatic selection's order, the best first.
    public var rank: Int
    /// Filling a page would cut into a face: print it whole, with a margin.
    public var keepsWhole: Bool

    public init(ownFavorite: Bool = false, partnerFavorite: Bool = false, rank: Int = .max, keepsWhole: Bool = false) {
        self.ownFavorite = ownFavorite
        self.partnerFavorite = partnerFavorite
        self.rank = rank
        self.keepsWhole = keepsWhole
    }
}

extension CoverCrop {
    /// Whether filling `boxSize` cuts into one of the known faces (normalized,
    /// top-left origin), even with the crop that keeps the most of them.
    public static func cutsFace(_ faces: [Rect], imageSize: Size, boxSize: Size) -> Bool {
        guard let focus = focus(keeping: faces, imageSize: imageSize, boxSize: boxSize) else { return false }
        let shown = visibleNormalizedRect(imageSize: imageSize, boxSize: boxSize, focus: focus)
        return faces.contains { $0.x < shown.x - 0.001 || $0.y < shown.y - 0.001 || $0.maxX > shown.maxX + 0.001 || $0.maxY > shown.maxY + 0.001 }
    }
}

extension MemoryBookLayout {
    /// A book laid out in spreads: every section opens on a left page, its
    /// most meaningful photo is the largest, and photos are printed whole.
    /// The rules are in docs/design/album-layout.md.
    /// `subtitles`: the line under a section's heading, by section; without
    /// one the places of its photos.
    public static func albumPages(
        _ input: Input, weights: [String: AlbumWeight] = [:], subtitles: [String: String] = [:],
        metrics: MemoryBookLayoutMetrics = .a4, measure: @escaping Measure
    ) -> [MemoryBookPage] {
        AlbumComposer(input: input, weights: weights, subtitles: subtitles, metrics: metrics, measure: measure).pages()
    }
}

/// Decides which photos and words share a page (see `AlbumPageLayout` for
/// where they go on it). Nothing is dropped: what does not fit moves on.
struct AlbumComposer {
    typealias Block = MemoryBookLayout.Block
    typealias Draft = AlbumPageLayout.Draft

    let input: MemoryBookLayout.Input
    let weights: [String: AlbumWeight]
    let subtitles: [String: String]
    let layout: AlbumPageLayout
    private var m: MemoryBookLayoutMetrics { layout.m }

    init(input: MemoryBookLayout.Input, weights: [String: AlbumWeight], subtitles: [String: String],
         metrics: MemoryBookLayoutMetrics, measure: @escaping MemoryBookLayout.Measure) {
        self.input = input
        self.weights = weights
        self.subtitles = subtitles
        layout = AlbumPageLayout(input: input, m: metrics, measure: measure)
    }

    enum Tier: Int { case small, middle, large }

    /// Large: both wrote, or both marked it a favourite. Middle: one did.
    func tier(_ photo: MemoryBookPhoto) -> Tier {
        let writers = photo.memories.flatMap { memory in
            (memory.text.isBlank ? [] : [memory.isOwn]) + memory.comments.filter { !$0.text.isBlank }.map(\.isOwn)
        }
        let weight = weights[photo.id] ?? AlbumWeight()
        if Set(writers).count == 2 || (weight.ownFavorite && weight.partnerFavorite) { return .large }
        return writers.isEmpty && !weight.ownFavorite && !weight.partnerFavorite ? .small : .middle
    }

    /// The section's main photo. Equal ones keep the order they came in.
    func hero(of photos: [MemoryBookPhoto]) -> Int {
        func words(_ photo: MemoryBookPhoto) -> Int {
            photo.memories.reduce(0) { $0 + $1.text.count + $1.comments.reduce(0) { $0 + $1.text.count } }
        }
        let order = photos.map { (tier($0).rawValue, words($0), -(weights[$0.id]?.rank ?? .max)) }
        return photos.indices.reduce(0) { order[$1] > order[$0] ? $1 : $0 }
    }

    func pages() -> [MemoryBookPage] {
        var book = [layout.cover()] + footprints()
        let sections = input.document.days.filter { !$0.photos.isEmpty }
        // Alternates the side of the main photo from spread to spread.
        var heroWasLeft = false
        var i = 0
        while i < sections.count {
            let page = light(sections[i])
            if let page, i + 1 < sections.count, let next = light(sections[i + 1]) {
                book += [page, next]
                heroWasLeft = false
                i += 2
                continue
            }
            // Only a book without a summary beside its map gets here off
            // its left page; a small month puts it back.
            if let page, book.count.isMultiple(of: 2) {
                book.append(page)
            } else {
                book += spreads(sections[i], heroWasLeft: &heroWasLeft)
            }
            i += 1
        }
        return book.enumerated().map { index, draft in page(draft, at: index) }
    }

    private func page(_ draft: Draft, at index: Int) -> MemoryBookPage {
        let x = m.pageOriginX(forPageIndex: index)
        let number = String(index + 1), title = input.document.title
        var footer = index.isMultiple(of: 2) ? (left: title, right: number) : (left: number, right: title)
        if index == 0 { footer = (left: input.madeWith, right: input.coverFooterRight) }
        if draft.fillsPage { footer = (left: "", right: "") }
        return MemoryBookPage(
            pieces: draft.edge + draft.column.map { MemoryBookPiece(content: $0.content, frame: $0.frame.offsetBy(dx: x, dy: 0)) },
            footer: footer, contentX: x, contentWidth: m.usableContentWidth
        )
    }

    /// The map on the left and the summary on the right. Without a map the
    /// summary takes both pages, so the first month still opens on the left.
    private func footprints() -> [Draft] {
        let document = input.document
        var front = input.includesRouteMap ? [layout.map()] : []
        guard !document.chapterMemories.isEmpty else { return front }
        var blocks = [layout.block(MemoryBookText([.plain(input.strings.beforeWeBegin)], style: .sectionLabel))]
        for note in document.chapterMemories {
            blocks += MemoryBookLayout.noteBlocks(
                note.text, author: note.showsAuthor ? input.strings.author(note.isOwn) : "", isOwn: note.isOwn,
                style: .body, x: 0, width: m.usableContentWidth, measure: layout.measure
            )
        }
        let top = 30 * layout.unit, gap = m.blockSpacing
        var texts = layout.flow(blocks, first: m.contentHeight - top, others: m.contentHeight - top, gap: gap)
        if !(front.count + texts.count).isMultiple(of: 2), let last = texts.popLast() { texts += layout.halves(last) }
        front += texts.map { layout.text($0, y: m.margin + top) }
        return front
    }

    /// A month of one or two photos without a large one, on a single page.
    private func light(_ section: MemoryBookDay) -> Draft? {
        guard section.photos.count <= 2, !section.id.hasPrefix("collection-"),
              section.photos.allSatisfy({ tier($0) != .large }) else { return nil }
        return layout.side(section.photos, heading: heading(section), isLight: true).first
    }

    private func heading(_ section: MemoryBookDay) -> Block {
        var places: [String] = []
        for place in section.photos.compactMap(\.placeName) where !place.isBlank && !places.contains(place) { places.append(place) }
        return layout.heading(input.strings.heading(for: section), subtitle: subtitles[section.id], places: places)
    }

    // MARK: One section

    private func spreads(_ section: MemoryBookDay, heroWasLeft: inout Bool) -> [Draft] {
        let head = heading(section)
        let index = hero(of: section.photos)
        let main = section.photos[index]
        var rest = section.photos
        rest.remove(at: index)
        // A photo whose words need a page of their own gets its own spread.
        let stories = rest.filter { layout.side([$0]).isEmpty }
        rest.removeAll { photo in stories.contains { $0.id == photo.id } }
        let size = tier(main), ratio = layout.ratio(main)
        let isLong = layout.words(main).height > m.contentHeight * 0.42
        let fills = size == .large && !(weights[main.id]?.keepsWhole ?? false) && (0.55...0.90).contains(ratio)
        let after = stories.flatMap { story($0, heading: nil, size: tier($0), fills: false, beside: []) }

        if section.photos.count == 1 || isLong || (fills && rest.count <= 2) {
            heroWasLeft = false
            return story(main, heading: head, size: size, fills: fills, beside: rest) + after
        }
        if size == .middle, ratio > 1, heroWasLeft, (1...2).contains(rest.count),
           let left = layout.side(rest, heading: head).first, let right = layout.hero(main, heading: nil, isLarge: false).first {
            heroWasLeft = false
            return [left, right] + after
        }
        guard let left = layout.hero(main, heading: head, isLarge: size == .large).first, !rest.isEmpty else {
            heroWasLeft = false
            return story(main, heading: head, size: size, fills: fills, beside: rest) + after
        }
        heroWasLeft = true
        // The main photo stays the largest one.
        let limit = left.largestPhoto * 0.9
        let right = facing(&rest, limit: limit)
        return [left] + right + sides(rest, limit: limit) + after
    }

    /// The words on the left, the photo alone on the right. Words longer
    /// than the page continue on the next left page, the other photos beside
    /// them; a couple of photos may sit under words that leave room.
    private func story(_ photo: MemoryBookPhoto, heading: Block?, size: Tier, fills: Bool, beside others: [MemoryBookPhoto]) -> [Draft] {
        var rest = others
        let words = layout.words(photo)
        let picture = layout.solo(photo, fills: fills, isLarge: size == .large)
        guard heading != nil || !words.pieces.isEmpty else { return [picture] }
        let lead = heading.map { $0.height + 22 * layout.unit } ?? 0
        var texts = layout.flow(layout.wordBlocks(photo), first: m.contentHeight - lead, others: m.contentHeight, gap: layout.wordGap)
        if texts.count <= 1 {
            let page = texts.first ?? Block(height: 0, pieces: [])
            let isLong = words.height > m.contentHeight * 0.42
            if (1...(isLong ? 1 : 2)).contains(rest.count), let shared = layout.words(page, heading: heading, above: rest) { return [shared, picture] }
            // One photo left over: part of the words goes with it.
            let parts = rest.count == 1 && isLong ? layout.halves(page) : []
            guard parts.count == 2 else {
                return [layout.words(page, heading: heading), picture] + sides(rest, limit: .infinity)
            }
            texts = parts
        }
        var pages = [layout.words(texts.removeFirst(), heading: heading), picture]
        while !texts.isEmpty {
            let left = texts.removeFirst()
            if !rest.isEmpty {
                pages += [layout.words(left, heading: nil)] + facing(&rest, limit: .infinity).prefix(1)
            } else if !texts.isEmpty {
                pages += [layout.words(left, heading: nil), layout.words(texts.removeFirst(), heading: nil)]
            } else {
                pages += layout.halves(left).map { layout.words($0, heading: nil) }
            }
        }
        return pages + sides(rest, limit: .infinity)
    }

    /// The right page beside a main photo or its words: up to four photos.
    private func facing(_ rest: inout [MemoryBookPhoto], limit: Double) -> [Draft] {
        for count in stride(from: min(4, rest.count), to: 0, by: -1) {
            // One photo left would have a spread to itself: move one more on.
            if rest.count - count == 1, count > 1 { continue }
            guard let page = layout.side(Array(rest.prefix(count)), limit: limit).first else { continue }
            rest.removeFirst(count)
            return [page]
        }
        // Better a photo as large as the main one than an empty page.
        return limit.isFinite ? facing(&rest, limit: .infinity) : []
    }

    /// Whole spreads of small photos: up to four a page, shared evenly.
    private func sides(_ photos: [MemoryBookPhoto], limit: Double) -> [Draft] {
        var rest = photos[...], pages: [Draft] = []
        while !rest.isEmpty {
            if rest.count == 1, let photo = rest.first {
                return pages + story(photo, heading: nil, size: .small, fills: false, beside: [])
            }
            var count = rest.count == 9 ? 7 : min(8, rest.count)
            var spread: [Draft]?
            while spread == nil, count > 1 {
                for pageCount in stride(from: 2, through: count, by: 2) where (count + pageCount - 1) / pageCount <= 4 {
                    let batch = Array(rest.prefix(count))
                    var start = 0
                    let drafts = (0..<pageCount).compactMap { page -> Draft? in
                        let size = count / pageCount + (page < count % pageCount ? 1 : 0)
                        defer { start += size }
                        return layout.side(Array(batch[start..<(start + size)]), limit: limit).first
                    }
                    if drafts.count == pageCount { spread = drafts; break }
                }
                if spread == nil { count -= 1 }
            }
            // Two single photos always fit: those that do not are stories.
            guard let spread else {
                return pages + rest.flatMap { story($0, heading: nil, size: .small, fills: false, beside: []) }
            }
            pages += spread
            rest = rest.dropFirst(count)
        }
        return pages
    }
}
