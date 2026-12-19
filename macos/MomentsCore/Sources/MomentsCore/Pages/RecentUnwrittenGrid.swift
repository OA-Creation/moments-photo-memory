import Foundation

/// Geometry of the Mac Recent page's "Not written yet" grid (maple, 2026-12-19,
/// option B): the chapter cards wrap into a vertical grid of 3 or 4 columns
/// that fills the content width, so every card can be reached by scrolling the
/// page down. Cards keep the 4:3 shape they had in the old horizontal row.
/// The iPhone keeps its horizontal row and does not use this.
public struct RecentUnwrittenGrid: Equatable, Sendable {
    /// Fewest columns, used on narrow windows.
    public static let minColumns = 3
    /// Most columns, used once each card can stay at least `minCardWidth` wide.
    public static let maxColumns = 4
    /// Space between cards, horizontally and vertically.
    public static let spacing: Double = 14
    /// Narrowest card that still earns a fourth column.
    public static let minCardWidth: Double = 190
    /// Card height divided by card width (4:3, as in the old 220 × 165 row).
    public static let heightRatio: Double = 0.75

    public let columns: Int
    public let cardWidth: Double
    public let cardHeight: Double

    /// Lays out the grid for an available width (points).
    public init(availableWidth: Double) {
        let width = max(0, availableWidth.isFinite ? availableWidth : 0)
        let spacing = Self.spacing
        let fitting = Int(((width + spacing) / (Self.minCardWidth + spacing)).rounded(.down))
        let columns = min(Self.maxColumns, max(Self.minColumns, fitting))
        let cardWidth = max(0, (width - spacing * Double(columns - 1)) / Double(columns))
        self.columns = columns
        self.cardWidth = cardWidth
        self.cardHeight = cardWidth * Self.heightRatio
    }

    /// Number of rows needed for `count` cards.
    public func rows(for count: Int) -> Int {
        count <= 0 ? 0 : (count + columns - 1) / columns
    }

    /// Total height of the grid for `count` cards.
    public func height(for count: Int) -> Double {
        let rows = rows(for: count)
        guard rows > 0 else { return 0 }
        return Double(rows) * cardHeight + Double(rows - 1) * Self.spacing
    }

    /// Top-left origin of the card at `index`, in reading order.
    public func origin(at index: Int) -> (x: Double, y: Double) {
        let column = index % columns
        let row = index / columns
        return (Double(column) * (cardWidth + Self.spacing), Double(row) * (cardHeight + Self.spacing))
    }
}
