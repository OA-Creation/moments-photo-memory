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
        /// The only `TextEditor` of its window.
        case editor
    }

    private var shown = ShownWords()
    @ObservationIgnored private var isFocused = false
    @ObservationIgnored private weak var known: NSTextView?
    @ObservationIgnored private let kind: Kind
    @ObservationIgnored private let window: @MainActor () -> NSWindow?
    @ObservationIgnored private let inputSource: @MainActor (NSTextView) -> String?

    /// The last two are for tests.
    init(
        _ kind: Kind,
        window: @escaping @MainActor () -> NSWindow? = { NSApp.keyWindow },
        inputSource: @escaping @MainActor (NSTextView) -> String? = { $0.inputContext?.selectedKeyboardInputSource }
    ) {
        self.kind = kind
        self.window = window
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

    /// While the field has the focus, every change of its letters counts,
    /// those being composed included.
    func listen(_ isFocused: Bool) {
        self.isFocused = isFocused
        let center = NotificationCenter.default, name = NSTextStorage.didProcessEditingNotification
        center.removeObserver(self, name: name, object: nil)
        if isFocused {
            center.addObserver(self, selector: #selector(changed), name: name, object: nil)
        } else {
            look()
        }
    }

    /// Any text, on any thread. The field knows what is marked only after the
    /// change.
    @objc private nonisolated func changed() {
        DispatchQueue.main.async { [weak self] in
            // A field that is gone took nothing back.
            guard let self, self.field() != nil else { return }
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

    private func field() -> NSTextView? {
        if let field = window()?.firstResponder as? NSTextView, isOurs(field) {
            known = field
            return field
        }
        // Another window may be the key one just now, or none.
        if let known, known.window?.firstResponder === known, isOurs(known) { return known }
        return nil
    }

    private func isOurs(_ field: NSTextView) -> Bool {
        switch kind {
        case .line: isFocused
        // A window lends its field editor to its single lines.
        case .editor: !field.isFieldEditor
        }
    }
}

extension View {
    /// Goes on the field itself.
    func read(by words: FieldWords, isFocused: Bool) -> some View {
        onChange(of: isFocused, initial: true) { _, isFocused in words.listen(isFocused) }
    }
}

/// What depends on letters being composed is drawn in here, so that they never
/// draw their own field again.
struct FieldWordsReader<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}
