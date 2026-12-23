import Foundation
import XCTest
@testable import MomentsCore

final class AlbumComposerTests: XCTestCase {
    struct Shot {
        var ratio = 1.5, own = 0, theirs = 0, place: String? = "青湾", both = false, mine = false
    }

    private func book(_ months: [[Shot]], collections: [[Shot]] = [], map: Bool = true, summary: String = "一句话\n\n国家：1\n\n城市：青湾",
                      whole: Bool = false, metrics: MemoryBookLayoutMetrics = AlbumPageLayoutTests.a5,
                      layouts: [String: Int] = [:], wordless: Set<String> = [], swaps: [String: Double] = [:], notes: [Int: Int] = [:], intro: Int = 0) -> [MemoryBookPage] {
        var choices = AlbumPageChoices(layouts: layouts)
        var ratios: [String: Double] = [:], weights: [String: AlbumWeight] = [:]
        func day(_ id: String, _ number: Int, _ shots: [Shot]) -> MemoryBookDay {
            MemoryBookDay(id: id, number: number, photos: shots.enumerated().map { i, shot in
                let photo = "\(id)/\(i)"
                ratios[photo] = shot.ratio
                weights[photo] = AlbumWeight(ownFavorite: shot.both || shot.mine, partnerFavorite: shot.both, keepsWhole: whole)
                var memories: [MemoryBookMemory] = []
                if shot.own > 0 { memories.append(.init(text: String(repeating: "甲", count: shot.own), isOwn: true)) }
                if shot.theirs > 0 { memories.append(.init(text: String(repeating: "乙", count: shot.theirs), isOwn: false)) }
                var printed = MemoryBookPhoto(id: photo, placeName: shot.place, memories: memories)
                if wordless.contains(photo) {
                    choices.originals[photo] = printed
                    printed.memories = []
                }
                // Another shape with the same words, in the same place.
                if let ratio = swaps[photo] {
                    let original = printed
                    printed.id = photo + "*"
                    ratios[printed.id] = ratio
                    choices.originals[printed.id] = original
                }
                return printed
            })
        }
        let days = months.enumerated().map { index, shots in
            var section = day("month-\(index)", index, shots)
            // About the day for even months, about a place for the others.
            let text = String(repeating: "丙", count: notes[index] ?? 0)
            if !text.isEmpty, index.isMultiple(of: 2) { section.memories = [.init(text: text, isOwn: true)] }
            if !text.isEmpty, !index.isMultiple(of: 2) { section.placeNotes = [.init(placeName: "灯塔", text: text, isOwn: false)] }
            return section
        }
            + collections.enumerated().map { day("collection-\($0.offset)", 100 + $0.offset, $0.element) }
        var strings = MemoryBookTests.strings
        strings.photoCaption = { _, place in place ?? "" }
        let document = MemoryBookDocument(title: "我们的 2026", placeNames: ["青湾"], chapterMemories: intro > 0 ? [.init(text: String(repeating: "丁", count: intro), isOwn: true)] : summary.isEmpty ? [] : [.init(text: summary, isOwn: true, showsAuthor: false)], days: days)
        let input = MemoryBookLayout.Input(document: document, strings: strings, aspectRatios: ratios, coverPhotoID: "cover", madeWith: "", includesRouteMap: map)
        return MemoryBookLayout.albumPages(input, weights: weights, choices: choices, metrics: metrics, measure: AlbumPageLayoutTests.measure)
    }

