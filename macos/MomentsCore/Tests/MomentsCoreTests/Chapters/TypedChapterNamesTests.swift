import Foundation
import XCTest
@testable import MomentsCore

/// Whose a chapter's name is, and which names a judge's prompt may hold.
final class TypedChapterNamesTests: XCTestCase {
    func testOnlyTheVeryNameTypedHereIsOwn() {
        var typed = TypedChapterNames()
        XCTAssertNil(typed.own("Theirs", for: "a"), "not known")
        typed.note(" Mine ", for: "a")
        XCTAssertEqual(typed.own("Mine", for: "a"), "Mine")
        XCTAssertNil(typed.own("Mine", for: "b"), "another chapter")
        XCTAssertNil(typed.own("Theirs", for: "a"), "renamed by the partner since")
        XCTAssertNil(typed.own(nil, for: "a"))
        for nothing in [nil, "", "  "] {
            typed.note("Mine", for: "a")
            typed.note(nothing, for: "a")
            XCTAssertNil(typed.own("Mine", for: "a"), "its name was taken away")
        }
        XCTAssertNil(typed.own("", for: "a"))
    }

    func testTheNamesAreKeptAndAnythingUnreadableIsNothingKnown() {
        var typed = TypedChapterNames()
        typed.note("海边", for: "a")
        XCTAssertEqual(TypedChapterNames(stored: typed.encoded()), typed)
        for stored in [nil, "", "not names", "[1]", #"{"a":1}"#] {
            XCTAssertEqual(TypedChapterNames(stored: stored), TypedChapterNames(), stored ?? "nil")
        }
    }

    func testAnEarlierDecisionCarriesOnlyANameThePersonTyped() {
        // Few facts, so the name is among the ones an example sums up.
        func evidence(_ title: String) -> SegmentEvidence {
            let start = Date(timeIntervalSince1970: 1_700_000_000)
            return SegmentEvidence(start: start, end: start.addingTimeInterval(172_800), dayCount: 3, weekendDayCount: 0,
                                   photoCount: 3, photoDayCount: 3, workHourShare: 0.2, title: title)
        }
        var book = ChapterJudgeBook()
        book.decide(.trip, for: "theirs", title: "PARTNER-NAME", evidence: evidence("PARTNER-NAME"), now: .now)
        book.decide(.trip, for: "mine", title: "Typed here", evidence: evidence("Typed here"), now: .now)
        var typed = TypedChapterNames()
        typed.note("Typed here", for: "mine")

        func prompt(_ book: ChapterJudgeBook) -> String {
            JudgePrompt.make(evidence: evidence(""), book: book, language: "English", calendar: Calendar(identifier: .gregorian)).user
        }
        XCTAssertTrue(prompt(book).contains("PARTNER-NAME"), "what the filter is for")
        let sent = prompt(book.naming(only: typed))
        XCTAssertFalse(sent.contains("PARTNER-NAME"), sent)
        XCTAssertTrue(sent.contains("Typed here"), sent)
        XCTAssertTrue(sent.contains("2. "), "both decisions still guide the judge")
        XCTAssertEqual(book.examples.map(\.title), ["Typed here", "PARTNER-NAME"], "the device keeps its own names")
    }
}
