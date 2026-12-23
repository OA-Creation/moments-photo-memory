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
    }

    private struct Head: Decodable {
        var title: String?
        var story: String?
        var name: String?
        var start: Double?
        var end: Double?
    }

    private static let mark = "//# "
    private var line = ""
    private var head: String?
    private var body = ""
    private var bytes = 0
    private var isThinking = false

    public init() {}

    /// Takes the next piece of the answer, cut anywhere, and gives back what it finished.
    public mutating func take(_ piece: String) throws -> [Part] {
        bytes += piece.utf8.count
        guard bytes <= DrawnFilmLimits.filmBytes else { throw DrawnFilmFault(.tooHeavy, detail: "the answer is over 2 MB") }
        var parts: [Part] = []
        let lines: [Substring] = (line + piece).split(omittingEmptySubsequences: false) { $0.isNewline }
        for whole in lines.dropLast() {
            if let part = try end(of: String(whole)) { parts.append(part) }
        }
        line = String(lines.last ?? "")
        return parts
    }

    /// The answer is complete: gives back its last part.
    /// Not for an answer that broke off, whose last shot is only half there.
    public mutating func finish() throws -> [Part] {
        var parts: [Part] = []
        if let part = try end(of: line) { parts.append(part) }
        line = ""
        if let part = try closed() { parts.append(part) }
        head = nil
        return parts
    }

    private mutating func end(of text: String) throws -> Part? {
        // Some models think aloud first, and may draft dividing lines there.
        if head == nil, text.contains("<think>") { isThinking = true }
        if isThinking {
            guard let close = text.range(of: "</think>") else { return nil }
            isThinking = false
            return try end(of: String(text[close.upperBound...]))
        }
        guard text.hasPrefix(Self.mark) else {
            // Whatever stands before the first dividing line is not the film
            // (a greeting, the fence of a code block), nor is a closing fence.
            if head != nil, !text.hasPrefix("```") { body += text + "\n" }
            return nil
        }
        let part: Part? = try closed()
        head = text.dropFirst(Self.mark.count).trimmingCharacters(in: .whitespaces)
        body = ""
        return part
    }

    private func closed() throws -> Part? {
        guard let head else { return nil }
        if head == "cast" { return .cast(body) }
        func refuse(_ why: String) -> DrawnFilmFault { DrawnFilmFault(.badManifest, detail: "\(why): \(Self.mark)\(head)") }
        let kind: Substring = head.prefix { $0 != " " && $0 != "{" }
        guard kind == "film" || kind == "shot" else { throw refuse("unknown dividing line") }
        guard let facts = try? JSONDecoder().decode(Head.self, from: Data(head.dropFirst(kind.count).utf8)) else {
            throw refuse("the JSON on this line cannot be read")
        }
        if kind == "film" { return .film(title: facts.title ?? "", story: facts.story ?? "") }
        guard let start = facts.start, let end = facts.end else { throw refuse("a shot needs start and end") }
        return .shot(title: facts.name ?? "", start: start, end: end, code: body)
    }
}
