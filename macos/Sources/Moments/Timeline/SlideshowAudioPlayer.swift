// not-high-risk: rebuildable on-demand cache of public CC0 slideshow audio tracks in Caches; deleted files redownload or fall back to silence
import AVFoundation
import CryptoKit
import Foundation
import MomentsCore
import Observation

/// Playback state for chapter slideshow background music.
/// Download or decode failures transition quietly to `.silent` with no error UI.
enum SlideshowAudioState: Equatable, Sendable {
    case idle, loading(SlideshowTrack), playing(SlideshowTrack), paused(SlideshowTrack), silent
}

/// Distinguishes transient audio-session failures from genuinely corrupt cached audio files.
enum SlideshowAudioBackendError: Error, Equatable, Sendable {
    case audioSessionUnavailable
    case corruptAudioFile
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
        do {
            try configureSession()
        } catch {
            throw SlideshowAudioBackendError.audioSessionUnavailable
        }
        player?.stop()
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: fileURL)
            audioPlayer.numberOfLoops = -1
            audioPlayer.volume = 0
            guard audioPlayer.prepareToPlay(), audioPlayer.play() else {
                throw SlideshowAudioBackendError.corruptAudioFile
            }
            audioPlayer.setVolume(volume, fadeDuration: fadeIn)
            player = audioPlayer
        } catch let err as SlideshowAudioBackendError {
            throw err
        } catch {
            throw SlideshowAudioBackendError.corruptAudioFile
        }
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
    @ObservationIgnored private let allowNetworkDownload: Bool
    @ObservationIgnored private let expectedSHA256: @Sendable (SlideshowMusicAsset) -> String
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var generation: Int = 0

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

    /// True in unit-test hosts and UI-test / demo launches (Debug and Release),
    /// ensuring default instances never fire live GitHub requests during tests.
    nonisolated static func isTestEnvironment(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if TestDataIsolationGuard.isTestProcess { return true }
        if environment["XCTestConfigurationFilePath"] != nil { return true }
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

    init(
        defaultTrack: SlideshowTrack = SlideshowMusicCatalog.defaultTrack,
        isMacPlatform: Bool = SlideshowAudioPlayer.defaultIsMacPlatform,
        cacheDirectory: URL = SlideshowAudioPlayer.defaultCacheDirectory(),
        session: URLSession? = nil,
        backend: (any SlideshowAudioBackend)? = nil,
        fileManager: FileManager = .default,
        allowNetworkDownload: Bool? = nil,
        expectedSHA256: @escaping @Sendable (SlideshowMusicAsset) -> String = { $0.sha256 }
    ) {
        self.selectedTrack = defaultTrack
        self.isMuted = Self.defaultIsMuted(isMac: isMacPlatform)
        self.cacheDirectory = cacheDirectory
        self.session = session ?? Self.defaultSession
        self.backend = backend ?? AVFoundationSlideshowAudioBackend()
        self.fileManager = fileManager
        self.allowNetworkDownload = allowNetworkDownload ?? (session != nil || !Self.isTestEnvironment())
        self.expectedSHA256 = expectedSHA256
    }

    deinit {
        loadTask?.cancel()
    }

    nonisolated static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        guard allowNetworkDownload else {
            backend.stop(fadeOut: 0)
            state = .silent
            return
        }

        state = .loading(track)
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
                guard let self, !Task.isCancelled, self.generation == expectedGeneration, !self.isMuted, self.selectedTrack == track else {
                    return
                }
                self.playLocalFile(localURL, track: track)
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

    private func playLocalFile(_ localURL: URL, track: SlideshowTrack) {
        do {
            try backend.playLooping(fileURL: localURL, volume: SlideshowMusicCatalog.defaultVolume, fadeIn: SlideshowMusicCatalog.fadeInDuration)
            state = .playing(track)
        } catch SlideshowAudioBackendError.audioSessionUnavailable {
            MomentsLog.notice(.app, "slideshow-audio-session-silent-fallback")
            backend.stop(fadeOut: 0)
            state = .silent
        } catch {
            TestDataIsolationGuard.assertSafeFileURL(localURL, purpose: "SlideshowAudioPlayer")
            try? fileManager.removeItem(at: localURL)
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
        let data = try await fetchTrackData(from: url, expectedSHA256: expectedSHA256, session: session)
        try Task.checkCancellation()
        TestDataIsolationGuard.assertSafeFileURL(cacheDirectory, purpose: "SlideshowAudioPlayer")
        TestDataIsolationGuard.assertSafeFileURL(destinationURL, purpose: "SlideshowAudioPlayer")
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: destinationURL, options: .atomic)
    }

    private nonisolated static func fetchTrackData(from url: URL, expectedSHA256: String, session: URLSession) async throws -> Data {
        guard url.scheme?.lowercased() == "https" else {
            throw URLError(.unsupportedURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.url?.scheme?.lowercased() == "https" else {
            throw URLError(.badServerResponse)
        }
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           contentType.hasPrefix("text/") {
            throw URLError(.cannotDecodeContentData)
        }
        let maxBytes = SlideshowMusicCatalog.maxAssetBytes
        if http.expectedContentLength > Int64(maxBytes) {
            throw URLError(.dataLengthExceedsMaximum)
        }
        guard !data.isEmpty, data.count <= maxBytes else {
            throw URLError(.badServerResponse)
        }
        if http.expectedContentLength > 0, Int64(data.count) != http.expectedContentLength {
            throw URLError(.networkConnectionLost)
        }
        guard sha256Hex(of: data) == expectedSHA256 else {
            throw URLError(.cannotDecodeRawData)
        }
        return data
    }
}
