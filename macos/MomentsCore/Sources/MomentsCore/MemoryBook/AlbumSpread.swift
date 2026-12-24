/// The pages that lie open together: the cover alone on the right, then a
/// left and a right page.
public struct AlbumSpread: Equatable, Sendable, Identifiable {
    /// Page indexes, from 0.
    public let left, right: Int?

    public var pages: [Int] { [left, right].compactMap { $0 } }
    public var id: Int { (pages[0] + 1) / 2 }

    public static func all(pageCount: Int) -> [AlbumSpread] {
        guard pageCount > 0 else { return [] }
        return [AlbumSpread(left: nil, right: 0)] + stride(from: 1, to: pageCount, by: 2).map {
            AlbumSpread(left: $0, right: $0 + 1 < pageCount ? $0 + 1 : nil)
        }
    }
}
