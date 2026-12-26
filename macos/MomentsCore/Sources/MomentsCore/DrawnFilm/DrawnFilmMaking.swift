// not-high-risk: what the pages ask of the maker; keeps nothing
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// What the page before "Start drawing" says. Worked out on this device;
/// nothing is sent to answer it.
public struct DrawnFilmOffer: Equatable, Sendable {
    public enum Readiness: Equatable, Sendable {
        case ready
        /// No AI is set up in Settings yet.
        case noAI
        /// The AI set up in Settings cannot look at pictures.
        case blindModel(String)
        /// The chapter has no photo: none at all, or only videos and screenshots.
        case nothingToDraw
        /// All its photos are the partner's, and it is not shared for certain.
        case onlyTheirs
        /// It has photos, but no small picture of any could be had right now.
        case picturesAway
        /// The chapter could not be read.
        case unreadable

        /// Settings › AI can put it right.
        public var isAboutAI: Bool {
            switch self {
            case .noAI, .blindModel: true
            case .ready, .nothingToDraw, .onlyTheirs, .picturesAway, .unreadable: false
            }
        }
        /// May be over the next time the page asks.
        public var passes: Bool { [.onlyTheirs, .picturesAway, .unreadable].contains(self) }
    }

    public var readiness: Readiness
    /// How many scaled-down photos and how many memories would go out.
    public var photos: Int
    public var memories: Int
    public var minutes: ClosedRange<Int>
    /// Nil when the price of the person's model is not known.
    public var dollars: ClosedRange<Double>?

    public init(readiness: Readiness, photos: Int, memories: Int, minutes: ClosedRange<Int>, dollars: ClosedRange<Double>?) {
        self.readiness = readiness
        self.photos = photos
        self.memories = memories
        self.minutes = minutes
        self.dollars = dollars
    }
}

/// Why there is nothing to draw a chapter from.
public struct DrawnFilmObstacle: CustomNSError, Equatable, Sendable {
    public var readiness: DrawnFilmOffer.Readiness

    public init(_ readiness: DrawnFilmOffer.Readiness) { self.readiness = readiness }

    /// Tells the kinds apart in the log.
    public var errorCode: Int {
        switch readiness {
        case .nothingToDraw: 1
        case .onlyTheirs: 2
        case .picturesAway: 3
        case .unreadable, .ready, .noAI, .blindModel: 4
        }
    }
}

/// Why drawing stopped before the film was finished. The AI's own words go
/// to the log only.
public enum DrawnFilmStop: String, CaseIterable, Equatable, Sendable {
    case offline
    /// The app went to the background, or was closed.
    case interrupted
    case byPerson
    /// The AI declined to draw this chapter.
    case refused
    case outOfCredit
    case badKey
    /// AI was turned off, or no AI is connected any more.
    case noAI
    case blindModel
    /// The AI service is overloaded or asks to slow down.
    case busy
    /// Going on could cost more than the page said.
    case allowance
    /// A part came out broken more than once.
    case badDrawing
    case unknown
}

/// Where a chapter's film stands.
public struct DrawnFilmStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case none
        /// Sent, and no part is drawn yet.
        case thinking
        case drawing
        /// Redrawing these parts; empty while the AI still works out which.
        case revising([String])
        case stopped(DrawnFilmStop)
        case done
    }

    public var phase: Phase
    /// The parts so far; the AI does not say beforehand how many there will be.
    public var parts: [DrawnFilm.Segment]
    /// The AI finished the film once. Stays true while a change is drawn or
    /// has stopped: the parts keep their last good version until then.
    public var isWhole: Bool
    /// The look, by its id (`flat`, `paper`…).
    public var style: String
    /// Whether the last change can be taken back.
    public var canUndo: Bool

    public init(phase: Phase = .none, parts: [DrawnFilm.Segment] = [], isWhole: Bool = false, style: String = "flat", canUndo: Bool = false) {
        self.phase = phase
        self.parts = parts
        self.isWhole = isWhole
        self.style = style
        self.canUndo = canUndo
    }
}

/// Draws films with the person's own AI. Implementations are observable, so
/// a page that reads `status(for:)` follows it.
@MainActor
public protocol DrawnFilmMaking: AnyObject {
    func offer(for chapterID: String) async -> DrawnFilmOffer
    func status(for chapterID: String) -> DrawnFilmStatus
    func start(_ chapterID: String)
    /// Goes on where a stopped film (or a stopped change) was.
    func resume(_ chapterID: String)
    /// The app is in front again: goes on with what was being drawn when it
    /// left, with the same AI, and with nothing else. Going on costs money, so a film left
    /// behind by an earlier run waits for the person. False when it did nothing.
    @discardableResult
    func comeBack(_ chapterID: String) -> Bool
    /// The person stopped it; the parts that are drawn stay.
    func stop(_ chapterID: String)
    func revise(_ chapterID: String, saying words: String)
    /// Draws one part again that came out broken; the others stay.
    func redraw(_ chapterID: String, part id: String)
    func undoRevision(_ chapterID: String)
    /// Changes the look on this device; no AI is asked.
    func setStyle(_ chapterID: String, to style: String)
}

#if canImport(CoreGraphics)
/// Plays one film. The page draws the buttons and the progress bar itself.
@MainActor
public protocol DrawnFilmPlaying: AnyObject {
    var time: Double { get }
    var isPlaying: Bool { get }
    /// Playback reached a part that is not drawn yet.
    var isWaiting: Bool { get }
    /// There is a picture to look at; opening one takes a moment.
    var hasPicture: Bool { get }
    /// The picture could not be opened; playing again tries again.
    var cannotShow: Bool { get }
    func play()
    func pause()
    func seek(to time: Double)
    func picture(part id: String, style: String, width: Int) async -> CGImage?
    /// A temporary video file; the page puts it where the person wants it.
    func saveVideo(progress: @escaping @MainActor (Double) -> Void) async throws -> URL
}

extension DrawnFilmPlaying {
    public var hasPicture: Bool { true }
    public var cannotShow: Bool { false }
}
#endif
