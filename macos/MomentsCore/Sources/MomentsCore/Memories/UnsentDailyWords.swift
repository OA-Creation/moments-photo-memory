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
}
