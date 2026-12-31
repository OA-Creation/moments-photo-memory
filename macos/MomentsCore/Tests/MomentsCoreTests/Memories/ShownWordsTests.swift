import MomentsCore
import XCTest

/// The steps are those a real Pinyin keyboard took on a Mac. They show how the
/// rule reads them, not that the system keeps to them: only a run with the
/// real keyboard does.
final class ShownWordsTests: XCTestCase {
    private let pinyin = "com.apple.inputmethod.SCIM.ITABC"

    func testLettersTheBindingWasNotToldOfCount() {
        var shown = ShownWords()
        var binding = ""
        // The first letter arrives finished, the rest is composed after it.
        binding = "n"
        shown.look(at: "n", hasMarkedText: false, inputSource: pinyin)
        XCTAssertFalse(shown.isComposing)
        for text in ["ni", "ni h", "ni ha", "ni hao"] {
            shown.look(at: text, hasMarkedText: true, inputSource: pinyin)
            XCTAssertEqual(shown.words(binding), text)
        }
        XCTAssertEqual(binding, "n")

        // A word is chosen: the binding has it all again.
        binding = "你好"
        shown.look(at: "你好", hasMarkedText: false, inputSource: pinyin)
        XCTAssertEqual(shown.words(binding), "你好")
        XCTAssertFalse(shown.isComposing)
    }

    func testOnlyUnfinishedLettersAreWordsToo() {
        var shown = ShownWords()
        XCTAssertEqual(shown.words(""), "")
        shown.look(at: "ni", hasMarkedText: true, inputSource: pinyin)
        XCTAssertEqual(shown.words(""), "ni")
        // Escape takes the letters back.
        shown.look(at: "", hasMarkedText: false, inputSource: pinyin)
        XCTAssertEqual(shown.words(""), "")
    }

    func testAGreyPredictionIsNobodysWord() {
        var shown = ShownWords()
        for layout in ["com.apple.keylayout.US", "com.apple.keylayout.German", "org.example.keylayout.mine"] {
            shown.look(at: "see you tomorrow", hasMarkedText: true, inputSource: layout)
            XCTAssertEqual(shown.words("see you"), "see you", layout)
        }
        for method in [pinyin, "com.example.inputmethod.pinyin", nil] {
            shown.look(at: "KEEP ni hao", hasMarkedText: true, inputSource: method)
            XCTAssertEqual(shown.words("KEEP n"), "KEEP ni hao", method ?? "unknown")
        }
    }

    // MARK: From one field to another

    /// As on a Mac: the letter shows "ni hao", underlined, its binding has
    /// "n", and the person clicks into the title.
    func testLettersLeftInAFieldAreItsWords() {
        for typed in ["n", ""] {
            var shown = ShownWords()
            XCTAssertNil(shown.look(at: "ni hao", hasMarkedText: true, inputSource: pinyin, typed: typed))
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
        _ = shown.look(at: "ni hao", hasMarkedText: true, inputSource: pinyin, typed: "n")
        XCTAssertNil(shown.leave(typed: "你好"))
        XCTAssertEqual(shown.words("你好"), "你好")
    }

    /// The keyboard was changed before the person came back. What the binding
    /// has already is no prediction, so it still hears what is taken back.
    func testLettersTakenBackWithAnotherKeyboardAreGone() {
        var shown = ShownWords()
        let layout = "com.apple.keylayout.US"
        XCTAssertNil(shown.look(at: "ni hao", hasMarkedText: true, inputSource: layout, typed: "ni hao"))
        XCTAssertEqual(shown.look(at: "n", hasMarkedText: false, inputSource: layout, typed: "ni hao"), "n")

        // One after the other, the rest still marked.
        shown = ShownWords()
        for text in ["ni hao", "ni ha", "i ha"] {
            XCTAssertNil(shown.look(at: text, hasMarkedText: true, inputSource: layout, typed: "ni hao"))
            XCTAssertEqual(shown.words("ni hao"), text)
        }
        XCTAssertEqual(shown.look(at: "", hasMarkedText: false, inputSource: layout, typed: "ni hao"), "")
    }

    /// Also one that comes right after letters were deleted.
    func testAPredictionAddsToWhatTheBindingHas() {
        var shown = ShownWords()
        for (typed, text) in [("see", "see you"), ("ni ha", "ni happy"), ("", "a"), ("ab", "b")] {
            _ = shown.look(at: text, hasMarkedText: true, inputSource: "com.apple.keylayout.US", typed: typed)
            XCTAssertEqual(shown.words(typed), text.count > typed.count ? typed : text)
        }
    }

    func testNothingIsLeftWhereNothingWasComposed() {
        var shown = ShownWords()
        XCTAssertNil(shown.leave(typed: "Hello"))
        XCTAssertNil(shown.look(at: "Hello there", hasMarkedText: true, inputSource: "com.apple.keylayout.US", typed: "Hello"))
        XCTAssertNil(shown.leave(typed: "Hello"), "A grey prediction")
        XCTAssertEqual(shown.words("Hello"), "Hello")
    }

    /// Back in the field, Escape takes the letters away. The binding got them
    /// when the person left, and has to give them back.
    func testLettersTakenBackLaterAreGone() {
        var shown = ShownWords()
        _ = shown.look(at: "ni hao", hasMarkedText: true, inputSource: pinyin, typed: "n")
        _ = shown.leave(typed: "n")
        shown = ShownWords()
        XCTAssertNil(shown.look(at: "ni hao", hasMarkedText: true, inputSource: pinyin, typed: "ni hao"))
        XCTAssertEqual(shown.look(at: "n", hasMarkedText: false, inputSource: pinyin, typed: "ni hao"), "n")
        XCTAssertNil(shown.look(at: "n", hasMarkedText: false, inputSource: pinyin, typed: "n"))
        // A field that was never composed in tells its binding nothing.
        XCTAssertNil(shown.look(at: "older", hasMarkedText: false, inputSource: pinyin, typed: "newer"))
    }
}