    /// Nothing lost, twice, outside the paper, overlapping or on a blank
    /// page; nothing cropped but a photo that fills its page.
    private func check(_ pages: [MemoryBookPage], _ sections: [[Shot]], metrics m: MemoryBookLayoutMetrics = AlbumPageLayoutTests.a5, _ note: String = "", line: UInt = #line) {
        let shots = sections.flatMap { $0 }
        XCTAssertEqual(Set(pages.dropFirst().flatMap(\.photoIDs)).count, shots.count, note, line: line)
        XCTAssertEqual(pages.dropFirst().flatMap(\.photoIDs).count, shots.count, note, line: line)
        let text = pages.map(\.text).joined()
        XCTAssertEqual(text.filter { $0 == "甲" }.count, shots.reduce(0) { $0 + $1.own }, note, line: line)
        XCTAssertEqual(text.filter { $0 == "乙" }.count, shots.reduce(0) { $0 + $1.theirs }, note, line: line)
        for (number, page) in pages.enumerated() {
            XCTAssertFalse(page.pieces.isEmpty, "\(note) blank page \(number)", line: line)
            let paper = MemoryBookRect(x: 0, y: 0, width: m.pageWidth, height: m.pageHeight)
            for (i, piece) in page.pieces.enumerated() {
                XCTAssertTrue(piece.frame.width > 0 && piece.frame.height > 0 && paper.contains(piece.frame), "\(note) \(number) \(piece)", line: line)
                if piece.frame != paper { XCTAssertLessThanOrEqual(piece.frame.maxY, m.margin + m.contentHeight + 0.01, "\(note) footer \(number)", line: line) }
                XCTAssertFalse(page.pieces.dropFirst(i + 1).contains { $0.frame.intersects(piece.frame) }, "\(note) overlap \(number)", line: line)
                switch piece.content {
                case let .photo(_, fills): if number > 0 { XCTAssertEqual(fills, piece.frame == paper, line: line) }
                default: XCTAssertTrue(piece.frame.x >= page.contentX - 0.01 && piece.frame.maxX <= page.contentX + page.contentWidth + 0.01, line: line)
                }
            }
        }
    }

    private func openings(_ pages: [MemoryBookPage], _ count: Int) -> [Int] {
        (0..<count).compactMap { month in pages.firstIndex { $0.text.contains("Day \(month)\n") || $0.text.hasSuffix("Day \(month)") } }
    }

    func testAnyMixOfPhotosAndWordsKeepsEverythingOnEveryPaperSize() {
        var random = SplitMix(seed: 7)
        let ratios = [0.2, 0.5, 0.56, 0.67, 0.75, 0.95, 1, 1.33, 1.5, 1.78, 5]
        let lengths = [0, 0, 0, 0, 0, 0, 0, 12, 40, 90, 200, 420, 1300]
        for round in 0..<240 {
            let sections = (0..<Int.random(in: 1...4, using: &random)).map { _ in
                (0..<Int.random(in: 1...12, using: &random)).map { _ in
                    Shot(ratio: ratios.randomElement(using: &random)!, own: lengths.randomElement(using: &random)!, theirs: lengths.randomElement(using: &random)!,
                         place: ["青湾", "雾山", nil].randomElement(using: &random)!, both: Int.random(in: 0..<6, using: &random) == 0)
                }
            }
            let metrics = [AlbumPageLayoutTests.a5, .a4, AlbumPageLayoutTests.letter][round % 3]
            let pages = book(sections, map: round % 2 == 0, summary: round % 5 == 0 ? "" : "一句话\n\n国家：1", whole: round % 4 == 0, metrics: metrics)
            check(pages, sections, metrics: metrics, "round \(round)")
        }
    }

    func testEveryMonthOpensOnTheLeftWithAndWithoutFootprints() {
        let months: [[Shot]] = [[Shot(own: 9)], [Shot(), Shot(), Shot(), Shot(), Shot(), Shot()], [Shot(ratio: 0.7, own: 20, theirs: 20), Shot()],
                                [Shot(own: 900), Shot()], [Shot(own: 2600), Shot(), Shot()], [Shot(), Shot(own: 1500), Shot(ratio: 0.6)], [Shot(both: true)]]
        for (map, summary) in [(true, "一\n\n二"), (false, "一\n\n二"), (false, "一"), (false, "")] {
            let pages = book(months, map: map, summary: summary)
            let starts = openings(pages, months.count)
            XCTAssertEqual(starts.count, months.count)
            for start in starts { XCTAssertFalse(start.isMultiple(of: 2), "\(map) \(summary) \(starts)") }
            check(pages, months)
        }
    }

    func testTheMeaningfulPhotoIsTheLargest() throws {
        for ratio in [0.6, 0.75, 1, 1.33, 1.6] {
            for others in 1...6 {
                var month = (0..<others).map { Shot(ratio: $0.isMultiple(of: 2) ? 1.5 : 0.7) }
                month.insert(Shot(ratio: ratio, own: 10, theirs: 10), at: others / 2)
                for whole in [true, false] {
                    let frames = book([month], whole: whole).dropFirst().flatMap(\.pieces).compactMap { piece -> (String, Double)? in
                        if case let .photo(id, _) = piece.content { return (id, piece.frame.width * piece.frame.height) }
                        return nil
                    }
                    XCTAssertEqual(frames.max { $0.1 < $1.1 }?.0, "month-0/\(others / 2)", "\(ratio) \(others) \(whole)")
                }
            }
        }
    }

