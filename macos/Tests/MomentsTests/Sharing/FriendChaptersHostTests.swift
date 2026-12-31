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
        FriendCoverFiles.removeOthers(in: caches, account: "_bea")
        XCTAssertFalse(FileManager.default.fileExists(atPath: annas.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: beas.path), "Nothing is known yet about the own ones")
    }

    /// Also if the pages of chapters are never opened after that, and those
    /// from before a start.
    func testSigningOutLeavesNoPictureOfAFriend() throws {
        let photo = photos(1)[0], chapter = try zone("7")
        let cover = FriendCoverFiles(caches: caches, account: "_anna")
        let pictures = FriendPictureFiles(caches: caches, account: "_anna").pictures(of: chapter)
        let host = FriendChaptersHost(caches: caches)
        let kept = [try write(cover, photo), try write(pictures, photo)]
        host.settle("_anna")
        for file in kept { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
        host.settle(nil)
        for file in kept { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.path) }
        let again = [try write(cover, photo), try write(pictures, photo)]
        host.settle("_bea")
        for file in again { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.path) }
    }

    /// A page that is open somewhere behind is closed first, or a picture that
    /// still arrives would be kept after the clearing.
    func testSigningOutClosesWhatStillLoads() async throws {
        let zone = try zone("7"), photo = photos(1)[0]
        var closed = 0
        let host = FriendChaptersHost(caches: caches)
        let files = FriendPictureFiles(caches: caches, account: "_anna").pictures(of: zone)
        host.demoAccountID = "_anna"
        host.follow()
        let seen: FriendChapterReading = chapter(zone)
        host.use(
            FriendChaptersTools(
                canAsk: true, read: { _ in FriendShelfRead(cards: [], isWhole: true) }, requests: { [] }, forget: { _ in },
                open: { _ in .canAsk }, accept: { _ in .outdated }, ask: { _ in throw FriendNotAsked.leadsNowhere }, picture: { _, _ in nil }
            ),
            reading: { (_: FriendChapterZone) -> FriendReadingTools in
                FriendReadingTools(read: { seen }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: { closed += 1 })
            }
        )
        host.openReading(card(zone))
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let source = caches.appending(path: "download", directoryHint: .notDirectory)
        try Data([1]).write(to: source)
        let saved: URL? = await files.save(source, as: photo) {
            host.demoAccountID = nil
            host.settle(nil)
            return closed == 0
        }
        XCTAssertEqual(closed, 1)
        XCTAssertNil(saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.folder.path))
    }

    func testACoverThatIsNotListedAnyMoreGoes() throws {
        let files = FriendCoverFiles(caches: caches, account: "_anna"), two = photos(2)
        let kept = try write(files, two[0]), gone = try write(files, two[1])
        files.keepPhotos([two[0]])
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

    // MARK: One open chapter

    private func zone(_ digit: String) throws -> FriendChapterZone {
        try XCTUnwrap(FriendChapterZone(
            zoneName: "moments-friends-v1-0123456\(digit)-89AB-4CDE-8012-3456789ABCDE", zoneOwnerName: "_bea", database: .sharedDatabase
        ))
    }

    private func card(_ zone: FriendChapterZone) -> FriendShelfCard {
        FriendShelfCard(zone: zone, title: "Kyoto", photos: 0, cover: nil, people: [], isMine: false, someoneAsks: false)
    }

    private func chapter(_ zone: FriendChapterZone) -> FriendChapterReading {
        let heading = FriendStoredRecord(
            type: "Trip", name: "chapter1", creator: "_bea", modifier: "_bea", created: Date(), fields: ["name": .string("Autumn")]
        )
        return FriendChapterReading(records: [heading], zoneName: zone.zoneName, me: "_anna", starter: "_bea")
    }

    /// A host with one chapter; `answer` is what the next read of it says.
    private func host(answer: @escaping () throws -> FriendChapterReading, closed: @escaping () -> Void = {}) -> FriendChaptersHost {
        let host = FriendChaptersHost()
        host.use(
            FriendChaptersTools(
                canAsk: true, read: { _ in FriendShelfRead(cards: [], isWhole: true) }, requests: { [] }, forget: { _ in },
                open: { _ in .canAsk }, accept: { _ in .outdated }, ask: { _ in throw FriendNotAsked.leadsNowhere }, picture: { _, _ in nil }
            ),
            reading: { (_: FriendChapterZone) -> FriendReadingTools in
                FriendReadingTools(read: { try answer() }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: closed)
            }
        )
        return host
    }

    func testAPageThatGoesAwayIsClosedAndComesBackAsItWasSeen() async throws {
        let zone = try zone("7")
        let seen: FriendChapterReading = chapter(zone)
        var isOnline = true, closed = 0
        let host = host(
            answer: {
                guard isOnline else { throw FriendReadFailure.wait(seconds: 1) }
                return seen
            },
            closed: { closed += 1 }
        )
        host.openReading(card(zone))
        let first = try XCTUnwrap(host.reading)
        await first.refresh()
        XCTAssertEqual(first.title, "Autumn")
        host.reading = nil
        XCTAssertEqual(closed, 1)
        XCTAssertNotNil(first.page, "It is still drawn while it goes away")
        isOnline = false
        host.openReading(card(zone))
        let again = try XCTUnwrap(host.reading)
        XCTAssertEqual(again.title, "Autumn")
        await again.refresh()
        guard case .offlineSince? = again.note else { return XCTFail("\(String(describing: again.note))") }
    }

    func testNothingOfAChapterStaysWhenTheAccountChanges() async throws {
        let zone = try zone("7")
        let seen: FriendChapterReading = chapter(zone)
        let host = host(answer: { seen })
        host.openReading(card(zone))
        let page = try XCTUnwrap(host.reading)
        await page.refresh()
        host.use(nil, reading: nil)
        XCTAssertNil(host.reading)
        XCTAssertTrue(page.isForgotten)
        XCTAssertNil(page.page)
        host.openReading(card(zone))
        XCTAssertNil(host.reading, "Nobody is signed in")
    }

    func testSomebodyElseSigningInTakesTheOpenChapterAway() async throws {
        let zone = try zone("7")
        let seen: FriendChapterReading = chapter(zone)
        var closed = 0
        let host = host(answer: { seen }, closed: { closed += 1 })
        host.openReading(card(zone))
        let page = try XCTUnwrap(host.reading)
        await page.refresh()
        host.demoAccountID = "_somebodyElse"
        XCTAssertFalse(host.isShown, "Hidden at once, before anything was closed")
        host.follow()
        XCTAssertNil(host.reading)
        XCTAssertTrue(page.isForgotten)
        XCTAssertEqual(closed, 1)
        XCTAssertFalse(host.isShown)
    }

    func testAChapterThatClosedLeavesItsPageAndSaysSoOnce() async throws {
        let zone = try zone("7")
        let host = host(answer: { throw FriendReadFailure.notThere })
        host.openReading(card(zone))
        let page = try XCTUnwrap(host.reading)
        host.page(page, isNow: .open)
        await page.refresh()
        XCTAssertTrue(page.isGone)
        host.chapterClosed(page)
        XCTAssertNil(host.reading)
        XCTAssertNil(host.closedTitle, "Its page is still on the screen")
        host.page(page, isNow: .gone)
        XCTAssertEqual(host.closedTitle, "Kyoto")
        host.closedTitle = nil
        host.chapterClosed(page)
        host.page(page, isNow: .gone)
        XCTAssertNil(host.closedTitle)
    }

    /// The read fails before the page has appeared.
    func testAChapterThatClosedWhileItsPageComesWaitsForIt() async throws {
        let host = host(answer: { throw FriendReadFailure.notThere })
        host.openReading(card(try zone("7")))
        let page = try XCTUnwrap(host.reading)
        await page.refresh()
        host.chapterClosed(page)
        XCTAssertNil(host.closedTitle, "The page is still coming")
        XCTAssertTrue(host.reading === page)
        host.page(page, isNow: .open)
        XCTAssertNil(host.reading)
        XCTAssertNil(host.closedTitle)
        host.page(page, isNow: .gone)
        XCTAssertEqual(host.closedTitle, "Kyoto")
    }

    func testAClosedChapterStillGoingAwayIsForgottenForSomebodyElse() async throws {
        let zone = try zone("7")
        let seen: FriendChapterReading = chapter(zone)
        let host = host(answer: { seen })
        host.openReading(card(zone))
        let page = try XCTUnwrap(host.reading)
        host.page(page, isNow: .open)
        host.chapterClosed(page)
        XCTAssertFalse(page.isForgotten)
        host.use(nil, reading: nil)
        XCTAssertTrue(page.isForgotten, "Its page may still show")
        host.page(page, isNow: .gone)
        XCTAssertNil(host.closedTitle)
    }

    func testAClosedChapterIsNamedOnlyForItsOwnPage() async throws {
        let zone = try zone("7")
        let host = host(answer: { throw FriendReadFailure.notThere })
        host.openReading(card(zone))
        let left = try XCTUnwrap(host.reading)
        host.page(left, isNow: .open)
        host.reading = nil
        host.chapterClosed(left)
        host.page(left, isNow: .gone)
        XCTAssertNil(host.closedTitle, "Going back is not closing")
        host.openReading(card(zone))
        let first = try XCTUnwrap(host.reading)
        host.page(first, isNow: .open)
        host.chapterClosed(first)
        host.openReading(card(zone))
        host.page(first, isNow: .gone)
        XCTAssertNil(host.closedTitle, "Another page is open already")
        XCTAssertNotNil(host.reading)
    }

    // MARK: What I wrote

    /// Two chapters, and words that are kept on this device.
    private func hostWithWords(_ zones: [FriendChapterZone]) async throws -> (host: FriendChaptersHost, writing: MyWriting) {
        let host = FriendChaptersHost()
        let writing = MyWriting(root: caches.appending(path: "words", directoryHint: .isDirectory), accountID: "_anna", memory: MyWritingMemory())
        let journal = FriendJournal(root: caches.appending(path: "journal", directoryHint: .isDirectory), accountID: "_anna")
        let cards: [FriendShelfCard] = zones.map { (zone: FriendChapterZone) -> FriendShelfCard in card(zone) }
        host.use(
            FriendChaptersTools(
                canAsk: true, read: { _ in FriendShelfRead(cards: cards, isWhole: true) }, requests: { [] }, forget: { _ in },
                open: { _ in .canAsk }, accept: { _ in .outdated }, ask: { _ in throw FriendNotAsked.leadsNowhere }, picture: { _, _ in nil }
            ),
            reading: { (zone: FriendChapterZone) -> FriendReadingTools in
                FriendReadingTools(
                    read: { self.chapter(zone) }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}
                )
            },
            words: MyWordsTools(writing: writing, journal: journal) { (_: FriendChapterZone) -> (any FriendContributing)? in nil }
        )
        await host.model.refresh()
        return (host, writing)
    }

    func testFromWhatIWroteToItsChapterOnlyOnceThatPageIsGone() async throws {
        let first = try zone("7"), second = try zone("8")
        let (host, writing) = try await hostWithWords([first, second])
        XCTAssertFalse(host.hasMyWords)
        try writing.keepDraft("Later", id: "a", place: .init(chapterID: second.zoneName))
        XCTAssertTrue(host.hasMyWords)
        host.openReading(card(first))
        host.openMyWords()
        let mine = try XCTUnwrap(host.myWords), row = try XCTUnwrap(mine.open.first)
        XCTAssertNil(host.grantWish())
        host.leaveMyWords(for: try XCTUnwrap(mine.chapter(of: row)), goingOnWith: row)
        XCTAssertNil(host.myWords)
        XCTAssertEqual(host.reading?.card.zone, first)
        XCTAssertEqual(host.grantWish()?.zone, second)
        XCTAssertEqual(host.reading?.card.zone, second)
        host.page(try XCTUnwrap(host.reading), isNow: .open)
        XCTAssertNil(host.grantWish(), "Only once")
        // Closed without a wish: the chapter stays.
        host.openMyWords()
        host.myWords = nil
        XCTAssertNil(host.grantWish())
        XCTAssertEqual(host.reading?.card.zone, second)
    }

    func testWhatIWroteMakesWayForAChapterThatClosed() async throws {
        let zone = try zone("7")
        let (host, writing) = try await hostWithWords([zone])
        try writing.keepDraft("Later", id: "a", place: .init(chapterID: zone.zoneName))
        host.openReading(card(zone))
        let page = try XCTUnwrap(host.reading)
        host.page(page, isNow: .open)
        host.openMyWords()
        host.chapterClosed(page)
        XCTAssertNil(host.myWords)
        host.page(page, isNow: .gone)
        XCTAssertEqual(host.closedTitle, "Kyoto")
        host.openMyWords()
        XCTAssertNil(host.closedTitle)
        XCTAssertEqual(host.myWords?.open.map(\.text), ["Later"])
    }

    func testNothingOfWhatIWroteStaysForSomebodyElse() async throws {
        let zone = try zone("7")
        let (host, writing) = try await hostWithWords([zone])
        try writing.keepDraft("Hers", id: "a", place: .init(chapterID: zone.zoneName))
        host.openMyWords()
        let mine = try XCTUnwrap(host.myWords)
        host.leaveMyWords(for: card(zone), goingOnWith: mine.open.first)
        host.use(nil, reading: nil)
        XCTAssertNil(host.grantWish())
        XCTAssertTrue(mine.isEmpty)
        XCTAssertFalse(host.hasMyWords)
        host.openMyWords()
        XCTAssertNil(host.myWords)
    }

    func testPicturesStayOnlyForThisAccountsListedChapters() throws {
        let photo = photos(1)[0], one = try zone("7"), two = try zone("8")
        let anna = FriendPictureFiles(caches: caches, account: "_anna"), bea = FriendPictureFiles(caches: caches, account: "_bea")
        let annas = try write(anna.pictures(of: one), photo)
        let kept = try write(bea.pictures(of: one), photo), left = try write(bea.pictures(of: two), photo)
        XCTAssertNotEqual(kept, left)
        FriendCoverFiles.removeOthers(in: caches, account: "_bea")
        XCTAssertFalse(FileManager.default.fileExists(atPath: annas.path))
        bea.keepOnly([one])
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: left.path))
        bea.pictures(of: one).keepPhotos([])
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path), "Taken out of the chapter")
        for part in [one.zoneName, "_bea"] { XCTAssertFalse(kept.path.contains(part)) }
    }

    /// A read may end, and clear away what is gone, while a picture is saved.
    func testCleaningUpLeavesAPictureThatIsBeingSaved() async throws {
        let photo = photos(1)[0]
        let files = FriendPictureFiles(caches: caches, account: "_anna").pictures(of: try zone("7"))
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let source = caches.appending(path: "download", directoryHint: .notDirectory)
        try Data([1]).write(to: source)
        let saved = await files.save(source, as: photo) {
            files.keepPhotos([photo])
            return true
        }
        XCTAssertEqual(saved, files.file(for: photo))
        let unwanted = photos(1)[0]
        let nothing = await files.save(source, as: unwanted) { false }
        XCTAssertNil(nothing)
        let left = try FileManager.default.contentsOfDirectory(atPath: files.folder.path)
        XCTAssertEqual(left, [files.file(for: photo).lastPathComponent])
    }

    /// The clock time at the place, whatever the device's own time zone.
    func testTheTimeUnderAPhotoIsTheOneAtThePlace() throws {
        let photo = try XCTUnwrap(FriendPhotoID(name: "photo1_\(String(repeating: "a", count: 32))_\(String(repeating: "b", count: 32))_1_20261129T142000"))
        let record = FriendStoredRecord(type: "PreviewAsset", name: photo.name, creator: "_jo", modifier: "_jo", created: Date(), fields: [:])
        let reading = FriendChapterReading(records: [record], zoneName: try zone("7").zoneName, me: "_anna", starter: "_bea")
        let unknown = FriendChapterPage(reading, names: [:])
        let caption: String = FriendWords.caption(try XCTUnwrap(unknown.days.first?.photos.first))
        XCTAssertTrue(caption.contains("20"), caption)
        XCTAssertFalse(caption.contains("·"), "No name is made up: \(caption)")
        let named = FriendChapterPage(reading, names: ["_jo": "Jo"])
        XCTAssertTrue(FriendWords.caption(try XCTUnwrap(named.days.first?.photos.first)).contains("Jo"))
        XCTAssertTrue(FriendWords.day(named.days[0]).contains("29"))
        XCTAssertNil(FriendWords.starter(named))
    }

    func testLeavingSaysNothingOfPhotosWithoutAny() {
        XCTAssertTrue(FriendWords.leaving(photos: 3, keepsWords: true).contains("3"))
        let none: String = FriendWords.leaving(photos: 0, keepsWords: true)
        XCTAssertFalse(none.contains("0"), none)
    }

    func testWhatWasSeenOnAnEarlierDayIsNotCalledToday() {
        let now = Date()
        let today: String = FriendWords.note(.offlineSince(now)).title
        let earlier: String = FriendWords.note(.offlineSince(now.addingTimeInterval(-3 * 86_400))).title
        XCTAssertTrue(today.contains(":"), today)
        XCTAssertFalse(earlier.contains(":"), "It says a time of another day: \(earlier)")
    }
}
