import Foundation

/// Pure bounded-concurrency and visible-window prefetch policy for the iPhone
/// Moments grid (`1 / 3 / 5 / 9` columns).
///
/// Selects only the `rowBuffer` rows (default 2) immediately before the first
/// visible row and immediately after the last visible row, excluding tiles
/// already visible on screen, and clamps concurrent thumbnail prefetch workers
/// to `2...4` (no PhotoKit preheat).
public enum MomentsGridPrefetchPolicy {
    /// Minimum concurrent prefetch workers.
    public static let minConcurrency = 2
    /// Maximum concurrent prefetch workers.
    public static let maxConcurrency = 4
    /// Default concurrent prefetch workers (`2...4`).
    public static let defaultConcurrency = 3
    /// Number of offscreen rows before and after the visible rows to prefetch.
    public static let defaultRowBuffer = 2

    /// Clamps a requested concurrency level into `minConcurrency...maxConcurrency`.
    public static func clampedConcurrency(_ requested: Int) -> Int {
        min(max(requested, minConcurrency), maxConcurrency)
    }

    /// Computes deduplicated offscreen photo IDs within `rowBuffer` visual rows
    /// before and after the visible rows across `sectionPhotoIDs`.
    ///
    /// Nearest rows are prioritized first (`+1`, `-1`, `+2`, `-2`) so scrolling
    /// in either direction warms the immediately entering row first.
    public static func candidatePhotoIDs(
        sectionPhotoIDs: [[String]],
        visiblePhotoIDs: Set<String>,
        columnCount: Int,
        rowBuffer: Int = defaultRowBuffer
    ) -> [String] {
        guard !sectionPhotoIDs.isEmpty, !visiblePhotoIDs.isEmpty, rowBuffer > 0 else {
            return []
        }
        let cols: Int = max(1, columnCount)

        var firstVisibleRow: Int?
        var lastVisibleRow: Int?
        var totalRows = 0

        for photos in sectionPhotoIDs {
            guard !photos.isEmpty else { continue }
            let sectionRowCount: Int = (photos.count + cols - 1) / cols
            for (index, photoID) in photos.enumerated() where visiblePhotoIDs.contains(photoID) {
                let row: Int = totalRows + (index / cols)
                if let currentFirst = firstVisibleRow {
                    if row < currentFirst { firstVisibleRow = row }
                } else {
                    firstVisibleRow = row
                }
                if let currentLast = lastVisibleRow {
                    if row > currentLast { lastVisibleRow = row }
                } else {
                    lastVisibleRow = row
                }
            }
            totalRows += sectionRowCount
        }

        guard let firstVisible = firstVisibleRow, let lastVisible = lastVisibleRow else {
            return []
        }

        var targetRows: [Int] = []
        targetRows.reserveCapacity(rowBuffer * 2)
        for distance in 1...rowBuffer {
            let trailing: Int = lastVisible + distance
            if trailing < totalRows {
                targetRows.append(trailing)
            }
            let leading: Int = firstVisible - distance
            if leading >= 0 {
                targetRows.append(leading)
            }
        }
        guard !targetRows.isEmpty else { return [] }

        let targetRowSet = Set(targetRows)
        var idsByRow: [Int: ArraySlice<String>] = [:]
        idsByRow.reserveCapacity(targetRows.count)

        var rowOffset = 0
        for photos in sectionPhotoIDs {
            guard !photos.isEmpty else { continue }
            let sectionRowCount: Int = (photos.count + cols - 1) / cols
            let sectionEndRow: Int = rowOffset + sectionRowCount
            for row in targetRowSet where row >= rowOffset && row < sectionEndRow {
                let localRow: Int = row - rowOffset
                let start: Int = localRow * cols
                let end: Int = min(start + cols, photos.count)
                idsByRow[row] = photos[start..<end]
            }
            rowOffset = sectionEndRow
        }

        var ordered: [String] = []
        ordered.reserveCapacity(targetRows.count * cols)
        var seen = visiblePhotoIDs
        for row in targetRows {
            guard let slice = idsByRow[row] else { continue }
            for photoID in slice where seen.insert(photoID).inserted {
                ordered.append(photoID)
            }
        }
        return ordered
    }
}