    func testSixKindsOfMonth() throws {
        let paper = MemoryBookRect(x: 0, y: 0, width: AlbumPageLayoutTests.a5.pageWidth, height: AlbumPageLayoutTests.a5.pageHeight)
        func month(_ shots: [Shot], whole: Bool = false) -> [MemoryBookPage] { Array(book([shots], whole: whole).dropFirst(3)) }
        // Both wrote, upright: the whole right page, unless a face would be cut.
        let upright = [Shot(ratio: 0.67, own: 20, theirs: 20), Shot(), Shot()]
        XCTAssertEqual(month(upright).map(\.photoIDs), [["month-0/1", "month-0/2"], ["month-0/0"]])
        XCTAssertEqual(month(upright)[1].pieces[0].frame, paper)
        XCTAssertEqual(month(upright)[1].footer.left, "")
        XCTAssertNotEqual(month(upright, whole: true)[1].pieces[0].frame, paper)
        // Both wrote, sideways: across the page, the others opposite.
        let across = month([Shot(own: 20, theirs: 20), Shot(), Shot(), Shot(), Shot()])
        XCTAssertEqual(across.map(\.photoIDs.count), [1, 4])
        XCTAssertEqual(across[0].pieces[0].frame, MemoryBookRect(x: 0, y: 0, width: paper.width, height: paper.width / 1.5))
        // Long words face their photo; the other photos share the next spread.
        let long = month([Shot(), Shot(own: 700), Shot(), Shot(), Shot()])
        XCTAssertEqual(long.map(\.photoIDs), [[], ["month-0/1"], ["month-0/0", "month-0/2"], ["month-0/3", "month-0/4"]])
        // One photo: words left, photo right.
        XCTAssertEqual(month([Shot(own: 20)]).map(\.photoIDs), [[], ["month-0/0"]])
        // Two quiet months share a spread; a collection never does.
        let quiet: [[Shot]] = [[Shot(), Shot()], [Shot(ratio: 0.7, theirs: 12)]]
        XCTAssertEqual(openings(book(quiet), 2), [3, 4])
        XCTAssertEqual(book([quiet[0]], collections: [quiet[1]]).count, 7)
    }

    func testSameDayAndPlaceIsWrittenOnceAndEmptyCaptionsLeaveNothing() {
        let month = [Shot(own: 5), Shot(ratio: 0.7), Shot(ratio: 0.7)]
        XCTAssertEqual(book([month]).last?.text.components(separatedBy: "青湾").count, 2)
        let blank = book([[Shot(place: nil), Shot(place: nil), Shot(place: nil)]]).last?.pieces ?? []
        XCTAssertFalse(blank.contains { if case .text = $0.content { return true }; return false })
    }

    func testEveryLayoutOfEveryPageKeepsItsContentAndLeavesTheOthersAlone() throws {
        let months: [[Shot]] = [
            [Shot(ratio: 0.67, own: 20, theirs: 20), Shot(), Shot()], [Shot(own: 20, theirs: 20), Shot(), Shot(ratio: 0.7), Shot(), Shot()],
            [Shot(), Shot(own: 1500), Shot(), Shot()], [Shot(own: 9)], [Shot(), Shot()], [Shot(ratio: 0.7)], [Shot(ratio: 0.7, own: 30), Shot(), Shot(), Shot()],
        ]
        for metrics in [AlbumPageLayoutTests.a5, .a4, AlbumPageLayoutTests.letter] {
            let automatic = book(months, metrics: metrics)
            XCTAssertTrue(automatic.prefix(3).allSatisfy { $0.album == nil })
            let infos = automatic.compactMap(\.album)
            XCTAssertEqual(infos.count, automatic.count - 3)
            XCTAssertEqual(Set(infos.map(\.key)).count, infos.count)
            XCTAssertGreaterThan(infos.filter { $0.layouts.count > 1 }.count, infos.count / 2)
            for (index, page) in automatic.enumerated() {
                guard let info = page.album else { continue }
                XCTAssertTrue((1...4).contains(info.layouts.count))
                XCTAssertEqual(info.layouts.first, page)
                for layout in 1..<max(1, info.layouts.count) {
                    var edited = book(months, metrics: metrics, layouts: [info.key: layout])
                    check(edited, months, metrics: metrics, "\(info.key) \(layout)")
                    XCTAssertEqual(edited[index].album?.layout, layout)
                    XCTAssertNotEqual(edited[index].pieces, page.pieces)
                    XCTAssertEqual(edited[index], info.layouts[layout])
                    edited[index] = page
                    XCTAssertEqual(edited, automatic)
                }
            }
            // A layout that is not offered, or a page that is gone, changes nothing.
            XCTAssertEqual(book(months, metrics: metrics, layouts: [infos[0].key: 9, "gone": 1]), automatic)
        }
    }

