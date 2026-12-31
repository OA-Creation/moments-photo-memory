import AppKit
import XCTest
@testable import Moments

/// How the words of a composing field are found and read. The marked text is
/// set by the test itself, so this proves nothing about a real input method:
/// that takes a run with the real Pinyin keyboard.
@MainActor
final class FieldWordsTests: XCTestCase {
    private let pinyin = "com.apple.inputmethod.SCIM.ITABC"
    private var window: NSWindow!
    private var editor: NSTextView!

    override func setUp() async throws {
        // Never shown.
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        window.contentView?.addSubview(editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
    }

    override func tearDown() async throws {
        window.close()
        window = nil
        editor = nil
    }

    private func words(_ kind: FieldWords.Kind, source: String) -> FieldWords {
        let window: NSWindow = self.window
        return FieldWords(kind, window: { window }, inputSource: { _ in source })
    }

    private func compose(_ letters: String) {
        editor.setMarkedText(letters, selectedRange: NSRange(location: letters.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func testAButtonGetsAllTheFieldShows() {
        let shown = words(.editor, source: pinyin)
        editor.insertText("KEEP n", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(shown.now("KEEP n"), "KEEP n")
        compose("i hao")
        XCTAssertEqual(shown.now("KEEP n"), "KEEP ni hao")
        XCTAssertTrue(editor.hasMarkedText(), "Looking ends nothing")
        XCTAssertEqual(editor.string, "KEEP ni hao")
    }

    func testWithoutAnInputMethodTheBindingCounts() {
        let shown = words(.editor, source: "com.apple.keylayout.US")
        compose("a prediction")
        XCTAssertEqual(shown.now(""), "")
    }

    func testALineIsReadOnlyWhileItHasTheFocus() {
        let shown = words(.line, source: pinyin)
        compose("ni hao")
        XCTAssertEqual(shown.now("other"), "other", "These letters stand in another field")
        shown.listen(true)
        XCTAssertEqual(shown.now(""), "ni hao")
        shown.listen(false)
        XCTAssertEqual(shown.words("ni"), "ni")
    }

    func testTheEditorIsNotTheWindowsSharedLine() {
        let shown = words(.editor, source: pinyin)
        editor.isFieldEditor = true
        compose("ni hao")
        XCTAssertEqual(shown.now(""), "")
    }

    /// Send and Seal are there, or on, while only such letters stand in the field.
    func testEveryChangeIsNoticedWhileComposing() async {
        let shown = words(.line, source: pinyin)
        shown.listen(true)
        compose("ni")
        await nextTurn()
        XCTAssertEqual(shown.words(""), "ni")
        compose("ni hao")
        await nextTurn()
        XCTAssertEqual(shown.words(""), "ni hao")
        compose("")
        await nextTurn()
        XCTAssertEqual(shown.words(""), "", "Escape took them back")
    }

    func testWhatIsShownStaysKnownWhenTheFieldGoesFirst() async {
        let shown = words(.line, source: pinyin)
        shown.listen(true)
        compose("ni hao")
        await nextTurn()
        editor.removeFromSuperview()
        editor.string = "n"
        await nextTurn()
        XCTAssertEqual(shown.words("n"), "ni hao")
    }

    func testTheFieldIsStillReadWhileItsWindowIsNotTheKeyOne() {
        var key: NSWindow? = window
        let shown = FieldWords(.editor, window: { key }, inputSource: { [pinyin] _ in pinyin })
        compose("ni")
        XCTAssertEqual(shown.now("n"), "ni")
        key = nil
        compose("ni hao")
        XCTAssertEqual(shown.now("n"), "ni hao")
        // Left on purpose: its binding has the last word again.
        window.makeFirstResponder(nil)
        XCTAssertEqual(shown.now("n"), "n")
    }

    func testASentLineIsEmptied() {
        let shown = words(.line, source: pinyin)
        shown.listen(true)
        compose("ni hao")
        XCTAssertEqual(shown.now(""), "ni hao")
        shown.clear()
        XCTAssertEqual(editor.string, "")
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(shown.now(""), "")
    }

    private func nextTurn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }
}
