import Foundation
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class MemoryBookCommentFetchTests: XCTestCase {
    func testCommentsByMemoryFetchesOnlySelectedIDsInBoundedChunks() throws {
        let selected = Set((0..<401).map { "memory-\($0)" })
        var fetchedChunks: [[String]] = []
        let comments = try MemoryBookCollector.commentsByMemory(
            selected,
            fetch: { ids in
                fetchedChunks.append(ids.sorted())
                return ids.map { Comment(id: "comment-\($0)", memoryID: $0, text: "Selected \($0)") }
            }
        )

        XCTAssertEqual(fetchedChunks.map(\.count), [400, 1])
        XCTAssertEqual(fetchedChunks.flatMap { $0 }.count, selected.count)
        XCTAssertEqual(Set(comments.keys), selected)
        XCTAssertEqual(comments["memory-400"]?.first?.text, "Selected memory-400")
    }
}
