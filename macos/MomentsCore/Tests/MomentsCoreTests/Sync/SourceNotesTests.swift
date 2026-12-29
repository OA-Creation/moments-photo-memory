import XCTest
@testable import MomentsCore

/// What a text about a day says of the chapters its words come from
/// (``SourceNotes``), when copies of it meet that changed apart.
final class SourceNotesTests: XCTestCase {
    private func joined(_ a: String?, _ b: String?) -> String? { SourceNotes.joined(a, b, sameText: true) }

    func testAChangeOfTheChapterReplacesItsOlderName() {
        let before = "kept:trip:a"
        let merged = SourceNotes.moved(before, from: "a", to: "b")
        XCTAssertEqual(merged, "kept:2*trip:a>trip:b")
        XCTAssertEqual(SourceNotes.trips(merged), ["b"])
        XCTAssertEqual(joined(before, merged), merged)
        let undone = SourceNotes.restored(before, over: merged)
        XCTAssertEqual(undone, "kept:3*trip:a")
        for older in [before, merged] { XCTAssertEqual(joined(older, undone), undone) }
        let again = SourceNotes.moved(undone, from: "a", to: nil)
        XCTAssertEqual(again, "kept:4*trip:a>deleted")
        for older in [before, merged, undone] { XCTAssertEqual(joined(again, older), again) }
    }

    /// Two devices merge two chapters each into the other: the line goes on
    /// naming both, never none.
    func testChaptersMergedIntoEachOther() {
        let before = SourceNotes.chapters(["a", "b"])
        let one = SourceNotes.moved(before, from: "a", to: "b"), two = SourceNotes.moved(before, from: "b", to: "a")
        XCTAssertEqual(SourceNotes.trips(joined(one, two)), ["a", "b"])
        XCTAssertEqual(joined(one, two), joined(two, one))
        // The same chapter into two others.
        let other = SourceNotes.moved(before, from: "a", to: "c")
        XCTAssertEqual(joined(one, other), "kept:2*trip:a>trip:b|trip:c,trip:b")
    }

    /// Undo of a merge takes back only the words that moved: those typed on
    /// the other chapter's page meanwhile, here or elsewhere, stay its own.
    func testUndoLeavesWordsTypedInTheOtherChapter() {
        let before = SourceNotes.chapters(["a"])
        let merged = SourceNotes.moved(before, from: "a", to: "b")
        let typed = SourceNotes.rewritten(merged, inChapter: "b")
        let undone = SourceNotes.restored(before, over: merged)
        XCTAssertEqual(SourceNotes.trips(undone), ["a"])
        XCTAssertEqual(SourceNotes.trips(joined(typed, undone)), ["a", "b"])
        XCTAssertEqual(SourceNotes.trips(SourceNotes.restored(before, over: typed)), ["a", "b"])
        // Typed in `a` again after its words went to `b`.
        let back = SourceNotes.rewritten(merged, inChapter: "a")
        XCTAssertEqual(back, "kept:2*trip:a>trip:b,trip:a~2")
        XCTAssertEqual(SourceNotes.trips(back), ["a", "b"])
        XCTAssertEqual(SourceNotes.rewritten(back, inChapter: "a"), back)
    }

    func testAnAIMarkStaysOnlyOnItsOwnText() {
        XCTAssertEqual(SourceNotes.joined("note", nil, sameText: true), "note")
        XCTAssertEqual(SourceNotes.joined("note", nil, sameText: false), "kept:note")
        XCTAssertEqual(SourceNotes.joined("note", "kept:note", sameText: true), "kept:note")
        XCTAssertEqual(SourceNotes.joined("note", "other", sameText: true), "kept:note,other")
        XCTAssertNil(SourceNotes.joined(nil, nil, sameText: false))
        XCTAssertEqual(SourceNotes.withoutMark("note"), "kept:note")
        XCTAssertNil(SourceNotes.withoutMark(nil))
        XCTAssertTrue(SourceNotes.nameTheSame("kept:trip:b", "kept:2*trip:a>trip:b"))
        XCTAssertFalse(SourceNotes.nameTheSame("note", "kept:note"))
        XCTAssertEqual(SourceNotes.chapters(["a>b"]), SourceNotes.unknown, "not an ID")
    }

    /// Three copies of one line, words typed in five chapters, chapters merged,
    /// split, deleted and put back, and copies that meet in any order: every
    /// word's chapter, or one its words went to, is always named, and the
    /// order of meeting makes no difference.
    func testRandomChanges() {
        let chapters = ["a", "b", "c", "d", "e"]
        for seed in 0..<3_000 {
            var random = OwnZoneRandom(seed: UInt64(seed))
            var copies: [String?] = Array(repeating: SourceNotes.chapters(["a"]), count: 3)
            var undo: [String?] = [nil, nil, nil]
            var typed: Set<String> = ["a"], went: [String: Set<String>] = [:]
            for _ in 0..<12 {
                let here = random.pick([0, 1, 2]), chapter = random.pick(chapters)
                switch random.pick(Array(0..<6)) {
                case 0, 1:
                    copies[here] = SourceNotes.rewritten(copies[here], inChapter: chapter)
                    typed.insert(chapter)
                case 2, 3:
                    let next: String? = random.chance(0.2) ? nil : random.pick(chapters.filter { $0 != chapter })
                    guard let moved = SourceNotes.moved(copies[here], from: chapter, to: next) else { continue }
                    undo[here] = copies[here]
                    copies[here] = moved
                    went[chapter, default: []].insert(next.map { "trip:" + $0 } ?? "deleted")
                case 4:
                    guard let before = undo[here] else { continue }
                    copies[here] = SourceNotes.restored(before, over: copies[here])
                    undo[here] = nil
                default:
                    copies[here] = joined(copies[here], copies[random.pick([0, 1, 2])])
                }
            }
            let orders = [[0, 1, 2], [1, 0, 2], [2, 1, 0], [0, 2, 1]].map { order in order.dropFirst().reduce(copies[order[0]]) { joined($0, copies[$1]) } }
            XCTAssertEqual(Set(orders).count, 1, "seed \(seed)")
            XCTAssertEqual(joined(orders[0], orders[0]), orders[0])
            XCTAssertEqual(joined(copies[0], joined(copies[1], copies[2])), orders[0], "seed \(seed)")
            let names = Set(SourceNotes.ids(orders[0]))
            for word in typed {
                var places: Set<String> = [], next: Set<String> = ["trip:" + word]
                while !next.isSubset(of: places) {
                    places.formUnion(next)
                    next = Set(next.flatMap { went[String($0.dropFirst(5))] ?? [] })
                }
                XCTAssertFalse(names.isDisjoint(with: places), "seed \(seed): \(word) not in \(orders[0] ?? "-")")
            }
        }
    }
}
