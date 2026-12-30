import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Where the iPhone's pages get their data: what a launch opens, the demo
/// states, the chapters built from the photo replica, links from
/// notifications, how sharing reads as status, and the library on disk.
/// Synthetic data, in-memory stores and temporary folders only.
@MainActor
final class PhonePageDataTests: XCTestCase {
    private var wasEnabled: Bool = false
    private var folders: [URL] = []

    override func setUp() async throws {
        wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasEnabled
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    // MARK: Launch

    func testLaunchArgumentsChooseTheLibrary() {
        let host: PhoneLaunch = PhoneLaunch.reading(arguments: ["app"], environment: ["XCTestConfigurationFilePath": "x"])
        XCTAssertEqual(host, PhoneLaunch(library: .inMemory, scenario: nil, link: nil, isUnitTestHost: true))

        let uiTest: PhoneLaunch = PhoneLaunch.reading(arguments: ["app", "-MomentsUITesting"], environment: ["XCTestConfigurationFilePath": "x"])
        XCTAssertEqual(uiTest.library, .inMemory)
        XCTAssertEqual(uiTest.scenario, .threeChapters)
        XCTAssertFalse(uiTest.isUnitTestHost)

        let offline: PhoneLaunch = PhoneLaunch.reading(arguments: ["app", "-MomentsPhoneScenario", "offline", "-MomentsPhoneOpen", "memory/demo-memory-D0031-me"], environment: [:])
        XCTAssertEqual(offline.library, .inMemory)
        XCTAssertEqual(offline.scenario, .offline)
        XCTAssertEqual(offline.link, .memory("demo-memory-D0031-me"))

        let own: PhoneLaunch = PhoneLaunch.reading(arguments: ["app"], environment: [:])
        XCTAssertEqual(own, PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: false))
    }

    func testThePhotoReplicaIsOnByDefault() {
        // The app registers it at launch; the unit-test host launched the app.
        XCTAssertEqual(UserDefaults.standard.object(forKey: PhotoReplica.defaultsKey) as? Bool, true)
    }

    // MARK: Demo states

    func testEveryStateOpensWithItsLibraryAndStatus() async throws {
        for scenario in DemoScenario.allCases {
            let session: PhoneSession = try PhoneSession.openInMemory(scenario: scenario)
            XCTAssertNil(session.sharing, "\(scenario): a demo state never reaches iCloud")
            XCTAssertEqual(session.status.facts, scenario.facts, "\(scenario)")
            let built: Bool = await built(session)
            XCTAssertTrue(built, "\(scenario)")
            XCTAssertEqual(session.shelf.cards.count, scenario.hasChapters ? 3 : 0, "\(scenario)")
            XCTAssertEqual(session.status.unsentMemoryIDs.count, scenario.unsentMemories, "\(scenario)")
        }
    }

    func testTheShelfListsTheSharedChaptersNewestFirst() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let demo: DemoSeeder.SharedChapters = try XCTUnwrap(session.demo)
        let built: Bool = await built(session)
        XCTAssertTrue(built)
        let cards: [ChapterCard] = session.shelf.cards
        XCTAssertEqual(cards.map(\.id), demo.chapterIDs)
        XCTAssertEqual(cards.first?.id, DemoSeeder.thirdDemoTripID)
        XCTAssertTrue(cards.allSatisfy { (card: ChapterCard) -> Bool in card.isShared && card.photoCount > 0 && !card.coverPhotoIDs.isEmpty })
        let own: Int = cards.reduce(0) { (sum: Int, card: ChapterCard) -> Int in sum + card.ownMemoryCount }
        let partner: Int = cards.reduce(0) { (sum: Int, card: ChapterCard) -> Int in sum + card.partnerMemoryCount }
        // Every memory with words on a photo in a chapter: the seed's, and
        // the one the sample data writes itself.
        let written: [Memory] = try session.container.mainContext.fetch(FetchDescriptor<Memory>()).filter { (memory: Memory) -> Bool in
            memory.mediaItem?.tripID != nil && !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        XCTAssertEqual(own, written.filter(\.isOwn).count)
        XCTAssertEqual(partner, written.filter { (memory: Memory) -> Bool in !memory.isOwn }.count)
        XCTAssertGreaterThanOrEqual(own, demo.ownMemoryIDs.count)
        XCTAssertEqual(partner, demo.partnerMemoryIDs.count)
    }

