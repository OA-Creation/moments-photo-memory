import AVFoundation
import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

@MainActor
private final class PhoneMockRecordingBackend: VoiceRecordingBackend {
    var elapsed: TimeInterval = 3.0
    private var outputURL: URL?

    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws {
        self.outputURL = outputURL
    }

    func currentTime() -> TimeInterval { elapsed }
    func sampleNormalizedPeak() -> Float { 0.6 }

    func finishRecording() -> TimeInterval {
        if let outputURL {
            _ = try? Self.writeSyntheticM4A(to: outputURL)
        }
        return elapsed
    }

    func cancelRecording() {
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
    }

    static func writeSyntheticM4A(to url: URL) throws -> Data {
        TestDataIsolationGuard.assertSafeFileURL(url, purpose: "VoiceEngineTests.syntheticM4A")
        let sampleRate = VoiceMemoryRules.sampleRateHz
        let frames = AVAudioFrameCount(sampleRate * 0.6)
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        if let samples = buffer.floatChannelData?[0] {
            for i in 0..<Int(frames) { samples[i] = Float(sin(2.0 * Double.pi * 440.0 * Double(i) / sampleRate) * 0.2) }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: VoiceMemoryRules.targetBitRateBps,
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }
}

@MainActor
private final class PhoneMockPlaybackBackend: VoicePlaybackBackend {
    var stopCount = 0
    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval { 5.0 }
    func pause() {}
    func resume() -> Bool { true }
    func seek(to time: TimeInterval) {}
    func setRate(_ rate: Float) {}
    func currentTime() -> TimeInterval { 0 }
    func stop() { stopCount += 1 }
}

private actor PhoneMockTranscriptionBackend: VoiceTranscriptionBackend {
    nonisolated let isPlatformSupported = true
    var status: VoiceTranscriptionModelStatus = .supported
    var downloadCalls = 0
    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus { status }
    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool {
        downloadCalls += 1; status = .installed; return true
    }
    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String? { "Sea breeze on the pier" }
}

final class VoiceEngineTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let dir = tempRoot.appendingPathComponent("VoiceEngineTests-\(UUID().uuidString)", isDirectory: true)
        guard dir.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(tempRoot.path + "/") else {
            XCTFail("Refusing to run test outside temp directory")
            throw NSError(domain: "VoiceEngineTests", code: 1)
        }
        TestDataIsolationGuard.assertSafeFileURL(dir, purpose: "VoiceEngineTests")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testPhoneVoiceEndToEndRecordStorePlayAndNoSilentModelDownload() async throws {
        // Default flag is off.
        XCTAssertFalse(VoiceMemoriesFlag.isEnabled)

        let store = VoiceAudioStore(storeFolder: tempDir, platform: .iOS, isEnabled: { true })
        let coordinator = VoicePlaybackCoordinator()
        let playbackBackend1 = PhoneMockPlaybackBackend()
        let playbackBackend2 = PhoneMockPlaybackBackend()
        let player1 = VoicePlayer(backend: playbackBackend1, coordinator: coordinator, isEnabled: { true })
        let player2 = VoicePlayer(backend: playbackBackend2, coordinator: coordinator, isEnabled: { true })

        let recordBackend = PhoneMockRecordingBackend()
        let recorder = VoiceRecorder(
            backend: recordBackend, stagingDirectory: tempDir.appendingPathComponent("staging"),
            isEnabled: { true }, onWillStartRecording: { coordinator.stopActivePlayer() },
            meterIntervalSeconds: 10.0, observeSystemInterruptions: false
        )

        // Interruption auto-finalizes cleanly into a valid M4A.
        try recorder.startRecording()
        recorder.pollMeterTick()
        let finished = try XCTUnwrap(recorder.handleAudioInterruption())
        XCTAssertEqual(finished.autoFinalizedReason, .audioInterruption)
        XCTAssertEqual(finished.waveformBins.count, 48)

        // Store into iOS Own/ and confirm backup exclusion + pinned protection before upload.
        let stored = try await store.storeAudio(
            from: finished.fileURL, voiceID: "ios-own-1", bucket: .own,
            durationSeconds: finished.durationSeconds, expectedSHA256: finished.sha256
        )
        XCTAssertEqual(try stored.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        let planBeforeUpload = await store.enforceBudget(.gb1, context: .init(ownZoneSyncEnabled: true), maxBytesOverride: 0)
        XCTAssertEqual(planBeforeUpload.evictedIDs, [], "Unuploaded own audio on iOS must never be evicted")

        // Exclusive playback stops prior player when second starts.
        try player1.play(voiceID: "ios-own-1", fileURL: stored.fileURL)
        try player2.play(voiceID: "ios-own-1", fileURL: stored.fileURL)
        XCTAssertEqual(player1.state, .idle)
        XCTAssertEqual(playbackBackend1.stopCount, 1)
        XCTAssertEqual(player2.state.activeVoiceID, "ios-own-1")

        // On-device transcription never downloads models silently.
        let txBackend = PhoneMockTranscriptionBackend()
        let transcriber = VoiceTranscriber(backend: txBackend, isEnabled: { true })
        let outcome = await transcriber.transcribe(fileURL: stored.fileURL, locale: Locale(identifier: "en-US"))
        if case .modelDownloadRequired = outcome { } else { XCTFail("Expected modelDownloadRequired, got \(outcome)") }
        let downloads = await txBackend.downloadCalls
        XCTAssertEqual(downloads, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.fileURL.path))
    }

    @MainActor
    func testPhoneAccountSwitchMovesVoiceMemoriesFolderAsideWithoutDeleting() throws {
        let library = PhoneLibrary(folder: tempDir.appendingPathComponent("phone-lib", isDirectory: true))
        try library.prepare()
        try library.mark(owner: "account-a")

        let voiceRoot = VoiceAudioStore.rootFolder(in: library.folder)
        let ownDir = voiceRoot.appendingPathComponent(VoiceCachePolicy.ownFolderName, isDirectory: true)
        let cacheDir = voiceRoot.appendingPathComponent(VoiceCachePolicy.cacheFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: ownDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let ownFile = ownDir.appendingPathComponent("own-sample.m4a")
        let cacheFile = cacheDir.appendingPathComponent("cache-sample.m4a")
        try Data("own-bytes".utf8).write(to: ownFile)
        try Data("cache-bytes".utf8).write(to: cacheFile)

        XCTAssertTrue(library.companionURLs.contains { $0.lastPathComponent == VoiceCachePolicy.rootFolderName })
        let moved = try XCTUnwrap(library.apply(.moveAside(newOwner: "account-b")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: voiceRoot.path), "old account VoiceMemories/ must move out of active library")
        let movedOwn = moved.appendingPathComponent("\(VoiceCachePolicy.rootFolderName)/\(VoiceCachePolicy.ownFolderName)/own-sample.m4a")
        let movedCache = moved.appendingPathComponent("\(VoiceCachePolicy.rootFolderName)/\(VoiceCachePolicy.cacheFolderName)/cache-sample.m4a")
        XCTAssertEqual(try Data(contentsOf: movedOwn), Data("own-bytes".utf8))
        XCTAssertEqual(try Data(contentsOf: movedCache), Data("cache-bytes".utf8))
        XCTAssertEqual(library.owner, "account-b")
    }
}
