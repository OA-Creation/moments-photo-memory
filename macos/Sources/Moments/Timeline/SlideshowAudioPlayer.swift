// not-high-risk: rebuildable on-demand cache of public CC0 slideshow audio tracks in Caches; deleted files redownload or fall back to silence
import AVFoundation
import Foundation
import MomentsCore
import Observation

/// Playback state for chapter slideshow background music.
/// Download or decode failures transition quietly to `.silent` with no error UI.
enum SlideshowAudioState: Equatable, Sendable {
    case idle, loading(SlideshowTrack), playing(SlideshowTrack), paused(SlideshowTrack), silent
}

/// Low-level audio playback contract so unit tests run silently without emitting sound.
@MainActor
protocol SlideshowAudioBackend: AnyObject {
    func playLooping(fileURL: URL, volume: Float, fadeIn: TimeInterval) throws
    func pause()
    @discardableResult func resume(volume: Float, fadeIn: TimeInterval) -> Bool
    func stop(fadeOut: TimeInterval)
}

/// Live `AVAudioPlayer` backend shared by macOS and iOS.
/// On iOS, activates `.ambient` so the hardware Ring/Silent switch silences music automatically.
@MainActor
final class AVFoundationSlideshowAudioBackend: SlideshowAudioBackend {
    private var player: AVAudioPlayer?
    private let configureSession: () throws -> Void

    init(configureSession: @escaping () throws -> Void = AVFoundationSlideshowAudioBackend.configurePlatformAudioSession) {
        self.configureSession = configureSession
    }

    nonisolated static func configurePlatformAudioSession() throws {
        #if os(iOS)
        if SlideshowMusicCatalog.iOSFollowsSilentSwitch {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.ambient, mode: .default, options: [])
            try session.setActive(true)
        }
        #endif
    }

    func playLooping(fileURL: URL, volume: Float, fadeIn: TimeInterval) throws {
        try configureSession()
        player?.stop()
        let audioPlayer = try AVAudioPlayer(contentsOf: fileURL)
        audioPlayer.numberOfLoops = -1
        audioPlayer.volume = 0
        guard audioPlayer.prepareToPlay(), audioPlayer.play() else { throw CocoaError(.fileReadCorruptFile) }
        audioPlayer.setVolume(volume, fadeDuration: fadeIn)
        player = audioPlayer
    }

    func pause() { player?.pause() }

    @discardableResult
    func resume(volume: Float, fadeIn: TimeInterval) -> Bool {
        guard let player else { return false }
        if !player.isPlaying { player.play() }
        player.setVolume(volume, fadeDuration: fadeIn)
        return true
    }

    func stop(fadeOut: TimeInterval) {
        guard let current = player else { return }
        if fadeOut > 0, current.isPlaying { current.setVolume(0, fadeDuration: fadeOut) }
        current.stop()
        player = nil
    }
}

/// Shared on-demand slideshow music player for Mac and iPhone.
/// Mac plays gently by default; iPhone uses `.ambient` to follow the hardware silent switch.
/// Each CC0 track downloads once on first selection from a fixed GitHub Release URL into Caches,
/// sending no user data; failures fall back to `.silent` with no error UI.
@MainActor
@Observable
final class SlideshowAudioPlayer {
    private(set) var selectedTrack: SlideshowTrack
    private(set) var isMuted: Bool
    private(set) var state: SlideshowAudioState = .idle
    let cacheDirectory: URL

    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let backend: any SlideshowAudioBackend
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var generation: Int = 0

    nonisolated static var defaultIsMacPlatform: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    nonisolated static func defaultIsMuted(isMac: Bool = defaultIsMacPlatform) -> Bool {
        isMac ? !SlideshowMusicCatalog.macPlaysByDefault : false
    }

    nonisolated static func defaultCacheDirectory() -> URL {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess {
            return TestDataIsolationGuard.testTempURL("Moments-TestSlideshowAudioCache")
        }
        #endif
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Moments", isDirectory: true)
            .appendingPathComponent(SlideshowMusicCatalog.cacheFolderName, isDirectory: true)
    }

    nonisolated static func makePrivacySafeSession(configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = SlideshowMusicCatalog.downloadTimeout
        configuration.timeoutIntervalForResource = SlideshowMusicCatalog.downloadTimeout * 2
        return URLSession(configuration: configuration)
    }

