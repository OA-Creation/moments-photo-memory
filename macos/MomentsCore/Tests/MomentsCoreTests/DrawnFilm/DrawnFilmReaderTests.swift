import Foundation
import XCTest
@testable import MomentsCore

final class DrawnFilmReaderTests: XCTestCase {
    private func parts(_ answer: String, pieces size: Int = 10_000) throws -> [DrawnFilmReader.Part] {
        var reader = DrawnFilmReader()
        var parts: [DrawnFilmReader.Part] = []
        var rest = Substring(answer)
        while !rest.isEmpty {
            parts += try reader.take(String(rest.prefix(size)))
            rest = rest.dropFirst(size)
        }
        return parts + reader.finish()
    }

    func testAnAnswerIsTakenApartWhereverItIsCut() throws {
        let answer = """
        Here is the film:
        ```
        //# film {"title":"Snow","story":"A scarf turns into a cable car"}
        //# cast
        const RED = '#d13f34';
        //# not a dividing line
        //# shot {"name":"Scarf","start":0,"end":3.2,"in":"a","out":"b"}
        sky('#fff');
        //# shot {"name":"Broken","start":3.2
        nothing();
        //# shot {"name":"Car","start":3.2,"end":6}
        circ(t, u, 3, RED);
        ```
        I hope you both like it.
        """
        for size in [1, 2, 7, 50, 10_000] {
            let found = try parts(answer, pieces: size)
            XCTAssertEqual(found.count, 5)
            guard case .unreadable(let fault) = found[3] else { return XCTFail("the broken shot is named") }
            XCTAssertEqual(fault.code, .badManifest)
            XCTAssertEqual(found.enumerated().filter { $0.offset != 3 }.map(\.element), [
                .film(title: "Snow", story: "A scarf turns into a cable car"),
                .cast("const RED = '#d13f34';\n//# not a dividing line\n"),
                .shot(title: "Scarf", start: 0, end: 3.2, code: "sky('#fff');\n"),
                .shot(title: "Car", start: 3.2, end: 6, code: "circ(t, u, 3, RED);\n"),
            ], "pieces of \(size)")
        }
    }

    func testAShotIsGivenOnlyOnceItIsWhole() throws {
        var reader = DrawnFilmReader()
        XCTAssertEqual(try reader.take("//# cast\nconst A = 1;\n//# shot {\"start\":0,\"end\":3}\nsky("), [.cast("const A = 1;\n")])
        XCTAssertEqual(try reader.take("'#fff');\n"), [])
        XCTAssertEqual(reader.finish(), [.shot(title: "", start: 0, end: 3, code: "sky('#fff');\n")])
    }

    func testTalkAroundTheCodeIsNotPartOfIt() throws {
        let line = "//# shot {\"name\":\"Car\",\"start\":3,\"end\":6}\n"
        let shot: DrawnFilmReader.Part = .shot(title: "Car", start: 3, end: 6, code: "sky('#fff');\n")
        for answer in [
            line + "sky('#fff');",
            "<think>\n//# cast\ndraft\n//# shot {broken\n</think>\n" + line + "sky('#fff');",
            "<think>short</think>" + line + "sky('#fff');",
            line + "```js\nsky('#fff');\n```\nThat was it.",
            line + "sky('#fff');\n```\nThat was it.",
        ] {
            XCTAssertEqual(try parts(answer), [shot], answer)
        }
        let two = line + "```js\nsky('#fff');\n```\nAnd then:\n"
        XCTAssertEqual(try parts(two + two), [shot, shot])
    }

    func testAnAnswerThatIsNotAFilm() throws {
        XCTAssertEqual(try parts("I cannot draw this."), [])
        var reader = DrawnFilmReader()
        XCTAssertThrowsError(try reader.take(String(repeating: "x", count: DrawnFilmLimits.filmBytes + 1))) {
            XCTAssertEqual(($0 as? DrawnFilmFault)?.code, .tooHeavy)
        }
    }
}
