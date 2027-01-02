import SwiftUI

/// Shown where the undo bar said "Sent to" when that send did not go out: what
/// happened, the words it carried, and the way to send it again.
struct FailedSendNotice: View {
    static let longestWords = 80

    /// The start of the person's own words, so they know which send it was.
    static func shownWords(_ words: String) -> String? {
        let line: String = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > longestWords ? String(line.prefix(longestWords - 1)) + "…" : line
    }

    let words: String
    /// False when nobody is left to send it to.
    var canSendAgain = true
    let onSendAgain: () -> Void
    let onClose: () -> Void

    private var title: String {
        String(localized: "Could not send this photo right now. Check iCloud and try again.", table: "Recent")
    }

    var body: some View {
        PhoneNotice(
            title,
            symbol: "exclamationmark.triangle",
            message: Self.shownWords(words).map { Text(verbatim: String(format: String(localized: "“%@”", table: "Recent"), $0)) }
        ) {
            if canSendAgain {
                PhoneActionButton(String(localized: "Try again", table: "Recent"), kind: .prominent, size: .small, action: onSendAgain)
                    .accessibilityIdentifier("daily.failed.retry")
            }
            PhoneActionButton("Close", kind: .plain, size: .small, action: onClose)
                .accessibilityIdentifier("daily.failed.close")
        }
        .accessibilityIdentifier("daily.failed.notice")
        .onAppear { PaperAnnouncement.post(title) }
    }
}
