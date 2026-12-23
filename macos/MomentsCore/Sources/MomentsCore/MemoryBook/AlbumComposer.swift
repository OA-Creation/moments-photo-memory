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

/// A page whose photos, words and layout can be changed one by one.
public struct AlbumPageInfo: Equatable, Sendable {
    /// Its section and the photos the automatic selection put on it, so an
    /// edit ends when other photos come to the page.
    public var key: String
    public var sectionID: String
    /// The photos shown or written about on it, swapped ones included.
    public var photoIDs: [String]
    /// The photos on it that stand in for another one, with that one.
    public var originals: [String: String]
    /// The page in each of its layouts, and the one in use; 0 is the
    /// automatic one.
    public var layouts: [MemoryBookPage]
    public var layout: Int
}

extension AlbumPageInfo {
    /// Where this page is after the book was laid out again: under the same
    /// key, else the page of its section with the most of its photos. A swap
    /// or hidden words can take a page away.
    public func index(in pages: [MemoryBookPage]) -> Int? {
        if let same = pages.firstIndex(where: { $0.album?.key == key }) { return same }
        let own = automaticIDs
        var best: (index: Int, shared: Int)?
        for (index, page) in pages.enumerated() {
            guard let album = page.album, album.sectionID == sectionID else { continue }
            let shared = album.automaticIDs.intersection(own).count
            if shared > (best?.shared ?? 0) { best = (index, shared) }
        }
        return best?.index
    }

    private var automaticIDs: Set<String> { Set(photoIDs.map { originals[$0] ?? $0 }) }
}

/// Changes made to single pages by hand.
public struct AlbumPageChoices: Sendable {
    /// The layout in use, by `AlbumPageInfo.key`.
    public var layouts: [String: Int]
    /// For a photo standing in for another or printed without its words: the
    /// photo and words that decide its size, so the other pages stay put.
    public var originals: [String: MemoryBookPhoto]

