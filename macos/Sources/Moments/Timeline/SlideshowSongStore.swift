// high-risk: slideshow songs: the person's imported music and the names they gave it
import AVFoundation
import CryptoKit
import Foundation
import MomentsCore
import Observation

enum SlideshowSongImportError: Error, Equatable {
    /// Still in iCloud, and it could not be downloaded now.
    case notDownloaded
    /// Copy-protected, damaged, or not music.
    case notPlayable
    /// The copy could not be written, for example because the disk is full.
    case notCopied
}

/// The person's own slideshow songs, for both apps. A song is two files in one
/// folder: the copied music and a small `.json` beside it, written last, so an
/// import that breaks off leaves no half song in the list.
@MainActor
@Observable
final class SlideshowSongStore {
    struct Inspected: Equatable, Sendable {
        var title: String?
        var duration: TimeInterval
    }

    /// One store for the app: opening it clears what a broken-off import left.
    /// Not before the library is open: on the iPhone another account's songs
    /// are moved aside then (`PhoneLibrary.apply`).
    static let shared: SlideshowSongStore = {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return makeForTests() }
        #endif
        return SlideshowSongStore()
    }()

    nonisolated static let folderName = "SlideshowSongs"
    nonisolated private static let incomingPrefix = "incoming-"

    private(set) var songs: [SlideshowSong] = []
    let folder: URL
    @ObservationIgnored private let inspect: @Sendable (URL) async -> Inspected?

    nonisolated static func folder(inLibrary library: URL) -> URL {
        library.appendingPathComponent(folderName, isDirectory: true)
    }

    nonisolated static func defaultFolder() -> URL {
        let base = TestDataIsolationGuard.isTestProcess
            ? TestDataIsolationGuard.testTempURL("MomentsTestSlideshowSongs")
            : MomentsPersistence.defaultStoreFolder()
        return folder(inLibrary: base)
    }

    init(
        folder: URL = SlideshowSongStore.defaultFolder(),
        inspect: @escaping @Sendable (URL) async -> Inspected? = SlideshowSongStore.inspectAudio
    ) {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SlideshowSongStore")
        self.folder = folder
        self.inspect = inspect
        Self.removeUnfinishedImports(in: folder)
        songs = Self.readSongs(in: folder)
    }

    func fileURL(for song: SlideshowSong) -> URL { folder.appendingPathComponent(song.fileName, isDirectory: false) }

    /// Copies one picked file in, downloading it from iCloud first if needed.
    /// The same music picked again gives the song that is already here.
    func importSong(from source: URL) async throws -> SlideshowSong {
        let id = UUID().uuidString
        let ext = source.pathExtension.lowercased()
        let fileName = ext.isEmpty ? id : "\(id).\(ext)"
        // The extension stays last: the audio reader goes by it.
        let incoming = folder.appendingPathComponent(Self.incomingPrefix + fileName, isDirectory: false)
        defer { try? FileManager.default.removeItem(at: incoming) }

        let hash = try await Self.copy(source, to: incoming)
        try Task.checkCancellation()
        if let known = knownSong(hash) { return known }
        let inspected: Inspected? = await inspect(incoming)
        // First, or a cancelled check would read as a file that cannot be played.
        try Task.checkCancellation()
        guard let found = inspected else { throw SlideshowSongImportError.notPlayable }
        // Another import of the same file may have ended during the check.
        if let known = knownSong(hash) { return known }

        let title = SlideshowSong.title(metadata: found.title, originalFileName: source.lastPathComponent)
        let song = SlideshowSong(id: id, title: title, fileName: fileName, duration: found.duration, sha256: hash, addedAt: .now)
        let kept = fileURL(for: song)
        do {
            try FileManager.default.moveItem(at: incoming, to: kept)
            try write(song)
        } catch {
            try? FileManager.default.removeItem(at: kept)
            throw SlideshowSongImportError.notCopied
        }
        // A listed song with this music got here only because its file vanished.
        songs = SlideshowSong.inMenuOrder(songs.filter { $0.sha256 != hash } + [song])
        return song
    }

    /// A listed song with this music, if its file is really there.
    private func knownSong(_ hash: String) -> SlideshowSong? {
        songs.first { $0.sha256 == hash && FileManager.default.fileExists(atPath: fileURL(for: $0).path) }
    }

    /// False when the name is empty or cannot be saved; the old name stays.
    @discardableResult
    func rename(_ id: String, to title: String) -> Bool {
        guard let index = songs.firstIndex(where: { $0.id == id }), let renamed = songs[index].renamed(to: title) else { return false }
        do { try write(renamed) } catch { return false }
        songs[index] = renamed
        return true
    }

    /// Removes the app's copy only; the person's own file is never touched.
    @discardableResult
    func remove(_ id: String) -> Bool {
        guard let song = songs.first(where: { $0.id == id }) else { return false }
        do { try FileManager.default.removeItem(at: Self.noteURL(for: id, in: folder)) } catch { return false }
        try? FileManager.default.removeItem(at: fileURL(for: song))
        songs.removeAll { $0.id == id }
        return true
    }

    #if DEBUG
    /// UI tests: an empty folder, or three made-up silent songs with
    /// `-MomentsUITestSlideshowSongs`.
    private static func makeForTests() -> SlideshowSongStore {
        let folder = defaultFolder()
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "SlideshowSongStore.makeForTests")
        try? FileManager.default.removeItem(at: folder)
        let store = SlideshowSongStore(folder: folder)
        guard ProcessInfo.processInfo.arguments.contains("-MomentsUITestSlideshowSongs") else { return store }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let made: [(title: String, duration: TimeInterval)] = [("Evening Breeze", 222), ("Afternoon by the Sea", 255), ("First Dance", 178)]
        for (index, entry) in made.enumerated() {
            let song = SlideshowSong(
                id: "test-song-\(index)", title: entry.title, fileName: "test-song-\(index).wav", duration: entry.duration,
                sha256: "test-\(index)", addedAt: Date(timeIntervalSince1970: TimeInterval(index))
            )
            try? silentSound().write(to: store.fileURL(for: song))
            try? store.write(song)
        }
        store.songs = readSongs(in: folder)
        return store
    }

    /// One second of silence as a WAV file (8 kHz, 8 bit, mono).
    private static func silentSound() -> Data {
        func number(_ value: UInt32, bytes: Int) -> Data { Data((0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }) }
        let samples = Data(repeating: 128, count: 8_000)
        var data = Data("RIFF".utf8)
        data.append(number(UInt32(36 + samples.count), bytes: 4))
        data.append(Data("WAVEfmt ".utf8))
        let format: [(value: UInt32, bytes: Int)] = [(16, 4), (1, 2), (1, 2), (8_000, 4), (8_000, 4), (1, 2), (8, 2)]
        for field in format { data.append(number(field.value, bytes: field.bytes)) }
        data.append(Data("data".utf8))
        data.append(number(UInt32(samples.count), bytes: 4))
        data.append(samples)
        return data
    }
    #endif

    // MARK: - Files

    nonisolated private static func noteURL(for id: String, in folder: URL) -> URL {
        folder.appendingPathComponent("\(id).json", isDirectory: false)
    }

    private func write(_ song: SlideshowSong) throws {
        try JSONEncoder().encode(song).write(to: Self.noteURL(for: song.id, in: folder), options: .atomic)
    }

    nonisolated private static func removeUnfinishedImports(in folder: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(incomingPrefix) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name, isDirectory: false))
        }
    }

    /// Lists the songs whose music is there. A note that cannot be read is
    /// skipped and left as it is, never deleted.
    nonisolated private static func readSongs(in folder: URL) -> [SlideshowSong] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let found: [SlideshowSong] = files.compactMap { file in
            guard file.pathExtension == "json",
                  let data = try? Data(contentsOf: file),
                  let song = try? JSONDecoder().decode(SlideshowSong.self, from: data),
                  file.lastPathComponent == "\(song.id).json",
                  song.fileName == (song.fileName as NSString).lastPathComponent,
                  FileManager.default.fileExists(atPath: folder.appendingPathComponent(song.fileName).path) else { return nil }
            return song
        }
        return SlideshowSong.inMenuOrder(found)
    }

    /// Copies through a file coordinator, which downloads an iCloud Drive file
    /// first, and returns the copy's SHA-256. Cancelling the task stops the wait.
    nonisolated private static func copy(_ source: URL, to destination: URL) async throws -> String {
        let coordinator = CoordinatorBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                // The coordinator blocks while iCloud downloads: not on Swift's own threads.
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try copyNow(source, to: destination, coordinator: coordinator.value) })
                }
            }
        } onCancel: {
            coordinator.value.cancel()
        }
    }

    nonisolated private static func copyNow(_ source: URL, to destination: URL, coordinator: NSFileCoordinator) throws -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let cloud = try? source.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        let waitsForCloud = cloud?.isUbiquitousItem == true && cloud?.ubiquitousItemDownloadingStatus != .current

        var coordinationError: NSError?
        var copied: Result<Void, any Error>?
        coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { readable in
            copied = Result {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                // The music itself, not a link to it.
                try FileManager.default.copyItem(at: readable.resolvingSymlinksInPath(), to: destination)
                // A copy of a file locked in Finder is locked too, and could not be renamed or removed.
                try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: destination.path)
            }
        }
        if let coordinationError, coordinationError.domain == NSCocoaErrorDomain, coordinationError.code == NSUserCancelledError {
            throw CancellationError()
        }
        switch copied {
        case .success?: break
        // The file was readable, so the copy itself failed.
        case .failure?: throw SlideshowSongImportError.notCopied
        case nil: throw waitsForCloud ? SlideshowSongImportError.notDownloaded : SlideshowSongImportError.notCopied
        }
        do { return try sha256(of: destination) } catch { throw SlideshowSongImportError.notCopied }
    }

    nonisolated private static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Nil when this device cannot play the file: protected, damaged or not music.
    nonisolated static func inspectAudio(_ file: URL) async -> Inspected? {
        let asset = AVURLAsset(url: file)
        guard let (protected, length) = try? await asset.load(.hasProtectedContent, .duration), !protected else { return nil }
        // The slideshow plays with AVAudioPlayer, so that is what has to accept it.
        guard let player = try? AVAudioPlayer(contentsOf: file), player.duration > 0 else { return nil }
        let metadata: [AVMetadataItem] = (try? await asset.load(.commonMetadata)) ?? []
        let titleItem = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle).first
        let title: String? = try? await titleItem?.load(.stringValue)
        let seconds = length.seconds
        return Inspected(title: title, duration: seconds.isFinite && seconds > 0 ? seconds : player.duration)
    }
}

/// `NSFileCoordinator.cancel()` may be called from any thread.
private final class CoordinatorBox: @unchecked Sendable {
    let value = NSFileCoordinator()
}
