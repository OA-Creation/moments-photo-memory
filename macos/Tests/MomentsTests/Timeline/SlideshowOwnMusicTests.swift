import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
private final class SongSpyBackend: SlideshowAudioBackend {
    var played: [URL] = []
    var playError: (any Error)?

    func playLooping(fileURL: URL, volume: Float, fadeIn: TimeInterval) throws {
        if let playError { throw playError }
        played.append(fileURL)
    }
    func pause() {}
    func resume(volume: Float, fadeIn: TimeInterval) -> Bool { !played.isEmpty }
    func stop(fadeOut: TimeInterval) {}
}

/// Playing the person's own songs, and importing them from the slideshow.
@MainActor
final class SlideshowOwnMusicTests: XCTestCase {
    private var root: URL!
    private var picks: UserDefaults!
    private var suite = ""
    private let backend = SongSpyBackend()

    override func setUp() async throws {
        try await super.setUp()
        suite = "SlideshowOwnMusicTests-\(UUID().uuidString)"
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        picks = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        picks.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func makeStore(playable: Bool = true) -> SlideshowSongStore {
        SlideshowSongStore(folder: root.appendingPathComponent("songs", isDirectory: true), inspect: { _ in playable ? .init(title: nil, duration: 12) : nil })
    }

    private func makePlayer(_ store: SlideshowSongStore) -> SlideshowAudioPlayer {
        SlideshowAudioPlayer(
            defaultTrack: .acousticGuitar, isMacPlatform: false, cacheDirectory: root.appendingPathComponent("cache", isDirectory: true),
            backend: backend, allowNetworkDownload: false, songs: store, picks: picks
        )
    }

    private func file(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    func testAnImportedSongPlaysAndIsRememberedForTheNextSlideshow() async throws {
        let store = makeStore()
        let player = makePlayer(store)
        let music = SlideshowOwnMusic(player: player)
        await music.importSong(from: try file("Evening Breeze.mp3"))

        let song = try XCTUnwrap(store.songs.first)
        XCTAssertEqual(player.selectedSong, song)
        XCTAssertEqual(player.state, .playing(.song(id: song.id)))
        XCTAssertEqual(backend.played, [store.fileURL(for: song)])
        XCTAssertFalse(music.isImporting)
        XCTAssertEqual(makePlayer(makeStore()).selected, .song(id: song.id))
    }

    func testMutingIsNotRememberedAndUnmutingReturnsToTheSong() async throws {
        let store = makeStore()
        let player = makePlayer(store)
        let song = try await store.importSong(from: file("a.mp3"))
        player.selectSong(song.id)
        player.selectTrack(.none)
        XCTAssertEqual(player.state, .silent)
        XCTAssertEqual(makePlayer(store).selected, .song(id: song.id))

        player.toggleMute()
        XCTAssertEqual(player.state, .playing(.song(id: song.id)))
    }

    func testRemovingTheSongThatPlaysGoesBackToTheDefaultTrack() async throws {
        let store = makeStore()
        let player = makePlayer(store)
        let music = SlideshowOwnMusic(player: player)
        await music.importSong(from: try file("a.mp3"))
        music.remove(try XCTUnwrap(store.songs.first))

        XCTAssertTrue(store.songs.isEmpty)
        XCTAssertEqual(player.selected, .track(.acousticGuitar))
        XCTAssertEqual(makePlayer(store).selected, .track(.acousticGuitar))
    }

    func testASongThatCannotBePlayedIsNotDeleted() async throws {
        let store = makeStore()
        let player = makePlayer(store)
        let song = try await store.importSong(from: file("a.mp3"))
        backend.playError = SlideshowAudioBackendError.corruptAudioFile
        player.selectSong(song.id)

        XCTAssertEqual(player.state, .silent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL(for: song).path))
        XCTAssertEqual(store.songs, [song])
    }

    func testAnImportThatEndsAfterClosingIsKeptButPlaysNothing() async throws {
        let store = makeStore()
        let player = makePlayer(store)
        let music = SlideshowOwnMusic(player: player)
        music.slideshowClosed()
        await music.importSong(from: try file("a.mp3"))

        let song = try XCTUnwrap(store.songs.first)
        XCTAssertEqual(backend.played, [])
        XCTAssertEqual(makePlayer(store).selected, .song(id: song.id))
    }

    func testALateImportDoesNotReplaceANewerPick() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let store = SlideshowSongStore(folder: root.appendingPathComponent("songs", isDirectory: true), inspect: { _ in
            started.continuation.finish()
            for await _ in gate.stream {}
            return .init(title: nil, duration: 12)
        })
        let music = SlideshowOwnMusic(player: makePlayer(store))
        let source = try file("a.mp3")
        let importing = Task { await music.importSong(from: source) }
        for await _ in started.stream {}
        music.slideshowClosed()
        makePlayer(store).selectTrack(.gentleRain)
        gate.continuation.finish()
        await importing.value

        XCTAssertEqual(store.songs.count, 1)
        XCTAssertEqual(makePlayer(store).selected, .track(.gentleRain))
    }

    func testRemovingTheSongBeingRenamedEndsTheRename() async throws {
        let store = makeStore()
        let music = SlideshowOwnMusic(player: makePlayer(store))
        let first = try await store.importSong(from: file("a.mp3"))
        let second = try await store.importSong(from: file("b.mp3"))
        music.renamingID = second.id
        music.remove(first)
        XCTAssertEqual(music.renamingID, second.id)
        music.remove(second)
        XCTAssertNil(music.renamingID)
    }

    func testAFailedImportNamesTheSongAndKeepsTheMusic() async throws {
        let player = makePlayer(makeStore(playable: false))
        let music = SlideshowOwnMusic(player: player)
        await music.importSong(from: try file("Evening Breeze.m4p"))

        XCTAssertEqual(music.failure, .init(songName: "Evening Breeze", error: .notPlayable))
        XCTAssertEqual(player.selected, .track(.acousticGuitar))
        XCTAssertFalse(music.isImporting)
    }
}
