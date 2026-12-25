// not-high-risk: rebuildable on-demand cache of public CC0 slideshow audio tracks in Caches; deleted files redownload or fall back to silence
import AVFoundation
import CryptoKit
import Foundation
import MomentsCore
import Observation

/// Playback state for chapter slideshow background music.
/// Download or decode failures transition quietly to `.silent` with no error UI.
enum SlideshowAudioState: Equatable, Sendable {
    case idle, loading(SlideshowPick), playing(SlideshowPick), paused(SlideshowPick), pending(SlideshowPick), silent
}

/// Distinguishes transient audio-session failures from genuinely corrupt cached audio files.
enum SlideshowAudioBackendError: Error, Equatable, Sendable {
    case audioSessionUnavailable, corruptAudioFile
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
    private var fadeOutTask: Task<Void, Never>?
    private let configureSession: () throws -> Void
    private let deactivateSession: () -> Void

    init(
        configureSession: @escaping () throws -> Void = AVFoundationSlideshowAudioBackend.configurePlatformAudioSession,
        deactivateSession: @escaping () -> Void = AVFoundationSlideshowAudioBackend.deactivatePlatformAudioSession
    ) {
        self.configureSession = configureSession
        self.deactivateSession = deactivateSession
    }

    deinit { fadeOutTask?.cancel() }

    nonisolated static func configurePlatformAudioSession() throws {
        #if os(iOS)
        if SlideshowMusicCatalog.iOSFollowsSilentSwitch {
            let session = AVAudioSession.sharedInstance()
            AudioSessionOrder.shared.waitForEarlier()
            try session.setCategory(.ambient, mode: .default, options: [])
            try session.setActive(true)
        }
        #endif
    }

    nonisolated static func deactivatePlatformAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func playLooping(fileURL: URL, volume: Float, fadeIn: TimeInterval) throws {
        cancelFadeOut()
        do { try configureSession() } catch { throw SlideshowAudioBackendError.audioSessionUnavailable }
        player?.stop()
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: fileURL)
            audioPlayer.numberOfLoops = -1
            audioPlayer.volume = 0
            guard audioPlayer.prepareToPlay(), audioPlayer.play() else { throw SlideshowAudioBackendError.corruptAudioFile }
            audioPlayer.setVolume(AppSound.volume(volume), fadeDuration: fadeIn)
            player = audioPlayer
        } catch let err as SlideshowAudioBackendError {
            throw err
        } catch {
            throw SlideshowAudioBackendError.corruptAudioFile
        }
    }

    func pause() {
        cancelFadeOut()
        player?.pause()
    }

    @discardableResult
    func resume(volume: Float, fadeIn: TimeInterval) -> Bool {
        cancelFadeOut()
        guard let player else { return false }
        player.volume = 0
        guard player.play() else { return false }
        player.setVolume(AppSound.volume(volume), fadeDuration: fadeIn)
        return true
    }

    func stop(fadeOut: TimeInterval) {
        cancelFadeOut()
        guard let current = player else {
            deactivateSession()
            return
        }
        player = nil
        if fadeOut > 0, current.isPlaying {
            current.setVolume(0, fadeDuration: fadeOut)
            fadeOutTask = Task { [weak self, current] in
                try? await Task.sleep(for: .seconds(fadeOut))
                current.stop()
                guard !Task.isCancelled else { return }
                self?.deactivateSession()
            }
        } else {
            current.stop()
            deactivateSession()
        }
    }

    private func cancelFadeOut() {
        fadeOutTask?.cancel()
        fadeOutTask = nil
    }
}

