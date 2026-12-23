import Foundation

/// Takes an AI's answer apart while it is still arriving. The answer is one
/// plain text whose dividing lines start with `//# `: `film {…}`, `cast`, then
/// one `shot {…}` after another. A part is finished when the next one begins,
/// so the film can be watched before the answer is complete. An answer that
/// goes on with a film may begin at any `shot`.
public struct DrawnFilmReader {
    public enum Part: Equatable, Sendable {
        case film(title: String, story: String)
        case cast(String)
        case shot(title: String, start: Double, end: Double, code: String)
        /// A dividing line that cannot be understood; the parts after it still come.
        case unreadable(DrawnFilmFault)
    }

    private struct Head: Decodable {
        var title: String?
        var story: String?
        var name: String?
        var start: Double?
        var end: Double?
    }

    private static let mark = "//# "
    private static let kinds = ["film", "cast", "shot"]
    private var line = ""
    private var head: (kind: String, facts: String)?
    private var body = ""
    private var bytes = 0
    private var isThinking = false
    private var isFenced = false
    /// The code block was closed: what follows is talk, until the next dividing line.
    private var isOver = false

    public init() {}

    /// Takes the next piece of the answer, cut anywhere, and gives back what it finished.
    /// Throws only when the answer is too long to go on.
    public mutating func take(_ piece: String) throws -> [Part] {
        bytes += piece.utf8.count
        guard bytes <= DrawnFilmLimits.filmBytes else { throw DrawnFilmFault(.tooHeavy, detail: "the answer is over 2 MB") }
        let lines: [Substring] = (line + piece).split(omittingEmptySubsequences: false) { $0.isNewline }
        line = String(lines.last ?? "")
        return lines.dropLast().compactMap { read(String($0)) }
    }

    /// The answer is complete: gives back its last part.
    /// Not for an answer that broke off, whose last shot is only half there.
    public mutating func finish() -> [Part] {
        let parts: [Part?] = [line.isEmpty ? nil : read(line), closed()]
        line = ""
        head = nil
        return parts.compactMap { $0 }
    }

    private mutating func read(_ text: String) -> Part? {
        // Some models think aloud first, and may draft dividing lines there.
        if head == nil, text.contains("<think>") { isThinking = true }
        if isThinking {
            guard let close = text.range(of: "</think>") else { return nil }
            isThinking = false
            return read(String(text[close.upperBound...]))
        }
        if text.hasPrefix("```") {
            let closes: Bool = isFenced || !body.allSatisfy(\.isWhitespace)
            isFenced = !closes
            isOver = closes
            return nil
        }
        let rest: Substring = text.hasPrefix(Self.mark) ? text.dropFirst(Self.mark.count) : ""
        let kind = String(rest.prefix { $0.isLetter })
        guard Self.kinds.contains(kind) else {
            // Before the first dividing line there may be a greeting.
            if head != nil, !isOver { body += text + "\n" }
            return nil
        }
        let part: Part? = closed()
        head = (kind, String(rest.dropFirst(kind.count)))
        body = ""
        isOver = false
        return part
    }

    private func closed() -> Part? {
        guard let head else { return nil }
        if head.kind == "cast" { return .cast(body) }
        func unreadable(_ why: String) -> Part {
            .unreadable(DrawnFilmFault(.badManifest, detail: "\(why): \(Self.mark)\(head.kind)\(head.facts)"))
        }
        guard let facts = try? JSONDecoder().decode(Head.self, from: Data(head.facts.utf8)) else {
            return unreadable("the JSON on this line cannot be read")
        }
        if head.kind == "film" { return .film(title: facts.title ?? "", story: facts.story ?? "") }
        guard let start = facts.start, let end = facts.end else { return unreadable("a shot needs start and end") }
        return .shot(title: facts.name ?? "", start: start, end: end, code: body)
    }
}