    func testUnsentMemoriesAreMarkedOnTheirPhotos() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .offline)
        let built: Bool = await built(session)
        XCTAssertTrue(built)
        let lines: [TimelineMemorySnippet] = session.shelf.cards.flatMap { (card: ChapterCard) -> [TimelineItemSnapshot] in
            session.shelf.chapter(id: card.id)?.orderedItems ?? []
        }.flatMap(\.memories)
        let marked: [TimelineMemorySnippet] = lines.filter { (line: TimelineMemorySnippet) -> Bool in session.status.unsentMemoryIDs.contains(line.memoryID) }
        XCTAssertEqual(marked.count, DemoScenario.offline.unsentMemories)
        XCTAssertTrue(marked.allSatisfy(\.isOwn))
    }

    func testTheShelfBuildsAgainWhenAChapterChanges() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await built(session)
        XCTAssertTrue(built)
        let context: ModelContext = session.container.mainContext
        let trip: Trip = try XCTUnwrap(context.fetch(FetchDescriptor<Trip>()).first { (trip: Trip) -> Bool in trip.id == DemoSeeder.thirdDemoTripID })
        trip.overrideName = "Synthetic renamed chapter"
        trip.updatedAt = Date()
        try context.save()
        let renamed: Bool = await waitUntil {
            _ = await session.shelf.refresh()
            return session.shelf.cards.first?.name == "Synthetic renamed chapter"
        }
        XCTAssertTrue(renamed)
    }

    // MARK: Links

    func testANotificationAboutAMemoryOpensItsPhotoInItsChapter() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let demo: DemoSeeder.SharedChapters = try XCTUnwrap(session.demo)
        let memoryID: String = try XCTUnwrap(demo.partnerMemoryIDs.first)
        let router: PhoneRouter = PhoneRouter()
        let link: PageLink = try XCTUnwrap(PageLink(notification: [PageLink.notificationMemoryKey: memoryID]))

        // Before the chapters are built, the link waits.
        XCTAssertFalse(router.open(link, in: session.shelf))
        XCTAssertEqual(router.pending, link)

        let built: Bool = await built(session)
        XCTAssertTrue(built)
        router.retryPending(in: session.shelf)
        XCTAssertNil(router.pending)
        XCTAssertEqual(router.tab, .chapters)
        let photoID: String = try XCTUnwrap(session.shelf.photoID(ofMemory: memoryID))
        let chapterID: String = try XCTUnwrap(session.shelf.chapterID(containingPhoto: photoID))
        XCTAssertEqual(router.chaptersPath, [.chapter(chapterID), .photo(photoID, memoryID: memoryID)])
        XCTAssertTrue(session.shelf.photo(id: photoID)?.memories.contains { (memory: TimelineMemorySnippet) -> Bool in memory.memoryID == memoryID } ?? false)
    }

    func testLinksToAChapterAndAPhoto() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await built(session)
        XCTAssertTrue(built)
        let router: PhoneRouter = PhoneRouter()
        router.showSettings()
        let card: ChapterCard = try XCTUnwrap(session.shelf.cards.last)
        XCTAssertTrue(router.open(.chapter(card.id), in: session.shelf))
        XCTAssertEqual(router.chaptersPath, [.chapter(card.id)])
        XCTAssertFalse(router.isShowingSettings)

        let photoID: String = try XCTUnwrap(session.shelf.chapter(id: card.id)?.orderedItems.first?.id)
        XCTAssertTrue(router.open(.photo(photoID), in: session.shelf))
        XCTAssertEqual(router.chaptersPath, [.chapter(card.id), .photo(photoID, memoryID: nil)])

        XCTAssertFalse(router.open(.chapter("no-such-chapter"), in: session.shelf))
        XCTAssertEqual(router.chaptersPath, [.chapter(card.id), .photo(photoID, memoryID: nil)], "a link that cannot be placed leaves the page as it is")
    }

    func testALinkThatNeverArrivesStopsWaiting() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await built(session)
        XCTAssertTrue(built)
        let router: PhoneRouter = PhoneRouter()
        let start: Date = Date()
        XCTAssertFalse(router.open(.chapter("not-here-yet"), in: session.shelf, now: start))
        router.retryPending(in: session.shelf, now: start.addingTimeInterval(PhoneRouter.pendingLife / 2))
        XCTAssertEqual(router.pending, .chapter("not-here-yet"))
        router.retryPending(in: session.shelf, now: start.addingTimeInterval(PhoneRouter.pendingLife + 1))
        XCTAssertNil(router.pending)
        XCTAssertEqual(router.chaptersPath, [])
    }

    func testTheAppHoldsALinkUntilItsSessionIsOpen() async throws {
        let app: PhoneApp = PhoneApp(launch: PhoneLaunch(library: .inMemory, scenario: .threeChapters, link: .chapter(DemoSeeder.thirdDemoTripID), isUnitTestHost: false))
        XCTAssertEqual(app.router.pending, .chapter(DemoSeeder.thirdDemoTripID))
        await app.start()
        let session: PhoneSession = try XCTUnwrap(app.session)
        let built: Bool = await built(session)
        XCTAssertTrue(built)
        app.router.retryPending(in: session.shelf)
        XCTAssertEqual(app.router.chaptersPath, [.chapter(DemoSeeder.thirdDemoTripID)])
    }

    // MARK: Status

    func testSharingReadsAsStatus() {
        func facts(_ phase: SharingController.Phase, _ connection: PhoneStatus.Connection = .connected, hint: SyncStatusFacts.Account = .signedIn, joining: SharingController.Joining? = nil, online: Bool = true, pending: Int = 0) -> SyncStatusFacts {
            PhoneStatus.facts(connection: connection, accountHint: hint, phase: phase, joining: joining, sync: CloudSyncEngine.Status(pendingCount: pending), isOnline: online)
        }
        XCTAssertEqual(facts(.unavailable).account, .unavailableInThisBuild)
        XCTAssertEqual(facts(.signedOut).account, .signedOut)
        XCTAssertEqual(facts(.checking, hint: .signedOut).account, .signedOut, "until sharing reads the account, the launch's answer stands")
        XCTAssertEqual(facts(.notShared), SyncStatusFacts(account: .signedIn, sharing: .none))
        XCTAssertEqual(facts(.notShared, joining: .inProgress).sharing, .joining)
        XCTAssertEqual(facts(.invited).sharing, .invited)
        XCTAssertEqual(facts(.shared(isOwner: false), online: false, pending: 3), SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: 3))
        XCTAssertEqual(facts(.shared(isOwner: true), .otherAccount), SyncStatusFacts(account: .signedIn, sharing: .none), "another account's library shows, unshared, until the next launch")
        XCTAssertEqual(facts(.checking, .unknown, hint: .signedOut).account, .signedOut, "signed out, the welcome shows before sharing connects")
        XCTAssertEqual(facts(.checking, .unknown).account, .signedIn, "a phone iCloud cannot answer for shows its library")

        XCTAssertEqual(PhoneStatusRule.entry(facts(.signedOut)), .signInToICloud)
        XCTAssertEqual(PhoneStatusRule.notices(facts(.shared(isOwner: false), online: false, pending: 3)), [.offline(unsent: 3)])
    }

    // MARK: The library on disk

    func testTheLibraryStaysOutOfBackups() throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        try library.prepare()
        XCTAssertTrue(library.isExcludedFromBackup)
    }

    /// Words written for chapters with friends have no other copy, so the
    /// phone's backup may take them, and a library set aside leaves them.
    func testWordsForFriendsAreBesideTheLibraryAndMayBeBackedUp() throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder().appending(path: "Moments"))
        try library.prepare()
        let root: URL = MyWriting.root(besideLibrary: library.folder)
        let writing: MyWriting = MyWriting(root: root, accountID: "account-A")
        try writing.keepDraft("mine", id: "a", place: MyWriting.Place(chapterID: "chapter"))

        let files: [URL] = try FileManager.default.subpathsOfDirectory(atPath: root.path).map { root.appending(path: $0) }
        XCTAssertEqual(files.filter { $0.pathExtension == "json" }.count, 1)
        for url in files + [root] {
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false, url.lastPathComponent)
        }
        try FileManager.default.removeItem(at: library.folder)
        XCTAssertEqual(try writing.contents().entries.first?.draft?.text, "mine")
    }

    func testAnotherAccountMovesTheLibraryAndItsSyncStateAside() throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        try library.prepare()
        try library.apply(.adopt("account-a"))
        XCTAssertEqual(library.owner, "account-a")
        do {
            // The store is never open while it moves: the decision comes first.
            let first: ModelContainer = try library.open()
            first.mainContext.insert(Trip(id: "synthetic-trip", name: "Synthetic trip"))
            try first.mainContext.save()
        }
        let syncFolder: URL = library.syncStateURL.appending(path: "account-a", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: syncFolder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: syncFolder.appending(path: "settings.json"))
        let previews: URL = library.folder.appending(path: "SharedPreviews", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: previews.appending(path: "preview.jpg"))
        try Data("synthetic".utf8).write(to: library.folder.appending(path: "Moments.store.replica"))

        XCTAssertEqual(LibraryOwnership.decide(owner: library.owner, account: "account-a"), .keep)
        let decision: LibraryOwnership.Decision = LibraryOwnership.decide(owner: library.owner, account: "account-b")
        XCTAssertEqual(decision, .moveAside(newOwner: "account-b"))
        let moved: URL = try XCTUnwrap(library.apply(decision))

        XCTAssertEqual(library.owner, "account-b")
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.syncStateURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appending(path: "Moments.store").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appending(path: "Moments.store-owner").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appending(path: "Sync/account-a/settings.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appending(path: "SharedPreviews/preview.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appending(path: "Moments.store.replica").path))
        for companion in library.companionURLs {
            XCTAssertFalse(FileManager.default.fileExists(atPath: companion.path), companion.lastPathComponent)
        }
        let second: ModelContainer = try library.open()
        XCTAssertEqual(try second.mainContext.fetchCount(FetchDescriptor<Trip>()), 0, "the new account starts a new library")
    }

    func testAnAccountMarkNamesNoOne() {
        let mark: String = PhoneAccount.mark(of: "_synthetic-record-name")
        XCTAssertEqual(mark.count, 32)
        XCTAssertFalse(mark.contains("synthetic"))
        XCTAssertEqual(mark, PhoneAccount.mark(of: "_synthetic-record-name"))
        XCTAssertNotEqual(mark, PhoneAccount.mark(of: "_another-record-name"))
    }

    // MARK: Helpers

    private func built(_ session: PhoneSession) async -> Bool {
        await waitUntil { await session.shelf.refresh() && session.shelf.isBuilt }
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () async -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func temporaryFolder() -> URL {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "PhonePageDataTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
    }
}
