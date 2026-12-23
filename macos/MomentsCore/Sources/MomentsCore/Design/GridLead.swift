/// The empty places a pinch on the photo grid leaves before a chapter's first
/// photo, so the photo under the fingers keeps its column when the photos
/// per row change: every chapter starts at the left, so without them that
/// photo jumps to whatever column its number falls in. Both apps' grids.
///
/// It holds for one chapter in one number of columns; anywhere else there
/// are none.
public struct GridLead: Equatable, Sendable {
    public let sectionID: String
    public let columns: Int
    /// Always less than a row.
    public let blanks: Int

    public init(sectionID: String, columns: Int, blanks: Int) {
        self.sectionID = sectionID
        self.columns = max(columns, 1)
        self.blanks = min(max(blanks, 0), self.columns - 1)
    }

    /// The lead that puts photo `item` in the column nearest `column`: where
    /// the fingers are, counted in columns from the photo's place in the
    /// first one, so 2.4 is the third column.
    public init(sectionID: String, columns: Int, keeping item: Int, atColumn column: Double) {
        let count: Int = max(columns, 1)
        let nearest: Double = column.isFinite ? min(max(column.rounded(), 0), Double(count - 1)) : 0
        self.init(sectionID: sectionID, columns: count, blanks: ((Int(nearest) - item) % count + count) % count)
    }

    /// The lead that keeps the photo at `old` in its column now that photos
    /// arriving or leaving before it made it number `new`.
    public func following(from old: Int, to new: Int) -> GridLead {
        GridLead(sectionID: sectionID, columns: columns, keeping: new, atColumn: Double((old + blanks) % columns))
    }

    /// Nil when it leaves nothing empty.
    public var ifAny: GridLead? { blanks > 0 ? self : nil }

    public func blanks(in sectionID: String, columns: Int) -> Int {
        self.sectionID == sectionID && self.columns == columns ? blanks : 0
    }
}