    func testAPageWithoutWordsKeepsItsPhotosAndTheOtherPages() throws {
        let months: [[Shot]] = [[Shot(own: 20, theirs: 20), Shot(own: 8), Shot(theirs: 9)], [Shot(own: 9)], [Shot(own: 1500), Shot(), Shot()], [Shot(own: 3)]]
        let automatic = book(months)
        let page = try XCTUnwrap(automatic[4].album)
        XCTAssertEqual(page.photoIDs, ["month-0/1", "month-0/2"])
        let quiet = book(months, wordless: Set(page.photoIDs))
        XCTAssertEqual(quiet.map(\.photoIDs), automatic.map(\.photoIDs))
        XCTAssertEqual(quiet[4].text.filter { "甲乙".contains($0) }.count, 0)
        XCTAssertTrue(quiet[4].text.contains("青湾"))
        for index in automatic.indices where index != 4 { XCTAssertEqual(quiet[index], automatic[index]) }
        // The photo both wrote about stays the largest without its words.
        XCTAssertEqual(book(months, wordless: ["month-0/0"])[3].photoIDs, ["month-0/0"])
        // Words over several pages go together; the next month still opens on the left.
        var bare = months
        bare[2][0].own = 0
        let short = book(months, wordless: ["month-2/0"])
        check(short, bare)
        XCTAssertTrue(openings(short, 4).allSatisfy { !$0.isMultiple(of: 2) })
    }

    func testASwapOfAnotherShapeLeavesTheOtherPagesAlone() {
        var random = SplitMix(seed: 11)
        let ratios = [0.56, 0.67, 0.75, 1, 1.33, 1.5, 1.78], lengths = [0, 0, 0, 12, 40, 90, 200, 700]
        var moved: [String] = []
        for round in 0..<250 {
            let months = (0..<3).map { _ in
                (0..<Int.random(in: 1...7, using: &random)).map { _ in
                    Shot(ratio: ratios.randomElement(using: &random)!, own: lengths.randomElement(using: &random)!, theirs: lengths.randomElement(using: &random)!,
                         both: Int.random(in: 0..<5, using: &random) == 0)
                }
            }
            let month = Int.random(in: 0..<3, using: &random), index = Int.random(in: 0..<months[month].count, using: &random)
            let id = "month-\(month)/\(index)", ratio = months[month][index].ratio < 1 ? 1.5 : 0.7
            let before = book(months), after = book(months, swaps: [id: ratio])
            check(after, months, "round \(round)")
            let same = before.count == after.count && zip(before, after).allSatisfy { old, new in
                old.photoIDs == new.photoIDs.map { $0 == id + "*" ? id : $0 } && (new.photoIDs.contains(id + "*") || old == new)
            }
            if !same { moved.append("\(round): \(months[month][index]) of \(months[month].count) to \(ratio)") }
        }
        XCTAssertEqual(moved, [])
    }

