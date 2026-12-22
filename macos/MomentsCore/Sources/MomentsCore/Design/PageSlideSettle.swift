import Foundation

/// How a page the hand slid sideways comes to rest once the finger lifts:
/// it starts at the hand's own speed and slows down to its place, without
/// overshooting (pages are paper).
///
/// The slide runs from 0 (the page it left) to 1 (the page it goes to), so
/// speeds are in page widths a second, positive towards 1.
///
/// The curve is the `move` spring. When the hand is so fast that this spring
/// would run past the end, the slide slows down evenly from the hand's speed
/// instead, which reaches the end without a stop.
public struct PageSlideSettle: Equatable, Sendable {
    /// Where the slide was and how fast it moved when the finger lifted.
    public let start: Double
    public let velocity: Double
    /// `true` when it goes on to the new page, `false` when it goes back.
    public let finishes: Bool

    /// Signed distance still to go at the start.
    private let distance: Double
    private let rate: Double
    /// What the critically damped spring carries besides its distance.
    private let drift: Double

    public init(start: Double, velocity: Double, finishes: Bool, platform: MotionPlatform = .current) {
        let start: Double = start.isFinite ? min(max(start, 0), 1) : 0
        let velocity: Double = velocity.isFinite ? velocity : 0
        self.start = start
        self.velocity = velocity
        self.finishes = finishes
        let distance: Double = (finishes ? 1 : 0) - start
        self.distance = distance
        let duration: Double = MotionStep.move.tempo(on: platform)?.duration ?? 0.35
        let spring: Double = 2 * Double.pi / duration
        // Above this rate the spring no longer runs past the end.
        let evenRate: Double = abs(distance) > 1e-6 ? velocity / distance : 0
        rate = max(spring, evenRate)
        drift = rate * distance - velocity
    }

    /// Where the slide is `time` seconds after the finger lifted.
    public func progress(at time: Double) -> Double {
        let time: Double = max(time, 0)
        let left: Double = (distance + drift * time) * exp(-rate * time)
        return min(max((finishes ? 1 : 0) - left, 0), 1)
    }

    /// Whether what is left is no more than `tolerance` (a share of a page
    /// width) and the slide is not still moving away from its end.
    public func isSettled(at time: Double, tolerance: Double) -> Bool {
        let time: Double = max(time, 0)
        let end: Double = finishes ? 1 : 0
        guard abs(end - progress(at: time)) <= tolerance else { return false }
        return abs(end - progress(at: time + 1.0 / 120)) <= tolerance
    }
}
