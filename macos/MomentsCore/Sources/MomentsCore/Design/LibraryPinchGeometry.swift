import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The photo under the pointer during a Mac Library pinch, and where inside
/// that photo's thumbnail/mat frame the pointer sits (each share in `0...1`).
public struct LibraryPinchAnchor: Equatable, Sendable {
    public var section: Int
    public var item: Int
    public var fraction: CGPoint

    public init(section: Int, item: Int, fraction: CGPoint) {
        self.section = section
        self.item = item
        self.fraction = CGPoint(
            x: min(max(Double(fraction.x), 0), 1),
            y: min(max(Double(fraction.y), 0), 1)
        )
    }
}

/// What the Mac pinch canvas geometry needs to know of one Library section.
public struct LibraryPinchSectionSpec: Equatable, Sendable {
    public var photoCount: Int
    /// Total height of the section header block including its bottom gap
    /// before row 0 (`12 pt` in `LibrarySectionView`).
    public var headerHeight: Double

    public init(photoCount: Int, headerHeight: Double) {
        self.photoCount = max(photoCount, 0)
        self.headerHeight = headerHeight.isFinite ? max(headerHeight, 0) : 0
    }
}

/// One placed photo cell inside a local window around the pinch anchor.
public struct LibraryPinchTilePlacement: Equatable, Sendable {
    public var section: Int
    public var item: Int
    /// Thumbnail (compact) or white-mat print frame (print), in local tier
    /// coordinates where the anchor's row top is `y = 0`.
    public var thumbnailFrame: CGRect
    /// Footer frame below the mat in print tiers; `.zero` in compact tiers.
    public var footerFrame: CGRect
    /// Full height of the row containing this tile.
    public var rowHeight: Double

    public init(
        section: Int,
        item: Int,
        thumbnailFrame: CGRect,
        footerFrame: CGRect,
        rowHeight: Double
    ) {
        self.section = section
        self.item = item
        self.thumbnailFrame = thumbnailFrame
        self.footerFrame = footerFrame
        self.rowHeight = rowHeight
    }
}

/// One placed section header inside a local window around the pinch anchor.
public struct LibraryPinchHeaderPlacement: Equatable, Sendable {
    public var section: Int
    public var frame: CGRect

    public init(section: Int, frame: CGRect) {
        self.section = section
        self.frame = frame
    }
}

/// Local-window layout for one Mac Library column tier around a pinch anchor.
///
/// Built strictly outward from the anchor's row within `maxUpDistance` above
/// and `maxDownDistance` below (and capped at `maxTiles`), so memory and CPU
/// are O(visible ± buffer) and never grow with total library size (2,000 or
/// 50,000 photos cost the same as 200).
///
/// Coordinates are local to the tier: `y = 0` is the top of the anchor photo's
/// row, `x = 0` is the scroll viewport's leading edge (so column 0 begins at
/// `x = horizontalInset`).
public struct LibraryPinchWindowLayout: Equatable, Sendable {
    /// Gap between the print mat bottom and the print footer (`VStack(spacing: 10)`).
    public static let printFooterTopGap: Double = 10
    /// Default spacing below a section's grid (`LibrarySectionView.sectionSpacing`).
    public static let defaultSectionSpacing: Double = 34
    /// Default horizontal inset (`PaperMetrics.screenInset`).
    public static let defaultHorizontalInset: Double = 34
    /// Default vertical padding at the top and bottom of the scroll content.
    public static let defaultVerticalPadding: Double = 24
    /// Print white-mat border thickness around the 4:3 photo.
    public static let printMat: Double = 5

    public let columns: Int
    public let isCompact: Bool
    public let gridWidth: Double
    public let horizontalInset: Double
    public let viewportWidth: Double
    public let photoWidth: Double
    public let thumbnailHeight: Double
    public let colSpacing: Double
    public let rowSpacing: Double
    public let sectionSpacing: Double
    public let anchor: LibraryPinchAnchor
    /// Anchor point inside local tier coordinates.
    public let anchorPoint: CGPoint
    public let headers: [LibraryPinchHeaderPlacement]
    public let tiles: [LibraryPinchTilePlacement]
    /// Whether the outward walk reached the very top of section 0.
    public let reachedTop: Bool
    /// Top of scroll content in local tier coordinates when `reachedTop` is true.
    public let contentTopY: Double?
    /// Whether the outward walk reached the very bottom of the last section.
    public let reachedBottom: Bool
    /// Bottom of scroll content in local tier coordinates when `reachedBottom` is true.
    public let contentBottomY: Double?