/// Shared on-demand slideshow music player for Mac and iPhone.
/// Mac plays gently by default; iPhone uses `.ambient` to follow the hardware silent switch.
/// Each CC0 track downloads once on first selection from a fixed GitHub Release URL into Caches,
/// verified with SHA-256 and sending no user data; failures fall back to `.silent` with no error UI.
@MainActor
@Observable
final class SlideshowAudioPlayer {
    private(set) var selected: SlideshowPick
    private(set) var isMuted: Bool
    private(set) var state: SlideshowAudioState = .idle
    let cacheDirectory: URL
    /// The person's own songs; nil in tests that do not need them.
    let songs: SlideshowSongStore?

    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let backend: any SlideshowAudioBackend
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private let allowNetworkDownload: Bool
    @ObservationIgnored private let expectedSHA256: @Sendable (SlideshowMusicAsset) -> String
    /// Where the last pick is remembered on this device; nil remembers nothing.
    @ObservationIgnored private let picks: UserDefaults?
    @ObservationIgnored private let defaultTrack: SlideshowTrack
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var generation: Int = 0
    // The slideshow can pause even when audio is muted, idle or unavailable.
    @ObservationIgnored private var slideshowPaused = false

    nonisolated static let pickKey = "moments.slideshow.music"

    /// The player of the apps' slideshows. UI tests start from the default
    /// track every time, so one test's pick never reaches the next.
    static func live(isMacPlatform: Bool = defaultIsMacPlatform) -> SlideshowAudioPlayer {
        let isTest: Bool = isTestEnvironment()
        // A demo launch is no test process, so its store would be the real one.
        let songs: SlideshowSongStore? = isTest && !TestDataIsolationGuard.isTestProcess ? nil : .shared
        return SlideshowAudioPlayer(isMacPlatform: isMacPlatform, songs: songs, picks: isTest ? nil : .standard)
    }

    private nonisolated static let defaultSession = makePrivacySafeSession()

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

    nonisolated static func isTestEnvironment(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if TestDataIsolationGuard.isTestProcess || environment["XCTestConfigurationFilePath"] != nil { return true }
        return arguments.contains {
            $0.hasPrefix("-MomentsUITest") || $0 == "-MomentsPhoneScenario" || $0 == "-MomentsPhoneShowcase"
        }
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
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = SlideshowMusicCatalog.downloadTimeout
        configuration.timeoutIntervalForResource = SlideshowMusicCatalog.downloadTimeout * 2
        return URLSession(configuration: configuration)
    }

    nonisolated static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init(
        defaultTrack: SlideshowTrack = SlideshowMusicCatalog.defaultTrack,
        isMacPlatform: Bool = SlideshowAudioPlayer.defaultIsMacPlatform,
        cacheDirectory: URL = SlideshowAudioPlayer.defaultCacheDirectory(),
        session: URLSession? = nil,
        backend: (any SlideshowAudioBackend)? = nil,
        fileManager: FileManager = .default,
        allowNetworkDownload: Bool? = nil,
        expectedSHA256: @escaping @Sendable (SlideshowMusicAsset) -> String = { $0.sha256 },
        songs: SlideshowSongStore? = nil,
        picks: UserDefaults? = nil
    ) {
        self.songs = songs
        self.picks = picks
        self.defaultTrack = defaultTrack
        self.selected = .starting(stored: picks?.string(forKey: Self.pickKey), songs: songs?.songs ?? [], defaultTrack: defaultTrack)
        self.isMuted = Self.defaultIsMuted(isMac: isMacPlatform)
        self.cacheDirectory = cacheDirectory
        self.session = session ?? Self.defaultSession
        self.backend = backend ?? AVFoundationSlideshowAudioBackend()
        self.fileManager = fileManager
        self.allowNetworkDownload = allowNetworkDownload ?? (session != nil || !Self.isTestEnvironment())
        self.expectedSHA256 = expectedSHA256
    }

    deinit { loadTask?.cancel() }

    func cachedFileURL(for track: SlideshowTrack) -> URL? {
        SlideshowMusicCatalog.asset(for: track).map { cacheDirectory.appendingPathComponent($0.fileName, isDirectory: false) }
    }

    /// The app track that is picked; nil while one of the person's songs is.
    var selectedTrack: SlideshowTrack? {
        if case .track(let track) = selected { return track }
        return nil
    }

