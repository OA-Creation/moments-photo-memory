import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Whose library is on the phone, and when sharing may connect: the
/// launch's question to iCloud (here a stand-in, as the unsigned test app
/// has no iCloud), the library moved aside for another account and never
/// on a guess, a late answer, signing in while the app runs, and a damaged
/// store. Temporary
/// folders and a defaults suite of their own; nothing reaches iCloud.
@MainActor
final class PhoneAccountTests: XCTestCase {
    private var folders: [URL] = []
    private var suiteName: String = ""
    private var defaults: UserDefaults = .standard

    override func setUp() async throws {
        suiteName = "PhoneAccountTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(temporaryDefaults(suiteName))
    }

    override func tearDown() async throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    func testALateAnswerStillArrivesAfterTheWait() async {
        let slow: Task<PhoneAccount.Check, Never> = Task {
            try? await Task.sleep(for: .milliseconds(500))
            return .signedIn("account-a")
        }
        let early: PhoneAccount.Check = await PhoneAccount.first(of: slow, within: .milliseconds(50))
        XCTAssertEqual(early, .unknown)
        let late: PhoneAccount.Check = await slow.value
        XCTAssertEqual(late, .signedIn("account-a"))

        let quick: Task<PhoneAccount.Check, Never> = Task { .signedOut }
        let answered: PhoneAccount.Check = await PhoneAccount.first(of: quick, within: .seconds(5))
        XCTAssertEqual(answered, .signedOut)
    }

