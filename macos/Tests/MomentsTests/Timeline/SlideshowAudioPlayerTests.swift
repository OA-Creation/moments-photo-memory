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
    var shouldThrowOnPlay = false
    var canResume = true

    func playLooping(fileURL: URL, volume: Float, fadeIn: TimeInterval) throws {
        if shouldThrowOnPlay { throw CocoaError(.fileReadCorruptFile) }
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
        let expectedURL = try XCTUnwrap(SlideshowMusicCatalog.asset(for: .lightPiano)?.remoteURL)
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
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )

        XCTAssertFalse(player.isMuted, "Mac should play light music by default")
        XCTAssertFalse(player.isCached(.lightPiano))

        player.start()
        await player.waitForCurrentLoad()

        XCTAssertEqual(player.state, .playing(.lightPiano))
        XCTAssertTrue(player.isCached(.lightPiano))
        XCTAssertEqual(StubSlideshowURLProtocol.requests.count, 1)
        let request = try XCTUnwrap(StubSlideshowURLProtocol.requests.first)
        XCTAssertEqual(request.url, expectedURL)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(backend.playedURLs.count, 1)
        XCTAssertEqual(backend.lastVolume, SlideshowMusicCatalog.defaultVolume)

        // Second start hits local cache with zero additional network requests.
        player.stop()
        player.start()
        XCTAssertEqual(player.state, .playing(.lightPiano))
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

    func testCorruptCachedFileIsRemovedAndFallsBackToSilence() async throws {
        let backend = SpySlideshowAudioBackend()
        backend.shouldThrowOnPlay = true
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )
        let cachedURL = try XCTUnwrap(player.cachedFileURL(for: .lightPiano))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("NOT-REAL-AUDIO".utf8).write(to: cachedURL, options: .atomic)

        player.start()
        XCTAssertEqual(player.state, .silent)
        XCTAssertFalse(player.isCached(.lightPiano), "corrupt cache entry should be removed")
    }

    func testSelectingNoneAndMutePauseResumeLifecycle() async throws {
        let backend = SpySlideshowAudioBackend()
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
        )
        let cachedURL = try XCTUnwrap(player.cachedFileURL(for: .lightPiano))
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("AUDIO".utf8).write(to: cachedURL, options: .atomic)

        player.selectTrack(.none)
        XCTAssertEqual(player.state, .silent)
        XCTAssertTrue(StubSlideshowURLProtocol.requests.isEmpty)

        player.setMuted(false)
        XCTAssertEqual(player.selectedTrack, .lightPiano)
        XCTAssertEqual(player.state, .playing(.lightPiano))

        player.pause()
        XCTAssertEqual(player.state, .paused(.lightPiano))
        XCTAssertEqual(backend.pauseCount, 1)

        player.resume()
        XCTAssertEqual(player.state, .playing(.lightPiano))
        XCTAssertEqual(backend.resumeCount, 1)

        player.toggleMute()
        XCTAssertTrue(player.isMuted)
        XCTAssertEqual(player.state, .silent)
    }

    func testPrivacySafeSessionSendsNoCookiesOrCredentials() {
        let session = SlideshowAudioPlayer.makePrivacySafeSession()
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
        let player = SlideshowAudioPlayer(
            isMacPlatform: true,
            cacheDirectory: tempDir,
            session: makeStubSession(),
            backend: backend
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

    func testAVFoundationBackendConfiguresSessionBeforePlayback() {
        var configured = false
        let backend = AVFoundationSlideshowAudioBackend(configureSession: {
            configured = true
        })
        let missingURL = tempDir.appendingPathComponent("missing.m4a")
        XCTAssertThrowsError(try backend.playLooping(fileURL: missingURL, volume: 0.35, fadeIn: 0.2))
        XCTAssertTrue(configured, "audio session hook must run before initializing AVAudioPlayer")
    }
}
