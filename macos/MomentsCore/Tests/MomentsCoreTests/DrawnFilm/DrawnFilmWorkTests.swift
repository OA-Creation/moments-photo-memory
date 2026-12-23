import Foundation
import XCTest
@testable import MomentsCore

/// An answer going to disk as it arrives. No service is asked.
final class DrawnFilmWorkTests: XCTestCase {
    private var library: URL!
    private var shelf: DrawnFilmShelf { DrawnFilmShelf(library: library) }

    override func setUpWithError() throws {
        library = FileManager.default.temporaryDirectory.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: library) }

    private static let head = "//# film {\"title\":\"Snow\"}\n//# cast\nconst RED = 1;\n"
    private static func shot(_ index: Int, _ code: String) -> String {
        "//# shot {\"name\":\"Shot \(index)\",\"start\":\(index * 3),\"end\":\(index * 3 + 3)}\n\(code)\n"
    }

    private func work() throws -> DrawnFilmWork {
        let making = DrawnFilmShelf.Making(chapterID: "synthetic-trip", filmID: UUID(), startedAt: Date(timeIntervalSince1970: 1), photoIDs: ["p1": "photo-1"], model: "m")
        try shelf.save(making)
        return DrawnFilmWork(making: making, folder: DrawnFilmFolder(url: shelf.folder(chapterID: making.chapterID, filmID: making.filmID)), shelf: shelf)
    }

    private func take(_ answer: String, _ job: DrawnFilmTaker.Job = .drawing(style: "flat"), in work: DrawnFilmWork, isWhole: Bool = true) throws {
        let taker = DrawnFilmTaker(job: job, work: work, changed: { _, _ in })
        for start in stride(from: 0, to: answer.count, by: 7) { try taker.take(String(answer.dropFirst(start).prefix(7))) }
        try taker.finish(isWhole: isWhole)
    }

    private func codes(_ work: DrawnFilmWork) throws -> [String] {
        try work.open().segments.map { try work.folder.code(of: $0) }
    }

    func testAnAnswerThatBreaksOffGoesOnWhereItWas() throws {
        let work = try work()
        try take(Self.head + Self.shot(0, "a();") + "//# shot {\"start\":3,\"end\":6}\nhalf();\nhal", in: work, isWhole: false)
        XCTAssertEqual(try codes(work), ["a();\n"])
        XCTAssertTrue(try XCTUnwrap(work.unfinished).hasSuffix("half();\n"))
        // A fence at the start of the rest is not code.
        try take("```js\nwhole();\n" + Self.shot(2, "c();"), in: work)
        XCTAssertEqual(try codes(work), ["a();\n", "half();\nwhole();\n", "c();\n"])
        XCTAssertNil(work.unfinished)
        XCTAssertEqual(try work.open().photos, ["p1"])
    }

    func testWhatIsThereIsNotWrittenAgain() throws {
        let work = try work()
        try take(Self.head + Self.shot(0, "a();"), in: work)
        try take(Self.head + Self.shot(0, "other();") + Self.shot(1, "b();"), in: work)
        XCTAssertEqual(try codes(work), ["a();\n", "b();\n"])
    }

    func testAShotThatLeavesAGapStopsTheAnswer() throws {
        let work = try work()
        XCTAssertThrowsError(try take(Self.head + Self.shot(0, "a();") + Self.shot(4, "e();") + Self.shot(5, "f();"), in: work)) {
            XCTAssertTrue($0 is DrawnFilmFault)
        }
        XCTAssertEqual(try codes(work), ["a();\n"])
    }

    func testAChangeTakesOnlyTheShotsItNames() throws {
        let work = try work()
        try take(Self.head + Self.shot(0, "a();") + Self.shot(1, "b();"), in: work)
        try take("//# cast\nconst BLUE = 2;\n" + Self.shot(1, "blue();") + Self.shot(7, "nowhere();"), .changing, in: work)
        XCTAssertEqual(try codes(work), ["a();\n", "blue();\n"])
        XCTAssertEqual(work.making.changed, ["s02"])
        XCTAssertTrue(work.castChanged)
        XCTAssertTrue(try work.folder.castCode(of: work.open()).contains("const BLUE = 2;"))
        XCTAssertThrowsError(try take("//# cast\nconst RED = 3;\n" + Self.shot(0, "red();"), .changing, in: work), "declared twice")
        XCTAssertEqual(try codes(work)[0], "a();\n")
    }

    func testOnlyAFunctionMayBeWrittenAgain() {
        let old = "const A = {};\nfunction person(x) {\n  const B = 1;\n}\n"
        XCTAssertNil(DrawnFilmTaker.declaredTwice(old, "function person(y) {}\nconst B = 2;\nObject.assign(A, {});"))
        XCTAssertEqual(DrawnFilmTaker.declaredTwice(old, "const A = 1;"), "A")
        XCTAssertEqual(DrawnFilmTaker.declaredTwice(old, "const person = 1;"), "person")
    }

    /// Such as a newer app's: it is not a film without shots.
    func testAListThatCannotBeReadIsNotTakenForAnEmptyFilm() throws {
        let work = try work()
        XCTAssertNil(try work.openIfBegun())
        try take(Self.head + Self.shot(0, "a();"), in: work)
        XCTAssertEqual(try work.openIfBegun()?.segments.count, 1)
        try Data("{}".utf8).write(to: work.folder.url.appendingPathComponent(DrawnFilmFolder.manifestName))
        XCTAssertThrowsError(try work.openIfBegun())
    }

    func testAFinishedFilmIsOnShowInTheStyleChosenMeanwhile() throws {
        let work = try work()
        try take(Self.head + Self.shot(0, "a();"), in: work)
        try DrawnFilmWork.restyle(work.folder, to: "chalk")
        work.count(AIUsage(input: 3, output: 4))
        XCTAssertNil(shelf.shown(for: "synthetic-trip")?.finishedAt)
        try work.finish(Date(timeIntervalSince1970: 5))
        XCTAssertEqual(shelf.shown(for: "synthetic-trip")?.usage, AIUsage(input: 3, output: 4))
        XCTAssertEqual([try work.open().style.base, try work.open().state.rawValue], ["chalk", "done"])
    }
}
