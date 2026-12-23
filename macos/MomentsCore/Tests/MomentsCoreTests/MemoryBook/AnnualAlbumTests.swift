import Foundation
import XCTest
@testable import MomentsCore

final class AnnualAlbumTests: XCTestCase {
    private func pages(_ ratios: [[Double]], memory: [MemoryBookMemory] = []) -> [MemoryBookPage] {
        var aspects = [String: Double]()
        let days = ratios.enumerated().map { month, values in
            let photos = values.enumerated().map { index, ratio in
                let id = "\(month)-\(index)"
                aspects[id] = ratio
                return MemoryBookPhoto(id: id, placeName: "Town \(index)", memories: memory)
            }
            return MemoryBookDay(id: "month-\(month)", number: month, photos: photos)
        }
        let book = MemoryBookDocument(title: "Test", days: days)
        let input = MemoryBookLayout.Input(document: book, strings: MemoryBookTests.strings, aspectRatios: aspects, madeWith: "")
        return MemoryBookLayout.annualPages(input, measure: MemoryBookTests.measure)
    }

    func testZeroThroughSevenAndEveryOrientationPreserveOrderAndBounds() {
        let m = MemoryBookLayoutMetrics.a4
        for n in 0...7 {
            for mask in 0..<(1 << n) {
                let ratios = (0..<n).map { mask & (1 << $0) == 0 ? 1.5 : 0.72 }
                let album = pages([ratios]).dropFirst()
                XCTAssertEqual(album.flatMap(\.photoIDs), (0..<n).map { "0-\($0)" })
                XCTAssertEqual(album.filter { $0.text.contains("Day 0") }.count, n == 0 ? 0 : 1)
                for page in album {
                    XCTAssertLessThanOrEqual(page.photoIDs.count, 3)
                    let bounds = MemoryBookRect(x: 0, y: 0, width: m.pageWidth, height: m.pageHeight)
                    for (i, piece) in page.pieces.enumerated() {
                        XCTAssertTrue(bounds.contains(piece.frame))
                        XCTAssertFalse(page.pieces.dropFirst(i + 1).contains { $0.frame.intersects(piece.frame) })
                    }
                }
            }
        }
    }

    func testLightMonthsFaceOneAnotherAfterCoverAndAfterLargerMonth() {
        for prefix in [[], [[1.5, 1.5, 1.5]], [[1.5, 0.72, 1.5]], [[0.7, 0.7, 1.5, 0.7]], [[0.7, 1.5, 0.7, 0.7]]] as [[[Double]]] {
            let book = pages(prefix + [[0.6, 0.8], [1.4]])
            XCTAssertFalse(book.count.isMultiple(of: 2))
            XCTAssertEqual(book.suffix(2).map { $0.photoIDs.count }, [2, 1])
            XCTAssertTrue(book[book.count - 2].text.contains("Day \(prefix.count)"))
            XCTAssertTrue(book.last!.text.contains("Day \(prefix.count + 1)"))
        }
    }

    func testFivePortraitsDoNotEndWithRepeatedPairs() {
        let album = pages([Array(repeating: 0.72, count: 5)])
        XCTAssertEqual(album.dropFirst(3).map { $0.photoIDs.count }, [1, 2, 1])
    }

    func testMixedPairsAlwaysUseSeparateSingles() {
        for months in [[[1.5, 0.75]], [[0.75, 1.5], [1.5]]] {
            XCTAssertEqual(pages(months).dropFirst().prefix(2).map(\.photoIDs), [["0-0"], ["0-1"]])
        }
    }

