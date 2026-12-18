import Foundation
import MomentsCore
import os
import XCTest
@testable import Moments

@MainActor
private final class MockVoicePlaybackBackend: VoicePlaybackBackend {
    var playCount = 0
    var stopCount = 0
    var isPaused = false
    var shouldResumeSucceed = true
    var currentPosition: TimeInterval = 0
    var appliedRate: Float = 1.0
    var simulatedDuration: TimeInterval = 18.0
    var finishCallback: (@MainActor () -> Void)?

    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval {
        playCount += 1; isPaused = false; currentPosition = 0; appliedRate = rate
        finishCallback = onDidFinish
        return simulatedDuration
    }

    func pause() { isPaused = true }
    func resume() -> Bool {
        guard shouldResumeSucceed else { return false }
        isPaused = false; return true
    }
    func seek(to time: TimeInterval) { currentPosition = time }
    func setRate(_ rate: Float) { appliedRate = rate }
    func currentTime() -> TimeInterval { currentPosition }
    func stop() { stopCount += 1; isPaused = false; finishCallback = nil }
}

@MainActor
final class VoicePlayerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "VoicePlayerTests")
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testFlagOffBlocksPlaybackAndMissingFileThrows() {
        let backend = MockVoicePlaybackBackend()
        let coordinator = VoicePlaybackCoordinator()
        let disabledPlayer = VoicePlayer(backend: backend, coordinator: coordinator, isEnabled: { false })
        let missingURL = tempDir.appendingPathComponent("missing.m4a")

        XCTAssertThrowsError(try disabledPlayer.play(voiceID: "v1", fileURL: missingURL)) { error in
            XCTAssertEqual(error as? VoicePlayerError, .featureDisabled)
        }
        XCTAssertEqual(backend.playCount, 0)

        let enabledPlayer = VoicePlayer(backend: backend, coordinator: coordinator, isEnabled: { true })
        XCTAssertThrowsError(try enabledPlayer.play(voiceID: "v1", fileURL: missingURL)) { error in
            XCTAssertEqual(error as? VoicePlayerError, .missingFile)
        }
    }

    func testOnePlayerAtATimeExclusivityAndControls() throws {
        let fileA = tempDir.appendingPathComponent("a.m4a")
        let fileB = tempDir.appendingPathComponent("b.m4a")
        try SyntheticAudioFixture.writeM4A(to: fileA)
        try SyntheticAudioFixture.writeM4A(to: fileB)

        let coordinator = VoicePlaybackCoordinator()
        var externalStopCount = 0
        coordinator.registerExternalAudioStop { externalStopCount += 1 }

        let backendA = MockVoicePlaybackBackend()
        let backendB = MockVoicePlaybackBackend()
        let playerA = VoicePlayer(backend: backendA, coordinator: coordinator, isEnabled: { true })
        let playerB = VoicePlayer(backend: backendB, coordinator: coordinator, isEnabled: { true })

        var activeChangesA: [String?] = []
        playerA.onActiveVoiceChanged = { activeChangesA.append($0) }

        try playerA.play(voiceID: "voice-A", fileURL: fileA)
        XCTAssertEqual(externalStopCount, 1)
        XCTAssertEqual(playerA.state.activeVoiceID, "voice-A")

        // Speed & seek controls work cleanly.
        playerA.setRate(.fast)
        XCTAssertEqual(backendA.appliedRate, 1.5)
        playerA.seek(to: 9.5)
        XCTAssertEqual(backendA.currentPosition, 9.5)
        playerA.pause()
        if case .paused(let id, let time, _, let rate) = playerA.state {
            XCTAssertEqual(id, "voice-A"); XCTAssertEqual(time, 9.5); XCTAssertEqual(rate, .fast)
        } else { XCTFail("Expected paused state") }
        XCTAssertTrue(playerA.resume())

        // Starting playerB immediately stops playerA (strict one-at-a-time).
        try playerB.play(voiceID: "voice-B", fileURL: fileB)
        XCTAssertEqual(playerA.state, .idle)
        XCTAssertEqual(backendA.stopCount, 1)
        XCTAssertEqual(activeChangesA, ["voice-A", nil])
        XCTAssertEqual(playerB.state.activeVoiceID, "voice-B")
        XCTAssertEqual(externalStopCount, 3) // play A, resume A, play B

        // Natural completion resets playerB to idle.
        backendB.finishCallback?()
        XCTAssertEqual(playerB.state, .idle)
    }

    func testStaleCompletionDoesNotStopNewTrackAndResumeHandlesFailuresAndFlagOff() throws {
        let fileA = tempDir.appendingPathComponent("stale-a.m4a")
        let fileB = tempDir.appendingPathComponent("stale-b.m4a")
        try SyntheticAudioFixture.writeM4A(to: fileA)
        try SyntheticAudioFixture.writeM4A(to: fileB)

        let flagEnabled = OSAllocatedUnfairLock(initialState: true)
        let coordinator = VoicePlaybackCoordinator()
        let backend = MockVoicePlaybackBackend()
        let player = VoicePlayer(backend: backend, coordinator: coordinator, isEnabled: { flagEnabled.withLock { $0 } })

        // Start Track A, capture its completion callback, then immediately switch to Track B.
        try player.play(voiceID: "track-A", fileURL: fileA)
        let staleTrackACallback = try XCTUnwrap(backend.finishCallback)
        try player.play(voiceID: "track-B", fileURL: fileB)

        // Firing Track A's stale completion callback must NOT stop Track B.
        staleTrackACallback()
        XCTAssertEqual(player.state.activeVoiceID, "track-B")
        XCTAssertTrue(coordinator.hasActivePlayer)

        // Live backend stale ObjectIdentifier guard ignores an unknown/stale player ID cleanly.
        let liveBackend = AVFoundationVoicePlaybackBackend()
        liveBackend.handlePlayerEnded(id: ObjectIdentifier(NSObject()))

        // Failed resume releases coordinator ownership instead of leaking it.
        player.pause()
        coordinator.releasePlayback(for: player)
        XCTAssertFalse(coordinator.hasActivePlayer)
        backend.shouldResumeSucceed = false
        XCTAssertFalse(player.resume())
        XCTAssertFalse(coordinator.hasActivePlayer, "Failed resume must release coordinator ownership")

        // Turning flag off while paused makes resume() stop cleanly and return false.
        backend.shouldResumeSucceed = true
        flagEnabled.withLock { $0 = false }
        XCTAssertFalse(player.resume())
        XCTAssertEqual(player.state, .idle)
        XCTAssertFalse(coordinator.hasActivePlayer)
    }
}
