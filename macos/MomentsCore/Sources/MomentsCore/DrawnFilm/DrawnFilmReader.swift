// not-high-risk: takes an answer apart; keeps nothing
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
        /// A dividing line that cannot be understood, or one with no code under
        /// it; the parts after it still come.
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
    private var body: [String] = []
    private var bytes = 0
    private var isThinking = false

    public init() {}

    /// Takes the next piece of the answer, cut anywhere, and gives back what it finished.
    /// Throws only when the answer is too long to go on.
    public mutating func take(_ piece: String) throws -> [Part] {
        bytes += piece.utf8.count
        guard bytes <= DrawnFilmLimits.filmBytes else { throw DrawnFilmFault(.tooHeavy, detail: "the answer is over 2 MB") }
        var text: String = line + piece
        // "\r\n" may be cut in its middle: the "\r" waits for what follows.
        let isCut: Bool = text.last == "\r"
        if isCut { text.removeLast() }
        let lines: [Substring] = text.split(omittingEmptySubsequences: false) { $0.isNewline }
        line = String(lines.last ?? "") + (isCut ? "\r" : "")
        return lines.dropLast().compactMap { read(String($0)) }
    }

    /// The answer is complete: gives back its last part.
    /// Not for an answer that broke off, whose last shot is only half there.
    public mutating func finish() -> [Part] {
        if line.last == "\r" { line.removeLast() }
        let parts: [Part?] = [line.isEmpty ? nil : read(line), closed()]
        line = ""
        head = nil
        return parts.compactMap { $0 }
    }

    /// The part still being written, up to its last whole line and with its
    /// dividing line: an answer that broke off can go on from there. Nil
    /// while there is no code in it.
    public var unfinished: String? {
        guard let head, body.contains(where: { !$0.allSatisfy(\.isWhitespace) }) else { return nil }
        return "\(Self.mark)\(head.kind)\(head.facts)\n" + body.joined(separator: "\n") + "\n"
    }

    /// Whether an answer that should go on inside the unfinished part writes
    /// that part, or one before it, again instead: `line` is its first.
    func beginsAgain(with line: String) -> Bool {
        guard let head, line.hasPrefix(Self.mark) else { return false }
        let rest: Substring = line.dropFirst(Self.mark.count)
        let kind = String(rest.prefix { $0.isLetter })
        guard kind == "shot" else { return Self.kinds.contains(kind) }
        func start(_ facts: String) -> Double? { (try? JSONDecoder().decode(Head.self, from: Data(facts.utf8)))?.start }
        guard head.kind == "shot", let old = start(head.facts), let new = start(String(rest.dropFirst(kind.count))) else { return false }
        return new < old + 0.05
    }

    private mutating func read(_ text: String) -> Part? {
        // Some models think aloud first, and may draft dividing lines there.
        if head == nil, text.contains("<think>") { isThinking = true }
        if isThinking {
            guard let close = text.range(of: "</think>") else { return nil }
            isThinking = false
            return read(String(text[close.upperBound...]))
        }
        let rest: Substring = text.hasPrefix(Self.mark) ? text.dropFirst(Self.mark.count) : ""
        let kind = String(rest.prefix { $0.isLetter })
        guard Self.kinds.contains(kind) else {
            // Before the first dividing line there may be a greeting.
            if head != nil { body.append(text) }
            return nil
        }
        let part: Part? = closed()
        head = (kind, String(rest.dropFirst(kind.count)))
        body = []
        return part
    }

    private func closed() -> Part? {
        guard let head else { return nil }
        func unreadable(_ why: String, _ code: DrawnFilmFault.Code = .badManifest) -> Part {
            .unreadable(DrawnFilmFault(code, detail: "\(why): \(Self.mark)\(head.kind)\(head.facts)"))
        }
        let code: String = Self.code(in: body)
        let isEmpty: Bool = code.allSatisfy(\.isWhitespace)
        if head.kind == "cast" { return isEmpty ? unreadable("no code follows this line", .badCode) : .cast(code) }
        guard let facts = try? JSONDecoder().decode(Head.self, from: Data(head.facts.utf8)) else {
            return unreadable("the JSON on this line cannot be read")
        }
        if head.kind == "film" { return .film(title: facts.title ?? "", story: facts.story ?? "") }
        guard let start = facts.start, let end = facts.end else { return unreadable("a shot needs start and end") }
        guard !isEmpty else { return unreadable("no code follows this line", .badCode) }
        return .shot(title: facts.name ?? "", start: start, end: end, code: code)
    }

    /// The code under one dividing line, without code fences and the talk
    /// around them. Each part is read by itself, so a fence left open or one
    /// around the whole answer never reaches the next part.
    private static func code(in lines: [String]) -> String {
        var fenced = ""
        var bare = ""
        /// The block that is open, and whether its fence named a language.
        var block: (text: String, isNamed: Bool)?
        for line in lines {
            let text: String = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("```") else {
                if block != nil { block?.text += line + "\n" } else if fenced.isEmpty { bare += line + "\n" }
                continue
            }
            if text.contains(where: { $0 != "`" }) {
                // With a language it always opens. After a fence without one,
                // that was no opening, and what stood in between was talk.
                if let block, block.isNamed { fenced += block.text }
                block = ("", true)
            } else if let whole = block {
                if !whole.text.allSatisfy(\.isWhitespace) { fenced += whole.text }
                block = nil
            } else if fenced.isEmpty {
                // The end of a block that began before the dividing line.
                guard bare.allSatisfy(\.isWhitespace) else { return bare }
                block = ("", false)
            }
        }
        fenced += block?.text ?? ""
        return fenced.allSatisfy(\.isWhitespace) ? bare : fenced
    }
}
