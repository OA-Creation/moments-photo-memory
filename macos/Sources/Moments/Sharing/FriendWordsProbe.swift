// high-risk: sharing: what the field for a chapter with friends shows while an input method composes, so that no letter is lost
import MomentsCore
import SwiftUI

/// Lies behind the system's field, at the same place, and tells the editor
/// what stands in it. SwiftUI's binding leaves out letters that are still
/// being composed (Pinyin, for example), or gets only the first of them.
struct FriendWordsProbe {
    let editor: FriendWordsEditor

    @MainActor
    private func update(_ probe: FriendWordsProbeView) { probe.show(editor) }
}

#if os(iOS)
typealias FriendWordsBaseView = UIView
typealias FriendWordsSystemField = UITextView

extension FriendWordsProbe: UIViewRepresentable {
    func makeUIView(context _: Context) -> FriendWordsProbeView { FriendWordsProbeView() }
    func updateUIView(_ probe: FriendWordsProbeView, context _: Context) { update(probe) }
}
#else
typealias FriendWordsBaseView = NSView
typealias FriendWordsSystemField = NSTextView

extension FriendWordsProbe: NSViewRepresentable {
    func makeNSView(context _: Context) -> FriendWordsProbeView { FriendWordsProbeView() }
    func updateNSView(_ probe: FriendWordsProbeView, context _: Context) { update(probe) }
}
#endif

@MainActor
final class FriendWordsProbeView: FriendWordsBaseView, FriendWordsScreen {
    private typealias Field = FriendWordsSystemField

    private weak var editor: FriendWordsEditor?
    private weak var field: Field?
    /// The field showed this editor's words once. Before that it may still
    /// show those of the one before.
    private var isMatched = false

    var isOnScreen: Bool { window != nil }

    func show(_ editor: FriendWordsEditor) {
        guard self.editor !== editor else { return }
        self.editor = editor
        isMatched = false
        editor.attach(self)
        lookSoon()
    }

    var shown: String? {
        guard let editor, let field = found() else { return nil }
        let now: String = Self.text(of: field)
        if !isMatched { isMatched = now == editor.text }
        return isMatched ? now : nil
    }

    #if os(iOS)
    func endComposing() {
        guard shown != nil, let field, field.markedTextRange != nil else { return }
        field.unmarkText()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        lookSoon()
    }

    private static func text(of field: Field) -> String { field.text ?? "" }
    private static func place(of view: FriendWordsBaseView) -> CGRect { view.convert(view.bounds, to: nil) }
    #else
    func endComposing() {
        guard shown != nil, let field, field.hasMarkedText() else { return }
        field.unmarkText()
        field.inputContext?.discardMarkedText()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        lookSoon()
    }

    /// Clicks are for the field.
    override func hitTest(_: NSPoint) -> NSView? { nil }

    private static func text(of field: Field) -> String { field.string }
    private static func place(of view: FriendWordsBaseView) -> CGRect { view.convert(view.visibleRect, to: nil) }
    #endif

    /// SwiftUI may put the field in only after this view.
    private func lookSoon() {
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in _ = self?.shown }
    }

    private func found() -> Field? {
        guard let window else { return nil }
        if let field, field.window === window { return field }
        let here: CGRect = convert(bounds, to: nil)
        var above: FriendWordsBaseView? = superview
        while let view = above {
            if let field = Self.fields(in: view).first(where: { (field: Field) -> Bool in
                let place: CGRect = Self.place(of: field)
                return !place.isEmpty && here.contains(CGPoint(x: place.midX, y: place.midY))
            }) {
                follow(field)
                return field
            }
            above = view.superview
        }
        return nil
    }

    private static func fields(in view: FriendWordsBaseView) -> [Field] {
        if let field = view as? Field {
            #if os(macOS)
            // The one a window lends to its single-line fields.
            if field.isFieldEditor { return [] }
            #endif
            return [field]
        }
        return view.subviews.flatMap { fields(in: $0) }
    }

    /// Every change of the letters, those being composed included.
    private func follow(_ field: Field) {
        self.field = field
        isMatched = false
        let center = NotificationCenter.default, name = NSTextStorage.didProcessEditingNotification
        center.removeObserver(self, name: name, object: nil)
        center.addObserver(self, selector: #selector(changed), name: name, object: field.textStorage)
    }

    @objc private func changed() { editor?.screenChanged() }
}
