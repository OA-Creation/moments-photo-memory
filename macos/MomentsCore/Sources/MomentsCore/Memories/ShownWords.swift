/// What a text field shows while an input method (Pinyin, for example) is
/// composing. SwiftUI's binding holds only some of those letters until they
/// are finished, so a button that reads the binding cuts words off.
public struct ShownWords: Equatable, Sendable {
    /// Everything the field shows, while letters in it are being composed.
    /// Nil when the binding has it all.
    private var composed: String?
    /// What the binding said meanwhile.
    private var typed: String?

    public init() {}

    public var isComposing: Bool { composed != nil }

    /// What the person sees, given what the binding says.
    public func words(_ typed: String) -> String { composed ?? typed }

    /// Looks at the system's field, whose binding says `typed`. Every marked
    /// letter counts. The system marks its own grey predictions as well, and
    /// nothing tells them apart for sure, not even the name of the keyboard:
    /// so a field read this way must have them switched off.
    /// - Returns: what the binding has to be told. Once it was given letters
    ///   that were being composed (`leave`), it may not hear by itself that the
    ///   person took them back.
    public mutating func look(at text: String, hasMarkedText: Bool, typed: String) -> String? {
        let wasComposing = isComposing
        composed = hasMarkedText ? text : nil
        self.typed = hasMarkedText ? typed : nil
        return wasComposing && !hasMarkedText && text != typed ? text : nil
    }

    /// The person went to another field. The letters stay on the screen, so
    /// they are the field's words from now on.
    /// - Returns: what the binding has to be told; nil if it was told
    ///   something else since, or has it all.
    public mutating func leave(typed now: String) -> String? {
        guard let composed, now == typed || now == composed else {
            self = ShownWords()
            return nil
        }
        return now == composed ? nil : composed
    }
}
