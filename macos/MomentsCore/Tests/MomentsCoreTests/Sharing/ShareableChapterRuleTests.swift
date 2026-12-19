import XCTest
@testable import MomentsCore

final class ShareableChapterRuleTests: XCTestCase {
    private struct Chapter {
        var id: String
        var photoIsOwn: [Bool]
    }

    func testAChapterWithAnOwnPhotoIsShareable() {
        XCTAssertTrue(ShareableChapterRule.isShareable(photoIsOwn: [true]))
        XCTAssertTrue(ShareableChapterRule.isShareable(photoIsOwn: [false, true]))
    }

    func testEmptyAndPartnerOnlyChaptersAreNotShareable() {
        XCTAssertFalse(ShareableChapterRule.isShareable(photoIsOwn: [Bool]()))
        XCTAssertFalse(ShareableChapterRule.isShareable(photoIsOwn: [false, false]))
    }

    func testShareableIDsKeepOrderAndDropEmptyAndPartnerOnly() {
        let chapters = [
            Chapter(id: "c", photoIsOwn: [true]),
            Chapter(id: "empty", photoIsOwn: []),
            Chapter(id: "a", photoIsOwn: [false, true]),
            Chapter(id: "partner", photoIsOwn: [false]),
        ]
        XCTAssertEqual(ShareableChapterRule.shareableIDs(chapters, id: \.id, photoIsOwn: \.photoIsOwn), ["c", "a"])
    }

    func testPreselectionKeepsOnlyShareableIDs() {
        XCTAssertEqual(ShareableChapterRule.applicablePreselection(["a"], shareableIDs: ["a", "b"]), ["a"])
        XCTAssertEqual(ShareableChapterRule.applicablePreselection(["partner"], shareableIDs: ["a"]), [])
    }
}