    /// The person's song that is picked, if one is.
    var selectedSong: SlideshowSong? {
        guard case .song(let id) = selected else { return nil }
        return songs?.songs.first { $0.id == id }
    }

    func isCached(_ track: SlideshowTrack) -> Bool {
        guard let url = cachedFileURL(for: track),
              let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return false }
        return size.intValue > 0
    }

    func start(track: SlideshowTrack? = nil) {
        slideshowPaused = false
        if let track { selected = .track(track) }
        if isMuted || selected.isSilent {
            stopPlayback(transitionTo: .silent, fadeOut: SlideshowMusicCatalog.fadeOutDuration)
            return
        }
        loadAndPlay(selected)
    }

    func selectTrack(_ track: SlideshowTrack) {
        selected = .track(track)
        if track.isSilent {
            isMuted = true
            stopPlayback(transitionTo: .silent, fadeOut: SlideshowMusicCatalog.fadeOutDuration)
            return
        }
        remember(selected)
        setMuted(false)
    }

    func selectSong(_ id: String) {
        selected = .song(id: id)
        remember(selected)
        setMuted(false)
    }

    /// Keeps the pick for the next slideshow without playing it now.
    func remember(_ pick: SlideshowPick) { picks?.set(pick.stored, forKey: Self.pickKey) }

    /// The stored form of the pick the next slideshow starts with.
    var rememberedPick: String? { picks?.string(forKey: Self.pickKey) }

    /// The song that was playing is gone: back to the default track.
    func songWasRemoved(_ id: String) {
        guard selected == .song(id: id) else { return }
        picks?.removeObject(forKey: Self.pickKey)
        selected = .track(defaultTrack)
        if !isMuted { setMuted(false) }
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        if muted {
            stopPlayback(transitionTo: .silent, fadeOut: SlideshowMusicCatalog.fadeOutDuration)
            return
        }
        if selected.isSilent {
            selected = .starting(stored: picks?.string(forKey: Self.pickKey), songs: songs?.songs ?? [], defaultTrack: defaultTrack)
        }
        if slideshowPaused {
            if state != .paused(selected) { state = .pending(selected) }
        } else {
            loadAndPlay(selected)
        }
    }

    func toggleMute() { setMuted(!isMuted) }

    func pause() {
        slideshowPaused = true
        if case .playing(let pick) = state {
            backend.pause()
            state = .paused(pick)
        } else if case .loading(let pick) = state {
            stopPlayback(transitionTo: .paused(pick), fadeOut: 0)
        }
    }

    func resume() {
        guard slideshowPaused else { return }
        slideshowPaused = false
        guard !isMuted, !selected.isSilent else { return }
        switch state {
        case .pending(let pick):
            loadAndPlay(pick)
        case .paused(let pick):
            if isOnDisk(pick), backend.resume(volume: SlideshowMusicCatalog.defaultVolume, fadeIn: SlideshowMusicCatalog.fadeInDuration) {
                state = .playing(pick)
            } else {
                loadAndPlay(pick)
            }
        default:
            break
        }
    }

    func stop() {
        slideshowPaused = false
        stopPlayback(transitionTo: .idle, fadeOut: SlideshowMusicCatalog.fadeOutDuration)
    }
    func waitForCurrentLoad() async { await loadTask?.value }

    private func cancelLoad() {
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
    }

    private func stopPlayback(transitionTo nextState: SlideshowAudioState, fadeOut: TimeInterval) {
        cancelLoad()
        backend.stop(fadeOut: fadeOut)
        state = nextState
    }

    private func isOnDisk(_ pick: SlideshowPick) -> Bool {
        switch pick {
        case .track(let track): return isCached(track)
        case .song(let id): return songURL(id) != nil
        }
    }

    private func songURL(_ id: String) -> URL? {
        guard let songs, let song = songs.songs.first(where: { $0.id == id }) else { return nil }
        let url = songs.fileURL(for: song)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    private func loadAndPlay(_ pick: SlideshowPick) {
        switch pick {
        case .track(let track):
            loadAndPlay(track)
        case .song(let id):
            cancelLoad()
            guard let url = songURL(id) else {
                selected = .track(defaultTrack)
                loadAndPlay(defaultTrack)
                return
            }
            playLocalFile(url, pick: pick)
        }
    }

    private func loadAndPlay(_ track: SlideshowTrack) {
        cancelLoad()
        let expectedGeneration = generation
        guard let asset = SlideshowMusicCatalog.asset(for: track), let localURL = cachedFileURL(for: track) else {
            stopPlayback(transitionTo: .silent, fadeOut: SlideshowMusicCatalog.fadeOutDuration)
            return
        }
        if isCached(track) {
            playLocalFile(localURL, pick: .track(track))
            return
        }
        backend.stop(fadeOut: SlideshowMusicCatalog.fadeOutDuration)
        guard allowNetworkDownload else {
            state = .silent
            return
        }

        state = .loading(.track(track))
        let requiredHash = expectedSHA256(asset).lowercased()
        let cacheDir = cacheDirectory
        let urlSession = session
        loadTask = Task { [weak self] in
            do {
                try await Self.downloadAndCacheTrack(
                    from: asset.remoteURL,
                    expectedSHA256: requiredHash,
                    cacheDirectory: cacheDir,
                    destinationURL: localURL,
                    session: urlSession
                )
                guard let self, !Task.isCancelled, self.generation == expectedGeneration, !self.isMuted, self.selected == .track(track) else { return }
                self.playLocalFile(localURL, pick: .track(track))
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.generation == expectedGeneration else { return }
                MomentsLog.notice(.app, "slideshow-audio-download-silent-fallback")
                self.backend.stop(fadeOut: 0)
                self.state = .silent
            }
        }
    }

    private func playLocalFile(_ localURL: URL, pick: SlideshowPick) {
        do {
            try backend.playLooping(fileURL: localURL, volume: SlideshowMusicCatalog.defaultVolume, fadeIn: SlideshowMusicCatalog.fadeInDuration)
            state = .playing(pick)
        } catch SlideshowAudioBackendError.audioSessionUnavailable {
            MomentsLog.notice(.app, "slideshow-audio-session-silent-fallback")
            backend.stop(fadeOut: 0)
            state = .silent
        } catch {
            // A damaged download is fetched again; the person's song is never deleted here.
            if case .track = pick {
                TestDataIsolationGuard.assertSafeFileURL(localURL, purpose: "SlideshowAudioPlayer")
                try? fileManager.removeItem(at: localURL)
            }
            MomentsLog.notice(.app, "slideshow-audio-playback-silent-fallback")
            backend.stop(fadeOut: 0)
            state = .silent
        }
    }

    private nonisolated static func downloadAndCacheTrack(
        from url: URL,
        expectedSHA256: String,
        cacheDirectory: URL,
        destinationURL: URL,
        session: URLSession
    ) async throws {
        guard url.scheme?.lowercased() == "https" else { throw URLError(.unsupportedURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.url?.scheme?.lowercased() == "https" else { throw URLError(.badServerResponse) }
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           contentType.hasPrefix("text/") { throw URLError(.cannotDecodeContentData) }
        let maxBytes = SlideshowMusicCatalog.maxAssetBytes
        if http.expectedContentLength > Int64(maxBytes) { throw URLError(.dataLengthExceedsMaximum) }
        guard !data.isEmpty, data.count <= maxBytes else { throw URLError(.badServerResponse) }
        if http.expectedContentLength > 0, Int64(data.count) != http.expectedContentLength { throw URLError(.networkConnectionLost) }
        guard sha256Hex(of: data) == expectedSHA256 else { throw URLError(.cannotDecodeRawData) }
        try Task.checkCancellation()
        TestDataIsolationGuard.assertSafeFileURL(cacheDirectory, purpose: "SlideshowAudioPlayer")
        TestDataIsolationGuard.assertSafeFileURL(destinationURL, purpose: "SlideshowAudioPlayer")
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: destinationURL, options: .atomic)
    }
}
