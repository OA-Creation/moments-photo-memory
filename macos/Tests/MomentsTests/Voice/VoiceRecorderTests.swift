import AVFoundation
import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
private final class MockVoiceRecordingBackend: VoiceRecordingBackend {
    var capturedSettings: [String: Any] = [:]
    var simulatedElapsed: TimeInterval = 2.5
    var simulatedPeaks: [Float] = [0.2, 0.8, 1.0, 0.4]
    var peakIndex = 0
    var payloadData: Data?
    var startCallCount = 0
    var cancelCallCount = 0
    private var outputURL: URL?

    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws {
        startCallCount += 1
        capturedSettings = settings
        self.outputURL = outputURL
    }

    func currentTime() -> TimeInterval { simulatedElapsed }

    func sampleNormalizedPeak() -> Float {
        guard !simulatedPeaks.isEmpty else { return 0 }
        let value = simulatedPeaks[peakIndex % simulatedPeaks.count]
        peakIndex += 1
        return value
    }

    func finishRecording() -> TimeInterval {
        if let outputURL {
            if let payloadData {
                try? payloadData.write(to: outputURL)
            } else {
                _ = try? SyntheticAudioFixture.writeM4A(to: outputURL, durationSeconds: max(0.5, min(2.0, simulatedElapsed)))
            }
        }
        return simulatedElapsed
    }

    func cancelRecording() {
        cancelCallCount += 1
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
    }
}

