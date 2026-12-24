/// Local overrides only. Recompute everything else from the current library.
public struct AnnualAlbumEdits: Codable, Equatable, Sendable {
    public private(set) var added = Set<String>()
    public private(set) var removed = Set<String>()
    public private(set) var cover: String?
    /// The photo printed in another one's place, by the one it stands for.
    public private(set) var swaps: [String: String] = [:]
    /// Photos printed without the words written about them.
    public private(set) var wordless = Set<String>()
    /// The chosen layout of a page, by `AlbumPageInfo.key`; 0 is not kept.
    public private(set) var layouts: [String: Int] = [:]

    public init() {}

    /// Edits saved before pages could be changed have only the first three.
    /// A page edit that cannot be read never costs the hand-picked photos.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        added = try values.decode(Set<String>.self, forKey: .added)
        removed = try values.decode(Set<String>.self, forKey: .removed)
        cover = try values.decodeIfPresent(String.self, forKey: .cover)
        swaps = (try? values.decode([String: String].self, forKey: .swaps)) ?? [:]
        wordless = (try? values.decode(Set<String>.self, forKey: .wordless)) ?? []
        layouts = (try? values.decode([String: Int].self, forKey: .layouts)) ?? [:]
    }

    /// Whether the photos in the book differ from the automatic ones.
    public var changesSelection: Bool { !added.isEmpty || !removed.isEmpty || cover != nil }

    /// `standIns`: the photos printed in another one's place now, with the
    /// one they stand for. A swap kept here can be out of use, for example
    /// when its photo has come into the book by itself.
    public mutating func set(_ id: String, selected: Bool, automatic: Set<String>, standIns: [String: String] = [:]) {
        if let original = standIns[id] {
            // Already in the book, in another photo's place.
            if selected { return }
            swaps[original] = nil
            select(original, false, automatic: automatic)
        } else if selected, let replacement = swaps.removeValue(forKey: id), standIns[replacement] == id {
            // Both were chosen by hand, so both stay.
            select(replacement, true, automatic: automatic)
        }
        select(id, selected, automatic: automatic)
    }

    private mutating func select(_ id: String, _ selected: Bool, automatic: Set<String>) {
        added.remove(id)
        removed.remove(id)
        if selected && !automatic.contains(id) { added.insert(id) }
        if !selected && automatic.contains(id) { removed.insert(id) }
        if !selected && cover == id { cover = nil }
    }

    public mutating func chooseCover(_ id: String, automatic: Set<String>, standIns: [String: String] = [:]) {
        set(id, selected: true, automatic: automatic, standIns: standIns)
        cover = id
    }

    public func available(in ids: Set<String>) -> Self {
        var result = self
        result.added.formIntersection(ids)
        result.removed.formIntersection(ids)
        result.cover = cover.flatMap { ids.contains($0) ? $0 : nil }
        result.swaps = swaps.filter { ids.contains($0.key) && ids.contains($0.value) }
        result.wordless.formIntersection(ids)
        return result
    }

    /// The sections with the swaps and hidden words of single pages. Call it
    /// last: it never changes which photos the sections pick. A photo stands
    /// in only for one of its own section, so `pools` has the photos each
    /// section could show; `printed` gives a photo with the words to print.
    public func applied(
        to sections: [MemoryBookDay], pools: [String: Set<String>], printed: (String) -> MemoryBookPhoto?
    ) -> (sections: [MemoryBookDay], choices: AlbumPageChoices, standIns: [String: String]) {
        var sections = sections, choices = AlbumPageChoices(layouts: layouts), standIns: [String: String] = [:]
        let picked = Set(sections.flatMap { $0.photos.map(\.id) })
        for day in sections.indices {
            let pool = pools[sections[day].id] ?? []
            for index in sections[day].photos.indices {
                let original = sections[day].photos[index]
                var photo = original
                if let id = swaps[original.id], pool.contains(id), !picked.contains(id), standIns[id] == nil, let standIn = printed(id) {
                    standIns[id] = original.id
                    photo = standIn
                    choices.originals[id] = original
                }
                if wordless.contains(photo.id), photo.hasMemory {
                    choices.originals[photo.id] = original
                    photo.memories = []
                }
                sections[day].photos[index] = photo
            }
        }
        return (sections, choices, standIns)
    }

    // MARK: One page

    /// Prints `replacement` where `shown` is on `page` now.
    public mutating func swap(_ shown: String, for replacement: String, on page: AlbumPageInfo) {
        let place = page.originals[shown] ?? shown
        // One photo stands in one place only.
        swaps = swaps.filter { $0.value != replacement }
        swaps[place] = place == replacement ? nil : replacement
        if wordless.remove(shown) != nil { wordless.insert(replacement) }
    }

    /// Whether swapping `shown` takes words out of the book. `written`: the
    /// photos with words the book may print.
    public func swapTakesWords(of shown: String, written: Set<String>) -> Bool {
        written.contains(shown) && !wordless.contains(shown)
    }

    public mutating func setWordless(_ isWordless: Bool, on page: AlbumPageInfo) {
        if isWordless { wordless.formUnion(page.photoIDs) } else { wordless.subtract(page.photoIDs) }
    }

    public mutating func setLayout(_ layout: Int, on page: AlbumPageInfo) {
        layouts[page.key] = layout > 0 ? layout : nil
    }

    public func changes(_ page: AlbumPageInfo) -> Bool {
        page.layout > 0 || page.photoIDs.contains { wordless.contains($0) || page.originals[$0] != nil }
    }

    /// The page as it was laid out automatically.
    public mutating func restore(_ page: AlbumPageInfo) {
        layouts[page.key] = nil
        wordless.subtract(page.photoIDs)
        for original in page.originals.values { swaps[original] = nil }
    }
}
