import Foundation
import XCTest
@testable import MomentsCore

/// Whose photos a folder import makes, and how long it waits for the library
/// of a new Mac. Synthetic accounts, a temporary folder.
final class OwnLibraryTests: XCTestCase {
    private var root = FileManager.default.temporaryDirectory

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("own-library-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testOnePersonsMacsAgreeOnAPhotoAndTwoPeopleNeverDo() {
        let mine = FolderPhotoID.make(checksum: "abc", person: "account-1")
        // Written out: another version must make the same ID of the same file.
        XCTAssertEqual(mine, "dac91e605175e5676b1a62cf20b97a85330f7a9ba251b60f5268e1e0240a6db0")
        XCTAssertNotEqual(mine, FolderPhotoID.make(checksum: "abc", person: "account-2"))
        XCTAssertNotEqual(mine, FolderPhotoID.make(checksum: "abd", person: "account-1"))
        XCTAssertNotEqual(FolderPhotoID.make(checksum: "abc", person: nil), FolderPhotoID.make(checksum: "abc", person: nil))
        XCTAssertNotEqual(FolderPhotoID.make(checksum: "abc", person: ""), "abc")
    }

    func testThePersonIsKnownUntilTheySignOutAndAnotherAccountTakesTheirPlace() throws {
        XCTAssertNil(OwnLibrary.person(root: root))
        try OwnLibrary.forgetPerson(root: root)
        try OwnLibrary.setPerson(accountID: SyncFixtures.ownerAccount, root: root)
        let first = try XCTUnwrap(OwnLibrary.person(root: root))
        XCTAssertFalse(first.contains(SyncFixtures.ownerAccount), "the account itself is never written down")
        try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(0))
        XCTAssertEqual(OwnLibrary.person(root: root), first, "restoring a library does not change whose it is")
        try OwnLibrary.setPerson(accountID: SyncFixtures.partnerAccount, root: root)
        XCTAssertNotEqual(OwnLibrary.person(root: root), first)
        try OwnLibrary.forgetPerson(root: root)
        XCTAssertNil(OwnLibrary.person(root: root))
    }

    func testAReadLibraryCountsForItsPersonOnlyAndUntilTheLibraryIsReplaced() throws {
        for rebuilding in [false, true] {
            try OwnLibrary.setPerson(accountID: SyncFixtures.ownerAccount, root: root)
            let account = SyncStateStore.accountFolder(root: root, accountID: SyncFixtures.ownerAccount)
            let own = SyncStateStore.engineFolder(accountFolder: account, space: .own)
            _ = try SyncStateStore(folder: account)
            _ = try SyncStateStore(folder: own)
            XCTAssertFalse(OwnLibrary.wasRead(root: root))
            try OwnLibrary.noteRead(in: own)
            XCTAssertTrue(OwnLibrary.wasRead(root: root))

            try OwnLibrary.setPerson(accountID: SyncFixtures.partnerAccount, root: root)
            XCTAssertFalse(OwnLibrary.wasRead(root: root), "another account's library was not read")
            try OwnLibrary.setPerson(accountID: SyncFixtures.ownerAccount, root: root)

            try SyncStateStore.forgetProgressAfterRestore(root: root, restoredAt: SyncFixtures.at(0), rebuildingEmptyLibrary: rebuilding)
            XCTAssertFalse(OwnLibrary.wasRead(root: root), "rebuilding: \(rebuilding)")
        }
    }

    func testTheWaitEndsWhenTheLibraryIsReadOrNothingNewComesForTwoMinutes() {
        var wait = OwnLibraryWait()
        XCTAssertTrue(wait.isOver(wasRead: true, photos: 0, now: 0))

        XCTAssertFalse(wait.isOver(wasRead: false, photos: 0, now: 10))
        XCTAssertFalse(wait.isOver(wasRead: false, photos: 0, now: 129))
        // It stopped, and starts again just before the two minutes are over.
        XCTAssertFalse(wait.isOver(wasRead: false, photos: 40, now: 129.5))
        XCTAssertFalse(wait.isOver(wasRead: false, photos: 40, now: 249))
        XCTAssertTrue(wait.isOver(wasRead: false, photos: 40, now: 249.5))
        // The next folder does not wait again, though the one before took a
        // photo over; news from iCloud makes it wait.
        XCTAssertTrue(wait.isOver(wasRead: false, photos: 39, now: 400))
        XCTAssertFalse(wait.isOver(wasRead: false, photos: 80, now: 500))
        XCTAssertTrue(wait.isOver(wasRead: true, photos: 80, now: 501))
    }
}