    public static func build(
        sections: [LibraryPinchSectionSpec],
        anchor: LibraryPinchAnchor,
        columns: Int,
        gridWidth: Double,
        horizontalInset: Double = defaultHorizontalInset,
        topPadding: Double = defaultVerticalPadding,
        bottomPadding: Double = defaultVerticalPadding,
        topContentHeight: Double = 0,
        sectionSpacing: Double = defaultSectionSpacing,
        lead: (section: Int, blanks: Int)? = nil,
        maxUpDistance: Double,
        maxDownDistance: Double,
        maxTiles: Int = 700,
        headerHeight: ((_ section: Int) -> Double)? = nil,
        footerHeight: (_ section: Int, _ item: Int) -> Double = { _, _ in 0 }
    ) -> LibraryPinchWindowLayout {
        let cols = max(columns, 1)
        let isCompact = cols > 5
        let safeGridWidth = gridWidth.isFinite && gridWidth > 0 ? gridWidth : 1
        let safeInset = horizontalInset.isFinite ? max(horizontalInset, 0) : 0
        let viewportWidth = safeGridWidth + 2 * safeInset
        let colSpacing: Double = isCompact ? 6 : 24
        let rowSpacing: Double = isCompact ? 6 : 28
        let photoWidth = LibraryPinchZoom.photoWidth(columns: cols, gridWidth: safeGridWidth)
        let thumbnailHeight = LibraryPinchZoom.thumbnailHeight(columns: cols, gridWidth: safeGridWidth, mat: printMat)
        let safeUp = maxUpDistance.isFinite ? max(maxUpDistance, 0) : 0
        let safeDown = maxDownDistance.isFinite ? max(maxDownDistance, 0) : 0
        let tileBudget = max(cols, maxTiles)

        guard !sections.isEmpty else {
            return LibraryPinchWindowLayout(
                columns: cols,
                isCompact: isCompact,
                gridWidth: safeGridWidth,
                horizontalInset: safeInset,
                viewportWidth: viewportWidth,
                photoWidth: photoWidth,
                thumbnailHeight: thumbnailHeight,
                colSpacing: colSpacing,
                rowSpacing: rowSpacing,
                sectionSpacing: sectionSpacing,
                anchor: anchor,
                anchorPoint: .zero,
                headers: [],
                tiles: [],
                reachedTop: true,
                contentTopY: -(topContentHeight + topPadding),
                reachedBottom: true,
                contentBottomY: bottomPadding
            )
        }

        let clampedSection = min(max(anchor.section, 0), sections.count - 1)
        let anchorSectionCount = sections[clampedSection].photoCount
        let clampedItem = anchorSectionCount > 0 ? min(max(anchor.item, 0), anchorSectionCount - 1) : 0
        let resolvedAnchor = LibraryPinchAnchor(section: clampedSection, item: clampedItem, fraction: anchor.fraction)

        // Empty places before a section's first photo (`GridLead`).
        func blanks(_ sec: Int) -> Int {
            guard let lead, lead.section == sec else { return 0 }
            return min(max(lead.blanks, 0), cols - 1)
        }

        func rowCount(_ sec: Int) -> Int {
            let count = sections[sec].photoCount
            return count > 0 ? (count + blanks(sec) + cols - 1) / cols : 0
        }

        func makeRow(section sec: Int, row: Int, at rowY: Double) -> (tiles: [LibraryPinchTilePlacement], height: Double) {
            let count = sections[sec].photoCount
            let firstPlace = row * cols - blanks(sec)
            let start = max(firstPlace, 0)
            guard start < count else { return ([], 0) }
            let end = min(firstPlace + cols, count)
            var footers: [Double] = []
            var maxRowHeight = thumbnailHeight
            if !isCompact {
                footers.reserveCapacity(end - start)
                for index in start..<end {
                    let fh = max(0, footerHeight(sec, index))
                    footers.append(fh)
                    let cellHeight = fh > 0 ? (thumbnailHeight + printFooterTopGap + fh) : thumbnailHeight
                    if cellHeight > maxRowHeight { maxRowHeight = cellHeight }
                }
            }
            var rowTiles: [LibraryPinchTilePlacement] = []
            rowTiles.reserveCapacity(end - start)
            for offset in 0..<(end - start) {
                let itemIndex = start + offset
                let x = safeInset + Double(itemIndex - firstPlace) * (photoWidth + colSpacing)
                let thumb = CGRect(x: x, y: rowY, width: photoWidth, height: thumbnailHeight)
                let footer: CGRect
                if !isCompact, footers[offset] > 0 {
                    footer = CGRect(x: x, y: rowY + thumbnailHeight + printFooterTopGap, width: photoWidth, height: footers[offset])
                } else {
                    footer = .zero
                }
                rowTiles.append(LibraryPinchTilePlacement(
                    section: sec,
                    item: itemIndex,
                    thumbnailFrame: thumb,
                    footerFrame: footer,
                    rowHeight: maxRowHeight
                ))
            }
            return (rowTiles, maxRowHeight)
        }

        let anchorRow = (clampedItem + blanks(clampedSection)) / cols
        let anchorCol = (clampedItem + blanks(clampedSection)) % cols
        let anchorRowBuilt = makeRow(section: clampedSection, row: anchorRow, at: 0)
        let anchorX = safeInset + Double(anchorCol) * (photoWidth + colSpacing) + Double(resolvedAnchor.fraction.x) * photoWidth
        let anchorY = Double(resolvedAnchor.fraction.y) * thumbnailHeight
        let anchorPoint = CGPoint(x: anchorX, y: anchorY)

        var upTiles: [LibraryPinchTilePlacement] = []
        var upHeaders: [LibraryPinchHeaderPlacement] = []
        var downTiles: [LibraryPinchTilePlacement] = []
        var downHeaders: [LibraryPinchHeaderPlacement] = []
        let remainingBudget = max(0, tileBudget - anchorRowBuilt.tiles.count)

        // Split remaining budget cleanly so neither direction starves the other.
        var upBudget = remainingBudget / 2
        var downBudget = remainingBudget - upBudget

        func resolvedHeaderHeight(for section: Int) -> Double {
            if let headerHeight {
                let measured = headerHeight(section)
                return measured.isFinite ? max(measured, 0) : 0
            }
            return sections[section].headerHeight
        }

        // Walk UPWARD from anchorRow - 1.
        var reachedTop = false
        var contentTopY: Double? = nil
        do {
            var cursorY: Double = 0
            var sec = clampedSection
            var row = anchorRow - 1
            while true {
                if row >= 0 {
                    guard upBudget > 0 else { break }
                    // Measure row first at y = 0 to know its height, then place above cursorY.
                    let measured = makeRow(section: sec, row: row, at: 0)
                    let rowTop = cursorY - rowSpacing - measured.height
                    let shifted = measured.tiles.map { tile in
                        LibraryPinchTilePlacement(
                            section: tile.section,
                            item: tile.item,
                            thumbnailFrame: tile.thumbnailFrame.offsetBy(dx: 0, dy: rowTop),
                            footerFrame: tile.footerFrame == .zero ? .zero : tile.footerFrame.offsetBy(dx: 0, dy: rowTop),
                            rowHeight: tile.rowHeight
                        )
                    }
                    upTiles.append(contentsOf: shifted)
                    upBudget = max(0, upBudget - shifted.count)
                    cursorY = rowTop
                    row -= 1
                    if cursorY < -safeUp { break }
                } else {
                    let headerH = resolvedHeaderHeight(for: sec)
                    let headerTop = cursorY - headerH
                    upHeaders.append(LibraryPinchHeaderPlacement(
                        section: sec,
                        frame: CGRect(x: safeInset, y: headerTop, width: safeGridWidth, height: headerH)
                    ))
                    cursorY = headerTop
                    if sec == 0 {
                        reachedTop = true
                        contentTopY = cursorY - max(0, topContentHeight) - max(0, topPadding)
                        break
                    }
                    if cursorY < -safeUp { break }
                    sec -= 1
                    cursorY -= sectionSpacing
                    if cursorY < -safeUp { break }
                    let prevCount = sections[sec].photoCount
                    if prevCount > 0 {
                        guard upBudget > 0 else { break }
                        let lastRow = rowCount(sec) - 1
                        let measured = makeRow(section: sec, row: lastRow, at: 0)
                        let rowTop = cursorY - measured.height
                        let shifted = measured.tiles.map { tile in
                            LibraryPinchTilePlacement(
                                section: tile.section,
                                item: tile.item,
                                thumbnailFrame: tile.thumbnailFrame.offsetBy(dx: 0, dy: rowTop),
                                footerFrame: tile.footerFrame == .zero ? .zero : tile.footerFrame.offsetBy(dx: 0, dy: rowTop),
                                rowHeight: tile.rowHeight
                            )
                        }
                        upTiles.append(contentsOf: shifted)
                        upBudget = max(0, upBudget - shifted.count)
                        cursorY = rowTop
                        row = lastRow - 1
                        if cursorY < -safeUp { break }
                    } else {
                        row = -1
                    }
                }
            }
        }

        // Any unused upward budget can feed downward (for example near the top of the library).
        downBudget += upBudget

        // Walk DOWNWARD from anchorRow + 1.
        var reachedBottom = false
        var contentBottomY: Double? = nil
        do {
            var cursorY: Double = anchorRowBuilt.height
            var sec = clampedSection
            var secRows = rowCount(clampedSection)
            var row = anchorRow + 1
            while true {
                if row < secRows {
                    guard downBudget > 0 else { break }
                    let rowTop = cursorY + rowSpacing
                    let built = makeRow(section: sec, row: row, at: rowTop)
                    downTiles.append(contentsOf: built.tiles)
                    downBudget = max(0, downBudget - built.tiles.count)
                    cursorY = rowTop + built.height
                    row += 1
                    if cursorY > safeDown { break }
                } else {
                    cursorY += sectionSpacing
                    if sec == sections.count - 1 {
                        reachedBottom = true
                        contentBottomY = cursorY + max(0, bottomPadding)
                        break
                    }
                    if cursorY > safeDown { break }
                    sec += 1
                    let headerH = resolvedHeaderHeight(for: sec)
                    downHeaders.append(LibraryPinchHeaderPlacement(
                        section: sec,
                        frame: CGRect(x: safeInset, y: cursorY, width: safeGridWidth, height: headerH)
                    ))
                    cursorY += headerH
                    secRows = rowCount(sec)
                    if secRows > 0 {
                        guard downBudget > 0 else { break }
                        let built = makeRow(section: sec, row: 0, at: cursorY)
                        downTiles.append(contentsOf: built.tiles)
                        downBudget = max(0, downBudget - built.tiles.count)
                        cursorY += built.height
                        row = 1
                        if cursorY > safeDown { break }
                    } else {
                        row = 0
                    }
                }
            }
        }

        var allHeaders: [LibraryPinchHeaderPlacement] = []
        allHeaders.reserveCapacity(upHeaders.count + downHeaders.count)
        allHeaders.append(contentsOf: upHeaders.reversed())
        allHeaders.append(contentsOf: downHeaders)

        var allTiles: [LibraryPinchTilePlacement] = []
        allTiles.reserveCapacity(upTiles.count + anchorRowBuilt.tiles.count + downTiles.count)
        allTiles.append(contentsOf: upTiles.reversed())
        allTiles.append(contentsOf: anchorRowBuilt.tiles)
        allTiles.append(contentsOf: downTiles)

        return LibraryPinchWindowLayout(
            columns: cols,
            isCompact: isCompact,
            gridWidth: safeGridWidth,
            horizontalInset: safeInset,
            viewportWidth: viewportWidth,
            photoWidth: photoWidth,
            thumbnailHeight: thumbnailHeight,
            colSpacing: colSpacing,
            rowSpacing: rowSpacing,
            sectionSpacing: sectionSpacing,
            anchor: resolvedAnchor,
            anchorPoint: anchorPoint,
            headers: allHeaders,
            tiles: allTiles,
            reachedTop: reachedTop,
            contentTopY: contentTopY,
            reachedBottom: reachedBottom,
            contentBottomY: contentBottomY
        )
    }