    func testWordsAboutADayAreAllPrintedWithOrWithoutPhotos() {
        var random = SplitMix(seed: 23)
        let ratios = [0.56, 0.75, 1, 1.33, 1.78], lengths = [0, 0, 0, 12, 90, 420, 1300], days = [0, 8, 40, 150, 600, 1500, 4000]
        for round in 0..<120 {
            var notes: [Int: Int] = [:]
            let months = (0..<4).map { month -> [Shot] in
                let count = Int.random(in: 0...6, using: &random)
                notes[month] = count == 0 ? days.dropFirst().randomElement(using: &random)! : days.randomElement(using: &random)!
                return (0..<count).map { _ in
                    Shot(ratio: ratios.randomElement(using: &random)!, own: lengths.randomElement(using: &random)!, theirs: lengths.randomElement(using: &random)!)
                }
            }
            let metrics = [AlbumPageLayoutTests.a5, .a4, AlbumPageLayoutTests.letter][round % 3], intro = [0, 9, 200, 700, 3000][round % 5]
            let pages = book(months, map: round % 2 == 0, summary: round % 4 < 2 ? "一句话" : "", metrics: metrics, notes: notes, intro: intro), note = "round \(round) \(months.map(\.count)) \(notes)"
            check(pages, months, metrics: metrics, note)
            XCTAssertEqual(pages.map(\.text).joined().filter { $0 == "丙" }.count, notes.values.reduce(0, +), note)
            XCTAssertEqual(pages.map(\.text).joined().filter { $0 == "丁" }.count, intro, note)
            let starts = openings(pages, 4)
            XCTAssertEqual(starts.count, 4, note)
            // Only the second of two small days starts on the right.
            for (month, start) in starts.enumerated() where start.isMultiple(of: 2) {
                XCTAssertTrue(months[month].count <= 2 && (month == 0 ? start == 2 : months[month - 1].count <= 2), note)
            }
        }
    }

    func testADayWithWordsOpensOnTheLeft() {
        for count in [8, 150, 600, 4000] {
            for shots in [[], [Shot(both: true)], [Shot(own: 20), Shot(), Shot(), Shot()]] as [[Shot]] {
                let months = [[Shot(both: true)], shots, [Shot(both: true)]], pages = book(months, notes: [1: count])
                let starts = openings(pages, 3)
                XCTAssertEqual(starts.filter { !$0.isMultiple(of: 2) }.count, 3, "\(count) \(shots.count) \(starts)")
                // The words come before the photos.
                let day = pages[starts[1]..<starts[2]].flatMap(\.pieces)
                let words = day.firstIndex { if case let .text(text) = $0.content { text.string.contains("丙") } else { false } }
                let picture = day.firstIndex { if case .photo = $0.content { true } else { false } }
                if let words, let picture, count != 8, count != 150 { XCTAssertLessThan(words, picture) }
                XCTAssertNotNil(words)
            }
        }
    }

    /// Without a map, a line about the chapter is not cut in two for the sake
    /// of filling two pages.
    func testAFewWordsAboutTheChapterStandAboveItsFirstDay() throws {
        let big = [Shot(own: 20, theirs: 20), Shot(), Shot(), Shot()]
        let firsts: [([Shot], Int)] = [([Shot()], 0), ([Shot(own: 20)], 0), ([Shot(both: true)], 0), ([Shot(ratio: 0.7, own: 300)], 0), (big, 0), (big, 40), (big, 900), ([], 40), ([], 900)]
        for (first, note) in firsts {
            for metrics in [AlbumPageLayoutTests.a5, .a4, AlbumPageLayoutTests.letter] {
                let days = [first, big], pages = book(days, map: false, metrics: metrics, notes: [0: note], intro: 12), starts = openings(pages, 2)
                check(pages, days, metrics: metrics)
                let words = pages[1].pieces.map { piece -> String in if case let .text(text) = piece.content { return text.string } else { return "" } }
                let intro = try XCTUnwrap(words.firstIndex { $0.contains(String(repeating: "丁", count: 12)) }, "\(first.count) \(note)")
                XCTAssertLessThan(intro, try XCTUnwrap(words.firstIndex { $0.contains("Day 0") }))
                XCTAssertEqual(starts.first, 1)
                XCTAssertEqual(starts.filter { !$0.isMultiple(of: 2) }.count, 2, "\(starts)")
            }
        }
        // Beside a map, and when there is more to read, they have their own pages.
        XCTAssertEqual(openings(book([big], intro: 12), 1), [3])
        XCTAssertEqual(openings(book([big], map: false, intro: 700), 1), [3])
    }

