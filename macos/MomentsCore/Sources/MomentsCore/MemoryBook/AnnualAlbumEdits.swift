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

    public mutating func set(_ id: String, selected: Bool, automatic: Set<String>) {
        if let original = original(of: id) {
            // Already in the book, in another photo's place.
            if selected { return }
            swaps[original] = nil
            select(original, false, automatic: automatic)
        } else if let replacement = swaps.removeValue(forKey: id), selected {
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

    public mutating func chooseCover(_ id: String, automatic: Set<String>) {
        set(id, selected: true, automatic: automatic)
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

    // MARK: One page

    /// The photo that `id` stands in for, when it does.
    public func original(of id: String) -> String? { swaps.first { $0.value == id }?.key }

    /// Prints `replacement` where `shown` is now.
    public mutating func swap(_ shown: String, for replacement: String) {
        let place = original(of: shown) ?? shown
        swaps[place] = place == replacement ? nil : replacement
        if wordless.remove(shown) != nil { wordless.insert(replacement) }
    }

    public mutating func setWordless(_ isWordless: Bool, on page: AlbumPageInfo) {
        if isWordless { wordless.formUnion(page.photoIDs) } else { wordless.subtract(page.photoIDs) }
    }

    public mutating func setLayout(_ layout: Int, on page: AlbumPageInfo) {
        layouts[page.key] = layout > 0 ? layout : nil
    }

    public func changes(_ page: AlbumPageInfo) -> Bool {
        page.layout > 0 || page.photoIDs.contains { wordless.contains($0) || original(of: $0) != nil }
    }

    /// The page as it was laid out automatically.
    public mutating func restore(_ page: AlbumPageInfo) {
        layouts[page.key] = nil
        wordless.subtract(page.photoIDs)
        swaps = swaps.filter { !page.photoIDs.contains($0.value) }
    }
}