    private func a5(_ months: [[MemoryBookPhoto]], summary: String = "") -> [MemoryBookPage] {
        var m = MemoryBookLayoutMetrics()
        m.pageWidth = 419.53; m.pageHeight = 595.28; m.horizontalMargin = 36; m.margin = 40
        m.mirrorGutter = 8; m.footerHeight = 20; m.blockSpacing = 11; m.innerSpacing = 5
        let days = months.enumerated().map { MemoryBookDay(id: "month-\($0.offset)", number: $0.offset, photos: $0.element) }
        let book = MemoryBookDocument(title: "Test", chapterMemories: summary.isEmpty ? [] : [.init(text: summary, isOwn: true)], days: days)
        let input = MemoryBookLayout.Input(document: book, strings: MemoryBookTests.strings,
                                           aspectRatios: Dictionary(uniqueKeysWithValues: book.photos.map { ($0.id, 1.5) }),
                                           coverPhotoID: "cover", madeWith: "")
        return MemoryBookLayout.annualPages(input, metrics: m) { text, width in
            let size: Double = text.style == .coverTitle ? 30 : 11
            return ceil(Double(text.string.count) / floor(width / size)) * (size + 4)
        }
    }

    func testAnnualBoundsGuardAlsoFitsOversizedCoverAndHeadings() {
        let huge = String(repeating: "Title ", count: 650)
        var strings = MemoryBookTests.strings
        strings.memoriesOf = huge
        strings.dayHeading = { _, _ in huge }
        let day = MemoryBookDay(id: "month-4", number: 4, photos: [.init(id: "photo")])
        let book = MemoryBookDocument(title: huge, chapterMemories: [.init(text: huge, isOwn: true)], days: [day])
        let input = MemoryBookLayout.Input(document: book, strings: strings, coverPhotoID: "cover", madeWith: "")
        let album = MemoryBookLayout.annualPages(input, measure: MemoryBookTests.measure)
        XCTAssertEqual(album.flatMap(\.photoIDs), ["cover", "photo"])
        XCTAssertTrue(album[0].text.contains("…"))
        for page in album {
            let bounds = MemoryBookRect(x: page.contentX, y: 56, width: page.contentWidth, height: MemoryBookLayoutMetrics.a4.contentHeight)
            for piece in page.pieces {
                XCTAssertTrue(bounds.contains(piece.frame), "\(piece.frame)")
                XCTAssertGreaterThan(piece.frame.height, 0)
                XCTAssertGreaterThan(piece.frame.width, 0)
            }
        }
    }

    func testLongPlacesKeepPictureAndEntireCaptionInBounds() {
        for length in [750, 2000] {
            let name = String(repeating: "城", count: length)
            let album = a5([[.init(id: "one", placeName: name)]]).dropFirst()
            XCTAssertEqual(album.flatMap(\.photoIDs), ["one"])
            let captions = album.flatMap(\.pieces).compactMap { piece -> String? in
                if case let .text(text) = piece.content, text.style == .albumCaption { return text.string }
                return nil
            }
            XCTAssertEqual(captions.joined(), name)
            for page in album {
                let bounds = MemoryBookRect(x: page.contentX, y: 40, width: page.contentWidth, height: 495.28)
                for piece in page.pieces { XCTAssertTrue(bounds.contains(piece.frame), "\(piece.frame)") }
            }
        }
    }

    func testLightSpreadAccountsForWritingAndMaplessFrontMatter() throws {
        let a = MemoryBookPhoto(id: "a", memories: [.init(text: String(repeating: "忆", count: 150), isOwn: true)])
        let b = MemoryBookPhoto(id: "b"), c = MemoryBookPhoto(id: "c")
        for album in [a5([[a, b], [c]]), a5([[b], [c]], summary: String(repeating: "迹", count: 472))] {
            let left = try XCTUnwrap(album.firstIndex { $0.text.contains("Day 0") })
            XCTAssertFalse(left.isMultiple(of: 2))
            XCTAssertTrue(album[left + 1].text.contains("Day 1"))
            XCTAssertEqual(album[left + 1].photoIDs, ["c"])
        }
    }

