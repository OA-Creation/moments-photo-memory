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
            let book = pages(prefix + [[0.6, 1.6], [1.4]])
            XCTAssertFalse(book.count.isMultiple(of: 2))
            XCTAssertEqual(book.suffix(2).map { $0.photoIDs.count }, [2, 1])
            XCTAssertTrue(book[book.count - 2].text.contains("Day \(prefix.count)"))
            XCTAssertTrue(book.last!.text.contains("Day \(prefix.count + 1)"))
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
