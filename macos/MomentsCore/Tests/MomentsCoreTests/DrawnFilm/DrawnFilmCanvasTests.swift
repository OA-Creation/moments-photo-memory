import Foundation
import XCTest
@testable import MomentsCore

final class DrawnFilmCanvasTests: XCTestCase {
    func testThePageMayLoadNothing() {
        let page = DrawnFilmCanvas.html(nonce: "abc")
        XCTAssertTrue(page.contains("content=\"default-src 'none'; script-src 'nonce-abc'; worker-src blob:; img-src data:; base-uri 'none'; form-action 'none'\""))
        XCTAssertFalse(DrawnFilmCanvas.policy(nonce: "abc").contains("unsafe"))
        XCTAssertFalse(page.contains("http:") || page.contains("https:"))
        // Another page, another nonce: one that leaked is worth nothing.
        XCTAssertNotEqual(DrawnFilmCanvas.html(), DrawnFilmCanvas.html())
    }

    func testNothingInTheScriptsClosesTheirTag() {
        XCTAssertEqual(DrawnFilmCanvas.html().components(separatedBy: "</script").count, 2)
        XCTAssertFalse(DrawnFilmCanvas.html().contains("<!--"))
    }
}
