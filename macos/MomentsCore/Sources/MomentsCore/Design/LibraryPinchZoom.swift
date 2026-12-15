import Foundation

/// Pinching the Mac Library grid on a trackpad, like Photos (maple
/// 2026-12-12, 12-13): spreading the fingers shows fewer, larger photos per
/// row, pinching shows more, smaller ones.
///
/// The pinch drives the same photos-per-row the toolbar's slider and its −
/// and + buttons set, so they move with it. The photos are as wide as the
/// fingers ask, all the time: the grid is laid out in the denser of the two
/// steps around that width and drawn a little larger, so it never shrinks
/// below the window and shows no empty edges (as the iPhone's grid does,
/// `MomentsGridPinch`). When the fingers cross a step the grid is laid out
/// in it at once while what it showed fades out over it (a cross-fade, as in
/// Photos), and the photo under the pointer stays under it. When the fingers
/// lift, the grid settles on the nearest step, still only ever drawn larger
/// than its layout.
///
/// Everything here is plain arithmetic in points, so Linux checks it.
public enum LibraryPinchZoom {
    /// How much further than the largest or smallest step the grid may be
    /// stretched while pinching, as a share of that step's photo width; it
    /// settles back when the fingers lift.
    public static let overshoot: Double = 0.08
    /// How far (a share of the photo width) the fingers may close before the
    /// grid is laid out in a denser step: until then the layout it has is
    /// drawn a little smaller, so a pinch that barely closes, or wavers about
    /// a step, never reflows the grid. The iPhone's grid waits as long
    /// (`MomentsGridPinchPolicy.denserLayoutDamping`).
    public static let denserLayoutDamping: Double = 0.03

    /// The width of one photo's cell in a grid `gridWidth` wide with
    /// `columns` equal columns. The gaps are the Library grid's
    /// (`LibraryThumbnailSize`): 6 points in the dense grid (more than five
    /// per row), 24 between prints.
    public static func photoWidth(columns: Int, gridWidth: Double) -> Double {
        let count = max(columns, 1)
        let spacing: Double = count > 5 ? 6 : 24
        return max((gridWidth - Double(count - 1) * spacing) / Double(count), 1)
    }

    /// The photo width the fingers ask for: the width at the start of the
    /// pinch times its magnification (twice the distance between the
    /// fingers, twice as wide). Past the largest or smallest step it gives
    /// at most `overshoot` more, ever more stiffly.
    public static func fingerWidth(startColumns: Int, magnification: Double, steps: [Int], gridWidth: Double) -> Double {
        fingerWidth(
            startWidth: photoWidth(columns: startColumns, gridWidth: gridWidth),
            magnification: magnification,
            steps: steps,
            gridWidth: gridWidth
        )
    }

    /// Same as `fingerWidth(startColumns:...)`, starting from an explicit visual
    /// photo width (for example when a new pinch interrupts an in-flight settle
    /// glide mid-scale).
    public static func fingerWidth(startWidth: Double, magnification: Double, steps: [Int], gridWidth: Double) -> Double {
        let start = startWidth.isFinite && startWidth > 0 ? startWidth : 1
        let raw = start * max(magnification, 0.01)
        guard let fewest = steps.min(), let most = steps.max() else { return raw }
        let largest = photoWidth(columns: fewest, gridWidth: gridWidth)
        let smallest = photoWidth(columns: most, gridWidth: gridWidth)
        if raw > largest {
            return largest * rubberBand(raw / largest)
        }
        if raw < smallest {
            return smallest / rubberBand(smallest / raw)
        }
        return raw
    }

