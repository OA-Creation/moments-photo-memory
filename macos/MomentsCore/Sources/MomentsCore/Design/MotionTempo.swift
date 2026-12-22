import Foundation

/// The app's eight motion tempos, shared by the Mac and iPhone apps.
///
/// Everything that moves picks one of these instead of its own duration.
/// Each tempo is a spring written as SwiftUI's `spring(duration:bounce:)`:
/// a bounce of 0 settles without overshoot. Photos, text and cards never
/// overshoot; only glass controls, something thrown by the hand and the
/// success checkmark do. The Mac runs about a fifth shorter than the phone.
public enum MotionStep: String, CaseIterable, Sendable {
    /// Press-and-hold shrink, field focus, button tint.
    case press
    /// Toggles, ticks, notices sliding in and out, small label changes.
    case quick
    /// Panels rising and falling, photos closing a gap, expand and collapse.
    case move
    /// A photo zooming open, a chapter opening, the small map growing.
    case open
    /// Closing what `open` opened.
    case close
    /// Something the hand lets go of; its start speed is the hand's speed.
    case toss
    /// The saved checkmark and favouriting: the one visible bounce.
    case pop
    /// Glass controls and floating bars appearing.
    case glass
}

public enum MotionPlatform: Sendable {
    case phone
    case mac

    /// The platform this build runs on.
    public static var current: MotionPlatform {
        #if os(macOS)
        return .mac
        #else
        return .phone
        #endif
    }
}

/// A spring's two numbers, in seconds and SwiftUI bounce.
public struct MotionTempo: Equatable, Sendable {
    public let duration: Double
    public let bounce: Double

    public init(duration: Double, bounce: Double) {
        self.duration = duration
        self.bounce = bounce
    }
}

extension MotionStep {
    /// The tempo on a platform, or nil where the system's own animation is
    /// used instead (glass on the Mac).
    public func tempo(on platform: MotionPlatform) -> MotionTempo? {
        switch (self, platform) {
        case (.press, .phone): return MotionTempo(duration: 0.15, bounce: 0)
        case (.press, .mac): return MotionTempo(duration: 0.12, bounce: 0)
        case (.quick, .phone): return MotionTempo(duration: 0.22, bounce: 0)
        case (.quick, .mac): return MotionTempo(duration: 0.20, bounce: 0)
        case (.move, .phone): return MotionTempo(duration: 0.35, bounce: 0)
        case (.move, .mac): return MotionTempo(duration: 0.30, bounce: 0)
        case (.open, .phone): return MotionTempo(duration: 0.24, bounce: 0)
        case (.open, .mac): return MotionTempo(duration: 0.24, bounce: 0)
        case (.close, .phone): return MotionTempo(duration: 0.22, bounce: 0)
        case (.close, .mac): return MotionTempo(duration: 0.21, bounce: 0)
        case (.toss, .phone): return MotionTempo(duration: 0.40, bounce: 0.15)
        case (.toss, .mac): return MotionTempo(duration: 0.34, bounce: 0.15)
        case (.pop, _): return MotionTempo(duration: 0.30, bounce: 0.30)
        case (.glass, .phone): return MotionTempo(duration: 0.40, bounce: 0.20)
        case (.glass, .mac): return nil
        }
    }
}

/// The fixed numbers that go with the tempos.
public enum MotionTiming {
    /// Delay between consecutive followers of a transition's lead.
    public static let staggerStep: Double = 0.04
    /// At most this many things are staggered; the rest arrive with the last.
    public static let maxStaggered = 6

    /// The extra delay of the follower at `index`, added to the base delay
    /// at which the followers start (0 is the first follower).
    public static func staggerDelay(_ index: Int) -> Double {
        Double(min(max(index, 0), maxStaggered - 1)) * staggerStep
    }

    /// Ease-out fades. Appearing is a little slower than disappearing.
    public static let fadeIn: Double = 0.18
    public static let fadeOut: Double = 0.12
    /// The short fade used for focus, hover and tone changes.
    public static let settle: Double = 0.16
    /// Half-cycle of a quiet waiting breath (unloaded tile, AI organizing sparkle),
    /// decoupled from `MotionStep.open` so fast open transitions never speed up pulsing.
    public static let breath: Double = 0.9

    /// How far something travels as it enters, in points.
    public static let entryOffset: Double = 6
    /// Nothing enters smaller than this; only glass starts from below 1.
    public static let minimumEntryScale: Double = 0.9

    /// Seconds a transient confirmation stays before it hides itself.
    public static let confirmationLifetime: Double = 2.5

    /// Waiting: nothing is shown for work that ends sooner than this...
    public static let waitIndicatorDelay: Double = 0.4
    /// ...and after this long the indicator grows a line saying what it waits for.
    public static let waitExplanationDelay: Double = 2.0

    /// Opening a chapter from its card: the two prints under the front one
    /// step aside this far, in points, and turn this many degrees more...
    public static let chapterPrintsAside: Double = 20
    public static let chapterPrintsTurn: Double = 7
    /// ...and, closing, come back this much after the cover starts shrinking.
    public static let chapterPrintsReturnDelay: Double = 0.08
    /// The page under the cover rises this far, in points, starting this
    /// much after the click.
    public static let chapterBodyRise: Double = 36
    public static let chapterBodyDelay: Double = 0.10
    /// The chapter's name and dates on the cover rise this far, in points,
    /// starting this much after the click.
    public static let chapterTitleRise: Double = 10
    public static let chapterTitleDelay: Double = 0.05
    /// The cover's sharp image fades in no earlier than this after the click.
    public static let chapterSharpNotBefore: Double = 0.18

    /// The slideshow's next photo lies under the shown one at this size, and
    /// a print drawn off the pile turns this many degrees on its way.
    public static let slidePrintUnder: Double = 0.95
    public static let slidePrintTurn: Double = 5

    /// How long AI-written text takes to resolve like ink on paper.
    public static func inkRevealDuration(characters: Int) -> Double {
        min(0.35 + Double(max(characters, 0)) * 0.018, 1.4)
    }
}

/// Stable, quantized pixel decode buckets so full-screen photos and chapter
/// covers never re-key or re-decode when bars, panels or keyboards change size.
public enum TextureSizeBucket {
    /// Constant quantized long edge (in pixels) for an iPhone full-screen photo,
    /// invariant to keyboard, toolbar and floating-panel height changes.
    public static func phoneFullScreenLongEdge(
        screenWidthPoints: Double,
        screenHeightPoints: Double,
        scale: Double
    ) -> Int {
        let width = screenWidthPoints.isFinite ? max(0, screenWidthPoints) : 0
        let height = screenHeightPoints.isFinite ? max(0, screenHeightPoints) : 0
        let resolvedScale = scale.isFinite ? max(1, scale) : 1
        let scaled = (max(width, height) * resolvedScale).rounded()
        guard scaled.isFinite, scaled > 0 else { return 0 }
        return min(2048, Int(min(scaled, 2048)))
    }

    public static let phoneChapterCoverPixels = (width: 1320, height: 960)
    public static let macChapterCoverPixels = (width: 1600, height: 720)
}