    /// The content layer's top-left origin in viewport coordinates that puts
    /// `anchorPoint` under `pointer`, sideways as well as up and down.
    public func layerOrigin(scale: Double, pointer: CGPoint) -> CGPoint {
        let s = max(scale.isFinite ? scale : 1, 0.01)
        return CGPoint(
            x: Double(pointer.x) - s * Double(anchorPoint.x),
            y: Double(pointer.y) - s * Double(anchorPoint.y)
        )
    }

    /// The lead that keeps `anchor` under a pointer `x` points from the left
    /// with `columns` photos per row, in the chapter `sectionID`.
    public static func lead(
        keeping anchor: LibraryPinchAnchor,
        atX x: Double,
        sectionID: String,
        columns: Int,
        gridWidth: Double,
        horizontalInset: Double = defaultHorizontalInset
    ) -> GridLead {
        let photoWidth = LibraryPinchZoom.photoWidth(columns: columns, gridWidth: gridWidth)
        let fromFirstColumn = x - horizontalInset - Double(anchor.fraction.x) * photoWidth
        return GridLead(
            sectionID: sectionID,
            columns: columns,
            keeping: anchor.item,
            atColumn: fromFirstColumn / (photoWidth + (columns > 5 ? 6 : 24))
        )
    }

    /// Where `other`, a photo in this window, is drawn in the viewport.
    public func viewportPoint(of other: LibraryPinchAnchor, scale: Double, pointer: CGPoint) -> CGPoint? {
        guard let frame = tiles.first(where: { $0.section == other.section && $0.item == other.item })?.thumbnailFrame else {
            return nil
        }
        let s = max(scale.isFinite ? scale : 1, 0.01)
        let origin = layerOrigin(scale: s, pointer: pointer)
        return CGPoint(
            x: Double(origin.x) + s * Double(frame.minX + other.fraction.x * frame.width),
            y: Double(origin.y) + s * Double(frame.minY + other.fraction.y * frame.height)
        )
    }

