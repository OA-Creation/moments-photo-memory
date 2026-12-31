import XCTest
@testable import MomentsCore

/// The iPhone does what the pages offer there, and nothing else.
final class FriendPhoneRuleTests: XCTestCase {
    private let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let photo = FriendPhotoID.newGroup([.undated(added: nil)], period: FriendRecordName.newRandom())[0].name

    private func may(_ type: String, _ name: String, old: Data? = nil, _ fields: [String: SyncValue] = [:], isStarter: Bool = false) -> Bool {
        FriendPhoneRule.maySave(
            FriendSave(type: type, name: name, systemFields: old, fields: fields), account: "_anna", zoneName: zoneName, isStarter: isStarter
        )
    }

    private func writer(_ account: String) -> String { FriendRecordName.writer(account: account, zoneName: zoneName) }

    func testPhotosAndWords() {
        XCTAssertTrue(may("PreviewAsset", photo))
        XCTAssertTrue(may("Memory", FriendRecordName.newEntry()))
        XCTAssertTrue(may("Memory", FriendRecordName.newEntry(), old: Data([1])))
        // A photo is never changed.
        XCTAssertFalse(may("PreviewAsset", photo, old: Data([1])))
        XCTAssertFalse(may("Memory", photo))
        XCTAssertFalse(may("PreviewAsset", FriendRecordName.newEntry()))
    }

    func testOnlyTheStarterChangesTheRecordOfSomebodyElse() {
        let open: [String: SyncValue] = ["name": .string(FriendWriting.admitted().stored)]
        XCTAssertTrue(may("Trip", writer("_anna"), open))
        XCTAssertFalse(may("Trip", writer("_ben"), open))
        XCTAssertTrue(may("Trip", writer("_ben"), open, isStarter: true))
        XCTAssertFalse(may("Trip", writer("_anna"), ["name": .string("damaged")]))
        XCTAssertFalse(may("Trip", writer("_anna"), open.merging(["note": .string("x")]) { a, _ in a }))
    }

    func testTheHeadingTheShareAndAnythingUnknownStayWithTheMac() {
        for isStarter in [false, true] {
            for (type, name) in [("Trip", FriendRecordName.heading), ("cloudkit.share", FriendRecordName.share),
                                 ("Memory", "entry2_x_y"), ("MediaItem", photo), ("Trip", "trip-1")] {
                XCTAssertFalse(may(type, name, ["name": .string("Title")], isStarter: isStarter), name)
            }
        }
    }

    func testDeleting() {
        for isStarter in [false, true] {
            func may(_ names: [String]) -> Bool { FriendPhoneRule.mayDelete(names, isStarter: isStarter) }
            XCTAssertTrue(may([]))
            XCTAssertTrue(may([photo, FriendRecordName.newEntry()]))
            XCTAssertEqual(may([FriendRecordName.share]), !isStarter)
            XCTAssertFalse(may([FriendRecordName.share, photo]))
            XCTAssertFalse(may([FriendRecordName.heading]))
            XCTAssertFalse(may([writer("_anna")]))
        }
    }
}
