import Foundation
import XCTest
@testable import MomentsCore

final class AlbumPageLayoutTests: XCTestCase {
    /// About the app's fonts: a Chinese character is as wide as it is tall.
    static let measure: MemoryBookLayout.Measure = { text, width in
        let sizes: [MemoryBookTextStyle: Double] = [.coverTitle: 28, .coverDetail: 10, .coverNames: 14, .dayHeading: 18, .body: 10.5, .comment: 9.5]
        let size = sizes[text.style] ?? 9
        let perLine = max(1, (width / size).rounded(.down))
        var lines = 0.0
        for line in text.string.utf8.split(separator: 10, omittingEmptySubsequences: false) {
            let plain = line.reduce(0) { (count: Int, byte: UInt8) -> Int in byte < 128 ? count + 1 : count }
            let ems = Double(plain) * 0.5 + Double(line.count - plain) / 3
            lines += max(1, (ems / perLine).rounded(.up))
        }
        return (lines * (size * 1.3 + 3)).rounded(.up) + 1
    }

    static let a5: MemoryBookLayoutMetrics = {
        var m = MemoryBookLayoutMetrics()
        m.pageWidth = 419.53; m.pageHeight = 595.28; m.horizontalMargin = 36; m.margin = 40
        m.mirrorGutter = 8; m.footerHeight = 20; m.blockSpacing = 11; m.innerSpacing = 5; m.columnGap = 14; m.commentIndent = 12
        return m
    }()
    static let letter: MemoryBookLayoutMetrics = {
        var m = MemoryBookLayoutMetrics()
        m.pageWidth = 612; m.pageHeight = 792; m.margin = 54
        return m
    }()

    private func layout(_ ratios: [Double], metrics: MemoryBookLayoutMetrics = a5) -> AlbumPageLayout {
        let ids = ratios.indices.map(String.init)
        let input = MemoryBookLayout.Input(document: MemoryBookDocument(title: "Test", days: []), strings: MemoryBookTests.strings,
                                           aspectRatios: Dictionary(uniqueKeysWithValues: zip(ids, ratios)), madeWith: "")
        return AlbumPageLayout(input: input, m: metrics, measure: Self.measure)
    }

    private func photo(_ index: Int, words: Int = 0) -> MemoryBookPhoto {
        let memory = MemoryBookMemory(text: String(repeating: "忆", count: words), isOwn: true)
        return MemoryBookPhoto(id: String(index), placeName: "青湾 \(index)", memories: words > 0 ? [memory] : [])
    }

    private func frames(_ draft: AlbumPageLayout.Draft) -> [MemoryBookRect] {
        (draft.edge + draft.column).compactMap { if case .photo = $0.content { return $0.frame } else { return nil } }
    }

    func testLongWordsCrossPagesWithoutLossAndKeepTheName() {
        let page = layout([1])
        for words in ["甲乙丙丁戊。", "sea and wind "] {
            let text = String(repeating: words, count: 700)
            let blocks = MemoryBookLayout.noteBlocks(text, author: "Ada", isOwn: true, style: .body, x: 0, width: 339.53, measure: Self.measure)
            let pages = page.flow(blocks, first: 200, others: 495, gap: 5)
            XCTAssertGreaterThan(pages.count, 2)
            XCTAssertLessThanOrEqual(pages[0].height, 200)
            XCTAssertTrue(pages.allSatisfy { $0.height <= 495 && !$0.pieces.isEmpty })
            let texts = pages.flatMap(\.pieces).compactMap { piece -> MemoryBookText? in if case let .text(text) = piece.content { return text } else { return nil } }
            XCTAssertEqual(texts.map(\.string).joined(), text.trimmingCharacters(in: .whitespaces) + " — Ada")
            XCTAssertEqual(texts.flatMap(\.runs).filter { if case .author = $0 { return true } else { return false } }.map(\.string).joined(), " — Ada")
            // English breaks between words.
            if words.contains(" ") { XCTAssertTrue(texts.dropLast().allSatisfy { $0.string.hasSuffix(" ") }) }
        }
    }

    func testHalvesOfAPageKeepEveryPieceAndNeverLeaveALabelAlone() {
        let page = layout([1])
        let label = page.block(MemoryBookText([.plain("Label")], style: .sectionLabel))
        let line = page.block(MemoryBookText([.plain("One two three four")], style: .body))
        let three = page.flow([label, line, line], first: 495, others: 495, gap: 5)[0]
        XCTAssertEqual(page.halves(three).map(\.pieces.count), [2, 1])
        XCTAssertEqual(page.halves(three)[1].pieces[0].frame.y, 0)
        let words = page.halves(line).flatMap(\.pieces).compactMap { piece -> String? in if case let .text(text) = piece.content { return text.string } else { return nil } }
        XCTAssertEqual(words, ["One two ", "three four"])
    }

