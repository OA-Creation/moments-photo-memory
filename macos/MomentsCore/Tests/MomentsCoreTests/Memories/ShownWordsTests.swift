import MomentsCore
import XCTest

/// The steps are those a real Pinyin keyboard took on a Mac. They show how the
/// rule reads them, not that the system keeps to them: only a run with the
/// real keyboard does.
final class ShownWordsTests: XCTestCase {
    func testLettersTheBindingWasNotToldOfCount() {
        var shown = ShownWords()
        var binding = ""
        // The first letter arrives finished, the rest is composed after it.
        binding = "n"
        _ = shown.look(at: "n", hasMarkedText: false, typed: binding)
        XCTAssertFalse(shown.isComposing)
        for text in ["ni", "ni h", "ni ha", "ni hao"] {
            _ = shown.look(at: text, hasMarkedText: true, typed: binding)
            XCTAssertEqual(shown.words(binding), text)
        }
        XCTAssertEqual(binding, "n")

        // A word is chosen: the binding has it all again.
        binding = "你好"
        _ = shown.look(at: "你好", hasMarkedText: false, typed: binding)
        XCTAssertEqual(shown.words(binding), "你好")
        XCTAssertFalse(shown.isComposing)
    }

    func testOnlyUnfinishedLettersAreWordsToo() {
        var shown = ShownWords()
        XCTAssertEqual(shown.words(""), "")
        _ = shown.look(at: "ni", hasMarkedText: true, typed: "")
        XCTAssertEqual(shown.words(""), "ni")
        // Escape takes the letters back.
        _ = shown.look(at: "", hasMarkedText: false, typed: "")
        XCTAssertEqual(shown.words(""), "")
    }

    // MARK: From one field to another

    /// As on a Mac: the letter shows "ni hao", underlined, its binding has
    /// "n", and the person clicks into the title.
    func testLettersLeftInAFieldAreItsWords() {
        for typed in ["n", ""] {
            var shown = ShownWords()
            XCTAssertNil(shown.look(at: "ni hao", hasMarkedText: true, typed: typed))
            XCTAssertEqual(shown.leave(typed: typed), "ni hao")
            // Until the binding says it, and after.
            XCTAssertEqual(shown.words(typed), "ni hao")
            XCTAssertEqual(shown.leave(typed: typed), "ni hao", "Asked again before the binding has it")
            XCTAssertNil(shown.leave(typed: "ni hao"))
            XCTAssertEqual(shown.words("ni hao"), "ni hao")
        }
    }

    func testWhatTheBindingGotSinceIsNewer() {
        var shown = ShownWords()
        _ = shown.look(at: "ni hao", hasMarkedText: true, typed: "n")
        XCTAssertNil(shown.leave(typed: "你好"))
        XCTAssertEqual(shown.words("你好"), "你好")
    }

    /// One after the other, the rest still marked.
    func testLettersDeletedOneByOneAreGone() {
        var shown = ShownWords()
        for text in ["ni hao", "ni ha", "i ha"] {
            XCTAssertNil(shown.look(at: text, hasMarkedText: true, typed: "ni hao"))
            XCTAssertEqual(shown.words("ni hao"), text)
        }
        XCTAssertEqual(shown.look(at: "", hasMarkedText: false, typed: "ni hao"), "")
    }

    func testNothingIsLeftWhereNothingWasComposed() {
        var shown = ShownWords()
        XCTAssertNil(shown.look(at: "Hello", hasMarkedText: false, typed: "Hello"))
        XCTAssertNil(shown.leave(typed: "Hello"))
        XCTAssertEqual(shown.words("Hello"), "Hello")
    }

    /// Back in the field, Escape takes the letters away. The binding got them
    /// when the person left, and has to give them back.
    func testLettersTakenBackLaterAreGone() {
        var shown = ShownWords()
        _ = shown.look(at: "ni hao", hasMarkedText: true, typed: "n")
        _ = shown.leave(typed: "n")
        shown = ShownWords()
        XCTAssertNil(shown.look(at: "ni hao", hasMarkedText: true, typed: "ni hao"))
        XCTAssertEqual(shown.look(at: "n", hasMarkedText: false, typed: "ni hao"), "n")
        XCTAssertNil(shown.look(at: "n", hasMarkedText: false, typed: "n"))
        // A field that was never composed in tells its binding nothing.
        XCTAssertNil(shown.look(at: "older", hasMarkedText: false, typed: "newer"))
    }
}
