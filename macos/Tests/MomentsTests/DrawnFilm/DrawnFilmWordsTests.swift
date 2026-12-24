import MomentsCore
import XCTest
@testable import Moments

final class DrawnFilmWordsTests: XCTestCase {
    func testEveryLookThatCanBeDrawnHasAName() {
        XCTAssertEqual(DrawnFilmWords.styles.map(\.id), DrawnFilm.styles)
    }
}
