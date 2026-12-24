// high-risk: stored data: the list a saved film is read back from
import Foundation

/// A chapter film the device draws itself: an AI writes how to draw each
/// segment, the app runs that code shut in (nothing it writes is trusted) and
/// colours it in the chosen style. This is `film.json`, the list of what the
/// film is made of; the code lies beside it (`DrawnFilmFolder`).
public struct DrawnFilm: Codable, Equatable, Sendable {
    /// The newest shape of this file, and of the drawing kit the code is
    /// written against, that this app reads. A newer film is refused, never guessed at.
    /// `format` goes up by one for a new field an older app must not drop or cannot do
    /// without, for a new value of `state` and for a limit that is raised; an older film
    /// that is saved with any of these gets the new number too. A limit is never lowered:
    /// films that were fine before could not be read any more.
    public static let format = 1
    public static let kit = 1

    public enum State: String, Codable, Sendable { case drawing, done }

    public struct Style: Codable, Equatable, Sendable {
        /// One of `DrawnFilm.styles`. The device colours the film, so
        /// another style asks no AI and changes no code.
        public var base: String

        public init(base: String) { self.base = base }
    }

    /// One version of a piece of code: its file's name carries `rev`, its bytes match `sha256`.
    public struct Code: Codable, Equatable, Sendable {
        public var rev: Int
        public var sha256: String

        public init(rev: Int, sha256: String) {
            self.rev = rev
            self.sha256 = sha256
        }
    }

    public struct Segment: Codable, Equatable, Sendable, Identifiable {
        public enum State: String, Codable, Sendable { case planned, ready, failed }

        public var id: String
        public var title: String
        /// Seconds of the whole film. A segment ends on the picture the next one begins with.
        public var start: Double
        public var end: Double
        public var state: State
        public var rev: Int?
        public var sha256: String?

        public var seconds: Double { end - start }

        public init(id: String, title: String, start: Double, end: Double, state: State = .planned) {
            self.id = id
            self.title = title
            self.start = start
            self.end = end
            self.state = state
        }

        public var code: Code? {
            guard state == .ready, let rev, let sha256 else { return nil }
            return Code(rev: rev, sha256: sha256)
        }
    }

    /// Watercolour, crayon and brush have no way of drawing yet.
    public static let styles = ["flat", "paper", "pixel", "chalk"]

    public var format: Int
    public var kit: Int
    public var id: UUID
    public var title: String
    public var state: State
    public var style: Style
    /// What every segment uses: the two people, their things, small functions.
    public var cast: Code?
    /// "p1", "p2", …: which photo each one is stays on the device, outside this file.
    public var photos: [String]
    public var segments: [Segment]

    public init(id: UUID = UUID(), title: String, style: Style = Style(base: "flat"), photos: [String] = [], segments: [Segment] = []) {
        format = Self.format
        kit = Self.kit
        self.id = id
        self.title = title
        state = .drawing
        self.style = style
        self.photos = photos
        self.segments = segments
    }

    /// Reads a manifest and holds it to the limits, so nothing after this has to.
    public static func read(_ data: Data) throws -> DrawnFilm {
        struct Head: Decodable { var format: Int; var kit: Int }
        guard data.count <= DrawnFilmLimits.manifestBytes, let head = try? JSONDecoder().decode(Head.self, from: data) else {
            throw DrawnFilmFault(.badManifest, detail: "film.json cannot be read")
        }
        guard head.format <= format, head.kit <= kit else {
            throw DrawnFilmFault(.tooNew, detail: "format \(head.format), kit \(head.kit)")
        }
        guard let film = try? JSONDecoder().decode(DrawnFilm.self, from: data) else {
            throw DrawnFilmFault(.badManifest, detail: "film.json does not have the expected fields")
        }
        try film.check()
        return film
    }

    public func check() throws {
        func refuse(_ why: String, _ segment: String? = nil) -> DrawnFilmFault {
            DrawnFilmFault(.badManifest, segment: segment, detail: why)
        }
        guard format >= 1, kit >= 1 else { throw refuse("unknown format") }
        guard segments.count <= DrawnFilmLimits.segments else { throw refuse("at most \(DrawnFilmLimits.segments) shots") }
        guard photos.count <= DrawnFilmLimits.photos, Set(photos).count == photos.count,
              photos.allSatisfy({ $0.range(of: "\\A[a-z][a-z0-9]{0,15}\\z", options: .regularExpression) != nil }) else {
            throw refuse("photo ids are short lower-case names, each once, at most \(DrawnFilmLimits.photos)")
        }
        guard Set(segments.map(\.id)).count == segments.count else { throw refuse("two shots share an id") }
        var at = 0.0
        for segment in segments {
            // The id becomes part of a file's name.
            guard segment.id.range(of: "\\As[0-9]{2}\\z", options: .regularExpression) != nil else { throw refuse("shot ids are s01, s02, …") }
            guard segment.start.isFinite, segment.end.isFinite, abs(segment.start - at) < 0.001 else {
                throw refuse("each shot starts when the one before it ends", segment.id)
            }
            // Rounded, because 2.3 - 1.8 is a little under 0.5.
            guard DrawnFilmLimits.segmentSeconds.contains((segment.seconds * 1000).rounded() / 1000) else { throw refuse("a shot lasts 0.5 to 15 seconds", segment.id) }
            guard segment.state != .ready || segment.code.map({ DrawnFilmLimits.revs.contains($0.rev) }) == true else { throw refuse("a ready shot names its code", segment.id) }
            at = segment.end
        }
        guard cast.map({ DrawnFilmLimits.revs.contains($0.rev) }) != false else { throw refuse("the cast starts at version 1") }
        guard at <= DrawnFilmLimits.filmSeconds + 0.001 else { throw refuse("a film lasts at most 180 seconds") }
    }
}

/// Guard rails against a film that would choke the device, not measures of quality.
public enum DrawnFilmLimits {
    public static let segments = 60
    public static let segmentSeconds: ClosedRange<Double> = 0.5...15
    public static let filmSeconds = 180.0
    public static let photos = 24
    /// Versions of one piece of code; the next one is always a number that exists.
    public static let revs = 1...1_000_000
    public static let manifestBytes = 256 * 1024
    public static let segmentBytes = 64 * 1024
    public static let castBytes = 192 * 1024
    public static let filmBytes = 2 * 1024 * 1024
}

/// What went wrong with a film or one of its segments.
public struct DrawnFilmFault: Error, Codable, Equatable, Sendable {
    public enum Code: String, Codable, Sendable {
        case badCode, badDrawing, tooHeavy, hung, blank
        case missing, damaged
        case tooNew, badManifest
        case engine

        /// Drawing this one segment again can put it right.
        public var isMendedByRedrawing: Bool {
            switch self {
            case .badCode, .badDrawing, .tooHeavy, .hung, .blank, .missing, .damaged: return true
            case .tooNew, .badManifest, .engine: return false
            }
        }
    }

    public var code: Code
    public var segment: String?
    /// One line in English for the AI that draws it again, never for the person.
    public var detail: String

    public init(_ code: Code, segment: String? = nil, detail: String = "") {
        self.code = code
        self.segment = segment
        self.detail = String(detail.prefix(300))
    }
}
