import Foundation

/// The paper plane's short arrival at the top of the first-launch screen.
///
/// The dotted trail writes itself on from its far end toward the plane while
/// the plane glides the last little way into place: about a second, played
/// once, with no overshoot. It ends on exactly the app icon's artwork
/// (`AppIcon.icon/Assets/art-light.svg`). Positions are in the icon's
/// 1024-point square, y pointing down.
public enum PaperPlaneIntro {
    public struct Dot: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public let radius: Double
        /// When the dot starts to appear, in seconds from the start.
        public let appearsAt: Double
    }

    public struct DotState: Equatable, Sendable {
        /// Radius factor: 0 while the dot is not shown yet, 1 once it is.
        public let scale: Double
        public let opacity: Double
        public static let hidden = DotState(scale: 0, opacity: 0)
    }

    public struct Frame: Equatable, Sendable {
        /// Where the plane's anchor point sits.
        public let planeX: Double
        public let planeY: Double
        /// Size factor on top of `planeUnit`: 1 at rest.
        public let planeScale: Double
        public let planeOpacity: Double
        /// One entry per `dots` element, in the same order.
        public let dots: [DotState]
    }

    /// The side of the square the positions are measured in.
    public static let canvas: Double = 1024
    /// Seconds until the last frame; from then on the artwork stands still.
    public static let duration: Double = 1.0
    /// The plane's heading at rest, in degrees (clockwise, y down).
    public static let heading: Double = -28
    /// Where the plane's anchor point rests.
    public static let restX: Double = 670.12
    public static let restY: Double = 371.74
    /// Points per unit of the plane drawing (`PaperPlane` image) at rest.
    public static let planeUnit: Double = 1.45
    /// The `PaperPlane` image's frame in plane units, relative to the anchor
    /// point: its viewBox (-150, -102, 309 × 175) moved by the anchor (-20, 4).
    public static let planeImageBox = (x: -130.0, y: -106.0, width: 309.0, height: 175.0)

    /// The trail, from its far end to the plane: each dot a little larger than
    /// the one before. Where the loop crosses itself the first pass goes
    /// "under", so a few dots of it are left out. `appearsAt` follows an
    /// ease-in-out write-on over 0.8 s, so the loop in the middle goes by
    /// quickly.
    public static let dots: [Dot] = [
        Dot(x: 167.4, y: 814.7, radius: 9.06, appearsAt: 0.0),
        Dot(x: 194.1, y: 777.2, radius: 9.42, appearsAt: 0.090),
        Dot(x: 221.6, y: 739.6, radius: 9.77, appearsAt: 0.129),
        Dot(x: 246.8, y: 700.1, radius: 10.14, appearsAt: 0.160),
        Dot(x: 264.3, y: 656.1, radius: 10.50, appearsAt: 0.187),
        Dot(x: 259.9, y: 513.9, radius: 11.63, appearsAt: 0.257),
        Dot(x: 230.4, y: 475.0, radius: 12.01, appearsAt: 0.279),
        Dot(x: 183.6, y: 463.1, radius: 12.39, appearsAt: 0.300),
        Dot(x: 146.9, y: 494.2, radius: 12.78, appearsAt: 0.321),
        Dot(x: 153.9, y: 542.5, radius: 13.17, appearsAt: 0.343),
        Dot(x: 193.2, y: 574.2, radius: 13.57, appearsAt: 0.365),
        Dot(x: 243.3, y: 586.0, radius: 13.97, appearsAt: 0.388),
        Dot(x: 295.3, y: 583.1, radius: 14.37, appearsAt: 0.412),
        Dot(x: 345.9, y: 568.6, radius: 14.78, appearsAt: 0.438),
        Dot(x: 393.3, y: 544.5, radius: 15.19, appearsAt: 0.467),
        Dot(x: 436.3, y: 512.5, radius: 15.60, appearsAt: 0.500),
        Dot(x: 480.1, y: 480.5, radius: 16.02, appearsAt: 0.542),
        Dot(x: 526.1, y: 450.7, radius: 16.45, appearsAt: 0.640),
    ]

    /// How long one dot takes to grow in.
    static let dotGrowth: Double = 0.16
    /// How far back along its heading the plane starts.
    static let glide: Double = 56
    /// How long the plane takes to fade in.
    static let planeFadeIn: Double = 0.18

    /// The drawing's outer box in the canvas (trail and plane), for placing
    /// it by its box rather than by the plane: the iPhone's sent memory.
    public static let artworkBox = (x: 134.0, y: 236.0, width: 765.0, height: 588.0)

    // MARK: A sent memory (iPhone)
    //
    // After a memory is written the plane is drawn straight on that photo:
    // no frame, no card, no words (maple 12-04). It fades in while the
    // intro plays, stays a moment once the plane has landed, then fades out.

    /// How long the drawing takes to fade in, while the intro plays.
    public static let sentFadeIn: Double = 0.22
    /// How long it stays still once the intro has ended.
    public static let sentHold: Double = 0.6
    /// How long it takes to fade out.
    public static let sentFadeOut: Double = 0.28
    /// The drawing's width as a share of the screen's (240 of 393 points).
    public static let sentWidth: Double = 0.61
    /// Where the middle of the drawing's box sits, as a share of the screen
    /// height from the top: a little above the middle, the visual centre.
    public static let sentCentre: Double = 0.40
    /// The photo under the drawing at least this bright (mean luminance,
    /// 0 to 1) gets the light icon's colours, dark lines; a darker photo the
    /// dark icon's, light lines. Tried on sample photos; tune on a device.
    public static let brightPhoto: Double = 0.45

    /// Seconds from the start until the drawing has gone.
    public static var sentLength: Double { duration + sentHold + sentFadeOut }

    /// How opaque the drawing on a sent memory's photo is `time` seconds
    /// after it started: in over `sentFadeIn` as the intro starts, still for
    /// `sentHold` after it ends, out over `sentFadeOut`; eased out both ways.
    public static func sentOpacity(at time: Double) -> Double {
        guard time > 0 else { return 0 }
        if time < sentFadeIn { return easeOutCubic(time / sentFadeIn) }
        let fading = time - (duration + sentHold)
        guard fading > 0 else { return 1 }
        return 1 - easeOutCubic(min(1, fading / sentFadeOut))
    }

    /// The drawing on a sent memory's photo `time` seconds after it started.
    /// With Reduce Motion nothing moves: the plane is already landed and the
    /// drawing only fades in and out (`sentOpacity`).
    public static func sentFrame(at time: Double, reduceMotion: Bool) -> Frame {
        frame(at: reduceMotion ? duration : time)
    }

    /// Whether a photo this bright under the drawing takes the light icon's
    /// colours (dark lines). Unknown brightness counts as bright.
    public static func drawsLight(onPhotoOfBrightness brightness: Double?) -> Bool {
        (brightness ?? 1) >= brightPhoto
    }

    /// The artwork `time` seconds after the screen appeared.
    public static func frame(at time: Double) -> Frame {
        let t = max(0, time)
        let arrived = easeOutCubic(min(1, t / duration))
        let back = glide * (1 - arrived)
        let angle = heading * .pi / 180
        let states = dots.map { dot -> DotState in
            let grown = (t - dot.appearsAt) / dotGrowth
            guard grown > 0 else { return .hidden }
            let scale = 0.35 + 0.65 * easeOutCubic(min(1, grown))
            return DotState(scale: scale, opacity: min(1, (scale - 0.35) / 0.4))
        }
        return Frame(
            planeX: restX - cos(angle) * back,
            planeY: restY - sin(angle) * back,
            planeScale: 0.94 + 0.06 * arrived,
            planeOpacity: min(1, t / planeFadeIn),
            dots: states
        )
    }

    static func easeOutCubic(_ x: Double) -> Double {
        let rest = 1 - x
        return 1 - rest * rest * rest
    }
}
