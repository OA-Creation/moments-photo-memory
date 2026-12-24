import XCTest
@testable import MomentsCore

final class CapsuleChapterPickerTests: XCTestCase {
    private func chapter(_ id: String, _ name: String, day: Double?, shared: Bool) -> CapsuleChapterOption {
        CapsuleChapterOption(id: id, name: name, startDate: day.map { Date(timeIntervalSince1970: $0 * 86_400) }, isShared: shared)
    }

    private var chapters: [CapsuleChapterOption] {
        [
            chapter("old", "第一场雪", day: 10, shared: true),
            chapter("private", "Private walk", day: 40, shared: false),
            chapter("new", "Café am Meer", day: 30, shared: true),
            chapter("undated", "Undated", day: nil, shared: true),
        ]
    }

    func testSharingOffersOnlySharedChaptersNewestFirst() {
        let picker = CapsuleChapterPicker(chapters: chapters, sharing: .on)
        XCTAssertEqual(picker.options.map(\.id), ["new", "old", "undated"])
        XCTAssertTrue(picker.listsSharedOnly)
    }

    func testWithoutSharingEveryChapterIsOfferedAndTheSharedNoteIsHidden() {
        let picker = CapsuleChapterPicker(chapters: chapters, sharing: .off)
        XCTAssertEqual(picker.options.map(\.id), ["private", "new", "old", "undated"])
        XCTAssertFalse(picker.listsSharedOnly)
    }

    func testNothingIsOfferedWhileSharingIsNotKnownOrNoChapterFits() {
        XCTAssertFalse(CapsuleChapterPicker(chapters: chapters, sharing: .checking).showsRow(selectedID: nil))
        XCTAssertFalse(CapsuleChapterPicker(chapters: [], sharing: .off).showsRow(selectedID: nil))
        let onlyPrivate = CapsuleChapterPicker(chapters: [chapters[1]], sharing: .on)
        XCTAssertFalse(onlyPrivate.showsRow(selectedID: nil))
    }

    func testAChosenChapterFollowsRenamesAndUnsharingAndGoesWhenItIsGone() {
        let renamed = CapsuleChapterPicker(chapters: [chapter("old", "Neuer Name", day: 10, shared: false)], sharing: .on)
        XCTAssertEqual(renamed.chapter("old")?.name, "Neuer Name")
        XCTAssertTrue(renamed.options.isEmpty)
        XCTAssertTrue(renamed.showsRow(selectedID: "old"), "an unshared choice can still be taken back")
        XCTAssertNil(renamed.chapter("merged-away"))
        XCTAssertFalse(renamed.showsRow(selectedID: "merged-away"))
        XCTAssertNil(renamed.chapter(nil))
    }

    func testSearchIgnoresCaseAndAccentsAndNeedsEveryWord() {
        let picker = CapsuleChapterPicker(chapters: chapters, sharing: .on)
        XCTAssertEqual(picker.options(matching: "MEER cafe").map(\.id), ["new"])
        XCTAssertEqual(picker.options(matching: "雪").map(\.id), ["old"])
        XCTAssertTrue(picker.options(matching: "private").isEmpty)
        XCTAssertEqual(picker.options(matching: "  ").count, 3)
    }
}