    /// The step the grid is laid out in while the fingers ask for photos
    /// `width` wide, starting from `current`: the step with the largest
    /// photos that are still no wider than that, so the grid is only ever
    /// drawn larger than its layout. Moving to a denser step waits until the
    /// fingers are `denserLayoutDamping` past the current one. `steps` are
    /// the steps the window has room for, in any order.
    public static func layoutStep(forWidth width: Double, current: Int, steps: [Int], gridWidth: Double) -> Int {
        let sorted = Array(Set(steps)).sorted()
        guard !sorted.isEmpty, width > 0, gridWidth > 0 else { return current }
        // Fewest photos per row first: the first whose photos fit is the one.
        let fitting = sorted.first { photoWidth(columns: $0, gridWidth: gridWidth) <= width * (1 + 1e-9) } ?? sorted.last!
        if fitting > current, sorted.contains(current),
           width >= photoWidth(columns: current, gridWidth: gridWidth) * (1 - denserLayoutDamping) {
            return current
        }
        return fitting
    }

    /// The step the grid settles on when the fingers lift with the photos
    /// `width` wide: the nearest by ratio, so 1.3 times wider and 1.3 times
    /// narrower are as far.
    public static func restingStep(forWidth width: Double, steps: [Int], gridWidth: Double) -> Int? {
        guard width > 0, gridWidth > 0 else { return nil }
        return Set(steps).min { a, b in
            let da = abs(log(width / photoWidth(columns: a, gridWidth: gridWidth)))
            let db = abs(log(width / photoWidth(columns: b, gridWidth: gridWidth)))
            return da == db ? a < b : da < db
        }
    }

    /// A stretch of `ratio` (at least 1) past an end, eased so it never goes
    /// beyond `1 + overshoot`.
    static func rubberBand(_ ratio: Double) -> Double {
        let excess = max(ratio - 1, 0)
        return 1 + overshoot * excess / (excess + overshoot)
    }

    /// The height of a photo's thumbnail in a grid `gridWidth` wide with
    /// `columns` equal columns: a square in the dense grid (more than five),
    /// otherwise a 4:3 print on a mat `mat` wide. The numbers are the Library
    /// grid's (`LibraryThumbnailSize` and `LibraryPhotoCell`).
    public static func thumbnailHeight(columns: Int, gridWidth: Double, mat: Double = 5) -> Double {
        let width = photoWidth(columns: columns, gridWidth: gridWidth)
        return columns > 5 ? width : (width - 2 * mat) / 1.33 + 2 * mat
    }

    /// The vertical unit point to scroll a photo to (as SwiftUI's
    /// `scrollTo(_:anchor:)` takes it) so that the point `fractionInPhoto`
    /// of the way down the photo, now `photoHeight` tall, sits `pointerY`
    /// from the top of a window `viewportHeight` tall. `scrollTo` lines the
    /// photo's anchor point up with the window's same point, so this solves
    /// top + a × photoHeight = a × viewportHeight for a.
    public static func scrollAnchorY(pointerY: Double, viewportHeight: Double, photoHeight: Double, fractionInPhoto: Double) -> Double {
        let fraction = min(max(fractionInPhoto, 0), 1)
        let top = pointerY - fraction * photoHeight
        let room = viewportHeight - photoHeight
        // A photo as tall as the window: keep its top where it falls.
        guard abs(room) > 0.5 else { return fraction }
        return top / room
    }

    /// Which thumbnail tier (`true` = compact 280×280, `false` = print 560×420,
    /// `nil` = none/cancel) should prewarm while pinching from `startWidth` to
    /// `width` at `activeColumns`.
    ///
    /// Uses a ±2% deadband around `startWidth` so stationary 1.000x pinches
    /// never pollute the cache. Zooming in while in or approaching print tiers
    /// (`activeColumns <= 8`) keeps prewarming print bitmaps continuously across
    /// the 6→5 boundary; zooming out past the deadband continuously prewarms
    /// compact bitmaps across 5→6 and deeper inside compact tiers (`6→8→12`).
    public static func prewarmTargetCompact(
        activeColumns: Int,
        width: Double,
        startWidth: Double
    ) -> Bool? {
        guard width.isFinite, startWidth.isFinite, startWidth > 0 else { return nil }
        if width > startWidth * 1.02 {
            return activeColumns <= 8 ? false : nil
        }
        if width < startWidth * 0.98 {
            return true
        }
        return nil
    }
}
