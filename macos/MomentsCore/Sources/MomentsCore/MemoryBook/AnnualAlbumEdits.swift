/// Local overrides only. Recompute everything else from the current library.
public struct AnnualAlbumEdits: Codable, Equatable, Sendable {
    public private(set) var added = Set<String>()
    public private(set) var removed = Set<String>()
    public private(set) var cover: String?

    public init() {}

    public mutating func set(_ id: String, selected: Bool, automatic: Set<String>) {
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
        return result
    }
}
