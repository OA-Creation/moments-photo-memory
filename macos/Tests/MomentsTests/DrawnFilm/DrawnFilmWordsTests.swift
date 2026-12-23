import MomentsCore
import XCTest
@testable import Moments

final class DrawnFilmWordsTests: XCTestCase {
    func testTheVideoCarriesTheChaptersNameWithoutPathCharacters() throws {
        let file: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
        try Data().write(to: file)
        let named: URL = try DrawnFilmWords.named(file, title: "海边/三天:夏")
        defer { try? FileManager.default.removeItem(at: named.deletingLastPathComponent()) }
        XCTAssertEqual(named.lastPathComponent, "海边-三天-夏.mp4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: named.path))
    }

    func testEveryLookThatCanBeDrawnHasAName() {
        XCTAssertEqual(DrawnFilmWords.styles.map(\.id), DrawnFilm.styles)
    }
}
