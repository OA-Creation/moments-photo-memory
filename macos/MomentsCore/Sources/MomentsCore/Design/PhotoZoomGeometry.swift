import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where the Mac viewer's zoomed photo sits, for the system zoom container
/// (an `NSScrollView` with magnification; maple 2026-12-12).
///
/// Everything is in the photo's own coordinates: the photo is
/// `content` big at 1×, with its top-left corner at 0,0, and the window onto it
/// (what the scroll view shows) is a rectangle `visible` in those
/// coordinates, `viewport / scale` big.
public enum PhotoZoomGeometry {
    /// The most the photo is magnified (500%).
    public static let maximumScale: Double = 5
    /// A double click zooms to this, at the click.
    public static let doubleClickScale: Double = 2
    /// A pinch that ends below this goes back to fit.
    public static let fitSnapScale: Double = 1.03
    /// Above this the photo counts as zoomed.
    public static let zoomedThreshold: Double = 1.001

    /// Keeps the photo's edges from coming inside the window: across a
    /// direction where the photo is smaller than the window, it is centred;
    /// where it is bigger, the window stays on the photo.
    public static func clampedOrigin(_ origin: CGPoint, visible: CGSize, content: CGSize) -> CGPoint {
        CGPoint(
            x: clamp(origin.x, visible: visible.width, content: content.width),
            y: clamp(origin.y, visible: visible.height, content: content.height)
        )
    }

    /// The window's origin at `scale` that keeps the photo's point `anchor`
    /// where it was under the fingers when the pinch began (`startOrigin`
    /// at `startScale`). Worked out from the start every time, so clamping
    /// on the way (the photo still smaller than the window in one
    /// direction) never moves the point away from the fingers for good.
    public static func anchoredOrigin(anchor: CGPoint, startOrigin: CGPoint, startScale: Double, scale: Double) -> CGPoint {
        guard scale > 0 else { return startOrigin }
        let ratio = CGFloat(startScale / scale)
        return CGPoint(
            x: anchor.x - (anchor.x - startOrigin.x) * ratio,
            y: anchor.y - (anchor.y - startOrigin.y) * ratio
        )
    }

    /// The scale a pinch, the zoom buttons or ⌘-scroll may reach.
    public static func clampedScale(_ scale: Double) -> Double {
        min(max(scale, 1), maximumScale)
    }

    /// What a pinch that ended at `scale` settles on: fit when it is only
    /// just above it.
    public static func settledScale(afterPinch scale: Double) -> Double {
        scale < fitSnapScale ? 1 : clampedScale(scale)
    }

    /// The double click: zoom in to `doubleClickScale` at the click, or back
    /// to fit when already zoomed.
    public static func doubleClickTarget(from scale: Double) -> Double {
        scale > zoomedThreshold ? 1 : doubleClickScale
    }

    /// The scale as read out by VoiceOver and the interface tests ("250%").
    public static func percent(_ scale: Double) -> String {
        "\(Int((scale * 100).rounded()))%"
    }

    private static func clamp(_ origin: CGFloat, visible: CGFloat, content: CGFloat) -> CGFloat {
        if visible >= content { return (content - visible) / 2 }
        return min(max(origin, 0), content - visible)
    }
}
