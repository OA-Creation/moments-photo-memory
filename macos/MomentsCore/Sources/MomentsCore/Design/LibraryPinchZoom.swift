import Foundation

/// Pinching the Mac Library grid on a trackpad, like Photos (maple
/// 2026-12-12): spreading the fingers shows fewer, larger photos per row,
/// pinching shows more, smaller ones.
///
/// The pinch drives the same photos-per-row the toolbar's slider and its −
/// and + buttons set, so they move with it. While the fingers move, the count
/// follows them step by step through the slider's steps, and between two
/// steps the grid is scaled about the pointer so the photos grow and shrink
/// with the fingers. The photo under the pointer stays under it when the
/// count changes. When the fingers lift, the scale settles back to 1 on the
/// step the grid already shows, the nearest one.
///
/// Everything here is plain arithmetic in points, so Linux checks it.
public enum LibraryPinchZoom {
    /// A count changes only once the pinch is this far (as a ratio of photo
    /// sizes) past the point halfway between two steps, so fingers resting
    /// near the middle do not flip the grid back and forth.
    public static let hysteresis: Double = 0.04
    /// How much further than the largest or smallest step the grid may be
    /// stretched while pinching; it settles back when the fingers lift.
    public static let overshoot: Double = 0.08

    /// The photos per row a pinch asks for, before it is matched to a step:
    /// spreading the fingers to twice the distance asks for half as many.
    public static func wantedColumns(start: Int, magnification: Double) -> Double {
        Double(max(start, 1)) / max(magnification, 0.01)
    }

    /// The step the grid shows for `wanted` photos per row, starting from
    /// `current`: the nearest step by photo size (on a log scale, so 3 and 4
    /// are as far apart as 30 and 40), with `hysteresis` around each midpoint.
    /// `steps` are the steps the window has room for, in any order.
    public static func step(for wanted: Double, current: Int, steps: [Int]) -> Int {
        let sorted = Array(Set(steps)).sorted()
        guard !sorted.isEmpty, wanted > 0 else { return current }
        let target = log(wanted)
        guard let index = sorted.firstIndex(of: current) else {
            return sorted.min { abs(log(Double($0)) - target) < abs(log(Double($1)) - target) } ?? current
        }
        // Leave `current` only once the pinch is clearly past the midpoint
        // towards each neighbour it crosses.
        let margin = log(1 + hysteresis)
        func midpoint(_ lower: Int) -> Double {
            (log(Double(sorted[lower])) + log(Double(sorted[lower + 1]))) / 2
        }
        var shown = index
        while shown + 1 < sorted.count, target > midpoint(shown) + margin {
            shown += 1
        }
        if shown == index {
            while shown > 0, target < midpoint(shown - 1) - margin {
                shown -= 1
            }
        }
        return sorted[shown]
    }

    /// How much the grid is scaled while pinching, about the pointer: the
    /// photo size the fingers ask for over the size the step `shown` draws,
    /// so photos grow and shrink smoothly between steps. Past the largest or
    /// smallest step it stretches at most `overshoot` further, ever more
    /// stiffly.
    public static func liveScale(wanted: Double, shown: Int, steps: [Int]) -> Double {
        guard let fewest = steps.min(), let most = steps.max(), wanted > 0 else { return 1 }
        let lo = Double(fewest)
        let hi = Double(most)
        let effective: Double
        if wanted < lo {
            effective = lo / rubberBand(lo / wanted)
        } else if wanted > hi {
            effective = hi * rubberBand(wanted / hi)
        } else {
            effective = wanted
        }
        return Double(max(shown, 1)) / effective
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
        let count = max(columns, 1)
        let compact = count > 5
        let spacing: Double = compact ? 6 : 24
        let width = max((gridWidth - Double(count - 1) * spacing) / Double(count), 1)
        return compact ? width : (width - 2 * mat) / 1.33 + 2 * mat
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
}
