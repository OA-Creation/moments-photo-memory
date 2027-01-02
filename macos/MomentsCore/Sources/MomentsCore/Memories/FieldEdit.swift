import Foundation

/// What leaving a field does to the text it was opened on. The same text can
/// change meanwhile, on another device or in another window, so what the field
/// showed at first decides whether anything was typed, not what is saved now.
public enum FieldEdit {
    public enum Outcome: Equatable, Sendable {
        case nothing
        /// `keepingStored`: the saved text came from elsewhere meanwhile and
        /// was never shown in the field, so it stays as an earlier version.
        case replace(keepingStored: Bool)
        case remove
        /// The text is gone: the typed words become a new one.
        case add
    }

    public static func wasTyped(opened: String, typed: String) -> Bool {
        trimmed(opened) != trimmed(typed)
    }

    /// `stored`: what the library holds now, nil when the text is gone.
    public static func outcome(opened: String, typed: String, stored: String?) -> Outcome {
        guard wasTyped(opened: opened, typed: typed) else { return .nothing }
        let isEmpty: Bool = trimmed(typed).isEmpty
        guard let stored else { return isEmpty ? .nothing : .add }
        let isUnchanged: Bool = !wasTyped(opened: opened, typed: stored)
        if isEmpty { return isUnchanged ? .remove : .nothing }
        guard wasTyped(opened: stored, typed: typed) else { return .nothing }
        return .replace(keepingStored: !isUnchanged && !trimmed(stored).isEmpty)
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
