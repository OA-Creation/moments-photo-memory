import MomentsCore
import SwiftUI
import XCTest
#if os(iOS)
@testable import MomentsPhone
#else
@testable import Moments
#endif

/// The system's own field, with letters that an input method is still
/// composing, as Pinyin does: what it shows is what is kept. Built for both
/// apps. The rules themselves are in `FriendWritingModelTests` (MomentsCore).
@MainActor
final class FriendWordsFieldTests: XCTestCase {
    private struct Page: View {
        let editor: FriendWordsEditor
        /// Words above it, so that it begins below what can be seen.
        let above: CGFloat
        @FocusState private var isFocused: Bool

        var body: some View {
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: above)
                    FriendWordsField(editor: editor, isFocused: $isFocused, minHeight: 140, radius: 8).frame(maxHeight: 140).padding(20)
                }
            }
        }
    }

    /// Never put in front of anything.
    #if os(iOS)
    private var window: UIWindow!

    private func put(_ editor: FriendWordsEditor, above: CGFloat) {
        window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 500)
        window.rootViewController = UIHostingController(rootView: Page(editor: editor, above: above))
        window.isHidden = false
        window.layoutIfNeeded()
    }

    private func root() -> UIView { window }
    private func compose(_ letters: String, in field: FriendWordsSystemField) {
        field.setMarkedText(letters, selectedRange: NSRange(location: letters.utf16.count, length: 0))
    }
    private func isComposing(_ field: FriendWordsSystemField) -> Bool { field.markedTextRange != nil }
    private func text(_ field: FriendWordsSystemField) -> String { field.text }
    #else
    private var window: NSWindow!

    private func put(_ editor: FriendWordsEditor, above: CGFloat) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Page(editor: editor, above: above))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func root() -> NSView { window.contentView ?? NSView() }
    private func compose(_ letters: String, in field: FriendWordsSystemField) {
        field.setMarkedText(
            letters, selectedRange: NSRange(location: letters.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }
    private func isComposing(_ field: FriendWordsSystemField) -> Bool { field.hasMarkedText() }
    private func text(_ field: FriendWordsSystemField) -> String { field.string }
    #endif

    override func tearDown() async throws { window = nil }

    private func find(in view: FriendWordsBaseView) -> FriendWordsSystemField? {
        if let field = view as? FriendWordsSystemField { return field }
        return view.subviews.lazy.compactMap { self.find(in: $0) }.first
    }

    private func wait(until what: String, _ isSo: () -> Bool) async throws {
        for _ in 0..<200 where !isSo() { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(isSo(), "Not in 5 seconds: \(what)")
    }

    /// The page of the made-up chapter, with a field open at its start.
    private func open(above: CGFloat = 0) async throws -> (writing: FriendWritingModel, editor: FriendWordsEditor, field: FriendWordsSystemField) {
        let zone: FriendChapterZone = try XCTUnwrap(FriendChapterZone(
            zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", zoneOwnerName: "_jonas", database: .sharedDatabase
        ))
        let demo = FriendReadingDemo("whole", zone: zone, end: FriendEndDemo(nil))
        let card = FriendShelfCard(zone: zone, title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false)
        let model = FriendReadingModel(card: card, tools: demo.tools)
        addTeardownBlock { @MainActor in withExtendedLifetime((demo, model)) {} }
        await model.refresh()
        let writing: FriendWritingModel = try XCTUnwrap(model.writing)
        try await wait(until: "the chapter can be written in") { writing.mayWrite && !writing.isWorking }
        writing.write(at: nil)
        let editor: FriendWordsEditor = try XCTUnwrap(writing.editor)
        put(editor, above: above)
        try await wait(until: "the field is there") { find(in: root()) != nil }
        let field: FriendWordsSystemField = try XCTUnwrap(find(in: root()))
        _ = field.becomeFirstResponder()
        // The probe looks for the field on the next turn.
        try await Task.sleep(for: .milliseconds(100))
        return (writing, editor, field)
    }

    func testLettersBeingComposedAreKeptWhenTheFieldCloses() async throws {
        let (writing, editor, field) = try await open()
        for letters in ["n", "ni", "nih", "nihao"] { compose(letters, in: field) }
        XCTAssertTrue(isComposing(field), "This test needs a field that composes")
        XCTAssertEqual(editor.words, "nihao")
        writing.closeEditor()
        XCTAssertFalse(isComposing(field), "The input method could still change them")
        // What it may do late.
        compose("", in: field)
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "nihao")
    }

    func testLettersAfterWordsAreKeptAfterAPause() async throws {
        let (writing, editor, field) = try await open()
        field.insertText("Hello ")
        try await Task.sleep(for: .milliseconds(100))
        compose("ni hao", in: field)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(editor.words, text(field))
        writing.closeEditor()
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "Hello ni hao")
    }

    /// Beside a photo with many words the field begins further down.
    func testLettersAreKeptInAFieldThatBeganOutOfSight() async throws {
        let (writing, editor, field) = try await open(above: 2_000)
        compose("nihao", in: field)
        XCTAssertEqual(editor.words, "nihao")
        writing.closeEditor()
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "nihao")
    }

    /// The system's grey words come as marked text, too, and would be sent.
    func testTheSystemPredictsNothingInThisField() async throws {
        let (_, _, field) = try await open()
        XCTAssertEqual(field.inlinePredictionType, .no)
    }

    /// The field is taken off the screen first, and is asked too late.
    func testLettersAreKeptWhenTheFieldGoesFirst() async throws {
        let (writing, _, field) = try await open()
        compose("nihao", in: field)
        #if os(iOS)
        window.rootViewController = nil
        #else
        window.contentView = nil
        #endif
        writing.closeEditor()
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "nihao")
    }
}
