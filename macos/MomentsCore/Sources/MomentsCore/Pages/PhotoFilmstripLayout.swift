import Foundation

/// Pure O(1) layout, virtualization and drag-scrubbing geometry for the viewer's
/// bottom thumbnail filmstrip (aligned 1:1 with Apple Photos on Mac and iPhone).
///
/// Unselected thumbnails are packed side by side at a fixed narrow slice width;
/// the active thumbnail expands to its natural aspect ratio (clamped to
/// `[minActiveWidth, maxActiveWidth]`) with symmetric breathing gaps on both
/// sides. Because only the single active item varies in width, every item's
/// frame, the visible index window, and hit-testing during drag-scrubbing run
/// in O(1) time regardless of library size (4,000+ photos).
public struct PhotoFilmstripLayout: Equatable, Sendable {
    public struct Metrics: Equatable, Sendable {
        public var barHeight: Double
        public var thumbnailHeight: Double
        public var unselectedWidth: Double
        public var minActiveWidth: Double
        public var maxActiveWidth: Double
        public var spacing: Double
        public var activeGap: Double
        public var horizontalPadding: Double
        public var edgeAutoScrollInset: Double
        public var minAutoScrollSpeed: Double
        public var maxAutoScrollSpeed: Double

        public init(
            barHeight: Double,
            thumbnailHeight: Double,
            unselectedWidth: Double,
            minActiveWidth: Double,
            maxActiveWidth: Double,
            spacing: Double,
            activeGap: Double,
            horizontalPadding: Double,
            edgeAutoScrollInset: Double = 36,
            minAutoScrollSpeed: Double = 120,
            maxAutoScrollSpeed: Double = 640
        ) {
            self.barHeight = barHeight
            self.thumbnailHeight = thumbnailHeight
            self.unselectedWidth = unselectedWidth
            self.minActiveWidth = minActiveWidth
            self.maxActiveWidth = maxActiveWidth
            self.spacing = spacing
            self.activeGap = activeGap
            self.horizontalPadding = horizontalPadding
            self.edgeAutoScrollInset = edgeAutoScrollInset
            self.minAutoScrollSpeed = minAutoScrollSpeed
            self.maxAutoScrollSpeed = maxAutoScrollSpeed
        }

        /// Mac viewer bottom filmstrip (`⌥S`), aligned with Apple Photos:
        /// 56 pt bar height, 38 pt thumbnails, 22 pt packed slices with 2 pt
        /// spacing, active thumbnail expanded to 28–52 pt with 8 pt breathing
        /// gaps. Note `maxActiveWidth - minActiveWidth == unselectedWidth + spacing`
        /// (24 pt), guaranteeing zero jitter or skipped items while drag-scrubbing
        /// across arbitrary adjacent aspect ratios.
        public static let mac = Metrics(
            barHeight: 56,
            thumbnailHeight: 38,
            unselectedWidth: 22,
            minActiveWidth: 28,
            maxActiveWidth: 52,
            spacing: 2,
            activeGap: 8,
            horizontalPadding: 14,
            edgeAutoScrollInset: 36,
            minAutoScrollSpeed: 120,
            maxAutoScrollSpeed: 640
        )

        /// iPhone full-screen scrubber metrics (for shared parity with iPhone).
        public static let phone = Metrics(
            barHeight: 40,
            thumbnailHeight: 36,
            unselectedWidth: 18,
            minActiveWidth: 24,
            maxActiveWidth: 54,
            spacing: 2,
            activeGap: 9,
            horizontalPadding: 12,
            edgeAutoScrollInset: 36,
            minAutoScrollSpeed: 120,
            maxAutoScrollSpeed: 640
        )

        public var step: Double { unselectedWidth + spacing }
    }

    public struct ItemFrame: Equatable, Sendable {
        public var minX: Double
        public var width: Double
        public var height: Double

        public var maxX: Double { minX + width }
        public var midX: Double { minX + width / 2 }

        public init(minX: Double, width: Double, height: Double) {
            self.minX = minX
            self.width = width
            self.height = height
        }
    }

    public let count: Int
    public let activeIndex: Int?
    public let activeAspectRatio: Double
    public let metrics: Metrics

    public init(
        count: Int,
        activeIndex: Int?,
        activeAspectRatio: Double = 4.0 / 3.0,
        metrics: Metrics = .mac
    ) {
        self.count = max(count, 0)
        if let activeIndex, activeIndex >= 0, activeIndex < self.count {
            self.activeIndex = activeIndex
        } else {
            self.activeIndex = nil
        }
        if activeAspectRatio.isFinite, activeAspectRatio > 0 {
            self.activeAspectRatio = activeAspectRatio
        } else {
            self.activeAspectRatio = 4.0 / 3.0
        }
        self.metrics = metrics
    }

    /// Expanded width for the active thumbnail based on its natural aspect ratio.
    public var activeWidth: Double {
        let raw = (metrics.thumbnailHeight * activeAspectRatio).rounded()
        return min(max(raw, metrics.minActiveWidth), metrics.maxActiveWidth)
    }

    /// Width occupied by the thumbnails alone (excluding outer horizontal padding).
    public var stripWidth: Double {
        guard count > 0 else { return 0 }
        if activeIndex != nil {
            return Double(count - 1) * metrics.step + 2 * metrics.activeGap + activeWidth
        }
        return Double(count) * metrics.unselectedWidth + Double(max(count - 1, 0)) * metrics.spacing
    }

    /// Total document width inside the horizontal scroll view (at least `viewportWidth`).
    public func contentWidth(viewportWidth: Double) -> Double {
        let viewport = viewportWidth.isFinite ? max(viewportWidth, 0) : 0
        guard count > 0 else { return viewport }
        return max(viewport, stripWidth + 2 * metrics.horizontalPadding)
    }