    init(
        defaultTrack: SlideshowTrack = SlideshowMusicCatalog.defaultTrack,
        isMacPlatform: Bool = SlideshowAudioPlayer.defaultIsMacPlatform,
        cacheDirectory: URL = SlideshowAudioPlayer.defaultCacheDirectory(),
        session: URLSession? = nil,
        backend: (any SlideshowAudioBackend)? = nil,
        fileManager: FileManager = .default
    ) {
        self.selectedTrack = defaultTrack
        self.isMuted = Self.defaultIsMuted(isMac: isMacPlatform)
        self.cacheDirectory = cacheDirectory
        self.session = session ?? Self.makePrivacySafeSession()
        self.backend = backend ?? AVFoundationSlideshowAudioBackend()
        self.fileManager = fileManager
    }

    func cachedFileURL(for track: SlideshowTrack) -> URL? {
        SlideshowMusicCatalog.asset(for: track).map { cacheDirectory.appendingPathComponent($0.fileName, isDirectory: false) }
    }

    func isCached(_ track: SlideshowTrack) -> Bool {
        guard let url = cachedFileURL(for: track),
              let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return false }
        return size.intValue > 0
    }

    func start(track: SlideshowTrack? = nil) {
        if let track { selectedTrack = track }
        if isMuted || selectedTrack.isSilent { cancelAndSilence(); return }
        loadAndPlay(selectedTrack)
    }

    func selectTrack(_ track: SlideshowTrack) {
        selectedTrack = track
        if track.isSilent { cancelAndSilence(); return }
        isMuted = false
        loadAndPlay(track)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        if muted { cancelAndSilence(); return }
        if selectedTrack.isSilent { selectedTrack = SlideshowMusicCatalog.defaultTrack }
        loadAndPlay(selectedTrack)
    }

    func toggleMute() { setMuted(!isMuted) }

    func pause() {
        if case .playing(let track) = state {
            backend.pause()
            state = .paused(track)
        } else if case .loading(let track) = state {
            generation &+= 1; loadTask?.cancel(); loadTask = nil
            state = .paused(track)
        }
    }

    func resume() {
        guard !isMuted, !selectedTrack.isSilent, case .paused(let track) = state else { return }
        if isCached(track), backend.resume(volume: SlideshowMusicCatalog.defaultVolume, fadeIn: SlideshowMusicCatalog.fadeInDuration) {
            state = .playing(track)
        } else {
            loadAndPlay(track)
        }
    }

    func stop() {
        generation &+= 1; loadTask?.cancel(); loadTask = nil
        backend.stop(fadeOut: SlideshowMusicCatalog.fadeOutDuration)
        state = .idle
    }

    func waitForCurrentLoad() async { await loadTask?.value }

    private func cancelAndSilence() {
        generation &+= 1; loadTask?.cancel(); loadTask = nil
        backend.stop(fadeOut: SlideshowMusicCatalog.fadeOutDuration)
        state = .silent
    }

    private func loadAndPlay(_ track: SlideshowTrack) {
        generation &+= 1
        let expectedGeneration = generation
        loadTask?.cancel(); loadTask = nil

        guard let asset = SlideshowMusicCatalog.asset(for: track), let localURL = cachedFileURL(for: track) else {
            cancelAndSilence(); return
        }
        if isCached(track) {
            playLocalFile(localURL, track: track)
            return
        }

        state = .loading(track)
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await Self.fetchTrackData(from: asset.remoteURL, session: self.session)
                guard !Task.isCancelled, self.generation == expectedGeneration, !self.isMuted, self.selectedTrack == track else { return }
                try self.writeCacheAtomically(data, to: localURL)
                guard !Task.isCancelled, self.generation == expectedGeneration else { return }
                self.playLocalFile(localURL, track: track)
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == expectedGeneration else { return }
                MomentsLog.notice(.app, "slideshow-audio-download-silent-fallback")
                self.backend.stop(fadeOut: 0)
                self.state = .silent
            }
        }
    }

    private func playLocalFile(_ localURL: URL, track: SlideshowTrack) {
        do {
            try backend.playLooping(fileURL: localURL, volume: SlideshowMusicCatalog.defaultVolume, fadeIn: SlideshowMusicCatalog.fadeInDuration)
            state = .playing(track)
        } catch {
            TestDataIsolationGuard.assertSafeFileURL(localURL, purpose: "SlideshowAudioPlayer")
            try? fileManager.removeItem(at: localURL)
            MomentsLog.notice(.app, "slideshow-audio-playback-silent-fallback")
            backend.stop(fadeOut: 0)
            state = .silent
        }
    }

    private func writeCacheAtomically(_ data: Data, to localURL: URL) throws {
        TestDataIsolationGuard.assertSafeFileURL(cacheDirectory, purpose: "SlideshowAudioPlayer")
        TestDataIsolationGuard.assertSafeFileURL(localURL, purpose: "SlideshowAudioPlayer")
        try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: localURL, options: .atomic)
    }

    private nonisolated static func fetchTrackData(from url: URL, session: URLSession) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