@MainActor
final class VoiceRecorderTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "VoiceRecorderTests")
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testFlagOffBlocksRecordingWithoutTouchingBackend() {
        let backend = MockVoiceRecordingBackend()
        let recorder = VoiceRecorder(backend: backend, stagingDirectory: tempDir, isEnabled: { false }, observeSystemInterruptions: false)

        XCTAssertThrowsError(try recorder.startRecording()) { error in
            XCTAssertEqual(error as? VoiceRecorderError, .featureDisabled)
        }
        XCTAssertEqual(backend.startCallCount, 0)
        XCTAssertEqual(recorder.state, .idle)
    }

    func testEncodingSettingsMinimumTrimOversizeAndNormalRecording() throws {
        let backend = MockVoiceRecordingBackend()
        var willStartCalled = false
        let recorder = VoiceRecorder(
            backend: backend, stagingDirectory: tempDir, isEnabled: { true },
            onWillStartRecording: { willStartCalled = true }, meterIntervalSeconds: 10.0, observeSystemInterruptions: false
        )

        // < 0.5 s tap is discarded cleanly.
        backend.simulatedElapsed = 0.3
        try recorder.startRecording()
        XCTAssertTrue(willStartCalled)
        XCTAssertEqual(backend.capturedSettings[AVFormatIDKey] as? Int, Int(kAudioFormatMPEG4AAC))
        XCTAssertEqual(backend.capturedSettings[AVSampleRateKey] as? Double, 24_000)
        XCTAssertEqual(backend.capturedSettings[AVNumberOfChannelsKey] as? Int, 1)
        XCTAssertEqual(backend.capturedSettings[AVEncoderBitRateKey] as? Int, 32_000)
        XCTAssertThrowsError(try recorder.stopRecording()) { error in
            XCTAssertEqual(error as? VoiceRecorderError, .tooShort)
        }
        XCTAssertEqual(recorder.state, .idle)

        // Normal recording produces 48-byte normalized waveform & valid SHA-256.
        backend.simulatedElapsed = 12.5
        try recorder.startRecording()
        recorder.pollMeterTick()
        recorder.pollMeterTick()
        let finished = try recorder.stopRecording()
        XCTAssertEqual(finished.durationSeconds, 12.5)
        XCTAssertEqual(finished.waveformBins.count, 48)
        XCTAssertTrue(VoiceMemoryRules.isValidSHA256Hex(finished.sha256))
        XCTAssertFalse(finished.hitMaximumCap)
        XCTAssertNil(finished.autoFinalizedReason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: finished.fileURL.path))

        // > 2 MB payload is rejected and staging file removed.
        backend.simulatedElapsed = 15.0
        backend.payloadData = Data(repeating: 0x01, count: VoiceMemoryRules.maximumByteCount + 1)
        try recorder.startRecording()
        XCTAssertThrowsError(try recorder.stopRecording()) { error in
            XCTAssertEqual(error as? VoiceRecorderError, .exceedsByteLimit(actual: VoiceMemoryRules.maximumByteCount + 1, limit: VoiceMemoryRules.maximumByteCount))
        }
    }

    func testAutoFinalizesAt180sCapAndOnInterruptionOrBackground() throws {
        let backend = MockVoiceRecordingBackend()
        let recorder = VoiceRecorder(
            backend: backend, stagingDirectory: tempDir, isEnabled: { true },
            onWillStartRecording: nil, meterIntervalSeconds: 10.0, observeSystemInterruptions: false
        )
        var autoSaved: [FinishedVoiceRecording] = []
        var autoDiscarded: [VoiceAutoFinalizeReason] = []
        recorder.onAutoFinalized = { autoSaved.append($0) }
        recorder.onAutoDiscarded = { autoDiscarded.append($0) }

        // 165 s enters warning window; 180 s auto-finalizes without losing audio.
        backend.simulatedElapsed = 166.0
        try recorder.startRecording()
        recorder.pollMeterTick()
        XCTAssertEqual(recorder.state, .recording(elapsedSeconds: 166.0, inWarningWindow: true))

        backend.simulatedElapsed = 181.2
        recorder.pollMeterTick()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(autoSaved.count, 1)
        XCTAssertEqual(autoSaved[0].durationSeconds, 180.0)
        XCTAssertTrue(autoSaved[0].hitMaximumCap)
        XCTAssertEqual(autoSaved[0].autoFinalizedReason, .reachedMaxDuration)

        // Incoming call interruption preserves audio >= 0.5 s.
        backend.simulatedElapsed = 8.0
        try recorder.startRecording()
        let interrupted = recorder.handleAudioInterruption()
        XCTAssertEqual(interrupted?.autoFinalizedReason, .audioInterruption)
        XCTAssertEqual(interrupted?.durationSeconds, 8.0)
        XCTAssertEqual(recorder.state, .idle)

        // Entering background preserves audio >= 0.5 s.
        backend.simulatedElapsed = 5.0
        try recorder.startRecording()
        let backgrounded = recorder.handleSceneEnteredBackground()
        XCTAssertEqual(backgrounded?.autoFinalizedReason, .enteredBackground)
        XCTAssertEqual(recorder.state, .idle)

        // Entering background before 0.5 s cleanly discards without saving junk.
        backend.simulatedElapsed = 0.2
        try recorder.startRecording()
        XCTAssertNil(recorder.handleSceneEnteredBackground())
        XCTAssertEqual(autoDiscarded, [.enteredBackground])
    }

    func testInterruptionAndBackgroundKeepRecordingWhenBackendCurrentTimeResetsToZero() throws {
        let backend = MockVoiceRecordingBackend()
        let recorder = VoiceRecorder(
            backend: backend, stagingDirectory: tempDir, isEnabled: { true },
            onWillStartRecording: nil, meterIntervalSeconds: 10.0, observeSystemInterruptions: false
        )
        var autoSaved: [FinishedVoiceRecording] = []
        var autoDiscarded: [VoiceAutoFinalizeReason] = []
        recorder.onAutoFinalized = { autoSaved.append($0) }
        recorder.onAutoDiscarded = { autoDiscarded.append($0) }

        // Simulate iOS pausing AVAudioRecorder before delivering interruptionNotification:
        // currentTime() and finishRecording() return 0.0 after 8.0 s were already observed.
        backend.simulatedElapsed = 8.0
        try recorder.startRecording()
        recorder.pollMeterTick()
        XCTAssertEqual(recorder.state, .recording(elapsedSeconds: 8.0, inWarningWindow: false))

        backend.simulatedElapsed = 0.0
        recorder.pollMeterTick()
        XCTAssertEqual(recorder.state, .recording(elapsedSeconds: 8.0, inWarningWindow: false), "Monotonic elapsed must not regress to 0")

        let savedOnInterrupt = recorder.handleAudioInterruption()
        XCTAssertEqual(savedOnInterrupt?.autoFinalizedReason, .audioInterruption)
        XCTAssertEqual(savedOnInterrupt?.durationSeconds, 8.0)
        XCTAssertNotNil(savedOnInterrupt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedOnInterrupt!.fileURL.path))
        XCTAssertEqual(autoSaved.count, 1)
        XCTAssertEqual(autoDiscarded, [])

        // Same resilience on background transition when AVAudioRecorder resets currentTime to 0.
        backend.simulatedElapsed = 6.5
        try recorder.startRecording()
        recorder.pollMeterTick()
        backend.simulatedElapsed = 0.0
        let savedOnBackground = recorder.handleSceneEnteredBackground()
        XCTAssertEqual(savedOnBackground?.autoFinalizedReason, .enteredBackground)
        XCTAssertEqual(savedOnBackground?.durationSeconds, 6.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedOnBackground!.fileURL.path))
        XCTAssertEqual(autoSaved.count, 2)
        XCTAssertEqual(autoDiscarded, [])
    }
}
