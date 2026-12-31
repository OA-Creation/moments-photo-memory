import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// The covers of chapters with friends on this device, and the one state the
/// pages share.
@MainActor
final class FriendChaptersHostTests: XCTestCase {
    private var caches: URL!

    override func setUp() async throws {
        caches = FileManager.default.temporaryDirectory
            .appending(path: "FriendChaptersHostTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: caches) }

    private func photos(_ count: Int) -> [FriendPhotoID] {
        let day = Date(timeIntervalSince1970: 1_760_000_000)
        return FriendPhotoID.newGroup(
            Array(repeating: FriendPhotoTime(captured: day, in: .gmt, addedAt: day), count: count), period: String(repeating: "a", count: 32)
        )
    }

    private func write(_ files: FriendCoverFiles, _ photo: FriendPhotoID) throws -> URL {
        try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
        let file = files.file(for: photo)
        try Data([1]).write(to: file)
        return file
    }

    func testCoversOfAnotherAccountGoAtOnce() throws {
        let photo = photos(1)[0]
        let anna = FriendCoverFiles(caches: caches, account: "_anna"), bea = FriendCoverFiles(caches: caches, account: "_bea")
        XCTAssertNotEqual(anna.folder, bea.folder)
        let annas = try write(anna, photo), beas = try write(bea, photo)
        bea.keepOnly(nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: annas.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: beas.path), "Nothing is known yet about the own ones")
    }

    func testACoverThatIsNotListedAnyMoreGoes() throws {
        let files = FriendCoverFiles(caches: caches, account: "_anna"), two = photos(2)
        let kept = try write(files, two[0]), gone = try write(files, two[1])
        files.keepOnly([two[0]])
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
    }

    func testAFileNameTellsNeitherThePhotoNorWhenItWasTaken() {
        let files = FriendCoverFiles(caches: caches, account: "_anna"), photo = photos(1)[0]
        let path = files.file(for: photo).path
        XCTAssertFalse(path.contains("_anna"))
        for part in photo.name.split(separator: "_") where part.count > 2 { XCTAssertFalse(path.contains(part), "\(part)") }
    }

    func testWithTheSwitchOffNothingShowsAndNoLinkIsTaken() async throws {
        let host = FriendChaptersHost()
        await FriendChapterFlag.$testOverride.withValue(false) {
            host.attach(to: SharingController())
            host.follow()
        }
        host.open(try XCTUnwrap(FriendChapterLink(pasted: "https://www.icloud.com/share/0a1B")))
        XCTAssertFalse(host.isShown)
        XCTAssertNil(host.accountID)
        host.takeLink()
        XCTAssertNil(host.join)
        XCTAssertNotNil(host.openedLink)
    }

    func testALinkWaitsUntilTheListIsReadyAndOpensOnePage() async throws {
        let host = FriendChaptersHost()
        host.open(try XCTUnwrap(FriendChapterLink(pasted: "https://www.icloud.com/share/0a1B")))
        XCTAssertFalse(host.canTakeLink)
        host.model.use(FriendChaptersTools(
            canAsk: true, read: { _ in FriendShelfRead(cards: [], isWhole: true) }, requests: { [] }, forget: { _ in },
            open: { _ in .canAsk }, accept: { _ in .outdated }, ask: { _ in throw FriendNotAsked.leadsNowhere }, picture: { _, _ in nil }
        ))
        XCTAssertTrue(host.canTakeLink)
        host.takeLink()
        let page = try XCTUnwrap(host.join)
        XCTAssertNil(host.openedLink)
        host.open(try XCTUnwrap(FriendChapterLink(pasted: "https://www.icloud.com/share/0zzz")))
        host.takeLink()
        XCTAssertTrue(host.join === page, "The second link goes into the open page")
    }

    func testAPageThatGoesAwayInAnyWaySendsNothingMore() async throws {
        let host = FriendChaptersHost()
        var sent = 0, asked = 0
        host.model.use(FriendChaptersTools(
            canAsk: true, read: { _ in FriendShelfRead(cards: [], isWhole: true) }, requests: { [] }, forget: { _ in },
            open: { _ in .canAsk }, accept: { _ in .outdated },
            ask: { _ in
                asked += 1
                try await Task.sleep(for: .seconds(30))
                sent += 1
                throw FriendNotAsked.leadsNowhere
            },
            picture: { _, _ in nil }
        ))
        host.openJoin()
        let page = try XCTUnwrap(host.join)
        page.text = "https://www.icloud.com/share/0a1B"
        let tap = Task { await page.ask() }
        try await wait(until: "the request is under way") { asked == 1 }
        // As a swipe down does it, by the sheet's binding.
        host.join = nil
        await tap.value
        XCTAssertEqual(sent, 0)
        XCTAssertFalse(host.model.isJoining)
    }
}
