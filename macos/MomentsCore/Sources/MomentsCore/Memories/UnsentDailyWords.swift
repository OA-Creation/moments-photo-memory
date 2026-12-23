import Foundation

/// The words of daily sends that never left the phone, given back to the
/// photo they were written under.
public enum UnsentDailyWords {
    /// What the writing box shows for `saved` (the person's own words already
    /// on the photo) and `unsent`, oldest first; `nil` when there is nothing
    /// to give back. Nothing saved is ever left out: editing and keeping the
    /// result must not replace words the person did not see.
    public static func draft(saved: String, unsent: [String]) -> String? {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let original = trimmed(saved)
        var draft = original
        for words in unsent.map(trimmed) where !words.isEmpty && !draft.contains(words) {
            draft = draft.isEmpty || words.contains(draft) ? words : draft + "\n" + words
        }
        return draft == original ? nil : draft
    }

    /// Who the box is set to when words are given back: the people they were
    /// written for, never the default. Empty means the person must choose,
    /// because the box also holds saved words or words for other people.
    public static func recipients(
        saved: String, unsent: [(text: String, recipients: [DailyRecipient])]
    ) -> [DailyRecipient] {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let first = unsent.first?.recipients,
              unsent.allSatisfy({ Set($0.recipients) == Set(first) }) else { return [] }
        // The words can be in the box already, saved while they were typed.
        let box: String = draft(saved: saved, unsent: unsent.map(\.text)) ?? trimmed(saved)
        guard trimmed(saved).isEmpty || unsent.contains(where: { trimmed($0.text) == box }) else { return [] }
        return first
    }
}
