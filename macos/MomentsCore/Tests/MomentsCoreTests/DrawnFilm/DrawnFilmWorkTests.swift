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

    /// Many AIs write a part they broke off in from its beginning again, though asked not to.
    func testAPartWrittenAgainFromItsBeginningTakesThePlaceOfTheHalf() throws {
        let cast = try work()
        try take("//# film {\"title\":\"Snow\"}\n//# cast\nfunction cat() {\n  body();\nta", in: cast, isWhole: false)
        try take("```js\n//# cast\nfunction cat() {\n  body();\n  tail();\n}\n" + Self.shot(0, "cat();") + "```", in: cast)
        XCTAssertEqual(try cast.folder.castCode(of: cast.open()), "function cat() {\n  body();\n  tail();\n}\n")
        XCTAssertEqual(try codes(cast), ["cat();\n"])

        let shot = try work()
        try take(Self.head + "//# shot {\"start\":0,\"end\":3}\nhalf(() => {\n  a(", in: shot, isWhole: false)
        try take(Self.shot(0, "half(() => {\n  a();\n});") + Self.shot(1, "b();"), in: shot)
        XCTAssertEqual(try codes(shot), ["half(() => {\n  a();\n});\n", "b();\n"])
    }

    /// Broken off again before it got as far, the longer half is still there.
    func testAHalfIsKeptUntilAsMuchHasComeAgain() throws {
        let work = try work()
        let half = "//# cast\n" + String(repeating: "body();\n", count: 600)
        try take("//# film {\"title\":\"Snow\"}\n" + half + "ta", in: work, isWhole: false)
        try take("//# cast\n" + String(repeating: "body();\n", count: 400), in: work, isWhole: false)
        XCTAssertEqual(work.unfinished, half)
        try take("//# cast\nnew();\n//# shot {\"start\":0,\"end\":3}\nx();\ny", in: work, isWhole: false)
        XCTAssertEqual(try work.folder.castCode(of: work.open()), "new();\n")
        XCTAssertEqual(work.unfinished, "//# shot {\"start\":0,\"end\":3}\nx();\n")
    }

    /// What is written later may be deleted, by the partner too: of the words
    /// that were sent only what the film quotes stays on disk.
    func testOnlyQuotedWordsAreKept() throws {
        let work = try work()
        try work.note { $0.told = ["今天好冷啊，还是去看雪了", "这句没有用到，只有我们知道"] }
        try take(Self.head + "//# shot {\"start\":0,\"end\":3}\nsay('好冷啊');\nsay('去看雪了');\n", in: work)
        XCTAssertEqual(work.making.told?.count, 2, "a change may still be taken back")
        try work.finish(Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(work.making.told, ["好冷啊", "去看雪了"])
    }

    /// A fence that comes after a blank line does not throw away what was there.
    func testAFenceAfterABlankLineLosesNothing() throws {
        let work = try work()
        try take(Self.head + "//# shot {\"start\":0,\"end\":3}\nfirst();\nsec", in: work, isWhole: false)
        try take("\n```javascript\nsecond();\n```\n" + Self.shot(1, "b();"), in: work)
        XCTAssertEqual(try codes(work).map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }, ["first(); second();", "b();"])
    }

    /// The app is closed just after a shot was put in place.
    func testAFinishedPartIsNotKeptAsBrokenOff() throws {
        let work = try work()
        let taker = DrawnFilmTaker(job: .drawing(style: "flat"), work: work, changed: { _, _ in })
        try taker.take(Self.head + "//# shot {\"start\":0,\"end\":3}\n" + String(repeating: "a();\n", count: 500))
        XCTAssertNotNil(work.unfinished)
        try taker.take("//# shot {\"start\":3,\"end\":6}\n")
        XCTAssertEqual(try codes(work).count, 1)
        XCTAssertNil(work.unfinished)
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