    /// X origin of item 0 in document coordinates: centered when the strip fits
    /// inside the viewport, otherwise inset by `metrics.horizontalPadding`.
    public func leftOrigin(viewportWidth: Double) -> Double {
        let viewport = viewportWidth.isFinite ? max(viewportWidth, 0) : 0
        let padded = stripWidth + 2 * metrics.horizontalPadding
        if padded <= viewport {
            return (viewport - stripWidth) / 2
        }
        return metrics.horizontalPadding
    }

    /// O(1) horizontal frame of item `index` in document coordinates.
    public func frame(at index: Int, viewportWidth: Double) -> ItemFrame {
        guard count > 0, index >= 0, index < count else {
            return ItemFrame(minX: 0, width: 0, height: metrics.thumbnailHeight)
        }
        let origin = leftOrigin(viewportWidth: viewportWidth)
        let step = metrics.step
        guard let active = activeIndex else {
            return ItemFrame(
                minX: origin + Double(index) * step,
                width: metrics.unselectedWidth,
                height: metrics.thumbnailHeight
            )
        }
        if index < active {
            return ItemFrame(
                minX: origin + Double(index) * step,
                width: metrics.unselectedWidth,
                height: metrics.thumbnailHeight
            )
        }
        if index == active {
            return ItemFrame(
                minX: origin + Double(active) * step + metrics.activeGap,
                width: activeWidth,
                height: metrics.thumbnailHeight
            )
        }
        let afterStart = origin + Double(active) * step + 2 * metrics.activeGap + activeWidth + metrics.spacing
        return ItemFrame(
            minX: afterStart + Double(index - active - 1) * step,
            width: metrics.unselectedWidth,
            height: metrics.thumbnailHeight
        )
    }

    /// O(1) half-open range of item indices intersecting `[visibleMinX, visibleMaxX]`
    /// expanded by `overscan` tiles on each side. Only items in this range are
    /// materialized and decoded, keeping 4,000+ photo libraries instant.
    public func visibleIndexRange(
        visibleMinX: Double,
        visibleMaxX: Double,
        viewportWidth: Double,
        overscan: Int = 4
    ) -> Range<Int> {
        guard count > 0, visibleMaxX > visibleMinX else { return 0..<0 }
        let pad = max(overscan, 0)
        let first = rawIndex(atContentX: visibleMinX, viewportWidth: viewportWidth)
        let last = rawIndex(atContentX: visibleMaxX, viewportWidth: viewportWidth)
        let lower = max(0, first - pad)
        let upper = min(count, last + 1 + pad)
        return lower < upper ? lower..<upper : 0..<0
    }

    /// O(1) hit-test for clicking and drag-scrubbing. The breathing gaps around
    /// the active thumbnail map to the active item so moving across thumbnails
    /// never oscillates or skips.
    public func index(atContentX contentX: Double, viewportWidth: Double) -> Int? {
        guard count > 0, contentX.isFinite else { return nil }
        return rawIndex(atContentX: contentX, viewportWidth: viewportWidth)
    }

    private func rawIndex(atContentX contentX: Double, viewportWidth: Double) -> Int {
        let origin = leftOrigin(viewportWidth: viewportWidth)
        let x = contentX - origin
        if x <= 0 { return 0 }
        if x >= stripWidth { return count - 1 }
        let step = metrics.step
        guard let active = activeIndex else {
            return min(max(Int(floor(x / step)), 0), count - 1)
        }
        if active > 0 {
            let beforeEnd = Double(active - 1) * step + metrics.unselectedWidth
            if x <= beforeEnd {
                return min(max(Int(floor(x / step)), 0), active - 1)
            }
        }
        let afterStart = Double(active) * step + 2 * metrics.activeGap + activeWidth + metrics.spacing
        if x >= afterStart, active + 1 < count {
            let offset = Int(floor((x - afterStart) / step))
            return min(max(active + 1 + offset, active + 1), count - 1)
        }
        return active
    }

    /// Target horizontal scroll origin that centers `index` inside the viewport,
    /// clamped to `[0, maxScrollX]`.
    public func scrollOffsetToCenter(index: Int, viewportWidth: Double) -> Double {
        let viewport = viewportWidth.isFinite ? max(viewportWidth, 0) : 0
        guard count > 0, viewport > 0 else { return 0 }
        let clampedIndex = min(max(index, 0), count - 1)
        let itemFrame = frame(at: clampedIndex, viewportWidth: viewport)
        let maxOffset = max(0, contentWidth(viewportWidth: viewport) - viewport)
        let desired = itemFrame.midX - viewport / 2
        return min(max(desired, 0), maxOffset)
    }

    /// Signed horizontal auto-scroll speed (points/sec) when drag-scrubbing
    /// inside the left or right edge hot-zone. Returns `0` outside the hot-zone.
    public func edgeAutoScrollSpeed(pointerXInViewport: Double, viewportWidth: Double) -> Double {
        guard pointerXInViewport.isFinite, viewportWidth.isFinite, viewportWidth > 0 else { return 0 }
        let inset = min(metrics.edgeAutoScrollInset, viewportWidth / 3)
        guard inset > 0 else { return 0 }
        if pointerXInViewport < inset {
            let depth = min(max((inset - pointerXInViewport) / inset, 0), 1)
            return -(metrics.minAutoScrollSpeed + depth * (metrics.maxAutoScrollSpeed - metrics.minAutoScrollSpeed))
        }
        let distToRight = viewportWidth - pointerXInViewport
        if distToRight < inset {
            let depth = min(max((inset - distToRight) / inset, 0), 1)
            return metrics.minAutoScrollSpeed + depth * (metrics.maxAutoScrollSpeed - metrics.minAutoScrollSpeed)
        }
        return 0
    }
}
