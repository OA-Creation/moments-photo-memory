import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where everything sits in the iPhone Moments grid in one tier, worked out
/// from the sections' photo counts and header heights alone: any photo's
/// frame is known without laying out the photos before it, so a collection
/// view layout can answer for 50,000 photos at the cost of a few.
///
/// From the top: `top` points (the page's own header), then each section's
/// header, `headerToGrid` points, and its rows of square tiles; sections are
/// `tier.sectionSpacing` apart and the content ends `bottom` points below
/// the last row. Points are the grid's content coordinates.
public struct MomentsGridGeometry: Equatable, Sendable {
    /// What the geometry needs to know of one section.
    public struct Section: Equatable, Sendable {
        public var photoCount: Int
        public var headerHeight: Double
        /// Empty places before the first photo, less than a row (`GridLead`).
        public var blanks: Int

        public init(photoCount: Int, headerHeight: Double, blanks: Int = 0) {
            self.photoCount = max(photoCount, 0)
            self.blanks = max(blanks, 0)
            self.headerHeight = headerHeight.isFinite ? max(headerHeight, 0) : 0
        }
    }

    /// Between a section's header and its first row of photos.
    public static let headerToGrid: Double = 10

    public let tier: MomentsGridZoomTier
    public let width: Double
    public let top: Double
    public let bottom: Double
    /// The side of one square tile.
    public let tileSide: Double
    /// Height of the whole content.
    public let contentHeight: Double

    private let sections: [Section]
    /// The top of each section's header.
    private let starts: [Double]
    /// The bottom of each section's last row.
    private let ends: [Double]

    public init(tier: MomentsGridZoomTier, width: Double, top: Double, bottom: Double, sections: [Section]) {
        self.tier = tier
        self.width = width.isFinite && width > 0 ? width : 1
        self.top = top.isFinite ? max(top, 0) : 0
        self.bottom = bottom.isFinite ? max(bottom, 0) : 0
        self.sections = sections
        let side: Double = tier.tileSide(gridWidth: self.width)
        tileSide = side
        var starts: [Double] = []
        var ends: [Double] = []
        starts.reserveCapacity(sections.count)
        ends.reserveCapacity(sections.count)
        var y: Double = self.top
        for (index, section) in sections.enumerated() {
            if index > 0 {
                y += tier.sectionSpacing
            }
            starts.append(y)
            y += section.headerHeight + Self.headerToGrid + Self.gridHeight(
                photoCount: section.photoCount > 0 ? section.photoCount + section.blanks : 0,
                columns: tier.columnCount,
                side: side,
                spacing: tier.gridSpacing
            )
            ends.append(y)
        }
        self.starts = starts
        self.ends = ends
        contentHeight = y + self.bottom
    }

    static func gridHeight(photoCount: Int, columns: Int, side: Double, spacing: Double) -> Double {
        guard photoCount > 0 else { return 0 }
        let rows: Int = (photoCount + columns - 1) / columns
        return Double(rows) * side + Double(rows - 1) * spacing
    }

    public var sectionCount: Int { sections.count }

    public func photoCount(inSection section: Int) -> Int {
        sections.indices.contains(section) ? sections[section].photoCount : 0
    }

    private func blanks(inSection section: Int) -> Int {
        sections.indices.contains(section) ? sections[section].blanks : 0
    }

    public func rowCount(inSection section: Int) -> Int {
        let count: Int = photoCount(inSection: section)
        guard count > 0 else { return 0 }
        return (count + blanks(inSection: section) + tier.columnCount - 1) / tier.columnCount
    }

    // MARK: Frames

    /// The section's header, the grid's whole width.
    public func headerFrame(section: Int) -> CGRect {
        guard sections.indices.contains(section) else { return .zero }
        return CGRect(x: 0, y: starts[section], width: width, height: sections[section].headerHeight)
    }

    /// The top of the section's first row.
    public func gridTop(section: Int) -> Double {
        guard sections.indices.contains(section) else { return top }
        return starts[section] + sections[section].headerHeight + Self.headerToGrid
    }

    /// The square of the photo at `item` in `section`.
    public func itemFrame(section: Int, item: Int) -> CGRect {
        let columns: Int = tier.columnCount
        let pitch: Double = tileSide + tier.gridSpacing
        let place: Int = max(item, 0) + blanks(inSection: section)
        let row: Int = place / columns
        let column: Int = place % columns
        return CGRect(
            x: tier.horizontalInset + Double(column) * pitch,
            y: gridTop(section: section) + Double(row) * pitch,
            width: tileSide,
            height: tileSide
        )
    }

    // MARK: What meets a stretch of the content