    /// Clamps the resting vertical position of `anchorPoint` at `scale = 1.0`
    /// so the scroll content stops cleanly at its top or bottom boundary.
    public func clampedRestingPointerY(
        wantedY: Double,
        viewportHeight: Double,
        insetTop: Double,
        insetBottom: Double
    ) -> Double {
        let topLimit: Double = if reachedTop, let topY = contentTopY {
            insetTop + (Double(anchorPoint.y) - topY)
        } else {
            .infinity
        }
        let bottomLimit: Double = if reachedBottom, let bottomY = contentBottomY {
            (viewportHeight - insetBottom) - (bottomY - Double(anchorPoint.y))
        } else {
            -.infinity
        }
        if reachedTop, reachedBottom, let topY = contentTopY, let bottomY = contentBottomY {
            let totalHeight = bottomY - topY
            let visibleHeight = viewportHeight - insetTop - insetBottom
            if totalHeight <= visibleHeight {
                return topLimit
            }
        }
        return min(max(wantedY, bottomLimit), topLimit)
    }

    /// Finds the visually closest tile under `viewportPoint` when a second
    /// pinch interrupts an in-flight settle glide.
    public func visualAnchor(
        atViewportPoint viewportPoint: CGPoint,
        scale: Double,
        pointer: CGPoint
    ) -> LibraryPinchAnchor? {
        guard !tiles.isEmpty else { return nil }
        let s = max(scale.isFinite ? scale : 1, 0.01)
        let origin = layerOrigin(scale: s, pointer: pointer)
        let localX = (Double(viewportPoint.x) - Double(origin.x)) / s
        let localY = (Double(viewportPoint.y) - Double(origin.y)) / s

        var bestTile: LibraryPinchTilePlacement?
        var bestDist = Double.infinity
        for tile in tiles {
            let frame = tile.thumbnailFrame
            let dx = max(Double(frame.minX) - localX, 0, localX - Double(frame.maxX))
            let dy = max(Double(frame.minY) - localY, 0, localY - Double(frame.maxY))
            let dist = dx * dx + dy * dy
            if dist < bestDist {
                bestDist = dist
                bestTile = tile
            }
        }
        guard let hit = bestTile else { return nil }
        let fx = (localX - Double(hit.thumbnailFrame.minX)) / max(Double(hit.thumbnailFrame.width), 1)
        let fy = (localY - Double(hit.thumbnailFrame.minY)) / max(Double(hit.thumbnailFrame.height), 1)
        return LibraryPinchAnchor(
            section: hit.section,
            item: hit.item,
            fraction: CGPoint(x: fx, y: fy)
        )
    }

