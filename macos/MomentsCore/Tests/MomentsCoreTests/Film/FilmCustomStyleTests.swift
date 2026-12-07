import Foundation
import XCTest
@testable import MomentsCore

/// Self-described styles: the sample that comes back, the card it becomes,
/// and the progress row while it is drawn.
final class FilmCustomStyleTests: XCTestCase {
    private let styleJSON = Data(#"{"format": "moments-film-style/1", "name": "作业本彩铅", "asked": "像小朋友用彩色铅笔画在作业本上", "understood": ["纸：白色作业本，淡蓝格子", "线: 灰色铅笔线", "每秒 12 张"]}"#.utf8)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("film-style-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testStyleJSONIsReadWithItsUnderstandingSplitIntoLabels() throws {
        let style = try XCTUnwrap(FilmCustomStyle(id: "sample", json: styleJSON))
        XCTAssertEqual(style.name, "作业本彩铅")
        XCTAssertEqual(style.asked, "像小朋友用彩色铅笔画在作业本上")
        XCTAssertEqual(style.lines, [
            .init(label: "纸", text: "白色作业本，淡蓝格子"),
            .init(label: "线", text: "灰色铅笔线"),
            .init(label: "", text: "每秒 12 张"),
        ])
        XCTAssertNil(FilmCustomStyle(id: "x", json: Data(#"{"format": "other"}"#.utf8)))
    }

    func testEverySelfDescribedStyleIsCustomOnTheRelay() {
        XCTAssertEqual(FilmCustomStyle.relayStyle("custom.ab12cd34"), "custom")
        XCTAssertEqual(FilmCustomStyle.relayStyle("custom"), "custom")
        XCTAssertEqual(FilmCustomStyle.relayStyle("water"), "water")
        XCTAssertNil(FilmCustomStyle.relayStyle(nil))
    }

    func testAPickedSampleBecomesACardLaterChaptersCanUse() throws {
        let folder = FilmFolder(root: root)
        XCTAssertNil(folder.sample("trip-1"))
        try folder.keepSample(["style.js": Data("addStyle({})".utf8), "style.json": styleJSON, "sample.mp4": Data([1]),
                               "poster.jpg": Data([2]), "other.txt": Data([3])], for: "trip-1")
        XCTAssertEqual(folder.sample("trip-1")?.name, "作业本彩铅")
        XCTAssertEqual(folder.sampleScript("trip-1"), Data("addStyle({})".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.sampleFolder("trip-1").appendingPathComponent("other.txt").path))

        let id = try folder.keepSampleAsStyle("trip-1")
        XCTAssertTrue(id.hasPrefix("custom."))
        XCTAssertEqual(folder.customStyles().map(\.id), [id])
        XCTAssertEqual(folder.customStyle(id)?.asked, "像小朋友用彩色铅笔画在作业本上")
        XCTAssertEqual(folder.customStyleScript(id), Data("addStyle({})".utf8))
        XCTAssertNil(folder.customStyleScript("water"))
        XCTAssertNil(folder.customStyle("custom."))
    }

    func testASampleRunHasItsOwnRow() {
        func job(_ status: FilmJob.Status, by: String? = nil) -> FilmJob {
            FilmJob(id: "j", kind: .sample, status: status, step: "drawing", text: nil, outputs: [], requests: [], by: by)
        }
        XCTAssertEqual(FilmStage.of(job(.queued), isOwner: true), .sampling)
        XCTAssertEqual(FilmStage.of(job(.running), isOwner: false), .sampling)
        XCTAssertEqual(FilmStage.of(job(.done), isOwner: true), .sampleReady)
        XCTAssertEqual(FilmStage.of(job(.failed), isOwner: true), .failed(retry: .sample))
        XCTAssertEqual(FilmStage.of(job(.waiting, by: "partner"), isOwner: true), .waitingForYes)
        XCTAssertNil(FilmStage.sampling.step)
    }

    func testARecordKeepsTheSampleBeingLookedAt() throws {
        let folder = FilmFolder(root: root)
        let record = FilmChapterRecord(chapterID: "trip-1", title: "t", style: "custom", sampleReady: true, sampleWords: "作业本")
        try folder.save(record)
        XCTAssertEqual(folder.record("trip-1")?.sampleWords, "作业本")
        XCTAssertEqual(folder.record("trip-1")?.sampleReady, true)
    }
}
