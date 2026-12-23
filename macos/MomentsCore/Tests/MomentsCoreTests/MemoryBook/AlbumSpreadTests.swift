import XCTest
@testable import MomentsCore

final class AlbumSpreadTests: XCTestCase {
    func testEveryPageLiesOpenOnce() {
        XCTAssertEqual(AlbumSpread.all(pageCount: 0), [])
        XCTAssertEqual(AlbumSpread.all(pageCount: 1).map(\.pages), [[0]])
        XCTAssertEqual(AlbumSpread.all(pageCount: 4).map(\.pages), [[0], [1, 2], [3]])
        for count in 1...30 {
            let spreads = AlbumSpread.all(pageCount: count)
            XCTAssertEqual(spreads.flatMap(\.pages), Array(0..<count))
            XCTAssertEqual(spreads.map(\.id), Array(spreads.indices))
            XCTAssertTrue(spreads.allSatisfy { ($0.left ?? 1) % 2 == 1 && ($0.right ?? 0) % 2 == 0 })
        }
    }
}
