import Foundation

/// How fast two fingers on the trackpad moved sideways when they lifted.
struct ViewerSwipeSpeed {
    /// Steps older than this no longer say how fast the hand is.
    static let window: TimeInterval = 0.06
    /// Fingers that rested longer than this before lifting have stopped.
    static let rest: TimeInterval = 0.1

    private var steps: [(time: TimeInterval, distance: CGFloat)] = []

    mutating func add(_ distance: CGFloat, at time: TimeInterval) {
        steps.removeAll { time - $0.time > Self.window }
        steps.append((time, distance))
    }

    /// Points a second, positive to the right.
    func speed(liftedAt time: TimeInterval) -> CGFloat {
        guard let first = steps.first, let last = steps.last, time - last.time <= Self.rest else { return 0 }
        // A step covers the time since the one before it, so the first only
        // marks where the time starts.
        guard steps.count > 1, last.time > first.time else { return last.distance * 60 }
        let distance: CGFloat = steps.dropFirst().reduce(0) { $0 + $1.distance }
        return distance / CGFloat(last.time - first.time)
    }
}
