import Foundation
import MomentsCore
import XCTest
@testable import Moments

private final class StubSlideshowURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handler: Handler?
    private static var recordedRequests: [URLRequest] = []

    static func reset(handler: Handler?) {
        lock.lock()
        self.handler = handler
        self.recordedRequests = []
        lock.unlock()
    }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler: Handler? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            Self.recordedRequests.append(request)
            return Self.handler
        }()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }

        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
private final class SpySlideshowAudioBackend: SlideshowAudioBackend {
    var playedURLs: [URL] = []
    var lastVolume: Float?
    var pauseCount = 0
    var resumeCount = 0
    var stopCount = 0
    var playError: (any Error)?
    var canResume = true

    func playLooping(fileURL: URL, volume: Float, fadeIn: TimeInterval) throws {
        if let playError { throw playError }
        playedURLs.append(fileURL)
        lastVolume = volume
    }

    func pause() { pauseCount += 1 }

    @discardableResult
    func resume(volume: Float, fadeIn: TimeInterval) -> Bool {
        guard canResume else { return false }
        resumeCount += 1
        lastVolume = volume
        return true
    }

    func stop(fadeOut: TimeInterval) { stopCount += 1 }
}

@MainActor
final class SlideshowAudioPlayerTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SlideshowAudioPlayerTests-\(UUID().uuidString)", isDirectory: true)
        StubSlideshowURLProtocol.reset(handler: nil)
    }

    override func tearDown() async throws {
        StubSlideshowURLProtocol.reset(handler: nil)
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubSlideshowURLProtocol.self]
        return SlideshowAudioPlayer.makePrivacySafeSession(configuration: config)
    }

    func testCacheMissDownloadsFixedAssetCachesLocallyAndPlays() async throws {
        let expectedURL = try XCTUnwrap(SlideshowMusicCatalog.asset(for: .acousticGuitar)?.remoteURL)
        let fakeAudioBytes = Data("M4A-SYNTHETIC-AUDIO-PAYLOAD".utf8)
        StubSlideshowURLProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url ?? expectedURL,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, fakeAudioBytes)
        }

        let backend = SpySlideshowAudioBackend()
        let expectedHash = SlideshowAudioPlayer.sha256Hex(of: fakeAudioBytes)
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend,
            expectedSHA256: { _ in expectedHash }
        )

        XCTAssertFalse(player.isMuted, "Mac should play light music by default")
        XCTAssertFalse(player.isCached(.acousticGuitar))

        player.start()
        await player.waitForCurrentLoad()

        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertTrue(player.isCached(.acousticGuitar))
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 1)
        let request = try XCTUnwrap(StubSlideshowURLProtocol.requests.first)
        XCTAssertEqual(request.url, expectedURL)
        XCTAssertNil(request.url?.query)
        XCTAssertNil(request.url?.fragment)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.httpBody)
        let headerKeys = Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
        XCTAssertFalse(headerKeys.contains("cookie"))
        XCTAssertFalse(headerKeys.contains("authorization"))
        XCTAssertEqual(backend.playedURLs.count, 1)
        XCTAssertEqual(backend.lastVolume, SlideshowMusicCatalog.defaultVolume)

        // Second start hits local cache with zero additional network requests.
        player.stop()
        player.start()
        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 1)
    }

    func testCacheHitPlaysImmediatelyWithZeroNetworkRequests() async throws {
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )
        let cachedURL = try XCTUnwrap(player.cachedFileURL(for: .acousticGuitar))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("CACHED-GUITAR".utf8).write(to: cachedURL, options: .atomic)

        XCTAssertTrue(player.isCached(.acousticGuitar))
        player.selectTrack(.acousticGuitar)

        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertTrue(StubSlideshowURLProtocol.requests.isEmpty)
        XCTAssertEqual(backend.playedURLs, [cachedURL])
    }

    func testDownloadFailureFallsBackSilentlyWithoutLeavingCorruptCache() async throws {
        StubSlideshowURLProtocol.reset { _ in
            throw URLError(.notConnectedToInternet)
        }

        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )

        player.selectTrack(.gentleRain)
        await player.waitForCurrentLoad()

        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.gentleRain))
        XCTAssertTrue(backend.playedURLs.isEmpty)
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 1)
    }

    func testHTTP404AndEmptyPayloadFallBackToSilence() async throws {
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )

        // HTTP 404
        StubSlideshowURLProtocol.reset { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data("not found".utf8))
        }
        player.selectTrack(.lightPiano)
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.lightPiano))

        // HTTP 200 with empty body
        StubSlideshowURLProtocol.reset { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        player.selectTrack(.acousticGuitar)
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.acousticGuitar))
    }

    func testChecksumMismatchRejectsDownloadWithoutCachingAndFallsBackToSilence() async throws {
        XCTAssertEqual(
            SlideshowAudioPlayer.sha256Hex(of: Data("hello".utf8)),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        )
        StubSlideshowURLProtocol.reset { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("TAMPERED-AUDIO-BYTES".utf8))
        }

        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )

        player.selectTrack(.lightPiano)
        await player.waitForCurrentLoad()

        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.lightPiano), "mismatched download must never be cached")
        XCTAssertTrue(backend.playedURLs.isEmpty)
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 1)
    }

    func testDefaultInstanceInTestEnvironmentNeverHitsNetwork() async {
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            backend: backend
        )
        player.start()
        await player.waitForCurrentLoad()

        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.acousticGuitar))
        XCTAssertTrue(backend.playedURLs.isEmpty)
        XCTAssertTrue(SlideshowAudioPlayer.isTestEnvironment(arguments: ["app", "-MomentsUITesting"], environment: [:]))
        XCTAssertTrue(SlideshowAudioPlayer.isTestEnvironment(arguments: ["app", "-MomentsPhoneScenario"], environment: [:]))
        XCTAssertTrue(SlideshowAudioPlayer.isTestEnvironment(arguments: ["app", "-MomentsPhoneShowcase"], environment: [:]))
    }

    func testCacheEvictionRedownloadsOnStartAndResume() async throws {
        let payload = Data("EVICTABLE-GUITAR-AUDIO".utf8)
        let hash = SlideshowAudioPlayer.sha256Hex(of: payload)
        StubSlideshowURLProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "audio/mp4", "Content-Length": "\(payload.count)"]
            )!
            return (response, payload)
        }

        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend,
            expectedSHA256: { _ in hash }
        )
        let cachedURL = try XCTUnwrap(player.cachedFileURL(for: .acousticGuitar))

        player.start()
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 1)

        // Simulate OS Caches eviction and restart.
        player.stop()
        try FileManager.default.removeItem(at: cachedURL)
        XCTAssertFalse(player.isCached(.acousticGuitar))

        player.start()
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertTrue(player.isCached(.acousticGuitar))
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 2)

        // Simulate eviction while paused, then resume.
        player.pause()
        try FileManager.default.removeItem(at: cachedURL)
        player.resume()
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertTrue(player.isCached(.acousticGuitar))
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 3)
    }

    func testRejectsNonHTTPSHTMLTruncatedAndOversizedResponses() async throws {
        let payload = Data("VALID-BYTES".utf8)
        let hash = SlideshowAudioPlayer.sha256Hex(of: payload)
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend,
            expectedSHA256: { _ in hash }
        )

        // 1. Cleartext HTTP redirect (captive portal).
        StubSlideshowURLProtocol.reset { _ in
            let response = HTTPURLResponse(
                url: URL(string: "http://captive.example/login")!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/octet-stream"]
            )!
            return (response, payload)
        }
        player.selectTrack(.lightPiano)
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.lightPiano))

        // 2. Captive-portal HTML body over HTTPS.
        StubSlideshowURLProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/html; charset=utf-8"]
            )!
            return (response, payload)
        }
        player.selectTrack(.acousticGuitar)
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.acousticGuitar))

        // 3. Truncated body (Content-Length disagrees with received bytes).
        StubSlideshowURLProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/octet-stream", "Content-Length": "9999"]
            )!
            return (response, payload)
        }
        player.selectTrack(.gentleRain)
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.gentleRain))

        // 4. Oversized Content-Length above maxAssetBytes.
        StubSlideshowURLProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "\(SlideshowMusicCatalog.maxAssetBytes + 1)"]
            )!
            return (response, payload)
        }
        player.selectTrack(.lightPiano)
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.lightPiano))
        XCTAssertTrue(backend.playedURLs.isEmpty)
    }

    func testTransientAudioSessionErrorPreservesValidCachedFile() async throws {
        let backend = SpySlideshowAudioBackend()
        backend.playError = SlideshowAudioBackendError.audioSessionUnavailable
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )
        let cachedURL = try XCTUnwrap(player.cachedFileURL(for: .acousticGuitar))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("VALID-CACHED-AUDIO".utf8).write(to: cachedURL, options: .atomic)

        player.start()
        XCTAssertEqual(player.state, .silent)
        XCTAssertTrue(player.isCached(.acousticGuitar), "transient audio session error must not wipe a valid cache")
    }

    func testCorruptCachedFileIsRemovedAndFallsBackToSilence() async throws {
        let backend = SpySlideshowAudioBackend()
        backend.playError = SlideshowAudioBackendError.corruptAudioFile
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )
        let cachedURL = try XCTUnwrap(player.cachedFileURL(for: .acousticGuitar))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("NOT-REAL-AUDIO".utf8).write(to: cachedURL, options: .atomic)

        player.start()
        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.acousticGuitar), "corrupt cache entry should be removed")
    }

    func testPausedSelectionWaitsForPlayAndPlayingSelectionSwitchesImmediately() throws {
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(cacheDirectory: tempDir, session: makeStubSession(), backend: backend)
        let piano = try XCTUnwrap(player.cachedFileURL(for: .lightPiano))
        let guitar = try XCTUnwrap(player.cachedFileURL(for: .acousticGuitar))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        for url in [piano, guitar] { try Data([0]).write(to: url) }

        player.start(track: .lightPiano)
        player.pause()
        player.selectTrack(.acousticGuitar)
        XCTAssertEqual(player.selectedTrack, .acousticGuitar)
        XCTAssertEqual(backend.playedURLs, [piano])
        player.resume()
        XCTAssertEqual(backend.resumeCount, 0)
        XCTAssertEqual(backend.playedURLs, [piano, guitar])
        XCTAssertEqual(player.state, .playing(.acousticGuitar))

        player.selectTrack(.lightPiano)
        XCTAssertEqual(backend.playedURLs, [piano, guitar, piano])
        player.pause()
        player.selectTrack(.none)
        player.resume()
        XCTAssertTrue(player.isMuted)
        XCTAssertEqual(player.state, .silent)
        XCTAssertEqual(backend.playedURLs.count, 3)
        XCTAssertEqual(backend.resumeCount, 0)
    }

    func testPausedSelectionFromSilenceDefersFailedDownloadUntilResume() async {
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(cacheDirectory: tempDir, session: makeStubSession(), backend: backend)
        player.selectTrack(.none)
        player.pause()
        player.selectTrack(.gentleRain)
        await player.waitForCurrentLoad()
        XCTAssertTrue(StubSlideshowURLProtocol.requests.isEmpty)
        XCTAssertFalse(player.isMuted)

        player.resume()
        await player.waitForCurrentLoad()
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 1)
        XCTAssertEqual(player.state, .silent)
        XCTAssertTrue(backend.playedURLs.isEmpty)
        XCTAssertEqual(backend.resumeCount, 0)

        player.pause()
        player.resume()
        await player.waitForCurrentLoad()
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 1)
        XCTAssertEqual(player.state, .silent)
    }

    func testSelectingNoneAndMutePauseResumeLifecycle() async throws {
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )
        let cachedURL = try XCTUnwrap(player.cachedFileURL(for: .acousticGuitar))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("AUDIO".utf8).write(to: cachedURL, options: .atomic)

        player.selectTrack(.none)
        XCTAssertTrue(player.isMuted, "selecting .none must keep isMuted truthful")
        XCTAssertEqual(player.state, .silent)
        XCTAssertTrue(StubSlideshowURLProtocol.requests.isEmpty)

        // Single toggleMute() must restore playback on the default track.
        player.toggleMute()
        XCTAssertFalse(player.isMuted)
        XCTAssertEqual(player.selectedTrack, .acousticGuitar)
        XCTAssertEqual(player.state, .playing(.acousticGuitar))

        player.pause()
        XCTAssertEqual(player.state, .paused(.acousticGuitar))
        XCTAssertEqual(backend.pauseCount, 1)

        player.resume()
        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertEqual(backend.resumeCount, 1)

        player.toggleMute()
        XCTAssertTrue(player.isMuted)
        XCTAssertEqual(player.state, .silent)
    }

    func testPauseWhileLoadingNewTrackStopsPreviousTrack() async throws {
        let gate = DispatchSemaphore(value: 0)
        StubSlideshowURLProtocol.reset { request in
            _ = gate.wait(timeout: .now() + 2)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("SLOW-GUITAR".utf8))
        }

        let backend = SpySlideshowAudioBackend()
        let guitarHash = SlideshowAudioPlayer.sha256Hex(of: Data("SLOW-GUITAR".utf8))
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend,
            expectedSHA256: { _ in guitarHash }
        )
        let cachedPianoURL = try XCTUnwrap(player.cachedFileURL(for: .lightPiano))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("CACHED-PIANO".utf8).write(to: cachedPianoURL, options: .atomic)

        player.selectTrack(.lightPiano)
        XCTAssertEqual(player.state, .playing(.lightPiano))
        let stopsBeforeSwitch = backend.stopCount

        player.selectTrack(.acousticGuitar)
        XCTAssertEqual(player.state, .loading(.acousticGuitar))
        XCTAssertGreaterThan(backend.stopCount, stopsBeforeSwitch, "switching to an uncached track must stop the previous track")

        player.pause()
        gate.signal()
        await player.waitForCurrentLoad()
        XCTAssertEqual(player.state, .paused(.acousticGuitar))
        XCTAssertGreaterThanOrEqual(backend.stopCount, stopsBeforeSwitch + 2)
    }

    func testIOSPlatformDefaultStartsUnmuted() {
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: false,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )
        XCTAssertFalse(player.isMuted, "iOS starts unmuted and delegates muting to AVAudioSession .ambient")
        XCTAssertEqual(player.selectedTrack, .acousticGuitar)
    }

    func testPrivacySafeSessionSendsNoCookiesOrCredentials() {
        let session = SlideshowAudioPlayer.makePrivacySafeSession()
        XCTAssertNil(session.configuration.urlCache)
        XCTAssertFalse(session.configuration.waitsForConnectivity)
        XCTAssertFalse(session.configuration.httpShouldSetCookies)
        XCTAssertEqual(session.configuration.httpCookieAcceptPolicy, .never)
        XCTAssertNil(session.configuration.httpCookieStorage)
        XCTAssertNil(session.configuration.urlCredentialStorage)
    }

    func testSwitchingTrackCancelsStaleDownloadAndPlaysLatest() async throws {
        let gate = DispatchSemaphore(value: 0)
        StubSlideshowURLProtocol.reset { request in
            _ = gate.wait(timeout: .now() + 2)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("LATE-PIANO".utf8))
        }

        let backend = SpySlideshowAudioBackend()
        let lateHash = SlideshowAudioPlayer.sha256Hex(of: Data("LATE-PIANO".utf8))
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend,
            expectedSHA256: { _ in lateHash }
        )
        let cachedGuitarURL = try XCTUnwrap(player.cachedFileURL(for: .acousticGuitar))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("CACHED-GUITAR".utf8).write(to: cachedGuitarURL, options: .atomic)

        player.selectTrack(.lightPiano)
        XCTAssertEqual(player.state, .loading(.lightPiano))

        // Switch to cached guitar before piano download finishes.
        player.selectTrack(.acousticGuitar)
        gate.signal()
        await player.waitForCurrentLoad()

        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertEqual(player.selectedTrack, .acousticGuitar)
        XCTAssertEqual(backend.playedURLs, [cachedGuitarURL])
    }

    func testAVFoundationBackendConfiguresAndDeactivatesSession() {
        var configured = false
        var deactivated = false
        let backend = AVFoundationSlideshowAudioBackend(
            configureSession: { configured = true },
            deactivateSession: { deactivated = true }
        )
        let missingURL = tempDir.appendingPathComponent("missing.m4a")
        XCTAssertThrowsError(try backend.playLooping(fileURL: missingURL, volume: 0.35, fadeIn: 0.2))
        XCTAssertTrue(configured, "audio session hook must run before initializing AVAudioPlayer")
        backend.stop(fadeOut: 0)
        XCTAssertTrue(deactivated, "stopping playback must deactivate the audio session")
    }
}
