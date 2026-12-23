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

    func testAFenceNeverReachesTheNextPart() throws {
        let car = "//# shot {\"name\":\"Car\",\"start\":0,\"end\":3}\n"
        let snow = "//# shot {\"name\":\"Snow\",\"start\":3,\"end\":6}\n"
        let expected: [DrawnFilmReader.Part] = [
            .cast("const A = 1;\n"),
            .shot(title: "Car", start: 0, end: 3, code: "car();\n"),
            .shot(title: "Snow", start: 3, end: 6, code: "snow();\n"),
        ]
        let answers: [String: String] = [
            "a closing fence is missing": "//# cast\n```js\nconst A = 1;\n" + car + "```js\ncar();\n```\n" + snow + "```js\nsnow();\n```",
            "one fence around the answer and one around each part":
                "```\n//# cast\n```js\nconst A = 1;\n```\n" + car + "```\ncar();\n```\n" + snow + "```js\nsnow();\n```\n```\nI hope you like it.",
            "a sentence before the fence": "//# cast\nThe colours:\n```js\nconst A = 1;\n```\n" + car + "Now the car:\n```js\ncar();\n```\n" + snow + "```js\nsnow();\n```",
            "the dividing line inside the fence":
                "```js\n//# cast\nconst A = 1;\n```\nNext:\n```js\n" + car + "car();\n```\nNext:\n```js\n" + snow + "snow();\n```",
            "four backticks around the answer":
                "````\n//# cast\nconst A = 1;\n" + car + "car();\n" + snow + "snow();\n````\nI hope you like it.",
            "four around the answer and three around each part":
                "````js\n//# cast\n```js\nconst A = 1;\n```\n" + car + "```js\ncar();\n```\n" + snow + "```js\nsnow();\n```\n````\nI hope you like it.",
            "a fence around the dividing line alone":
                "//# cast\nconst A = 1;\n```\n" + car + "```\nHere is the car:\n```js\ncar();\n```\n```\n" + snow + "```\nAnd snow:\n```js\nsnow();\n```",
            "a fence around the dividing line alone, then an empty line":
                "//# cast\nconst A = 1;\n```\n" + car + "```\n\n```\ncar();\n```\n```\n" + snow + "```\n\n```\nsnow();\n```",
        ]
        for (name, answer) in answers { XCTAssertEqual(try parts(answer, pieces: 5), expected, name) }
    }

    func testTwoBlocksUnderOneLineAreBothKept() throws {
        XCTAssertEqual(try parts("//# cast\n```js\nconst A = 1;\n```\nAnd:\n```js\nconst B = 2;\n```"), [.cast("const A = 1;\nconst B = 2;\n")])
    }

    func testWindowsLineEndsMayBeCutInTheirMiddle() throws {
        let answer = "//# shot {\"start\":0,\"end\":3}\r\na();\r\n\r\nb();\r\n"
        var reader = DrawnFilmReader()
        var found: [DrawnFilmReader.Part] = []
        for scalar in answer.unicodeScalars { found += try reader.take(String(scalar)) }
        found += reader.finish()
        XCTAssertEqual(found, [.shot(title: "", start: 0, end: 3, code: "a();\n\nb();\n")])
        XCTAssertEqual(try parts(answer), found)
    }

    func testAPartWithoutCodeIsNamed() throws {
        let found = try parts("//# cast\n\n//# shot {\"name\":\"Car\",\"start\":0,\"end\":3}\n```js\n```\n//# shot {\"start\":3,\"end\":6}\nsnow();")
        XCTAssertEqual(found.count, 3)
        for part in found.prefix(2) {
            guard case .unreadable(let fault) = part else { return XCTFail("empty code goes unnoticed") }
            XCTAssertEqual(fault.code, .badCode)
        }
        XCTAssertEqual(found.last, .shot(title: "", start: 3, end: 6, code: "snow();\n"))
    }

    func testAnAnswerThatIsNotAFilm() throws {
        XCTAssertEqual(try parts("I cannot draw this."), [])
        var reader = DrawnFilmReader()
        XCTAssertThrowsError(try reader.take(String(repeating: "x", count: DrawnFilmLimits.filmBytes + 1))) {
            XCTAssertEqual(($0 as? DrawnFilmFault)?.code, .tooHeavy)
        }
    }

    /// Fed back in, it goes on as if it had never broken off.
    func testAPartThatBrokeOffIsKeptUpToItsLastWholeLine() throws {
        var reader = DrawnFilmReader()
        _ = try reader.take("//# shot {\"start\":0,\"end\":3}\n")
        XCTAssertNil(reader.unfinished, "no code yet")
        _ = try reader.take("a();\nb();\nc(")
        let rest = try XCTUnwrap(reader.unfinished)
        XCTAssertTrue(rest.hasSuffix("a();\nb();\n"))
        var next = DrawnFilmReader()
        XCTAssertEqual(try next.take(rest + "c();\n") + next.finish(), [.shot(title: "", start: 0, end: 3, code: "a();\nb();\nc();\n")])
    }
}
