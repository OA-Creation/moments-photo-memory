import Foundation
import XCTest
@testable import MomentsCore

final class FriendRecordNamesTests: XCTestCase {
    private let period = String(repeating: "a", count: 32)
    private let group = String(repeating: "b", count: 32)
    private let added = Date(timeIntervalSince1970: 1_798_578_780) // 2026-12-29 21:13:00 UTC

    private func photo(_ time: String, group: String? = nil, position: String = "1") throws -> FriendPhotoID {
        try XCTUnwrap(FriendPhotoID(name: "photo1_\(period)_\(group ?? self.group)_\(position)_\(time)"))
    }

    // MARK: The time

    func testTheClockTimeAtThePlaceIsKeptAndTheZoneIsNot() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3600))
        let time = FriendPhotoTime(captured: added, in: zone, addedAt: added)
        XCTAssertEqual(time, .taken("20261230T061300"))
        XCTAssertEqual(time.day, "20261230")
        let id = try XCTUnwrap(FriendPhotoID.newGroup([time], period: period).first)
        XCTAssertTrue(id.name.hasSuffix("_1_20261230T061300"))
        XCTAssertLessThan(id.name.utf8.count, 255)
        XCTAssertEqual(FriendPhotoID(name: id.name)?.time, time)
    }

    func testWithoutACaptureTimeTheTimeOfAddingIsKept() throws {
        let id = try XCTUnwrap(FriendPhotoID.newGroup([.undated(addedAt: added)], period: period).first)
        XCTAssertTrue(id.name.hasSuffix("_none-20261229T211300Z"))
        XCTAssertEqual(FriendPhotoID(name: id.name)?.time, .undated(added: "20261229T211300"))
        XCTAssertNil(id.time.day)
        let tooOld = FriendPhotoTime(captured: Date(timeIntervalSince1970: -3_000_000_000), in: .gmt, addedAt: added)
        XCTAssertEqual(tooOld, .undated(added: "20261229T211300"))
    }

    func testAnImpossibleTimeCountsAsNoneAndThePhotoStays() throws {
        XCTAssertEqual(try photo("20240229T235959").time, .taken("20240229T235959"))
        for bad in ["20260229T120000", "21000229T120000", "20261301T120000", "20261200T120000", "20261231T240000",
                    "20261231T126000", "20261231T120060", "18991231T120000", "22010101T000000", "20261231 120000",
                    "2026123xT120000", "", "none", "none-", "none-20261340T000000Z", "later"] {
            let id = try photo(bad)
            XCTAssertEqual(id.time, .undated(added: nil), bad)
            XCTAssertEqual(id.period, period, bad)
            XCTAssertEqual(id.position, 1, bad)
        }
    }

    // MARK: The order

    func testOrderIsDayAndClockTimeThenTheOrderOfSelection() throws {
        let other = String(repeating: "c", count: 32)
        let wanted = try [
            photo("20261128T235959", group: other, position: "7"),
            photo("20261129T080000", position: "2"),
            photo("20261129T080000", position: "10"),
            photo("20261129T080000", group: other, position: "1"),
            photo("none", position: "3"),
            photo("none-20261201T100000Z", group: other, position: "1"),
            photo("none-20261202T100000Z", position: "1"),
            photo("none-20261202T100000Z", position: "2")
        ]
        for _ in 0..<10 { XCTAssertEqual(wanted.shuffled().sorted(), wanted) }
    }

    func testOneSelectionSharesAGroupAndASecondTryHasNewNames() {
        let times = Array(repeating: FriendPhotoTime.taken("20261129T080000"), count: 12)
        let first = FriendPhotoID.newGroup(times, period: period)
        XCTAssertEqual(first.map(\.position), Array(1...12))
        XCTAssertEqual(Set(first.map(\.group)).count, 1)
        XCTAssertEqual(first.shuffled().sorted(), first)
        XCTAssertTrue(Set(first).isDisjoint(with: FriendPhotoID.newGroup(times, period: period)))
    }

    // MARK: Damaged and newer names

    func testThePeriodIsReadInEveryVersion() throws {
        let newer = try XCTUnwrap(FriendPhotoID(name: "photo2_\(period)_something_quite_new"))
        XCTAssertTrue(newer.isNewerVersion)
        XCTAssertEqual(newer.period, period)
        XCTAssertEqual(newer.name, "photo2_\(period)_something_quite_new")
        let odd = try XCTUnwrap(FriendPhotoID(name: "photo1_\(period)_x_01_20261129T080000"))
        XCTAssertEqual(odd.period, period)
        XCTAssertEqual(odd.position, 0)
        XCTAssertEqual(odd.time, .taken("20261129T080000"))
        XCTAssertNotNil(FriendPhotoID(name: "photo1_\(period)"))
    }

    func testWithoutAPeriodThereIsNoPhoto() {
        for bad in ["", "photo", "photo1", "photo1_", "photo_\(period)", "photo0_\(period)", "photo01_\(period)",
                    "photo1_\(period.uppercased())", "photo1_\(period)a_x_1_none", "entry1_\(period)",
                    "photo1_\(period)_é", "photo1_\(period)_" + String(repeating: "x", count: 255)] {
            XCTAssertNil(FriendPhotoID(name: bad), bad)
        }
    }

    func testAWriterHasAnotherNameInEveryChapter() {
        let name = FriendRecordName.writer(account: "_anna", zoneName: "one")
        XCTAssertEqual(name, FriendRecordName.writer(account: "_anna", zoneName: "one"))
        XCTAssertNotEqual(name, FriendRecordName.writer(account: "_anna", zoneName: "two"))
        XCTAssertNotEqual(name, FriendRecordName.writer(account: "_ben", zoneName: "one"))
        XCTAssertFalse(name.contains("anna"))
        XCTAssertNotEqual(FriendRecordName.newEntry(), FriendRecordName.newEntry())
    }

    func testALogNamesOnlyTheKindAndNumberOfAnError() {
        let secret = "photo1_\(period)_\(group)_1_20261129T080000"
        let inner = NSError(domain: "CKErrorDomain", code: 14, userInfo: [NSLocalizedDescriptionKey: secret])
        let error = NSError(domain: "CKErrorDomain", code: 2, userInfo: [
            NSLocalizedDescriptionKey: secret, NSUnderlyingErrorKey: inner
        ])
        XCTAssertEqual(FriendErrorLog.text(for: error), "CKErrorDomain 2")
    }
}