    /// A photo's one long paragraph starts under its day and place; it does
    /// not move whole to a page beside another photo.
    func testWordsNeverLeaveTheirLabelBehind() {
        let page = layout([1])
        for (count, first) in [(600, 420.0), (900, 420.0), (1_400, 420.0)] {
            let pages = page.flow(page.wordBlocks(photo(0, words: count)), first: first, others: 495, gap: 5)
            for parts in [pages, page.halves(pages[0])] {
                XCTAssertEqual(parts[0].pieces.count, 2, "\(count)")
                XCTAssertTrue(pages.allSatisfy { $0.height <= 495 })
            }
            let text = pages.flatMap(\.pieces).map { piece -> String in if case let .text(text) = piece.content { return text.string } else { return "" } }.joined()
            XCTAssertEqual(text.filter { $0 == "忆" }.count, count)
        }
    }

    func testSmallPhotosAreWholeAndWithinTheirLimitInUpToFourWays() {
        for metrics in [Self.a5, .a4, Self.letter] {
            for ratios in [[1.5], [0.7], [1.5, 0.7], [1, 1.5, 0.6], [1.5, 1.5, 1.5, 1.5], [0.6, 0.7, 0.8, 1.2]] {
                let layout = layout(ratios, metrics: metrics), limit = 20_000 * layout.unit * layout.unit
                let photos = ratios.indices.map { photo($0, words: $0 == 1 ? 30 : 0) }
                for (drafts, most) in [(layout.side(photos), Double.infinity), (layout.side(photos, limit: limit), limit + 0.01)] {
                    XCTAssertTrue((1...4).contains(drafts.count), "\(ratios)")
                    for frames in drafts.map(frames) {
                        XCTAssertEqual(frames.count, ratios.count)
                        for (frame, ratio) in zip(frames, ratios) {
                            XCTAssertEqual(frame.width / frame.height, ratio, accuracy: 0.001)
                            XCTAssertLessThanOrEqual(frame.width * frame.height, most)
                        }
                    }
                }
            }
        }
    }

    /// The words under a single photo start and end with the photo, or take
    /// the whole column when it is the main photo.
    func testWordsUnderASinglePhotoLineUpWithIt() {
        var narrowed = 0
        for ratio in [0.5, 0.56, 0.72, 0.8, 1.0, 1.33, 1.78, 3.0] {
            for length in stride(from: 0, through: 900, by: 15) {
                let layout = layout([ratio]), photo = photo(0, words: length), heading = layout.heading("六月", subtitle: nil, places: [])
                func words(_ draft: AlbumPageLayout.Draft) -> (photo: MemoryBookRect, words: [MemoryBookRect]) {
                    let frame = frames(draft)[0]
                    return (frame, draft.column.map(\.frame).filter { $0.y >= frame.maxY })
                }
                for draft in layout.side([photo]) + layout.side([photo], heading: heading) + layout.side([photo], isLight: true) {
                    let (frame, words) = words(draft)
                    XCTAssertTrue(words.allSatisfy { abs($0.x - frame.x) < 0.01 && abs($0.maxX - frame.maxX) < 0.01 }, "ratio \(ratio), \(length) characters: photo \(frame), words \(words)")
                    if !words.isEmpty { narrowed += 1 }
                }
                for draft in layout.hero(photo, heading: heading, isLarge: false) + layout.hero(photo, heading: nil, isLarge: true) {
                    let (frame, words) = words(draft)
                    XCTAssertTrue(words.allSatisfy { $0.x == 0 && abs($0.width - Self.a5.usableContentWidth) < 0.01 }, "ratio \(ratio), \(length) characters: photo \(frame), words \(words)")
                    XCTAssertEqual(frame.x, 0)
                }
            }
        }
        XCTAssertGreaterThan(narrowed, 0)
    }

    func testMainPhotoAcrossThePageOrWithinTheMargins() {
        let layout = layout([1.5, 0.7]), heading = layout.heading("六月", subtitle: nil, places: ["青湾"])
        let large = layout.hero(photo(0, words: 40), heading: heading, isLarge: true).map(frames)
        let middle = layout.hero(photo(0, words: 40), heading: heading, isLarge: false).map(frames)
        XCTAssertEqual(large.count, 3)
        XCTAssertEqual(large[0][0], MemoryBookRect(x: 0, y: 0, width: 419.53, height: 419.53 / 1.5))
        XCTAssertEqual(middle[0], large[1])
        XCTAssertEqual(layout.hero(photo(1), heading: heading, isLarge: true).count, 2)
        // Words too long for one page have no such page.
        XCTAssertTrue(layout.hero(photo(0, words: 2_000), heading: heading, isLarge: true).isEmpty)
        XCTAssertTrue(layout.side([photo(0, words: 2_000)]).isEmpty)
    }

    func testCoverShortensOnlyOversizedWords() {
        let huge = String(repeating: "Title ", count: 650)
        for (title, isWhole) in [("Our 2026", true), (huge, false)] {
            var strings = MemoryBookTests.strings
            strings.memoriesOf = title
            let input = MemoryBookLayout.Input(document: MemoryBookDocument(title: title, days: []), strings: strings, coverPhotoID: "0", madeWith: "")
            let cover = AlbumPageLayout(input: input, m: Self.a5, measure: Self.measure).cover()
            XCTAssertLessThanOrEqual(cover.column.last?.frame.maxY ?? .infinity, 535.28)
            XCTAssertEqual(cover.column.contains { if case let .text(text) = $0.content { return text.string == title } else { return false } }, isWhole)
        }
    }
}