    /// The sections that have anything (header or photos) between `minY`
    /// and `maxY`.
    public func sections(meeting minY: Double, _ maxY: Double) -> Range<Int> {
        guard !sections.isEmpty, maxY >= minY else { return 0..<0 }
        // The first whose bottom reaches minY…
        var low = 0
        var high: Int = ends.count
        while low < high {
            let middle: Int = (low + high) / 2
            if ends[middle] < minY {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let first: Int = low
        // …to the last whose top is above maxY.
        low = first
        high = starts.count
        while low < high {
            let middle: Int = (low + high) / 2
            if starts[middle] <= maxY {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return first..<max(first, low)
    }

    /// The photos of `section` in rows between `minY` and `maxY`.
    public func items(inSection section: Int, meeting minY: Double, _ maxY: Double) -> Range<Int> {
        let count: Int = photoCount(inSection: section)
        guard count > 0, maxY >= minY else { return 0..<0 }
        let columns: Int = tier.columnCount
        let rows: Int = rowCount(inSection: section)
        let blanks: Int = blanks(inSection: section)
        let pitch: Double = tileSide + tier.gridSpacing
        let gridTop: Double = gridTop(section: section)
        let firstRow: Int = Int(((minY - gridTop - tileSide) / pitch).rounded(.up))
        let lastRow: Int = Int(((maxY - gridTop) / pitch).rounded(.down))
        let from: Int = min(max(firstRow, 0), rows)
        let through: Int = min(max(lastRow, -1), rows - 1)
        guard through >= from else { return 0..<0 }
        return max(from * columns - blanks, 0)..<min((through + 1) * columns - blanks, count)
    }

    // MARK: The photo under the fingers

    /// The photo at `point`, else the nearest one, and where in it the
    /// point falls (each share clamped to 0…1).
    public func anchor(at point: CGPoint) -> MomentsGridAnchor? {
        let y = Double(point.y)
        let x = Double(point.x)
        guard let section = nearestSectionWithPhotos(to: y) else { return nil }
        let item: Int = nearestItem(inSection: section, to: point)
        let frame: CGRect = itemFrame(section: section, item: item)
        let fraction = CGPoint(
            x: min(max((x - Double(frame.minX)) / tileSide, 0), 1),
            y: min(max((y - Double(frame.minY)) / tileSide, 0), 1)
        )
        return MomentsGridAnchor(section: section, item: item, fraction: fraction)
    }

    /// The photo of `section` (which has some) in the row and column at
    /// `point`, else the nearest one along that row.
    public func nearestItem(inSection section: Int, to point: CGPoint) -> Int {
        let columns: Int = tier.columnCount
        let pitch: Double = tileSide + tier.gridSpacing
        let row: Int = min(
            max(Int(((Double(point.y) - gridTop(section: section)) / pitch).rounded(.down)), 0),
            rowCount(inSection: section) - 1
        )
        let column: Int = min(max(Int(((Double(point.x) - tier.horizontalInset) / pitch).rounded(.down)), 0), columns - 1)
        let item: Int = row * columns + column - blanks(inSection: section)
        return min(max(item, 0), photoCount(inSection: section) - 1)
    }

    /// The lead that keeps `anchor` under fingers `x` points from the left
    /// in this tier, in the chapter `sectionID`.
    public func lead(keeping anchor: MomentsGridAnchor, atX x: Double, sectionID: String) -> GridLead {
        let fromFirstColumn: Double = x - tier.horizontalInset - Double(anchor.fraction.x) * tileSide
        return GridLead(
            sectionID: sectionID,
            columns: tier.columnCount,
            keeping: anchor.item,
            atColumn: fromFirstColumn / (tileSide + tier.gridSpacing)
        )
    }

    /// Where `anchor` sits in this tier.
    public func point(of anchor: MomentsGridAnchor) -> CGPoint {
        let frame: CGRect = itemFrame(section: anchor.section, item: anchor.item)
        return CGPoint(
            x: Double(frame.minX) + Double(anchor.fraction.x) * tileSide,
            y: Double(frame.minY) + Double(anchor.fraction.y) * tileSide
        )
    }

    private func nearestSectionWithPhotos(to y: Double) -> Int? {
        guard !sections.isEmpty else { return nil }
        // The last section starting above y (or the first).
        var low = 0
        var high: Int = starts.count
        while low < high {
            let middle: Int = (low + high) / 2
            if starts[middle] <= y {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let start: Int = max(low - 1, 0)
        if sections[start].photoCount > 0 {
            return start
        }
        var distance = 1
        while start - distance >= 0 || start + distance < sections.count {
            if start + distance < sections.count, sections[start + distance].photoCount > 0 {
                return start + distance
            }
            if start - distance >= 0, sections[start - distance].photoCount > 0 {
                return start - distance
            }
            distance += 1
        }
        return nil
    }

    // MARK: Scrolling

    /// The scroll offset that puts content point `y` at `viewportY` points
    /// below the top of the viewport, kept within the content: the viewport
    /// is `viewportHeight` tall with `insetTop` and `insetBottom` of it
    /// under bars.
    public func offset(
        putting y: Double,
        at viewportY: Double,
        viewportHeight: Double,
        insetTop: Double,
        insetBottom: Double
    ) -> Double {
        let wanted: Double = y - viewportY
        let lowest: Double = -insetTop
        let highest: Double = max(lowest, contentHeight - viewportHeight + insetBottom)
        return min(max(wanted, lowest), highest)
    }
}

/// A photo in the Moments grid and a point in it, as shares of its side:
/// the same photo and point in every tier.
public struct MomentsGridAnchor: Equatable, Sendable {
    public var section: Int
    public var item: Int
    public var fraction: CGPoint

    public init(section: Int, item: Int, fraction: CGPoint) {
        self.section = section
        self.item = item
        self.fraction = fraction
    }
}

/// What the Moments grid shows at one moment of a pinch, as in Photos: the
/// grid is laid out in the two tiers around the size the fingers ask for
/// and each is scaled to it, so the photo under the fingers is the same
/// size and in the same place in both; the denser one is drawn over the
/// other and fades in as the fingers close, out as they open.
public struct MomentsGridPinchBlend: Equatable, Sendable {
    /// Drawn underneath, at `baseOpacity`.
    public let base: MomentsGridZoomTier
    /// Drawn over `base` at `overlayOpacity`, when between two tiers.
    public let overlay: MomentsGridZoomTier?
    public let overlayOpacity: Double

    /// Where between two tiers (as a share of the way, by ratio of sizes)
    /// the denser one starts to show and where it covers the other.
    public static let fadeStart: Double = 0.2
    public static let fadeEnd: Double = 0.8

    public init(base: MomentsGridZoomTier, overlay: MomentsGridZoomTier?, overlayOpacity: Double) {
        self.base = base
        self.overlay = overlay
        self.overlayOpacity = overlay == nil ? 0 : min(max(overlayOpacity, 0), 1)
    }

    /// The blend for tiles `tileSide` points wide on a grid `gridWidth`
    /// points wide.
    public init(tileSide: Double, gridWidth: Double) {
        // From the largest tiles (one column) to the smallest.
        let tiers: [MomentsGridZoomTier] = MomentsGridZoomTier.allCases
        guard tileSide.isFinite, tileSide > 0, let first = tiers.first, let last = tiers.last else {
            self.init(base: .defaultTier, overlay: nil, overlayOpacity: 0)
            return
        }
        if tileSide >= first.tileSide(gridWidth: gridWidth) {
            self.init(base: first, overlay: nil, overlayOpacity: 0)
            return
        }
        if tileSide <= last.tileSide(gridWidth: gridWidth) {
            self.init(base: last, overlay: nil, overlayOpacity: 0)
            return
        }
        for (larger, denser) in zip(tiers, tiers.dropFirst()) {
            let big: Double = larger.tileSide(gridWidth: gridWidth)
            let small: Double = denser.tileSide(gridWidth: gridWidth)
            guard tileSide <= big, tileSide > small else { continue }
            let progress: Double = log(big / tileSide) / log(big / small)
            self.init(base: larger, overlay: denser, overlayOpacity: Self.opacity(progress: progress))
            return
        }
        self.init(base: .defaultTier, overlay: nil, overlayOpacity: 0)
    }

    /// The denser tier's opacity `progress` of the way to it: none before
    /// `fadeStart`, all after `fadeEnd`, eased in between.
    public static func opacity(progress: Double) -> Double {
        guard progress.isFinite else { return 0 }
        let t: Double = min(max((progress - fadeStart) / (fadeEnd - fadeStart), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// How far before the end of the fade `base` starts to go: it stays
    /// opaque under the denser tier until then.
    public static let baseFadeSpan: Double = 0.2

    /// `base`'s opacity: opaque while the denser tier fades in over it, so
    /// the page never shows through where both have a photo, then gone by
    /// the time the denser one covers it (at most 5 % shows through, in
    /// that last stretch; the thin gaps between the denser tier's photos
    /// fade rather than flick).
    public var baseOpacity: Double {
        guard overlay != nil else { return 1 }
        return min(max((1 - overlayOpacity) / Self.baseFadeSpan, 0), 1)
    }
}

/// The settling of a pinch once the fingers lift: the grid's tile size and
/// the point under the fingers glide to where the settled tier rests, on a
/// spring without overshoot (`MotionStep.move`), as in Photos.
public enum MomentsGridSettleCurve {
    /// How far along (0 to 1) a critically damped spring `duration` seconds
    /// long is `elapsed` seconds in; SwiftUI's `spring(duration:bounce: 0)`.
    public static func progress(elapsed: Double, duration: Double) -> Double {
        guard duration > 0, elapsed.isFinite else { return 1 }
        guard elapsed > 0 else { return 0 }
        let omega: Double = 2 * Double.pi / duration
        let value: Double = 1 - (1 + omega * elapsed) * exp(-omega * elapsed)
        return min(max(value, 0), 1)
    }

    /// When the spring is close enough to rest to stop drawing it.
    public static func isDone(elapsed: Double, duration: Double) -> Bool {
        progress(elapsed: elapsed, duration: duration) > 0.998 || elapsed >= duration * 2
    }

    /// The tile side `progress` of the way from `from` to `to`, moving by
    /// ratio so growing and shrinking feel alike.
    public static func tileSide(from: Double, to: Double, progress: Double) -> Double {
        guard from > 0, to > 0 else { return to }
        return from * pow(to / from, progress)
    }
}
