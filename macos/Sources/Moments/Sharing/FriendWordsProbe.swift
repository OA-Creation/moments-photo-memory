// high-risk: sharing: what the field for a chapter with friends shows while an input method composes, so that no letter is lost
import MomentsCore
import SwiftUI

/// Lies behind the system's field, at the same place, and tells the editor
/// what stands in it. SwiftUI's binding leaves out letters that are still
/// being composed (Pinyin, for example), or gets only the first of them.
///
/// The system shows its own grey predictions by the same means, so they can't
/// be told from letters the person typed. They are off in this field: nobody
/// may send words to friends that they didn't write.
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
    /// Whose field is whose. The one for the next words may come before the
    /// last one is gone, at the same place.
    private static let owners = NSMapTable<Field, FriendWordsProbeView>.weakToWeakObjects()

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
        // SwiftUI may set the field up again.
        if field.inlinePredictionType != .no { field.inlinePredictionType = .no }
        if field.mathExpressionCompletionType != .no { field.mathExpressionCompletionType = .no }
        let now: String = Self.text(of: field)
        // Without the letters being composed: of those the binding may know
        // nothing.
        if !isMatched { isMatched = now == editor.text || Self.finished(in: field) == editor.text }
        return isMatched ? now : nil
    }

    #if os(iOS)
    override func didMoveToWindow() {
        super.didMoveToWindow()
        lookSoon()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        lookSoon()
    }

    private static func finished(in field: Field) -> String {
        guard let marked = field.markedTextRange else { return text(of: field) }
        let start: Int = field.offset(from: field.beginningOfDocument, to: marked.start)
        return without(NSRange(location: start, length: field.offset(from: marked.start, to: marked.end)), text(of: field))
    }

    private static func text(of field: Field) -> String { field.text ?? "" }
    private static func place(of field: Field) -> CGRect { field.convert(field.bounds, to: nil) }
    #else
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        lookSoon()
    }

    /// Clicks are for the field.
    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        lookSoon()
    }

    private static func finished(in field: Field) -> String {
        field.hasMarkedText() ? without(field.markedRange(), text(of: field)) : text(of: field)
    }

    private static func text(of field: Field) -> String { field.string }
    /// Where its scroll view is: also while the page is scrolled past it.
    private static func place(of field: Field) -> CGRect {
        let view: NSView = field.enclosingScrollView ?? field
        return view.convert(view.bounds, to: nil)
    }
    #endif

    private static func without(_ range: NSRange, _ text: String) -> String {
        let text = text as NSString
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= text.length else { return text as String }
        return text.replacingCharacters(in: range, with: "")
    }

    /// SwiftUI may put the field in only after this view.
    private func lookSoon() {
        guard window != nil, !isMatched else { return }
        DispatchQueue.main.async { [weak self] in self?.editor?.screenChanged() }
    }

    private func found() -> Field? {
        guard let window else { return nil }
        if let field, field.window === window { return field }
        let here: CGRect = convert(bounds, to: nil)
        var above: FriendWordsBaseView? = superview
        while let view = above {
            if let field = Self.fields(in: view).first(where: { (field: Field) -> Bool in
                let place: CGRect = Self.place(of: field)
                return !place.isEmpty && here.contains(CGPoint(x: place.midX, y: place.midY)) && !isAnothers(field)
            }) {
                follow(field)
                return field
            }
            above = view.superview
        }
        return nil
    }

    private func isAnothers(_ field: Field) -> Bool {
        guard let owner = Self.owners.object(forKey: field), owner !== self else { return false }
        return owner.window != nil && owner.field === field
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
        Self.owners.setObject(self, forKey: field)
        isMatched = false
        field.inlinePredictionType = .no
        field.mathExpressionCompletionType = .no
        #if os(iOS)
        // The keyboard may be up already.
        if field.isFirstResponder { field.reloadInputViews() }
        #endif
        let center = NotificationCenter.default, name = NSTextStorage.didProcessEditingNotification
        center.removeObserver(self, name: name, object: nil)
        center.addObserver(self, selector: #selector(changed), name: name, object: field.textStorage)
    }

    @objc private func changed() { editor?.screenChanged() }
}
