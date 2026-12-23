import Foundation
import XCTest
@testable import MomentsCore

final class DrawnFilmPageTests: XCTestCase {
    func testThePageMayLoadNothing() {
        let page = DrawnFilmPage.html(nonce: "abc")
        XCTAssertTrue(page.contains("content=\"default-src 'none'; script-src 'nonce-abc'; worker-src blob:; img-src data:; base-uri 'none'; form-action 'none'\""))
        XCTAssertFalse(DrawnFilmPage.policy(nonce: "abc").contains("unsafe"))
        XCTAssertFalse(page.contains("http:") || page.contains("https:"))
        // Another page, another nonce: one that leaked is worth nothing.
        XCTAssertNotEqual(DrawnFilmPage.html(), DrawnFilmPage.html())
    }

    func testNothingInTheScriptsClosesTheirTag() {
        XCTAssertEqual(DrawnFilmPage.html().components(separatedBy: "</script").count, 2)
        XCTAssertFalse(DrawnFilmPage.html().contains("<!--"))
    }
}