    func testOpeningBleedStackColumnsAndTriptych() throws {
        let m = MemoryBookLayoutMetrics.a4
        let book = pages([[0.7, 1.5, 1.5, 1.5]])
        XCTAssertEqual(book.map { $0.photoIDs.count }, [0, 0, 1, 3])
        XCTAssertTrue(book[1].text.contains("Town 0 · Town 1 · Town 2 · Town 3"))
        XCTAssertEqual(book[2].pieces.first?.frame, MemoryBookRect(x: 0, y: 0, width: m.pageWidth, height: m.pageHeight))
        XCTAssertTrue(book[2].text.isEmpty)
        for ratios in [[1.2, 1.7], [0.6, 0.8], [1.6, 1.2, 1.5]] {
            let page = try XCTUnwrap(pages([ratios]).last)
            let frames = page.pieces.compactMap { piece -> MemoryBookRect? in
                if case .photo = piece.content { return piece.frame }
                return nil
            }
            XCTAssertEqual(frames.count, ratios.count)
            if ratios.count == 3 {
                XCTAssertEqual(frames[0].x, frames[1].x)
                XCTAssertEqual(frames[0].maxX, frames[2].maxX, accuracy: 0.001)
            } else if ratios[0] < 1 {
                XCTAssertEqual(frames[0].y, frames[1].y)
                XCTAssertEqual(frames[0].maxY, frames[1].maxY)
            } else {
                XCTAssertEqual(frames[0].x, frames[1].x)
                XCTAssertEqual(frames[0].maxX, frames[1].maxX)
            }
        }
    }

    /// The words under a single photo start and end with the photo, or take
    /// the whole column when the photo is too narrow to read under.
    func testWordsUnderASinglePhotoLineUpWithIt() {
        var narrowed = 0
        for ratio in [0.5, 0.56, 0.72, 0.8, 1.0, 1.33, 1.78, 3.0] {
            for length in stride(from: 0, through: 900, by: 15) {
                let memory = MemoryBookMemory(text: String(repeating: "忆", count: length), isOwn: true)
                for page in pages([[ratio]], memory: length == 0 ? [] : [memory]).dropFirst() {
                    guard let photo = page.pieces.first(where: { if case .photo = $0.content { true } else { false } })?.frame else { continue }
                    let words = page.pieces.filter { $0.frame.y >= photo.maxY }.map(\.frame)
                    let wholeColumn = words.allSatisfy { $0.x == page.contentX && $0.width == page.contentWidth }
                    if !wholeColumn { narrowed += 1 }
                    let underPhoto = words.allSatisfy { abs($0.x - photo.x) < 0.01 && abs($0.maxX - photo.maxX) < 0.01 }
                    XCTAssertTrue(wholeColumn || underPhoto, "ratio \(ratio), \(length) characters: photo \(photo), words \(words)")
                }
            }
        }
        XCTAssertGreaterThan(narrowed, 0)
    }

    func testOversizedMemoryAndReplyContinueWithoutLoss() {
        let memory = MemoryBookMemory(text: String(repeating: "甲", count: 5000), isOwn: true,
                                      comments: [.init(text: String(repeating: "乙", count: 6000), isOwn: false)])
        let album = pages([[0.72]], memory: [memory])
        let all = album.map(\.text).joined()
        XCTAssertEqual(all.filter { $0 == "甲" }.count, 5000)
        XCTAssertEqual(all.filter { $0 == "乙" }.count, 6000)
        XCTAssertTrue(album.flatMap(\.pieces).allSatisfy { $0.frame.maxY < 800 })
    }

    func testCaptionUsesCaptureDayAndAvailableChineseName() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-04-20T18:15:00Z"))
        for (alternative, expected) in [("苏州", "苏州"), ("", "Suzhou"), ("Soochow", "Suzhou")] {
            let place = AnnualAlbum.place(" Suzhou ", alternative: alternative)
            XCTAssertEqual(AnnualAlbum.caption(date: date, timeZone: zone, placeName: place, locale: Locale(identifier: "zh-Hans")),
                           "4 月 21 日 · \(expected)")
        }
        XCTAssertEqual(AnnualAlbum.place("苏州", alternative: "Suzhou"), "苏州")
        XCTAssertEqual(AnnualAlbum.caption(date: date, timeZone: zone, placeName: nil, locale: Locale(identifier: "en_US")), "Apr 21")
    }
}
