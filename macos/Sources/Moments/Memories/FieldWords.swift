// high-risk: what a field shows while an input method composes, so that no letter is cut off when it is kept, sent or sealed
import AppKit
import MomentsCore
import Observation
import SwiftUI

/// Reads what the system's field shows, for the buttons that act on its words
/// while an input method is still composing (see `ShownWords`).
///
/// It only looks. Ending the composing from code shortens the words by itself.
@MainActor
@Observable
final class FieldWords: NSObject {
    enum Kind {
        /// One line, known by having the focus.
        case line
        /// The only `TextEditor` of its window or sheet.
        case editor
    }

    private var shown = ShownWords()
    @ObservationIgnored private var isFocused = false
    /// Stands behind the field, so in the same window: a sheet leaves the
    /// field below it the focus, and its words are not this field's.
    @ObservationIgnored fileprivate weak var place: NSView?
    /// The line the window's shared field editor was lent to when this field
    /// had the focus.
    @ObservationIgnored private weak var line: AnyObject?
    @ObservationIgnored private let kind: Kind
    @ObservationIgnored var testWindow: NSWindow?
    @ObservationIgnored private let inputSource: @MainActor (NSTextView) -> String?

    /// The last two are for tests.
    init(
        _ kind: Kind,
        testWindow: NSWindow? = nil,
        inputSource: @escaping @MainActor (NSTextView) -> String? = { $0.inputContext?.selectedKeyboardInputSource }
    ) {
        self.kind = kind
        self.testWindow = testWindow
        self.inputSource = inputSource
        super.init()
    }

    /// What the field showed when it last changed; `typed` is its binding.
    func words(_ typed: String) -> String { shown.words(typed) }

    /// What the field shows now. For a button, before anything else happens.
    func now(_ typed: String) -> String {
        look()
        return shown.words(typed)
    }

    /// Empties a field whose letters were still being composed, once its words
    /// are safely sent: SwiftUI doesn't take away letters it was never told of.
    func clear() {
        guard shown.isComposing, let field = field() else { return }
        field.inputContext?.discardMarkedText()
        field.unmarkText()
        field.string = ""
        field.didChangeText()
        shown = ShownWords()
    }

    /// From the moment the field has the focus, every change of its letters
    /// counts, those being composed included, until another field has them.
    func listen(_ isFocused: Bool) {
        self.isFocused = isFocused
        let center = NotificationCenter.default, name = NSTextStorage.didProcessEditingNotification
        center.removeObserver(self, name: name, object: nil)
        if isFocused { line = nil }
        look()
        if isFocused || field() != nil {
            center.addObserver(self, selector: #selector(changed), name: name, object: nil)
        }
    }

    /// Any text, on any thread. The field knows what is marked only after the
    /// change.
    @objc private nonisolated func changed() {
        DispatchQueue.main.async { [weak self] in
            // A field that is gone took nothing back.
            guard let self, self.home != nil else { return }
            self.look()
        }
    }

    private func look() {
        var now = ShownWords()
        if let field = field() {
            now.look(at: field.string, hasMarkedText: field.hasMarkedText(), inputSource: inputSource(field))
        }
        if now != shown { shown = now }
    }

    private var home: NSWindow? { testWindow ?? place?.window }

    private func field() -> NSTextView? {
        guard let field = home?.firstResponder as? NSTextView else { return nil }
        switch kind {
        case .line:
            // The shared field editor may be lent to the next line before the
            // focus says so, and the focus may count as gone while another
            // window is in front. The line it was lent to decides.
            if line == nil, isFocused { line = field.delegate }
            if let line { return field.delegate === line ? field : nil }
            return isFocused ? field : nil
        // A window lends its field editor to its single lines.
        case .editor:
            return field.isFieldEditor ? nil : field
        }
    }
}

extension View {
    /// Goes on the field itself.
    func read(by words: FieldWords, isFocused: Bool) -> some View {
        onChange(of: isFocused, initial: true) { _, isFocused in words.listen(isFocused) }
            .background { FieldWordsPlace(words: words).accessibilityHidden(true) }
    }
}

private struct FieldWordsPlace: NSViewRepresentable {
    let words: FieldWords
    func makeNSView(context _: Context) -> NSView {
        let view = NSView()
        words.place = view
        return view
    }

    func updateNSView(_ view: NSView, context _: Context) { words.place = view }
}

/// What depends on letters being composed is drawn in here, so that they never
/// draw their own field again.
struct FieldWordsReader<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}
