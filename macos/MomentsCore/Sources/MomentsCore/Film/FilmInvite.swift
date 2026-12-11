import Foundation

/// An invite to a film relay: the file the owner's relay (or the owner's
/// Mac, for the partner) hands out. Joining with it is the only way the app
/// learns a relay's address; nothing about any server is built in.
///
///     {"type": "moments-film-invite", "relay": "https://…", "code": "…", "expires": "2026-12-07T00:00:00Z"}
///
/// `expires` is an ISO 8601 time or milliseconds since 1970 (the relay's
/// own invite answer uses milliseconds).
public struct FilmInvite: Equatable, Sendable {
    public static let type = "moments-film-invite"
    /// The file name the Mac writes for the partner.
    public static let fileExtension = "json"

    public var relay: URL
    public var code: String
    public var expires: Date?

    public init(relay: URL, code: String, expires: Date?) {
        self.relay = relay
        self.code = code
        self.expires = expires
    }

    public enum Problem: Error, Equatable, Sendable {
        /// Not an invite file at all.
        case notAnInvite
        /// The relay address is not a plain https address.
        case badAddress
        /// Past its expiry time.
        case expired
    }

    public static func parse(_ data: Data, now: Date = Date()) -> Result<FilmInvite, Problem> {
        guard data.count < 16_384,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == type,
              let code = object["code"] as? String,
              !code.isEmpty, code.count <= 200 else { return .failure(.notAnInvite) }
        guard let relay = relayAddress(object["relay"] as? String) else { return .failure(.badAddress) }
        let expires = expiry(object["expires"])
        if let expires, !(now < expires) { return .failure(.expired) }
        return .success(FilmInvite(relay: relay, code: code, expires: expires))
    }

    /// Parses pasted invite text: JSON, optionally wrapped in surrounding
    /// whitespace or Markdown code fences (such as ```json ... ```).
    public static func parse(text: String, now: Date = Date()) -> Result<FilmInvite, Problem> {
        let cleaned = stripFences(text)
        return parse(Data(cleaned.utf8), now: now)
    }

    private static func stripFences(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```"), text.count >= 6 {
            var inner = String(text.dropFirst(3).dropLast(3))
            if let newline = inner.firstIndex(where: \.isNewline) {
                let firstLine = inner[..<newline].trimmingCharacters(in: .whitespaces)
                if !firstLine.contains("{") {
                    inner = String(inner[inner.index(after: newline)...])
                }
            }
            text = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if text.hasPrefix("`"), text.hasSuffix("`"), text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// The invite file, as written for the partner.
    public func fileData() -> Data {
        var object: [String: Any] = ["type": Self.type, "relay": relay.absoluteString, "code": code]
        if let expires { object["expires"] = Self.iso.string(from: expires) }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])) ?? Data()
    }

    /// `https://host[:port][/path]` with no query, user or fragment, trailing
    /// slash removed. `http` only for this machine (tests).
    public static func relayAddress(_ text: String?) -> URL? {
        guard var text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count < 300 else { return nil }
        while text.hasSuffix("/") { text.removeLast() }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil else { return nil }
        let local = host == "localhost" || host == "127.0.0.1"
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        guard local || host.contains(".") else { return nil }
        return URL(string: text)
    }

    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func expiry(_ value: Any?) -> Date? {
        if let number = value as? Double { return Date(timeIntervalSince1970: number / 1000) }
        if let number = value as? Int { return Date(timeIntervalSince1970: Double(number) / 1000) }
        guard let text = value as? String else { return nil }
        if let date = iso.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}