    func testAMapWithoutWordsLeavesEveryDayOnTheLeft() throws {
        func map(_ pages: [MemoryBookPage]) -> Int? { pages.firstIndex { $0.pieces.contains { $0.content == .routeMap } } }
        let big = [Shot(own: 20, theirs: 20), Shot(), Shot(), Shot(), Shot()]
        // A large first day: the map closes the book.
        for (days, notes) in [([big, big], [:]), ([big, []], [1: 40]), ([[], big], [0: 900]), ([[Shot(both: true)]], [0: 4000])] as [([[Shot]], [Int: Int])] {
            let pages = book(days, summary: "", notes: notes), starts = openings(pages, days.count)
            check(pages, days)
            XCTAssertEqual(starts.count, days.count)
            for start in starts { XCTAssertFalse(start.isMultiple(of: 2), "\(starts)") }
            XCTAssertEqual(map(pages), pages.count - 1)
        }
        // A small one faces it, and the days after it open on the left.
        for (days, notes) in [([[Shot()], big, big], [:]), ([[], [Shot()], big], [0: 40]), ([[Shot()], [Shot()], [Shot()]], [:])] as [([[Shot]], [Int: Int])] {
            let pages = book(days, summary: "", notes: notes), starts = openings(pages, days.count)
            check(pages, days)
            XCTAssertEqual(map(pages), 1)
            XCTAssertEqual(Array(starts.prefix(2)), [2, 3])
        }
    }

    func testThePageBeingChangedIsFoundAgain() throws {
        // Words over a page: without them the photo's second page is gone.
        let months: [[Shot]] = [[Shot(own: 1500), Shot(), Shot()], [Shot(own: 1500)]]
        let long = book(months), short = book(months, wordless: ["month-0/0"])
        let picture = try XCTUnwrap(long.first { $0.photoIDs == ["month-0/0"] }?.album)
        XCTAssertFalse(short.contains { $0.album?.key == picture.key })
        let found = try XCTUnwrap(picture.index(in: short))
        XCTAssertTrue(short[found].album?.photoIDs.contains("month-0/0") ?? false)
        // A page after it moves forward and is still the same page.
        let next = try XCTUnwrap(long.last?.album), moved = try XCTUnwrap(next.index(in: short))
        XCTAssertEqual(short[moved].album?.key, next.key)
        XCTAssertLessThan(moved, long.count - 1)
        // A swapped photo is found under the one it stands for.
        let page = try XCTUnwrap(book([[Shot(ratio: 0.7), Shot(), Shot()]]).first { $0.photoIDs.contains("month-0/1") }?.album)
        let swapped = book([[Shot(ratio: 0.7), Shot(own: 1500), Shot()]], swaps: ["month-0/1": 0.6])
        let index = try XCTUnwrap(page.index(in: swapped))
        XCTAssertTrue(swapped[index].album?.originals.values.contains("month-0/1") ?? false)
        XCTAssertNil(picture.index(in: book([[Shot()]]).filter { $0.album == nil }))
    }

    func testAPageIsFilledOnlyWhenNoKnownFaceIsCut() {
        let page = CoverCrop.Size(width: 419.53, height: 595.28), photo = CoverCrop.Size(width: 0.85, height: 1)
        func face(_ x: Double) -> CoverCrop.Rect { CoverCrop.Rect(x: x, y: 0.3, width: 0.1, height: 0.1) }
        XCTAssertFalse(CoverCrop.cutsFace([], imageSize: photo, boxSize: page))
        XCTAssertFalse(CoverCrop.cutsFace([face(0)], imageSize: photo, boxSize: page))
        XCTAssertFalse(CoverCrop.cutsFace([face(0.2), face(0.7)], imageSize: photo, boxSize: page))
        XCTAssertTrue(CoverCrop.cutsFace([face(0), face(0.9)], imageSize: photo, boxSize: page))
    }

    func testAThousandPhotosWithWords() {
        let month = (0..<84).map { Shot(ratio: $0 % 3 == 0 ? 0.7 : 1.5, own: $0 % 7 * 30, theirs: $0 % 11) }
        let start = ContinuousClock.now
        let pages = book(Array(repeating: month, count: 12))
        print("1,008 photos on \(pages.count) pages: \(start.duration(to: .now))")
        check(pages, Array(repeating: month, count: 12))
    }
}

private struct SplitMix: RandomNumberGenerator {
    var seed: UInt64
    mutating func next() -> UInt64 {
        seed &+= 0x9E37_79B9_7F4A_7C15
        var z = seed
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
