import Foundation

/// A self-described style ("in our own words"): the film studio writes it
/// from the people's words, draws a short sample, and hands back
/// `style.js` (how to draw it, for the studio) and `style.json` (what the
/// app shows: their words and how Claude understood them). Once they pick
/// it, it is kept on this Mac as a card any later chapter can use; every
/// run of a film in it carries its `style.js` (PACKAGE.md, Styles).
public struct FilmCustomStyle: Equatable, Sendable, Identifiable {
    /// One line of "Claude's understanding": `纸：白色作业本` → 纸, 白色作业本.
    public struct Line: Equatable, Sendable {
        public var label: String
        public var text: String
    }

    /// The style a job carries on the relay for every self-described style.
    public static let relayID = "custom"
    /// A kept card's style id on this Mac: `custom.<card>`.
    public static let prefix = "custom."
    public static let format = "moments-film-style/1"

    public var id: String
    public var name: String
    public var asked: String
    public var understood: [String]

    public init(id: String, name: String, asked: String, understood: [String]) {
        self.id = id
        self.name = name
        self.asked = asked
        self.understood = understood
    }

    /// Reads `style.json`; nil when it isn't one.
    public init?(id: String, json: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              object["format"] as? String == Self.format else { return nil }
        let understood: [String] = (object["understood"] as? [Any] ?? []).compactMap { $0 as? String }
        self.init(id: id, name: object["name"] as? String ?? "", asked: object["asked"] as? String ?? "", understood: understood)
    }

    public var lines: [Line] { understood.map(Self.line) }

    static func line(_ text: String) -> Line {
        guard let colon = text.firstIndex(where: { $0 == "：" || $0 == ":" }) else { return Line(label: "", text: text) }
        let label = text[..<colon].trimmingCharacters(in: .whitespaces)
        let rest = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label.count <= 8 else { return Line(label: "", text: text) }
        return Line(label: label, text: rest)
    }

    /// A self-described style: a kept card, or one still being sampled.
    public static func isCustom(_ style: String) -> Bool {
        style == relayID || style.hasPrefix(prefix)
    }

    /// The style as the relay knows it: every self-described one is `custom`.
    public static func relayStyle(_ style: String?) -> String? {
        style.map { isCustom($0) ? relayID : $0 }
    }
}
