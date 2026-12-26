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

    /// Asked once a second until it is over or `upTo` seconds went by; how long it took.
    private func ask(_ wait: inout OwnLibraryWait, batches: Int, from start: Int, upTo seconds: Int = 1_000) -> Int? {
        (0...seconds).first { wait.isOver(wasRead: false, batches: batches, now: Double(start + $0)) }
    }

    func testTheWaitEndsWhenTheLibraryIsReadOrNothingNewComesForTwoMinutes() {
        var wait = OwnLibraryWait()
        XCTAssertTrue(wait.isOver(wasRead: true, batches: 0, now: 0))
        XCTAssertNil(ask(&wait, batches: 0, from: 10, upTo: 119))
        // It stopped, and starts again just before the two minutes are over.
        XCTAssertEqual(ask(&wait, batches: 1, from: 130), 120)
        // The next folder of the line does not wait again, but for news it does.
        XCTAssertEqual(ask(&wait, batches: 1, from: 400), 0)
        XCTAssertFalse(wait.isOver(wasRead: false, batches: 2, now: 401))
        XCTAssertTrue(wait.isOver(wasRead: true, batches: 2, now: 402))
    }

    func testTimeInWhichNoImportAskedDoesNotCount() {
        var wait = OwnLibraryWait()
        XCTAssertNil(ask(&wait, batches: 0, from: 0, upTo: 10))
        // Stopped, and the next folder read for an hour before it asked.
        XCTAssertEqual(ask(&wait, batches: 0, from: 3_600), 105)
    }
}