    /// Returns the tile whose thumbnail/mat frame contains `viewportPoint` at
    /// the given `scale` and `pointer`, or `nil` when pointing at empty space.
    public func tile(
        atViewportPoint viewportPoint: CGPoint,
        scale: Double,
        pointer: CGPoint
    ) -> LibraryPinchTilePlacement? {
        guard !tiles.isEmpty else { return nil }
        let s = max(scale.isFinite ? scale : 1, 0.01)
        let origin = layerOrigin(scale: s, pointer: pointer)
        let localPoint = CGPoint(
            x: (Double(viewportPoint.x) - Double(origin.x)) / s,
            y: (Double(viewportPoint.y) - Double(origin.y)) / s
        )
        if let exact = tiles.first(where: { $0.thumbnailFrame.contains(localPoint) }) {
            return exact
        }
        return tiles.first { $0.thumbnailFrame.insetBy(dx: -3, dy: -3).contains(localPoint) }
    }

    /// The photo a click means while the grid glides to rest: the one drawn
    /// there, or, on paper a pinch leaves at the side until the glide ends,
    /// the one that comes to rest there, not one a gap away: the grid at rest
    /// takes a click between photos as one on none.
    public func tile(
        clickedAt viewportPoint: CGPoint,
        scale: Double,
        pointer: CGPoint,
        resting: LibraryPinchWindowLayout,
        restingPointer: CGPoint
    ) -> LibraryPinchTilePlacement? {
        tile(atViewportPoint: viewportPoint, scale: scale, pointer: pointer)
            ?? resting.tiles.first {
                let origin = resting.layerOrigin(scale: 1, pointer: restingPointer)
                return $0.thumbnailFrame.contains(CGPoint(x: viewportPoint.x - origin.x, y: viewportPoint.y - origin.y))
            }
    }
}

/// Crossfade opacity curve for Mac grid tier changes on the CALayer canvas
/// (duration matches `MotionStep.move` on Mac = 0.30 s, aligning with Apple
/// Photos' observed ~0.30 s crossfade).
public enum LibraryPinchCrossfadeCurve {
    public static var duration: Double {
        MotionStep.move.tempo(on: .mac)?.duration ?? 0.30
    }

    /// Opacity of the outgoing (old) tier sheet `elapsed` seconds after a step
    /// boundary was crossed: starts at 1.0 and eases smoothly out to 0.0.
    public static func outgoingOpacity(elapsed: Double, duration: Double = Self.duration) -> Double {
        guard duration > 0, elapsed.isFinite else { return 0 }
        let t = min(max(elapsed / duration, 0), 1)
        let eased = 1 - (1 - t) * (1 - t)
        return 1 - eased
    }

    public static func isDone(elapsed: Double, duration: Double = Self.duration) -> Bool {
        guard duration > 0, elapsed.isFinite else { return true }
        return elapsed >= duration
    }
}