    public init(layouts: [String: Int] = [:], originals: [String: MemoryBookPhoto] = [:]) {
        self.layouts = layouts
        self.originals = originals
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
        choices: AlbumPageChoices = .init(), metrics: MemoryBookLayoutMetrics = .a4, measure: @escaping Measure
    ) -> [MemoryBookPage] {
        AlbumComposer(input: input, weights: weights, subtitles: subtitles, choices: choices, metrics: metrics, measure: measure).pages()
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
    let choices: AlbumPageChoices
    let layout: AlbumPageLayout
    /// Works out what shares a page as if swapped photos had the shape of
    /// the ones they stand for, so a swap leaves the other pages alone.
    private let judge: AlbumPageLayout
    private let hasSwaps: Bool
    private var m: MemoryBookLayoutMetrics { layout.m }

    init(input: MemoryBookLayout.Input, weights: [String: AlbumWeight], subtitles: [String: String], choices: AlbumPageChoices,
         metrics: MemoryBookLayoutMetrics, measure: @escaping MemoryBookLayout.Measure) {
        self.input = input
        self.weights = weights
        self.subtitles = subtitles
        self.choices = choices
        layout = AlbumPageLayout(input: input, m: metrics, measure: measure)
        var before = input
        for (shown, original) in choices.originals where shown != original.id {
            before.aspectRatios[shown] = input.aspectRatios[original.id]
        }
        hasSwaps = before.aspectRatios != input.aspectRatios
        judge = hasSwaps ? AlbumPageLayout(input: before, m: metrics, measure: measure) : layout
    }

    private func original(_ photo: MemoryBookPhoto) -> MemoryBookPhoto { choices.originals[photo.id] ?? photo }

    enum Tier: Int { case small, middle, large }

    /// Large: both wrote, or both marked it a favourite. Middle: one did.
    func tier(_ shown: MemoryBookPhoto) -> Tier {
        let photo = original(shown)
        let writers = photo.memories.flatMap { memory in
            (memory.text.isBlank ? [] : [memory.isOwn]) + memory.comments.filter { !$0.text.isBlank }.map(\.isOwn)
        }
        let weight = weights[photo.id] ?? AlbumWeight()
        if Set(writers).count == 2 || (weight.ownFavorite && weight.partnerFavorite) { return .large }
        return writers.isEmpty && !weight.ownFavorite && !weight.partnerFavorite ? .small : .middle
    }

    /// The section's main photo. Equal ones keep the order they came in.
    func hero(of photos: [MemoryBookPhoto]) -> Int {
        let photos = photos.map(original)
        func words(_ photo: MemoryBookPhoto) -> Int {
            photo.memories.reduce(0) { $0 + $1.text.count + $1.comments.reduce(0) { $0 + $1.text.count } }
        }
        let order = photos.map { (tier($0).rawValue, words($0), -(weights[$0.id]?.rank ?? .max)) }
        return photos.indices.reduce(0) { order[$1] > order[$0] ? $1 : $0 }
    }

    func pages() -> [MemoryBookPage] {
        var front = footprints(), back: [Draft] = []
        let sections = input.document.days.filter(isPrinted)
        // Alternates the side of the main photo from spread to spread.
        var heroWasLeft = false
        var i = 0
        if front.count == 1 {
            // A map without words beside it: a small first day faces it, else
            // it closes the book, so that every day still opens on the left.
            if let first = sections.first, let page = light(first) {
                front += chosen([page], in: first)
                i = 1
            } else {
                back = front
                front = []
            }
        }
        var book = [layout.cover()] + front
        while i < sections.count {
            if let page = light(sections[i]), i + 1 < sections.count, let next = light(sections[i + 1]) {
                book += chosen([page], in: sections[i]) + chosen([next], in: sections[i + 1])
                heroWasLeft = false
                i += 2
                continue
            }
            book += chosen(spreads(sections[i], heroWasLeft: &heroWasLeft), in: sections[i])
            i += 1
        }
        book += back
        return book.enumerated().map { index, draft in page(draft, at: index) }
    }

    /// Each page of a section in the layout picked by hand. One that is no
    /// longer offered, on other paper for example, gives the automatic one.
    private func chosen(_ drafts: [Draft], in section: MemoryBookDay) -> [Draft] {
        let originals = Dictionary(section.photos.map { ($0.id, original($0).id) }, uniquingKeysWith: { first, _ in first })
        var seen: [String: Int] = [:]
        return drafts.map { draft in
            let base = ([section.id] + draft.photos.map { originals[$0] ?? $0 }).joined(separator: "\n")
            let part = seen[base, default: 0]
            seen[base] = part + 1
            let key = base + "\n#\(part)", layouts = [draft] + draft.others
            let wanted = choices.layouts[key] ?? 0, layout = layouts.indices.contains(wanted) ? wanted : 0
            var result = layouts[layout]
            result.info = AlbumPageInfo(key: key, sectionID: section.id, photoIDs: draft.photos,
                                        originals: originals.filter { $0.key != $0.value && draft.photos.contains($0.key) }, layouts: [], layout: layout)
            result.others = layouts
            return result
        }
    }

    /// The first of a page's layouts, keeping the others with it.
    private func offer(_ layouts: [Draft], _ photos: [MemoryBookPhoto]) -> Draft? {
        guard var draft = layouts.first else { return nil }
        draft.photos = photos.map(\.id)
        draft.others = Array(layouts.dropFirst().prefix(3))
        return draft
    }

    /// The same after a swap: only when the page was there before it. A new
    /// shape that does not fit takes the old photo's place, whole.
    private func offer(_ photos: [MemoryBookPhoto], _ layouts: (AlbumPageLayout) -> [Draft]) -> Draft? {
        guard hasSwaps else { return offer(layouts(layout), photos) }
        let before = layouts(judge)
        guard !before.isEmpty else { return nil }
        let now = layouts(layout)
        return offer(now.isEmpty ? before.map(refitted) : now, photos)
    }

    private func refitted(_ draft: Draft) -> Draft {
        func fitted(_ piece: MemoryBookPiece) -> MemoryBookPiece {
            guard case let .photo(id, false) = piece.content, let old = judge.input.aspectRatios[id], let new = input.aspectRatios[id], old != new else { return piece }
            let frame = piece.frame, w = min(frame.width, frame.height * new), h = w / new
            return MemoryBookPiece(content: piece.content, frame: MemoryBookRect(x: frame.x + (frame.width - w) / 2, y: frame.y + (frame.height - h) / 2, width: w, height: h))
        }
        var result = draft
        result.column = draft.column.map(fitted)
        result.edge = draft.edge.map(fitted)
        return result
    }

    private func side(_ photos: [MemoryBookPhoto], heading: Block? = nil, isLight: Bool = false, limit: Double = .infinity) -> Draft? {
        offer(photos) { $0.side(photos, heading: heading, isLight: isLight, limit: limit) }
    }

    private func hero(_ photo: MemoryBookPhoto, heading: Block?, isLarge: Bool) -> Draft? {
        offer([photo]) { $0.hero(photo, heading: heading, isLarge: isLarge) }
    }

    /// A page of `photo`'s words alone.
    private func words(_ page: Block, of photo: MemoryBookPhoto, heading: Block?) -> Draft {
        var draft = layout.words(page, heading: heading), foot = layout.words(page, heading: heading, atFoot: true)
        draft.photos = [photo.id]
        foot.photos = [photo.id]
        if foot.column != draft.column { draft.others = [foot] }
        return draft
    }

    private func page(_ draft: Draft, at index: Int) -> MemoryBookPage {
        let x = m.pageOriginX(forPageIndex: index)
        let number = String(index + 1), title = input.document.title
        var footer = index.isMultiple(of: 2) ? (left: title, right: number) : (left: number, right: title)
        if index == 0 { footer = (left: input.madeWith, right: input.coverFooterRight) }
        if draft.fillsPage { footer = (left: "", right: "") }
        var page = MemoryBookPage(
            pieces: draft.edge + draft.column.map { MemoryBookPiece(content: $0.content, frame: $0.frame.offsetBy(dx: x, dy: 0)) },
            footer: footer, contentX: x, contentWidth: m.usableContentWidth
        )
        if var info = draft.info {
            info.layouts = draft.others.map { layout in
                var plain = layout
                plain.info = nil
                return self.page(plain, at: index)
            }
            page.album = info
        }
        return page
    }

    /// The map on the left and the summary on the right. Without a map the
    /// summary takes both pages, so the first month still opens on the left.
    private func footprints() -> [Draft] {
        let document = input.document
        var front = input.includesRouteMap ? [layout.map()] : []
        // Only a map: see `pages()` for where it goes.
        guard !document.chapterMemories.isEmpty, preface() == nil else { return front }
        let blocks = chapterBlocks()
        let top = 30 * layout.unit, gap = m.blockSpacing
        var texts = layout.flow(blocks, first: m.contentHeight - top, others: m.contentHeight - top, gap: gap)
        if !(front.count + texts.count).isMultiple(of: 2), let last = texts.popLast() { texts += layout.halves(last) }
        front += texts.map { layout.text($0, y: m.margin + top) }
        return front
    }

    private func chapterBlocks() -> [Block] {
        [layout.block(MemoryBookText([.plain(input.strings.beforeWeBegin)], style: .sectionLabel))] + input.document.chapterMemories.flatMap { note in
            MemoryBookLayout.noteBlocks(
                note.text, author: note.showsAuthor ? input.strings.author(note.isOwn) : "", isOwn: note.isOwn,
                style: .body, x: 0, width: m.usableContentWidth, measure: layout.measure
            )
        }
    }

    /// Without a map, a few words the people wrote about the chapter stand
    /// above its first day: a line or two would look lost over two pages.
    private func preface() -> Block? {
        let words = input.document.chapterMemories
        guard !input.includesRouteMap, words.contains(where: \.showsAuthor), input.document.days.contains(where: isPrinted) else { return nil }
        let all = layout.stack(chapterBlocks(), gap: m.blockSpacing)
        return all.height <= m.contentHeight * 0.25 ? all : nil
    }

    private func isPrinted(_ section: MemoryBookDay) -> Bool { !section.photos.isEmpty || !noteBlocks(section).isEmpty }

    /// A month of one or two photos without a large one, on a single page.
    private func light(_ section: MemoryBookDay) -> Draft? {
        guard section.photos.count <= 2, !section.id.hasPrefix("collection-"),
              section.photos.allSatisfy({ tier($0) != .large }), let head = opening(section) else { return nil }
        return side(section.photos, heading: head, isLight: true)
    }

    private func heading(_ section: MemoryBookDay) -> Block {
        var places: [String] = []
        for place in section.photos.compactMap(\.placeName) where !place.isBlank && !places.contains(place) { places.append(place) }
        let head = layout.heading(input.strings.heading(for: section), subtitle: subtitles[section.id], places: places)
        guard let preface = preface(above: section) else { return head }
        return layout.under(preface, [head])
    }

    private func preface(above section: MemoryBookDay) -> Block? {
        section.id == input.document.days.first(where: isPrinted)?.id ? preface() : nil
    }

    // MARK: A day's own words

    /// What was written about the day and its places, not about one photo.
    private func noteBlocks(_ section: MemoryBookDay) -> [Block] {
        func blocks(_ text: String, lead: String? = nil, author: String, isOwn: Bool) -> [Block] {
            MemoryBookLayout.noteBlocks(text, lead: lead, author: author, isOwn: isOwn, style: .body, x: 0, width: m.usableContentWidth, measure: layout.measure)
        }
        return section.memories.flatMap { blocks($0.text, author: $0.showsAuthor ? input.strings.author($0.isOwn) : "", isOwn: $0.isOwn) }
            + section.placeNotes.flatMap { blocks($0.text, lead: $0.placeName, author: input.strings.author($0.isOwn), isOwn: $0.isOwn) }
    }

    /// The heading with the day's words when they are short, so they stand
    /// above the photos; nil when they need room of their own.
    private func opening(_ section: MemoryBookDay) -> Block? {
        let head = heading(section), notes = noteBlocks(section)
        guard !notes.isEmpty else { return head }
        // The chapter's words above it do not count against the day's own.
        let all = layout.under(head, notes), above = preface(above: section).map { $0.height + 22 * layout.unit } ?? 0
        return all.height - above <= m.contentHeight * 0.35 ? all : nil
    }

    /// A page of the day's own words.
    private func notes(_ page: Block, heading: Block?) -> Draft {
        var draft = layout.words(page, heading: heading), foot = layout.words(page, heading: heading, atFoot: true)
        if foot.column != draft.column {
            foot.photos = draft.photos
            draft.others = [foot]
        }
        return draft
    }

    /// The day's long words from the left page on, its photos facing them.
    /// A day without photos has its heading on the left, its words opposite.
    private func noted(_ section: MemoryBookDay) -> [Draft] {
        let head = heading(section), blocks = noteBlocks(section), lead = head.height + 22 * layout.unit
        var rest = section.photos, after: [Draft] = [], limit = Double.infinity, picture: Draft?
        if !rest.isEmpty {
            let main = rest.remove(at: hero(of: rest))
            picture = hero(main, heading: nil, isLarge: tier(main) == .large)
            if let picture { limit = picture.largestPhoto * 0.9 }
            var stories = picture == nil ? [main] : []
            stories += rest.filter { judge.side([$0]).isEmpty }
            rest.removeAll { photo in stories.contains { $0.id == photo.id } }
            after = stories.flatMap { story($0, heading: nil, size: tier($0), fills: false, beside: []) }
        }
        func pages(first: Double) -> [Block] { layout.flow(blocks, first: first, others: m.contentHeight, gap: m.blockSpacing) }
        var texts = pages(first: m.contentHeight - lead), result: [Draft]
        if texts.count == 1, picture == nil, rest.isEmpty {
            texts = pages(first: m.contentHeight)
            result = [notes(Block(height: 0, pieces: []), heading: head)]
        } else {
            result = [notes(texts.removeFirst(), heading: head)]
        }
        while result.count % 2 == 1 || !texts.isEmpty {
            if result.count.isMultiple(of: 2) {
                let left = texts.removeFirst()
                if texts.isEmpty, rest.isEmpty { result += layout.halves(left).map { notes($0, heading: nil) } } else { result.append(notes(left, heading: nil)) }
            } else if let main = picture {
                result.append(main)
                picture = nil
            } else if let page = facing(&rest, limit: limit).first {
                result.append(page)
            } else if !texts.isEmpty {
                result.append(notes(texts.removeFirst(), heading: nil))
            } else {
                break
            }
        }
        return result + sides(rest, limit: limit) + after
    }

    // MARK: One section

    private func spreads(_ section: MemoryBookDay, heroWasLeft: inout Bool) -> [Draft] {
        guard !section.photos.isEmpty, let head = opening(section) else {
            heroWasLeft = false
            return noted(section)
        }
        let index = hero(of: section.photos)
        let main = section.photos[index]
        var rest = section.photos
        rest.remove(at: index)
        // A photo whose words need a page of their own gets its own spread.
        let stories = rest.filter { judge.side([$0]).isEmpty }
        rest.removeAll { photo in stories.contains { $0.id == photo.id } }
        let size = tier(main), ratio = judge.ratio(main)
        let isLong = layout.words(main).height > m.contentHeight * 0.42
        func canFill(_ id: String, _ ratio: Double) -> Bool {
            size == .large && !(weights[id]?.keepsWhole ?? false) && (0.55...0.90).contains(ratio)
        }
        let takesPage = canFill(original(main).id, ratio), fills = canFill(main.id, layout.ratio(main))
        let after = stories.flatMap { story($0, heading: nil, size: tier($0), fills: false, beside: []) }

        if section.photos.count == 1 || isLong || (takesPage && rest.count <= 2) {
            heroWasLeft = false
            return story(main, heading: head, size: size, fills: fills, beside: rest) + after
        }
        if size == .middle, ratio > 1, heroWasLeft, (1...2).contains(rest.count),
           let left = side(rest, heading: head), let right = hero(main, heading: nil, isLarge: false) {
            heroWasLeft = false
            return [left, right] + after
        }
        guard let left = hero(main, heading: head, isLarge: size == .large), !rest.isEmpty else {
            heroWasLeft = false
            return story(main, heading: head, size: size, fills: fills, beside: rest) + after
        }
        heroWasLeft = true
        // The main photo stays the largest one.
        let judged = hasSwaps ? judge.hero(main, heading: head, isLarge: size == .large).first : nil
        let limit = (judged ?? left).largestPhoto * 0.9
        let right = facing(&rest, limit: limit)
        return [left] + right + sides(rest, limit: limit) + after
    }

    /// The words on the left, the photo alone on the right. Words longer
    /// than the page continue on the next left page, the other photos beside
    /// them; a couple of photos may sit under words that leave room.
    private func story(_ photo: MemoryBookPhoto, heading: Block?, size: Tier, fills: Bool, beside others: [MemoryBookPhoto]) -> [Draft] {
        var rest = others
        let words = layout.words(photo)
        guard let picture = offer(layout.solo(photo, fills: fills, isLarge: size == .large), [photo]) else { return [] }
        guard heading != nil || !words.pieces.isEmpty else { return [picture] }
        let lead = heading.map { $0.height + 22 * layout.unit } ?? 0
        var texts = layout.flow(layout.wordBlocks(photo), first: m.contentHeight - lead, others: m.contentHeight, gap: layout.wordGap)
        if texts.count <= 1 {
            let page = texts.first ?? Block(height: 0, pieces: [])
            let isLong = words.height > m.contentHeight * 0.42
            if (1...(isLong ? 1 : 2)).contains(rest.count),
               let shared = offer([photo] + rest, { $0.words(page, heading: heading, above: rest) }) { return [shared, picture] }
            // One photo left over: part of the words goes with it.
            let parts = rest.count == 1 && isLong ? layout.halves(page) : []
            guard parts.count == 2 else {
                return [self.words(page, of: photo, heading: heading), picture] + sides(rest, limit: .infinity)
            }
            texts = parts
        }
        var pages = [self.words(texts.removeFirst(), of: photo, heading: heading), picture]
        while !texts.isEmpty {
            let left = texts.removeFirst()
            if !rest.isEmpty {
                pages += [self.words(left, of: photo, heading: nil)] + facing(&rest, limit: .infinity).prefix(1)
            } else if !texts.isEmpty {
                pages += [self.words(left, of: photo, heading: nil), self.words(texts.removeFirst(), of: photo, heading: nil)]
            } else {
                pages += layout.halves(left).map { self.words($0, of: photo, heading: nil) }
            }
        }
        return pages + sides(rest, limit: .infinity)
    }

    /// The right page beside a main photo or its words: up to four photos.
    private func facing(_ rest: inout [MemoryBookPhoto], limit: Double) -> [Draft] {
        for count in stride(from: min(4, rest.count), to: 0, by: -1) {
            // One photo left would have a spread to itself: move one more on.
            if rest.count - count == 1, count > 1 { continue }
            guard let page = side(Array(rest.prefix(count)), limit: limit) else { continue }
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
                        return side(Array(batch[start..<(start + size)]), limit: limit)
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
