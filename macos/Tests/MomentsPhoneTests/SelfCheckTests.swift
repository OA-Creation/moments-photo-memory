import XCTest
@testable import MomentsPhone

/// The test app's self-check (D1): the files it trades with the Mac and how
/// it compares a photo. The PhotoKit look-ups need a real library and run
/// on the owner's iPhone.
final class SelfCheckTests: XCTestCase {
    private let photo = SelfCheck.PhotoFacts(
        cloudIdentifier: "SYNTHETIC-1:001:abc",
        creationDate: Date(timeIntervalSince1970: 1_700_000_000),
        pixelWidth: 4032,
        pixelHeight: 3024
    )

    func testSameTimeAndSizeMatches() {
        var found = photo
        found.creationDate = photo.creationDate?.addingTimeInterval(1.5)
        XCTAssertEqual(SelfCheck.compare(expected: photo, found: found), .matched)
    }

    func testAnotherTimeIsAnotherPhoto() {
        var found = photo
        found.creationDate = photo.creationDate?.addingTimeInterval(60)
        XCTAssertEqual(SelfCheck.compare(expected: photo, found: found), .differentDate)
    }

    func testAnotherSizeIsCountedApart() {
        var found = photo
        found.pixelWidth = 3024
        found.pixelHeight = 4032
        XCTAssertEqual(SelfCheck.compare(expected: photo, found: found), .differentSize)
    }

    func testNothingFoundIsNotFound() {
        XCTAssertEqual(SelfCheck.compare(expected: photo, found: nil), .notFound)
    }

    func testTallyPassesOnlyWhenEveryPhotoMatches() {
        let all = SelfCheck.Tally([.matched, .matched])
        XCTAssertTrue(all.passed)
        let some = SelfCheck.Tally([.matched, .notFound, .differentDate, .differentSize])
        XCTAssertFalse(some.passed)
        XCTAssertEqual([some.total, some.matched, some.notFound, some.differentDate, some.differentSize], [4, 1, 1, 1, 1])
        XCTAssertFalse(SelfCheck.Tally([]).passed)
    }

    /// The sample exactly as scripts/iphone_selfcheck_mac.swift writes it.
    func testReadsTheMacSample() throws {
        let text = """
        {"kind":"moments-selfcheck-sample-1","photos":[
          {"cloudIdentifier":"SYNTHETIC-1:001:abc","creationDate":1700000000,"pixelHeight":3024,"pixelWidth":4032},
          {"cloudIdentifier":"SYNTHETIC-2:001:def","pixelHeight":1080,"pixelWidth":1920}
        ]}
        """
        let sample = try XCTUnwrap(SelfCheck.parseSample(Data(text.utf8)))
        XCTAssertEqual(sample.photos.first, photo)
        XCTAssertNil(sample.photos.last?.creationDate)
    }

    func testRejectsAnythingElse() {
        XCTAssertNil(SelfCheck.parseSample(Data(#"{"kind":"other","photos":[]}"#.utf8)))
        XCTAssertNil(SelfCheck.parseSample(Data(#"{"kind":"moments-selfcheck-sample-1","photos":[]}"#.utf8)))
        XCTAssertNil(SelfCheck.parseSample(Data("not json".utf8)))
    }

    /// The report keeps the keys the Mac script reads.
    func testReportRoundTripsWithTheKeysTheMacReads() throws {
        var report = SelfCheck.Report(written: Date(timeIntervalSince1970: 1_700_000_100), access: "full")
        report.latest = [photo]
        report.newPhoto = SelfCheck.NewPhoto(creationDate: Date(timeIntervalSince1970: 1_700_000_050), cloudIdentifier: "SYNTHETIC-3:001:ghi", secondsToCloudIdentifier: 7)
        report.finished = true
        let data = try SelfCheck.encoder().encode(report)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["kind", "access", "latest", "latestWithoutIdentifier", "newPhoto", "finished"] {
            XCTAssertNotNil(object[key], key)
        }
        XCTAssertEqual(try SelfCheck.decoder().decode(SelfCheck.Report.self, from: data), report)
    }

    func testCommittedBuildOpensNormallyWithoutASample() {
        XCTAssertFalse(SelfCheck.isRequested)
    }
}
