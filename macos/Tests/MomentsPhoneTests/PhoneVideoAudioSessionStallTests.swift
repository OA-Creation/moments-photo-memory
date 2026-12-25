import AVFoundation
import Foundation
import XCTest
@testable import MomentsPhone

/// An audio session that takes a second to switch, as the system's may.
private final class SlowAudioSessionBackend: PhoneAudioSessionBackend, @unchecked Sendable {
    static let switchSeconds: TimeInterval = 1

    private let lock = NSLock()
    private var recorded: [Bool] = []
    private var usedMainThread = false

    var switches: [Bool] { lock.withLock { recorded } }
    var touchedMainThread: Bool { lock.withLock { usedMainThread } }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        let onMain: Bool = Thread.isMainThread
        Thread.sleep(forTimeInterval: Self.switchSeconds)
        lock.withLock {
            recorded.append(active)
            usedMainThread = usedMainThread || onMain
        }
    }
}

/// Paging onto a video, or away from one, starts and stops it while the page
/// still moves, so neither may hold the main thread for the audio session.
@MainActor
final class PhoneVideoAudioSessionStallTests: XCTestCase {
    private var soundFile: URL!

    override func setUpWithError() throws {
        soundFile = FileManager.default.temporaryDirectory.appending(path: "silence-\(UUID().uuidString).wav")
        try Self.silentWave(seconds: 20).write(to: soundFile)
        // The first player of a process loads the media frameworks.
        _ = AVPlayer(playerItem: AVPlayerItem(url: soundFile))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: soundFile)
    }

    func testStartingAndStoppingAVideoNeverWaitsForTheAudioSession() async throws {
        let backend = SlowAudioSessionBackend()
        let session = PhoneMediaAudioSessionController(backend: backend)
        let controller = PhoneVideoPlaybackController(audioSession: session, fetchAsset: { _ in nil })
        let limit: Duration = .seconds(SlowAudioSessionBackend.switchSeconds / 2)
        let clock = ContinuousClock()

        let starting: Duration = clock.measure {
            controller.attachAndPlay(item: AVPlayerItem(url: soundFile), fallbackDuration: 20)
        }
        XCTAssertTrue(controller.isPlaying)
        XCTAssertLessThan(starting, limit, "Starting a video held the main thread, so the page stops halfway")

        let stopping: Duration = clock.measure { controller.stop() }
        XCTAssertFalse(controller.isPlaying)
        XCTAssertLessThan(stopping, limit, "Leaving a video held the main thread, so the page stops halfway")

        await wait { backend.switches.count == 2 }
        XCTAssertEqual(backend.switches, [true, false], "The session must end up off, in the order asked")
        XCTAssertFalse(backend.touchedMainThread)
    }

    func testAVideoPlaysOnceItsSessionIsOnAndNotAfterItWasPaused() async throws {
        let backend = SlowAudioSessionBackend()
        let session = PhoneMediaAudioSessionController(backend: backend)
        let controller = PhoneVideoPlaybackController(audioSession: session, fetchAsset: { _ in nil })

        controller.attachAndPlay(item: AVPlayerItem(url: soundFile), fallbackDuration: 20)
        let player: AVPlayer = try XCTUnwrap(controller.player)
        XCTAssertEqual(player.rate, 0, "The player started before the session was on")
        await wait { player.rate > 0 }
        XCTAssertEqual(backend.switches, [true])
        XCTAssertGreaterThan(player.rate, 0)

        // Play, then pause while the session is still switching on.
        controller.pause()
        controller.togglePlayPause()
        controller.pause()
        await wait { backend.switches.count == 4 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(backend.switches, [true, false, true, false])
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(player.rate, 0, "A paused video must not start when the session comes on late")
        controller.stop()
    }

    func testAResumedVoiceMemoryIsNotCutOffByAVideosLateOff() {
        let backend = SlowAudioSessionBackend()
        let session = PhoneMediaAudioSessionController(backend: backend)
        session.activateForPlayback(isMuted: false)
        session.deactivateIfNeeded()

        _ = AVFoundationVoicePlaybackBackend().resume()
        XCTAssertEqual(backend.switches, [true, false], "The voice went on before the video's session was off")
    }

    private func wait(_ done: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(15)
        while !done(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 16-bit mono PCM at 8 kHz, all zeros.
    private static func silentWave(seconds: Int) -> Data {
        let rate: UInt32 = 8_000
        let bytes: UInt32 = rate * 2 * UInt32(seconds)
        var data = Data()
        func add(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func add32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func add16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        add("RIFF"); add32(36 + bytes); add("WAVEfmt "); add32(16)
        add16(1); add16(1); add32(rate); add32(rate * 2); add16(2); add16(16)
        add("data"); add32(bytes)
        data.append(Data(count: Int(bytes)))
        return data
    }
}
