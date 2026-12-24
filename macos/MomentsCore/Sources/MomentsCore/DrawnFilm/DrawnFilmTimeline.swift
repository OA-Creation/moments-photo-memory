// not-high-risk: works out times; keeps nothing
import Foundation

/// What of a film can be played, and when. While it is being drawn it ends at
/// the first segment that is not ready, and grows as more come in; a segment
/// that cannot be drawn is left out and the rest moves up.
public struct DrawnFilmTimeline: Equatable, Sendable {
    public struct Span: Equatable, Sendable {
        public var segment: DrawnFilm.Segment
        /// Where it begins on the player's bar.
        public var start: Double
        public var end: Double { start + segment.seconds }

        /// The film second to draw (the code's own `t`) at a moment of the bar.
        public func filmTime(at time: Double) -> Double {
            segment.start + min(max(time - start, 0), segment.seconds)
        }
    }

    public let spans: [Span]
    /// More is coming: playback waits at the end instead of finishing.
    public let isGrowing: Bool

    public var seconds: Double { spans.last?.end ?? 0 }

    public init(_ film: DrawnFilm, leavingOut broken: Set<String> = []) {
        self.init(segments: film.segments, stillDrawing: film.state == .drawing, leavingOut: broken)
    }

    /// - Parameter broken: segments the player found it cannot draw.
    public init(segments: [DrawnFilm.Segment], stillDrawing: Bool, leavingOut broken: Set<String> = []) {
        var spans: [Span] = []
        for segment in segments {
            if segment.state == .ready, !broken.contains(segment.id) {
                spans.append(Span(segment: segment, start: spans.last?.end ?? 0))
            } else if stillDrawing, segment.state == .planned {
                break
            }
        }
        self.spans = spans
        isGrowing = stillDrawing
    }

    /// The segment on show at a moment of the bar; the ends hold the first and last frame.
    public func span(at time: Double) -> Span? {
        spans.last { $0.start <= time } ?? spans.first
    }
}

/// Films drawn on the device: on, unless a device turned them off.
public enum DrawnFilmFlag {
    public static let defaultsKey = "MomentsDrawnFilm"

    /// `-MomentsDrawnFilm NO` as a launch argument, or
    /// `defaults write <app> MomentsDrawnFilm -bool NO`, turns them off.
    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) == nil || defaults.bool(forKey: defaultsKey)
    }
}
