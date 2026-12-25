import AVFoundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class SlideshowSongStoreTests: XCTestCase {
    private var root: URL!
    private var folder: URL { root.appendingPathComponent("songs", isDirectory: true) }

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("slideshow-songs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func makeStore() -> SlideshowSongStore {
        SlideshowSongStore(folder: folder, inspect: { _ in .init(title: nil, duration: 12) })
    }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func filesInFolder() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func testImportCopiesTheFileAndSurvivesARestart() async throws {
        let source = try file("Evening Breeze.mp3", "music")
        let song = try await makeStore().importSong(from: source)
        XCTAssertEqual(song.title, "Evening Breeze")
        XCTAssertEqual(song.duration, 12)

        try FileManager.default.removeItem(at: source)
        let reopened = makeStore()
        XCTAssertEqual(reopened.songs.map(\.id), [song.id])
        XCTAssertEqual(try Data(contentsOf: reopened.fileURL(for: song)), Data("music".utf8))
        XCTAssertEqual(filesInFolder().count, 2, "one music file and its note, nothing left over")
    }

    func testTheSameMusicIsKeptOnce() async throws {
        let store = makeStore()
        let first = try await store.importSong(from: file("a.mp3", "same"))
        let again = try await store.importSong(from: file("b.mp3", "same"))
        XCTAssertEqual(again, first)
        XCTAssertEqual(store.songs.count, 1)
        XCTAssertEqual(filesInFolder().count, 2)
    }

    func testALinkedOrLockedFileGivesACopyOfItsOwn() async throws {
        let store = makeStore()
        let linked = try file("linked.mp3", "linked")
        let link = root.appendingPathComponent("link.mp3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: linked)
        let first = try await store.importSong(from: link)
        try FileManager.default.removeItem(at: linked)
        XCTAssertEqual(try Data(contentsOf: store.fileURL(for: first)), Data("linked".utf8))

        let locked = try file("locked.mp3", "locked")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        let second = try await store.importSong(from: locked)
        XCTAssertTrue(store.remove(second.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(for: second).path))
    }

    func testMusicWhoseCopyVanishedCanBeImportedAgain() async throws {
        let store = makeStore()
        let source = try file("a.mp3", "a")
        let first = try await store.importSong(from: source)
        try FileManager.default.removeItem(at: store.fileURL(for: first))
        let again = try await store.importSong(from: source)
        XCTAssertEqual(store.songs, [again])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL(for: again).path))
    }

    func testAFileThatCannotBePlayedLeavesNothingBehind() async throws {
        let store = SlideshowSongStore(folder: folder)
        do {
            _ = try await store.importSong(from: file("broken.mp3", "not music"))
            XCTFail("a broken file was imported")
        } catch {
            XCTAssertEqual(error as? SlideshowSongImportError, .notPlayable)
        }
        XCTAssertTrue(store.songs.isEmpty)
        XCTAssertEqual(filesInFolder(), [])
    }

    func testACancelledImportIsNotReportedAsABadFile() async throws {
        let checking = expectation(description: "the check of the copied file began")
        let store = SlideshowSongStore(folder: folder, inspect: { _ in
            checking.fulfill()
            try? await Task.sleep(for: .seconds(60))
            return nil
        })
        let source = try file("one.mp3", "1")
        let running = Task { try await store.importSong(from: source) }
        await fulfillment(of: [checking], timeout: 10)
        running.cancel()
        do {
            _ = try await running.value
            XCTFail("a cancelled import went through")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(filesInFolder(), [])
    }

    func testAMissingFileFails() async throws {
        let store = makeStore()
        do {
            _ = try await store.importSong(from: root.appendingPathComponent("gone.mp3"))
            XCTFail("a missing file was imported")
        } catch {
            XCTAssertEqual(error as? SlideshowSongImportError, .notCopied)
        }
        XCTAssertEqual(filesInFolder(), [])
    }

    func testRenameAndRemoveAreKeptAndLeaveTheOriginalAlone() async throws {
        let store = makeStore()
        let source = try file("one.mp3", "1")
        let one = try await store.importSong(from: source)
        let two = try await store.importSong(from: file("two.mp3", "2"))

        XCTAssertTrue(store.rename(one.id, to: " First Dance "))
        XCTAssertFalse(store.rename(one.id, to: "  "))
        XCTAssertEqual(makeStore().songs.map(\.title), ["First Dance", "two"])

        XCTAssertTrue(store.remove(one.id))
        XCTAssertFalse(store.remove(one.id))
        XCTAssertEqual(makeStore().songs.map(\.id), [two.id])
        XCTAssertEqual(filesInFolder().count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testAnUnreadableNoteIsSkippedAndNotDeleted() async throws {
        let song = try await makeStore().importSong(from: file("one.mp3", "1"))
        let note = folder.appendingPathComponent("\(song.id).json")
        try Data("{".utf8).write(to: note)
        XCTAssertTrue(makeStore().songs.isEmpty)
        XCTAssertEqual(filesInFolder().count, 2)
    }

    func testWhatABrokenOffImportLeftIsClearedAtTheNextStart() async throws {
        let song = try await makeStore().importSong(from: file("one.mp3", "1"))
        try Data("half".utf8).write(to: folder.appendingPathComponent("incoming-x.mp3"))
        XCTAssertEqual(makeStore().songs.map(\.id), [song.id])
        XCTAssertEqual(filesInFolder().count, 2)
    }

    func testARealSoundFileIsAccepted() async throws {
        let source = root.appendingPathComponent("tone.wav")
        try Self.writeTone(to: source)
        let song = try await SlideshowSongStore(folder: folder).importSong(from: source)
        XCTAssertEqual(song.title, "tone")
        XCTAssertEqual(song.duration, 1, accuracy: 0.05)
    }

    /// One second of a quiet tone, made here so no audio file is committed.
    private static func writeTone(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
        buffer.frameLength = 22_050
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<22_050 { samples[index] = 0.1 * sin(Float(index) * 0.125) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 22_050, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ]
        let output = try AVAudioFile(forWriting: url, settings: settings)
        try output.write(from: buffer)
    }
}
