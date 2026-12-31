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
}
