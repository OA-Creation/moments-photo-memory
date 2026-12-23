import AppKit
import MomentsCore
import SwiftUI

/// One leg of a chapter's way between card and page, sampled from its spring
/// at even steps. Paper, photo and page are all given these same samples as
/// Core Animation keyframes, so they stay together whatever the main thread
/// is doing.
struct ChapterFlightLeg {
    let id = UUID()
    let step: MotionStep
    /// 0 on the card, 1 open. The last one is where the leg ends.
    let samples: [Double]
    let duration: Double
    /// When it was handed to Core Animation.
    let startedAt: CFTimeInterval

    static let sampleInterval: Double = 1.0 / 120.0
    /// The spring counts as settled this close to its end.
    private static let settled: Double = 0.0005
    private static let longest: Double = 1

    var end: Double { samples.last ?? 0 }

    /// Standing still.
    init(at progress: Double) {
        step = .open
        samples = [progress]
        duration = 0
        startedAt = 0
    }

    init(from start: Double, velocity: Double, to end: Double, step: MotionStep) {
        let tempo = step.tempo(on: .mac) ?? MotionTempo(duration: MotionTiming.settle, bounce: 0)
        let spring = SwiftUI.Spring(duration: tempo.duration, bounce: tempo.bounce)
        let distance: Double = end - start
        var values: [Double] = [start]
        var time: Double = Self.sampleInterval
        while time < Self.longest {
            let moved: Double = spring.value(target: distance, initialVelocity: velocity, time: time)
            if time >= tempo.duration, abs(distance - moved) < Self.settled { break }
            values.append(start + moved)
            time += Self.sampleInterval
        }
        values.append(end)
        self.step = step
        samples = values
        duration = Double(values.count - 1) * Self.sampleInterval
        startedAt = CACurrentMediaTime()
    }

    /// Where the leg is `time` seconds in, and how fast it goes.
    func state(at time: Double) -> (progress: Double, velocity: Double) {
        guard samples.count > 1, time < duration else { return (end, 0) }
        let place: Double = max(0, time) / Self.sampleInterval
        let index: Int = min(Int(place), samples.count - 2)
        let change: Double = samples[index + 1] - samples[index]
        return (samples[index] + change * (place - Double(index)), change / Self.sampleInterval)
    }
}

/// A leg's keyframes, one value per sample.
enum ChapterFlightKeyframes {
    static func add(_ keyPath: String, values: [Any], duration: Double, to layer: CALayer) {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.duration = duration
        // Holds the end until the flight is cleared away: the page is still
        // there for a moment after it has closed.
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: key(keyPath))
    }

    static func key(_ keyPath: String) -> String { "chapter.\(keyPath)" }
}

/// Moves a chapter's page on the screen only: Core Animation draws the page's
/// scroll view smaller, elsewhere and cut to the paper, while the view itself
/// stays laid out where it rests when open. So SwiftUI never lays the page out
/// anywhere else, and the cover keeps reaching under the title bar.
///
/// The layer's own transform is never set: AppKit owns the geometry of a
/// view's layer. Only animations are added, and taken away at the end.
@MainActor
final class ChapterPageLayer {
    private(set) weak var scrollView: NSScrollView?
    private let mask = CALayer()

    init(scrollView: NSScrollView) {
        self.scrollView = scrollView
        mask.backgroundColor = NSColor.black.cgColor
        mask.cornerCurve = .continuous
    }

    /// Not drawn at all, until the first leg starts.
    func hold() {
        guard let layer = scrollView?.layer else { return }
        withoutActions {
            mask.frame = .zero
            layer.mask = mask
        }
    }

