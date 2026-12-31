/// What a text field shows while an input method (Pinyin, for example) is
/// composing. SwiftUI's binding holds only some of those letters until they
/// are finished, so a button that reads the binding cuts words off.
public struct ShownWords: Equatable, Sendable {
    /// Everything the field shows, while letters in it are being composed.
    /// Nil when the binding has it all.
    private var composed: String?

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
}
