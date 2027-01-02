import AppKit
import SwiftUI
import XCTest
@testable import Moments

/// How the words of a composing field are found and read. The marked text is
/// set by the test itself, so this proves nothing about a real input method:
/// that takes a run with the real Pinyin keyboard.
@MainActor
final class FieldWordsTests: XCTestCase {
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

    private func words(_ kind: FieldWords.Kind) -> FieldWords {
        FieldWords(kind, testWindow: window)
    }

    private func compose(_ letters: String) {
        editor.setMarkedText(letters, selectedRange: NSRange(location: letters.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func testAButtonGetsAllTheFieldShows() {
        let shown = words(.editor)
        editor.insertText("KEEP n", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(shown.now("KEEP n"), "KEEP n")
        compose("i hao")
        XCTAssertEqual(shown.now("KEEP n"), "KEEP ni hao")
        XCTAssertTrue(editor.hasMarkedText(), "Looking ends nothing")
        XCTAssertEqual(editor.string, "KEEP ni hao")
    }

    /// They are marked like unfinished letters, so they must not come at all.
    func testTheSystemPredictsNothingInTheseFields() {
        editor.inlinePredictionType = .yes
        editor.mathExpressionCompletionType = .yes
        let letter = words(.editor)
        XCTAssertEqual(letter.now(""), "")
        XCTAssertEqual([editor.inlinePredictionType, editor.mathExpressionCompletionType], [.no, .no])
    }

    /// A window lends one editor to all its lines: the next one, which isn't
    /// read, has its predictions again, and the next one that is has none.
    func testOnlyLinesThatAreReadHaveNoPredictions() {
        final class Line: NSObject, NSTextViewDelegate {}
        let line = Line(), search = Line(), next = Line()
        editor.isFieldEditor = true
        editor.delegate = line
        let shown = words(.line), other = words(.line)
        shown.listen(true)
        XCTAssertEqual([editor.inlinePredictionType, editor.mathExpressionCompletionType], [.no, .no])
        editor.delegate = search
        shown.listen(false)
        XCTAssertEqual([editor.inlinePredictionType, editor.mathExpressionCompletionType], [.default, .default])
        editor.delegate = line
        shown.listen(true)
        XCTAssertEqual([editor.inlinePredictionType, editor.mathExpressionCompletionType], [.no, .no])
        // To no field at all.
        window.makeFirstResponder(nil)
        shown.listen(false)
        XCTAssertEqual([editor.inlinePredictionType, editor.mathExpressionCompletionType], [.default, .default])
        window.makeFirstResponder(editor)
        shown.listen(true)
        // The next line may hear of its focus first.
        editor.delegate = next
        other.listen(true)
        shown.listen(false)
        XCTAssertEqual([editor.inlinePredictionType, editor.mathExpressionCompletionType], [.no, .no])
    }

    func testALineIsReadOnlyWhileItHasTheFocus() {
        let shown = words(.line)
        compose("ni hao")
        XCTAssertEqual(shown.now("other"), "other", "These letters stand in another field")
        shown.listen(true)
        XCTAssertEqual(shown.now(""), "ni hao")
        shown.listen(false)
        XCTAssertEqual(shown.words("ni"), "ni")
    }

    func testTheEditorIsNotTheWindowsSharedLine() {
        let shown = words(.editor)
        editor.isFieldEditor = true
        compose("ni hao")
        XCTAssertEqual(shown.now(""), "")
    }

    /// Send and Seal are there, or on, while only such letters stand in the field.
    func testEveryChangeIsNoticedWhileComposing() async {
        let shown = words(.line)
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
        let shown = words(.line)
        shown.listen(true)
        compose("ni hao")
        await nextTurn()
        shown.testWindow = nil
        editor.string = "n"
        await nextTurn()
        XCTAssertEqual(shown.words("n"), "ni hao")
        shown.listen(false)
        XCTAssertEqual(shown.now("n"), "ni hao", "The focus goes last")
    }

    /// A sheet, or another window, over a field that keeps its focus.
    func testWordsOfAnotherWindowAreNeverTaken() async {
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        let mine = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        other.contentView?.addSubview(mine)
        XCTAssertTrue(other.makeFirstResponder(mine))
        for kind in [FieldWords.Kind.line, .editor] {
            let shown = FieldWords(kind, testWindow: other)
            shown.listen(true)
            compose("a private letter")
            await nextTurn()
            XCTAssertEqual(shown.words(""), "")
            XCTAssertEqual(shown.now(""), "")
            shown.listen(false)
        }
    }

    /// The word is chosen after the focus counted as gone: it counts, not the
    /// letters it was made of.
    func testAWordChosenLaterReplacesItsLetters() async {
        final class Line: NSObject, NSTextViewDelegate {}
        let line = Line(), next = Line()
        for ends in [true, false] {
            let shown = words(.line)
            editor.delegate = line
            shown.listen(true)
            compose("ni hao")
            await nextTurn()
            shown.listen(false)
            XCTAssertEqual(shown.words("n"), "ni hao")
            if ends {
                editor.insertText("你好", replacementRange: editor.markedRange())
            } else {
                editor.delegate = next
                compose("other")
            }
            await nextTurn()
            XCTAssertEqual(shown.words("binding"), "binding")
            editor.string = ""
        }
    }

    /// The focus may count as gone while another window is in front.
    func testALineIsItsOwnAsLongAsTheSharedEditorIsLentToIt() {
        final class Line: NSObject, NSTextViewDelegate {}
        let line = Line(), next = Line()
        let shown = words(.line)
        editor.delegate = line
        shown.listen(true)
        compose("ni hao")
        XCTAssertEqual(shown.now("n"), "ni hao")
        shown.listen(false)
        XCTAssertEqual(shown.now("n"), "ni hao")
        shown.listen(true)
        // Lent on before the focus says so.
        editor.delegate = next
        XCTAssertEqual(shown.now("n"), "n", "The next line has it now")
        shown.listen(false)
        XCTAssertEqual(shown.now("n"), "n")
    }

    /// Stands for the page's own state.
    @MainActor
    private final class Typed {
        var text: String
        init(_ text: String) { self.text = text }
    }

    /// The letter keeps what it shows when the person clicks into the title,
    /// and the letters that Escape takes away later are gone.
    func testLettersLeftInALetterAreItsWords() async {
        let typed = Typed("")
        let shown = words(.editor)
        shown.binding = Binding(get: { typed.text }, set: { typed.text = $0 })
        let title = NSTextView(frame: NSRect(x: 0, y: 120, width: 300, height: 20))
        title.isFieldEditor = true
        window.contentView?.addSubview(title)
        shown.listen(true)
        compose("ni hao")
        await nextTurn()
        XCTAssertEqual(typed.text, "", "Nobody left the field")
        XCTAssertTrue(window.makeFirstResponder(title))
        shown.listen(false)
        XCTAssertEqual([typed.text, shown.words(typed.text), shown.now(typed.text)], ["ni hao", "ni hao", "ni hao"])

        XCTAssertTrue(window.makeFirstResponder(editor))
        shown.listen(true)
        compose("")
        await nextTurn()
        XCTAssertEqual(typed.text, editor.string)
        XCTAssertEqual(shown.words(typed.text), editor.string)
    }

    /// From one reply, or the title, to the next field: the shared field
    /// editor is lent on, with or without a change of its letters.
    func testLettersLeftInALineAreItsWords() async {
        final class Line: NSObject, NSTextViewDelegate {}
        let line = Line(), next = Line()
        let typed = Typed("KEEP n")
        let shown = words(.line)
        shown.binding = Binding(get: { typed.text }, set: { typed.text = $0 })
        editor.delegate = line
        editor.string = "KEEP n"
        shown.listen(true)
        compose("i hao")
        await nextTurn()
        editor.delegate = next
        editor.string = "Other"
        await nextTurn()
        XCTAssertEqual(typed.text, "KEEP ni hao")
        shown.listen(false)
        XCTAssertEqual([typed.text, shown.now(typed.text)], ["KEEP ni hao", "KEEP ni hao"])
        // Sent: nothing of it is left.
        shown.clear()
        typed.text = ""
        XCTAssertEqual(shown.words(typed.text), "")
        XCTAssertEqual(editor.string, "Other", "The next field is left alone")
    }

    func testASentLineIsEmptied() {
        let shown = words(.line)
        shown.listen(true)
        compose("ni hao")
        XCTAssertEqual(shown.now(""), "ni hao")
        shown.clear()
        XCTAssertEqual(editor.string, "")
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(shown.now(""), "")
    }

    /// Escape takes back some letters and finishes the rest. SwiftUI doesn't
    /// empty the field then (measured), though nothing is composed any more.
    func testASentLineIsEmptiedAfterEscape() async {
        let shown = words(.line)
        shown.listen(true)
        compose("KEEP0ni hao")
        await nextTurn()
        editor.insertText("KEEP0n", replacementRange: NSRange(location: NSNotFound, length: 0))
        await nextTurn()
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(shown.now("KEEP0n"), "KEEP0n")
        shown.clear()
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(shown.now(""), "")
    }

    /// Sending one line leaves alone what is being written in the next.
    func testOnlyTheSentLineIsEmptied() {
        final class Line: NSObject, NSTextViewDelegate {}
        let line = Line(), next = Line()
        let shown = words(.line)
        editor.delegate = line
        shown.listen(true)
        XCTAssertEqual(shown.now("sent"), "sent")
        editor.delegate = next
        shown.listen(false)
        compose("abc")
        shown.clear()
        XCTAssertEqual(editor.string, "abc")
    }

    private func nextTurn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }
}
