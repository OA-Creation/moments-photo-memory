import Foundation
import MomentsCore
import Observation

/// Importing and managing the person's own songs from the slideshow's music
/// menu, for both apps. Each app only lays out its menu and its list.
@MainActor
@Observable
final class SlideshowOwnMusic {
    struct Failure: Equatable {
        let songName: String
        let error: SlideshowSongImportError
    }

    let player: SlideshowAudioPlayer
    private(set) var isImporting = false
    var isPickingFile = false
    var isManaging = false
    var failure: Failure?
    /// The song whose name is being typed in the list.
    var renamingID: String?
    /// The song the person is asked about before it is removed.
    var removing: SlideshowSong?
    /// False once the slideshow closed: an import still ends, but plays nothing.
    @ObservationIgnored private var isOpen = true

    init(player: SlideshowAudioPlayer) { self.player = player }

    var songs: [SlideshowSong] { player.songs?.songs ?? [] }
    /// Something covers the photos, so they wait.
    var coversPhotos: Bool { isPickingFile || isManaging }

    func slideshowOpened() { isOpen = true }
    func slideshowClosed() { isOpen = false }

    func startImport() {
        guard !isImporting, player.songs != nil else { return }
        #if DEBUG
        if let error = Self.failureForUITests {
            // Long enough for the tour to take a picture of "Importing…".
            isImporting = true
            Task {
                try? await Task.sleep(for: .seconds(5))
                isImporting = false
                failure = Failure(songName: "Evening Breeze", error: error)
            }
            return
        }
        #endif
        isPickingFile = true
    }

    func picked(_ result: Result<URL, any Error>) {
        guard case .success(let file) = result else { return }
        Task { await importSong(from: file) }
    }

    func importSong(from file: URL) async {
        guard !isImporting, let store = player.songs else { return }
        let rememberedBefore = player.rememberedPick
        isImporting = true
        defer { isImporting = false }
        do {
            let song = try await store.importSong(from: file)
            if isOpen {
                player.selectSong(song.id)
            } else if player.rememberedPick == rememberedBefore {
                // Something picked in a later slideshow is newer than this import.
                player.remember(.song(id: song.id))
            }
        } catch let error as SlideshowSongImportError {
            guard isOpen else { return }
            failure = Failure(songName: SlideshowSong.title(metadata: nil, originalFileName: file.lastPathComponent), error: error)
        } catch {
            // Cancelled: the person knows.
        }
    }

    func rename(_ song: SlideshowSong, to title: String) { player.songs?.rename(song.id, to: title) }

    func remove(_ song: SlideshowSong) {
        guard player.songs?.remove(song.id) == true else { return }
        // Its name field goes with it, and Esc must close the list again.
        if renamingID == song.id { renamingID = nil }
        player.songWasRemoved(song.id)
    }

    #if DEBUG
    /// The system's file window cannot be driven in a UI test.
    private static var failureForUITests: SlideshowSongImportError? {
        guard TestDataIsolationGuard.isTestProcess else { return nil }
        return ProcessInfo.processInfo.arguments.contains("-MomentsUITestSlideshowMusicFails") ? .notPlayable : nil
    }
    #endif
}