    /// Call inside the transaction that also starts the paper and the photo.
    func play(_ leg: ChapterFlightLeg, along path: ChapterSheetPath, cornerRadius: CGFloat) -> Bool {
        guard let scrollView, let layer = scrollView.layer, let superview = scrollView.superview, scrollView.window != nil else { return false }
        var transforms: [Any] = []
        var opacities: [Any] = []
        var maskBounds: [Any] = []
        var maskPositions: [Any] = []
        var maskCorners: [Any] = []
        // The window's top left corner and a unit down and right from it, in
        // the coordinates the layer's position is in: they may be flipped.
        let zero: CGPoint = Self.layerPoint(.zero, in: superview)
        let unit: CGPoint = Self.layerPoint(CGPoint(x: 1000, y: 1000), in: superview)
        let direction = CGSize(width: (unit.x - zero.x) / 1000, height: (unit.y - zero.y) / 1000)
        let rest: CGPoint = layer.position
        for progress: Double in leg.samples {
            let scale: CGFloat = path.scale(at: progress)
            let shift: CGSize = path.shift(at: progress, origin: .zero)
            // A point p goes to scale * p + shift, seen from the window's
            // corner; Core Animation scales around the layer's position.
            let x: CGFloat = direction.width * shift.width + (1 - scale) * (zero.x - rest.x)
            let y: CGFloat = direction.height * shift.height + (1 - scale) * (zero.y - rest.y)
            var transform = CATransform3DMakeScale(scale, scale, 1)
            transform.m41 = x
            transform.m42 = y
            transforms.append(NSValue(caTransform3D: transform))
            opacities.append(NSNumber(value: path.contentOpacity(at: progress)))
            // The paper, as it would lie on the page at full size.
            let sheet: CGRect = path.sheet(at: progress)
            let onPage = CGRect(
                x: (sheet.minX - shift.width) / scale,
                y: (sheet.minY - shift.height) / scale,
                width: sheet.width / scale,
                height: sheet.height / scale
            )
            let cut: CGRect = Self.layerRect(onPage, in: scrollView)
            maskBounds.append(NSValue(rect: CGRect(origin: .zero, size: cut.size)))
            maskPositions.append(NSValue(point: CGPoint(x: cut.midX, y: cut.midY)))
            let share = CGFloat(min(max(progress, 0), 1))
            maskCorners.append(NSNumber(value: Double(cornerRadius * (1 - share) / scale)))
        }
        withoutActions {
            // Should AppKit drop the animations, the page shows whole.
            mask.frame = layer.bounds
            layer.mask = mask
            let duration: Double = leg.duration
            ChapterFlightKeyframes.add("transform", values: transforms, duration: duration, to: layer)
            ChapterFlightKeyframes.add("opacity", values: opacities, duration: duration, to: layer)
            ChapterFlightKeyframes.add("bounds", values: maskBounds, duration: duration, to: mask)
            ChapterFlightKeyframes.add("position", values: maskPositions, duration: duration, to: mask)
            ChapterFlightKeyframes.add("cornerRadius", values: maskCorners, duration: duration, to: mask)
        }
        return true
    }

    /// Whether the animation is still on the layer.
    var isAnimated: Bool {
        scrollView?.layer?.animation(forKey: ChapterFlightKeyframes.key("transform")) != nil
    }

    /// How large the page is on the screen just now; nil before the first
    /// frame has been drawn.
    var shownScale: CGFloat? {
        guard isAnimated, let shown = scrollView?.layer?.presentation() else { return nil }
        return shown.transform.m11
    }

    /// Open and at rest: the page is an ordinary view again.
    func rest() {
        guard let layer = scrollView?.layer else { return }
        withoutActions {
            layer.removeAnimation(forKey: ChapterFlightKeyframes.key("transform"))
            layer.removeAnimation(forKey: ChapterFlightKeyframes.key("opacity"))
            mask.removeAllAnimations()
            if layer.mask === mask { layer.mask = nil }
        }
    }

    /// Where a part of the open page, given in window coordinates, is drawn
    /// just now, measured from Core Animation and not from the path.
    func shownRect(of rect: CGRect) -> CGRect? {
        guard let scrollView, isAnimated, let shown = scrollView.layer?.presentation(),
              let content = scrollView.window?.contentView, let root = content.layer,
              let shownRoot = root.presentation()
        else { return nil }
        let drawn: CGRect = shown.convert(Self.layerRect(rect, in: scrollView), to: shownRoot)
        let inWindow: CGRect = content.convert(content.convertFromLayer(drawn), to: nil)
        return CGRect(x: inWindow.minX, y: content.bounds.height - inWindow.maxY, width: inWindow.width, height: inWindow.height)
    }

    private func withoutActions(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    /// A point given from the window's top left corner, in `view`'s layer.
    private static func layerPoint(_ point: CGPoint, in view: NSView) -> CGPoint {
        let height: CGFloat = view.window?.contentView?.bounds.height ?? 0
        return view.convertToLayer(view.convert(CGPoint(x: point.x, y: height - point.y), from: nil))
    }

    private static func layerRect(_ rect: CGRect, in view: NSView) -> CGRect {
        let a: CGPoint = layerPoint(CGPoint(x: rect.minX, y: rect.minY), in: view)
        let b: CGPoint = layerPoint(CGPoint(x: rect.maxX, y: rect.maxY), in: view)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

/// Lies behind the page's content, to find the scroll view around it.
struct ChapterPageAnchor: NSViewRepresentable {
    let flight: ChapterFlight?
    let tripID: String

    final class AnchorView: NSView {
        var onWindow: (@MainActor (NSView) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { onWindow?(self) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onWindow = { [weak flight, tripID] view in
            flight?.pageArrived(tripID, scrollView: view.enclosingScrollView)
        }
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {}
}

/// The spring as it is, but counted as running for longer: SwiftUI keeps a
/// page on its way out until this ends, and Core Animation, which draws that
/// way, may start a frame later.
struct LingeringSpring: CustomAnimation {
    let duration: Double
    let bounce: Double
    let lasts: Double

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard time < lasts else { return nil }
        return SwiftUI.Spring(duration: duration, bounce: bounce).value(target: value, initialVelocity: .zero, time: time)
    }
}
