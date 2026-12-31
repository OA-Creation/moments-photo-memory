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

    /// Looks at the system's field. `inputSource` is the system's name of the
    /// keyboard in use. A plain keyboard layout composes nothing: what is
    /// marked then is the system's own grey prediction (or a lone accent),
    /// and nobody's words may gain letters they didn't type.
    public mutating func look(at text: String, hasMarkedText: Bool, inputSource: String?) {
        let isLayout: Bool = inputSource?.contains(".keylayout.") ?? false
        composed = hasMarkedText && !isLayout ? text : nil
    }

    /// What the person sees, given what the binding says.
    public func words(_ typed: String) -> String { composed ?? typed }

    /// The same look, for a field whose binding says `typed`.
    /// - Returns: what the binding has to be told. Once it was given letters
    ///   that were being composed (`leave`), it may not hear by itself that the
    ///   person took them back.
    public mutating func look(at text: String, hasMarkedText: Bool, inputSource: String?, typed: String) -> String? {
        let wasComposing = isComposing
        look(at: text, hasMarkedText: hasMarkedText, inputSource: inputSource)
        // Nothing the binding doesn't have, so it is no prediction.
        if hasMarkedText, Self.isLeft(text, of: typed) { composed = text }
        self.typed = isComposing ? typed : nil
        return wasComposing && !hasMarkedText && text != typed ? text : nil
    }

    /// The same, or with letters deleted.
    private static func isLeft(_ text: String, of all: String) -> Bool {
        var rest = text[...]
        for letter in all where letter == rest.first { rest.removeFirst() }
        return rest.isEmpty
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
