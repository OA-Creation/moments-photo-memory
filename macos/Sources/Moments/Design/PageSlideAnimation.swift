import MomentsCore
import SwiftUI

/// Moves something the hand slid sideways to its place from the hand's own
/// speed, without overshooting (`PageSlideSettle`).
struct PageSlideAnimation: CustomAnimation {
    /// The hand's speed as shares of the way still to go, a second; negative
    /// when it was moving away.
    let velocity: Double
    /// What share of the way is too little to see.
    let tolerance: Double

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard let share = share(at: time) else { return nil }
        return value.scaled(by: share)
    }

    /// The share of the way gone after `time`, nil once it has arrived. The
    /// curve starts halfway along its slide, so that a hand moving away has
    /// room to turn.
    func share(at time: TimeInterval) -> Double? {
        let settle = PageSlideSettle(start: 0.5, velocity: velocity / 2, finishes: true)
        guard !settle.isSettled(at: time, tolerance: tolerance / 2) else { return nil }
        return settle.progress(at: time) * 2 - 1
    }
}

/// The animations a sideways swipe ends with, from the hand's speed
/// (points a second, positive to the right).
enum PageSlideMotion {
    /// On to the next page: pages are paper and do not overshoot.
    static func turn(from offset: CGFloat, to target: CGFloat, speed: CGFloat) -> Animation {
        let way = Double(target - offset)
        guard abs(way) > 0.5 else { return Motion.move }
        return Animation(PageSlideAnimation(velocity: Double(speed) / way, tolerance: 0.5 / abs(way)))
    }

    /// Back to where the page was, with the small bounce of `Motion.toss`.
    static func back(from offset: CGFloat, speed: CGFloat) -> Animation {
        guard abs(offset) > 0.5, let toss = MotionStep.toss.tempo(on: MotionPlatform.current) else { return Motion.toss }
        return .interpolatingSpring(
            duration: toss.duration,
            bounce: toss.bounce,
            initialVelocity: Double(-speed / offset)
        )
    }
}
