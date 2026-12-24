import Foundation

/// The chapter names the person typed on this device, by chapter id. A
/// chapter's own record says who changed it last, not who named it: a photo
/// added to a chapter the partner named signs the whole chapter. So a name
/// counts as the person's only when it is the very one kept here. Anything
/// not known counts as the partner's.
public struct TypedChapterNames: Equatable, Sendable {
    private var names: [String: String]

    public init() { names = [:] }

    /// Nothing readable is nothing known.
    public init(stored: String?) {
        names = stored.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
    }

    /// Nil when the names cannot be written down.
    public func encoded() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(names)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The person named the chapter; nil when they took its name away.
    public mutating func note(_ name: String?, for chapterID: String) {
        names[chapterID] = Self.trimmed(name)
    }

    /// `name`, when it is the one the person typed for this chapter.
    public func own(_ name: String?, for chapterID: String) -> String? {
        guard let name = Self.trimmed(name), names[chapterID] == name else { return nil }
        return name
    }

    private static func trimmed(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }
}

extension ChapterJudgeBook {
    /// The book as the person's AI may see it: an earlier decision keeps its
    /// chapter's name only when the person typed that name. For the prompt
    /// only; what is kept and shown on the device stays whole.
    public func naming(only typed: TypedChapterNames) -> ChapterJudgeBook {
        var book = self
        book.examples = examples.map { (example: JudgeExample) -> JudgeExample in
            var example = example
            example.title = typed.own(example.title, for: example.id) ?? ""
            example.evidence.title = typed.own(example.evidence.title, for: example.id)
            return example
        }
        return book
    }
}
