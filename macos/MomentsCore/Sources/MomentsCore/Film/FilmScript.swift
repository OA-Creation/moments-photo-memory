import Foundation

/// A film's script (`moments-film-script/1`, `PACKAGE.md` in the film
/// studio): what a `script` run hands back and the two people read before
/// anything is drawn. They may change a subtitle, delete a shot or move it;
/// the `draw` run draws exactly what comes back, in order. Fields this
/// version does not know are kept as they came.
public struct FilmScript: Equatable, Sendable {
    public static let format = "moments-film-script/1"
    /// Shots land on the beat: multiples of half a second.
    public static let beat = 0.5

    public struct Subtitle: Equatable, Sendable {
        public var raw: [String: FilmJSON]
        /// "A" or "B".
        public var by: String { raw["by"]?.string ?? "" }
        /// The memory or comment id it is cut from; nil once a person typed it.
        public var quote: String? { raw["quote"]?.string }
        public var text: String { raw["text"]?.string ?? "" }
    }

    public struct Shot: Equatable, Sendable, Identifiable {
        public var raw: [String: FilmJSON]
        public var id: String { raw["id"]?.string ?? "" }
        /// `opening`, `title`, `day`, `ending`.
        public var part: String { raw["part"]?.string ?? "" }
        public var day: Int? { raw["day"]?.int }
        public var seconds: Double { raw["seconds"]?.number ?? 0 }
        /// What is drawn, in one plain line.
        public var draw: String { raw["draw"]?.string ?? "" }
        public var subtitles: [Subtitle] { (raw["subtitles"]?.array ?? []).compactMap { $0.object.map(Subtitle.init(raw:)) } }
        public var stickerPlace: String? { raw["sticker"]?["place"]?.string }
        public var stickerTime: String? { raw["sticker"]?["time"]?.string }
        public var photos: [String] { (raw["photos"]?.array ?? []).compactMap(\.string) }
    }

    public struct Day: Equatable, Sendable {
        public var day: Int
        public var date: String
        public var card: String
    }

    public var raw: [String: FilmJSON]
    public var shots: [Shot]

    public var title: String { raw["title"]?.string ?? "" }
    public var style: String? { raw["style"]?.string }
    public var seconds: Double { raw["seconds"]?.number ?? shots.reduce(0) { $0 + $1.seconds } }
    /// "A" → "我", "B" → "恋人", as the run wrote them.
    public var people: [String: String] { (raw["people"]?.object ?? [:]).compactMapValues(\.string) }
    public var days: [Day] {
        (raw["days"]?.array ?? []).compactMap { value in
            guard let day = value["day"]?.int else { return nil }
            return Day(day: day, date: value["date"]?.string ?? "", card: value["card"]?.string ?? "")
        }
    }

    public enum Problem: Error, Equatable, Sendable {
        case notAScript
        case unknownFormat(String)
    }

    public init(data: Data) throws {
        guard let object = try? FilmJSON.decode(data).object else { throw Problem.notAScript }
        let format = object["format"]?.string ?? ""
        guard format == Self.format else { throw Problem.unknownFormat(format) }
        guard let shots = object["shots"]?.array else { throw Problem.notAScript }
        self.raw = object
        self.shots = shots.compactMap { $0.object.map(Shot.init(raw:)) }
    }

    /// The script to send back with a `draw` job, its total length recomputed.
    public func data() throws -> Data {
        var object = raw
        object["shots"] = .array(shots.map { .object($0.raw) })
        object["seconds"] = .number(shots.reduce(0) { $0 + Self.onBeat($1.seconds) })
        return try FilmJSON.object(object).encoded(pretty: true)
    }

    // MARK: Edits the people can make without asking Claude

    /// A person's own words for one subtitle: kept as typed, no longer a quote.
    public mutating func setSubtitle(shot id: String, index: Int, text: String) {
        guard let s = shots.firstIndex(where: { $0.id == id }),
              var subtitles = shots[s].raw["subtitles"]?.array, subtitles.indices.contains(index),
              var subtitle = subtitles[index].object else { return }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed != (subtitle["text"]?.string ?? "") else { return }
        subtitle["text"] = .string(typed)
        subtitle["quote"] = .null
        subtitles[index] = .object(subtitle)
        shots[s].raw["subtitles"] = .array(subtitles)
    }

    public mutating func deleteShot(_ id: String) {
        shots.removeAll { $0.id == id }
    }

    /// Moves shots as a list does (`move(fromOffsets:toOffset:)`).
    public mutating func moveShots(from source: [Int], to destination: Int) {
        let valid = source.filter(shots.indices.contains).sorted()
        guard !valid.isEmpty else { return }
        let moving = valid.map { shots[$0] }
        let before = valid.filter { $0 < destination }.count
        for index in valid.reversed() { shots.remove(at: index) }
        let target = min(max(0, destination - before), shots.count)
        shots.insert(contentsOf: moving, at: target)
    }

    static func onBeat(_ seconds: Double) -> Double {
        max(beat, (seconds / beat).rounded() * beat)
    }
}
