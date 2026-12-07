import Foundation

/// The file "Export Diagnostics…" writes and "Send Diagnostics…" sends, for
/// telling someone what went wrong: which version, which system, how sharing
/// and syncing stand, how big the library is, and the recent error codes and
/// log events. Nothing else goes in: every value is a number, a version, a
/// state or an already safe log event, so no memory, name, place,
/// coordinate, path or account can end up in it. The only words are the
/// plain words of what an AI service said to the connection test's fixed
/// question (`DiagnosticEvent.said`).
public struct DiagnosticsReport: Sendable {
    public var appVersion: String
    public var buildNumber: String
    public var systemVersion: String
    /// "macOS" or "iOS": the label of the system line.
    public var systemName: String
    public var architecture: String
    /// The app's interface language, such as "zh-Hans".
    public var language: String?
    public var sync: SyncDiagnostics?
    public var createdAt: Date
    /// What is in the library: ("photos", 21345), ("memories", 812)…
    public var counts: [(name: StaticString, value: Int)]
    public var events: [DiagnosticEvent]

    public init(
        appVersion: String,
        buildNumber: String,
        systemVersion: String,
        systemName: String = "macOS",
        architecture: String,
        language: String? = nil,
        createdAt: Date = Date(),
        sync: SyncDiagnostics? = nil,
        counts: [(name: StaticString, value: Int)],
        events: [DiagnosticEvent]
    ) {
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.systemVersion = systemVersion
        self.systemName = systemName
        self.architecture = architecture
        self.language = language
        self.sync = sync
        self.createdAt = createdAt
        self.counts = counts
        self.events = events
    }

    public var text: String {
        let iso = ISO8601DateFormatter()
        var lines = [
            "Moments diagnostics",
            "created: \(iso.string(from: createdAt))",
            "version: \(Self.version(appVersion)) (\(Self.version(buildNumber)))",
            "\(DiagnosticSanitizer.token(systemName) ?? "system"): \(Self.version(systemVersion))",
            "architecture: \(DiagnosticSanitizer.token(architecture) ?? "unknown")",
        ]
        if let language, let token = DiagnosticSanitizer.token(language) {
            lines.append("language: \(token)")
        }
        if let sync {
            lines.append("")
            lines.append("sync:")
            lines.append(contentsOf: sync.lines(iso))
        }
        lines.append("")
        lines.append("library:")
        if counts.isEmpty {
            lines.append("  no library open")
        } else {
            for count in counts {
                lines.append("  \(DiagnosticSanitizer.token(count.name.description) ?? "items"): \(count.value)")
            }
        }
        lines.append("")
        lines.append("recent errors:")
        let codes = Self.errorCodes(events)
        lines.append(contentsOf: codes.isEmpty ? ["  none"] : codes.map { "  \($0)" })
        lines.append("")
        lines.append("recent events (oldest first):")
        if events.isEmpty {
            lines.append("  none")
        } else {
            for event in events {
                lines.append("  \(iso.string(from: event.date)) \(event.line)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// "0.9.0", "14.6.1", "Version 15.1 (Build 24B83)" → its digits, dots
    /// and the build letters only. Anything else becomes a space, so a
    /// Chinese "版本26.7.2（版本号25G332）" reads "26.7.2 25G332".
    public static func version(_ text: String) -> String {
        let kept = text.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "(" || scalar == ")")
                ? Character(scalar) : " "
        }
        let words = String(kept).split(separator: " ").joined(separator: " ")
        let cut = String(words.prefix(40)).trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? "unknown" : cut
    }

    static func errorCodes(_ events: [DiagnosticEvent]) -> [String] {
        var seen = Set<String>()
        var codes: [String] = []
        for event in events.reversed() {
            guard let text = event.errorText, seen.insert(text).inserted else { continue }
            codes.append(text)
        }
        return codes
    }
}