    func testAnotherAccountAtLaunchStartsANewLibrary() async throws {
        let library: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        let session: PhoneSession = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { .signedIn("account-b") })
        let settled: Bool = await waitUntil { !session.isAsking }
        XCTAssertTrue(settled)
        XCTAssertEqual(library.owner, "account-b")
        XCTAssertEqual(try session.container.mainContext.fetchCount(FetchDescriptor<Trip>()), 0)
        XCTAssertEqual(session.status.connection, .connected)
        XCTAssertEqual(session.sharing?.phase, .unavailable, "the unsigned test app only says iCloud is unavailable")
        let backups: [URL] = try FileManager.default.contentsOfDirectory(at: library.folder.appending(path: "Backups", directoryHint: .isDirectory), includingPropertiesForKeys: nil)
        XCTAssertEqual(backups.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backups[0].appending(path: "Moments.store").path))
    }

    func testAGuessNeverMovesALibraryAside() async throws {
        // iCloud does not answer; the last account seen is someone else.
        let unanswered: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        defaults.set("account-b", forKey: PhoneAccount.lastSeenKey)
        let first: PhoneSession = try await PhoneSession.openOwn(library: unanswered, defaults: defaults, lookUp: { .unknown })
        let firstSettled: Bool = await waitUntil { !first.isAsking }
        XCTAssertTrue(firstSettled)
        XCTAssertEqual(unanswered.owner, "account-a")
        XCTAssertEqual(try first.container.mainContext.fetchCount(FetchDescriptor<Trip>()), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unanswered.folder.appending(path: "Backups", directoryHint: .isDirectory).path))
        XCTAssertNotEqual(first.status.connection, .connected)

        // Nobody is signed in; the last account seen is someone else.
        let signedOut: PhoneLibrary = try libraryWithATrip(owner: "account-b")
        defaults.set("account-a", forKey: PhoneAccount.lastSeenKey)
        let second: PhoneSession = try await PhoneSession.openOwn(library: signedOut, defaults: defaults, lookUp: { .signedOut })
        let secondSettled: Bool = await waitUntil { !second.isAsking }
        XCTAssertTrue(secondSettled)
        XCTAssertEqual(signedOut.owner, "account-b")
        XCTAssertEqual(try second.container.mainContext.fetchCount(FetchDescriptor<Trip>()), 1)
        XCTAssertEqual(second.status.entry, .signInToICloud)
    }

    func testTheLaunchWaitsLongerWhenTheLastAccountSeenIsAnothers() async throws {
        let library: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        defaults.set("account-b", forKey: PhoneAccount.lastSeenKey)
        let slow: @MainActor () async -> PhoneAccount.Check = {
            try? await Task.sleep(for: PhoneSession.accountWait + .milliseconds(500))
            return .signedIn("account-b")
        }
        let session: PhoneSession = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: slow)
        XCTAssertEqual(library.owner, "account-b", "the answer came within the longer wait")
        XCTAssertEqual(try session.container.mainContext.fetchCount(FetchDescriptor<Trip>()), 0)
        let settled: Bool = await waitUntil { !session.isAsking }
        XCTAssertTrue(settled)
        XCTAssertEqual(session.status.connection, .connected)
    }

    func testAskingAgainFindsASignInMadeMeanwhile() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        let answers: Answers = Answers([.signedOut, .signedIn("account-d")])
        let session: PhoneSession = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { answers.next() })
        let settled: Bool = await waitUntil { !session.isAsking }
        XCTAssertTrue(settled)
        XCTAssertEqual(session.status.entry, .signInToICloud)

        session.askAgain()
        let connected: Bool = await waitUntil { session.status.connection == .connected }
        XCTAssertTrue(connected)
        XCTAssertEqual(library.owner, "account-d")
        XCTAssertEqual(session.status.entry, .app)
    }

    func testALateAnswerNamingAnotherAccountKeepsSyncingOff() async throws {
        let library: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        defaults.set("account-a", forKey: PhoneAccount.lastSeenKey)
        let session: PhoneSession = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { .unknown })
        let settled: Bool = await waitUntil { !session.isAsking }
        XCTAssertTrue(settled)
        XCTAssertEqual(try session.container.mainContext.fetchCount(FetchDescriptor<Trip>()), 1, "opened as it was")
        XCTAssertEqual(session.status.connection, .unknown)
        XCTAssertEqual(session.status.entry, .app)

        session.settle(.signedIn("account-b"))
        XCTAssertEqual(session.status.connection, .otherAccount)
        XCTAssertEqual(session.sharing?.phase, .checking, "sharing never connected")
        XCTAssertEqual(session.status.entry, .app)
        XCTAssertEqual(library.owner, "account-a", "it moves aside at a launch that hears iCloud in time, never under the open store")
        XCTAssertEqual(LibraryOwnership.decide(owner: library.owner, account: "account-b"), .moveAside(newOwner: "account-b"))

        session.settle(.signedIn("account-a"))
        XCTAssertEqual(session.status.connection, .connected)
    }

    func testSigningInWhileTheAppRunsLeavesTheWelcome() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        let session: PhoneSession = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { .signedOut })
        let settled: Bool = await waitUntil { !session.isAsking }
        XCTAssertTrue(settled)
        XCTAssertEqual(session.status.entry, .signInToICloud)
        XCTAssertEqual(session.sharing?.phase, .checking)
        XCTAssertNil(library.owner)

        session.settle(.signedIn("account-c"))
        XCTAssertEqual(library.owner, "account-c", "an unmarked library becomes the account's")
        XCTAssertEqual(session.status.connection, .connected)
        XCTAssertEqual(session.status.entry, .app)
    }

    func testADamagedStoreTakesItsSyncStateAside() throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        try library.prepare()
        try Data("not a database".utf8).write(to: library.storeURL)
        let syncFolder: URL = library.syncStateURL.appending(path: "account-a", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: syncFolder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: syncFolder.appending(path: "settings.json"))
        try drawFilm(in: library)

        let container: ModelContainer = try library.open(notices: defaults)
        XCTAssertNotNil(DrawnFilmShelf(library: library.folder).shown(for: "synthetic-trip"), "iCloud does not have the films: they stay")
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Trip>()), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.syncStateURL.path), "the new store fetches everything again")
        let backups: [URL] = try FileManager.default.contentsOfDirectory(at: library.folder.appending(path: "Backups", directoryHint: .isDirectory), includingPropertiesForKeys: nil)
        XCTAssertEqual(backups.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backups[0].appending(path: "Moments.store").path), "the damaged store is kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backups[0].appending(path: "Sync/account-a/settings.json").path))
    }

    /// The films hold the words of the person before: they go aside with the library.
    func testAnotherAccountDoesNotFindTheFilmsOfTheOneBefore() throws {
        let library: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        try drawFilm(in: library)
        let backup: URL = try XCTUnwrap(library.apply(.moveAside(newOwner: "account-b")))
        XCTAssertNil(DrawnFilmShelf(library: library.folder).shown(for: "synthetic-trip"))
        XCTAssertNotNil(DrawnFilmShelf(library: backup).shown(for: "synthetic-trip"), "moved, not deleted")
    }

    /// The app was closed after the store and its mark had moved, before the films had.
    func testAMoveThatWasCutShortGoesOnAtTheNextLaunch() throws {
        let library: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        try drawFilm(in: library)
        try FileManager.default.removeItem(at: library.ownerCopyURL)
        try library.apply(.keep)
        _ = try MomentsPersistence.backUpStoreSet(at: library.storeURL, now: .now)

        let decision: LibraryOwnership.Decision = LibraryOwnership.decide(owner: library.owner, account: "account-b")
        XCTAssertEqual(decision, .moveAside(newOwner: "account-b"))
        let backup: URL = try XCTUnwrap(library.apply(decision))
        XCTAssertNil(DrawnFilmShelf(library: library.folder).shown(for: "synthetic-trip"))
        XCTAssertNotNil(DrawnFilmShelf(library: backup).shown(for: "synthetic-trip"))
        XCTAssertEqual(library.owner, "account-b")
    }

    /// The films outlive a damaged store, so the new store is still the same account's.
    func testADamagedStoreIsNotTheNextAccountsWithItsFilms() throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        try library.prepare()
        try library.mark(owner: "account-a")
        try Data("not a database".utf8).write(to: library.storeURL)
        try drawFilm(in: library)
        _ = try library.open(notices: defaults)
        XCTAssertNotNil(DrawnFilmShelf(library: library.folder).shown(for: "synthetic-trip"))
        XCTAssertEqual(library.owner, "account-a")
        XCTAssertEqual(LibraryOwnership.decide(owner: library.owner, account: "account-b"), .moveAside(newOwner: "account-b"))
    }

    /// The person's slideshow songs go the way of the films: aside with another
    /// account, also after a move cut short, and kept when only the store is damaged.
    func testAnotherAccountDoesNotFindTheSongsOfTheOneBefore() throws {
        let library: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        try keepSong(in: library)
        let backup: URL = try XCTUnwrap(library.apply(.moveAside(newOwner: "account-b")))
        XCTAssertEqual(songTitles(in: library.folder), [])
        XCTAssertEqual(songTitles(in: backup), ["Synthetic song"], "moved, not deleted")
    }

    func testSongsLeftByAMoveCutShortGoAsideAtTheNextLaunch() throws {
        let library: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        try keepSong(in: library)
        _ = try MomentsPersistence.backUpStoreSet(at: library.storeURL, now: .now)
        let backup: URL = try XCTUnwrap(library.apply(LibraryOwnership.decide(owner: library.owner, account: "account-b")))
        XCTAssertEqual(songTitles(in: library.folder), [])
        XCTAssertEqual(songTitles(in: backup), ["Synthetic song"])
    }

    func testADamagedStoreKeepsTheSongs() throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        try library.prepare()
        try Data("not a database".utf8).write(to: library.storeURL)
        try keepSong(in: library)
        _ = try library.open(notices: defaults)
        XCTAssertEqual(songTitles(in: library.folder), ["Synthetic song"])
    }

    // MARK: Helpers

    private func keepSong(in library: PhoneLibrary) throws {
        let song: SlideshowSong = SlideshowSong(id: "s1", title: "Synthetic song", fileName: "s1.m4a", duration: 1, sha256: "x", addedAt: Date(timeIntervalSince1970: 1))
        try FileManager.default.createDirectory(at: library.songsURL, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: library.songsURL.appending(path: song.fileName))
        try JSONEncoder().encode(song).write(to: library.songsURL.appending(path: "s1.json"))
    }

    private func songTitles(in folder: URL) -> [String] {
        SlideshowSongStore(folder: SlideshowSongStore.folder(inLibrary: folder)).songs.map(\.title)
    }

    private func drawFilm(in library: PhoneLibrary) throws {
        try DrawnFilmShelf(library: library.folder).save(DrawnFilmShelf.Making(
            chapterID: "synthetic-trip", filmID: UUID(), startedAt: Date(timeIntervalSince1970: 1), photoIDs: ["p1": "synthetic-photo"], model: "test-film-model"
        ))
    }

    /// iCloud's answers in turn, then no answer.
    @MainActor
    private final class Answers {
        private var queue: [PhoneAccount.Check]
        init(_ queue: [PhoneAccount.Check]) { self.queue = queue }
        func next() -> PhoneAccount.Check { queue.isEmpty ? .unknown : queue.removeFirst() }
    }

    private func libraryWithATrip(owner: String) throws -> PhoneLibrary {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        try library.prepare()
        try library.apply(.adopt(owner))
        do {
            let container: ModelContainer = try library.open(notices: defaults)
            container.mainContext.insert(Trip(id: "synthetic-trip", name: "Synthetic trip"))
            try container.mainContext.save()
        }
        return library
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func temporaryFolder() -> URL {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "PhoneAccountTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
    }
}
