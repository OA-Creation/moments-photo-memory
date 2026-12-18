import CoreMedia
import Foundation
import MomentsCore
import XCTest
@testable import Moments

private final class MockSpeechFileSession: SpeechFileAnalysisSession, @unchecked Sendable {
    var lastSampleTime: CMTime? = CMTime(seconds: 2.0, preferredTimescale: 600)
    var segments: [String] = ["Harbor", "bells"]
    var shouldThrowOnAnalyze = false
    private(set) var finalizedThrough: CMTime?
    private(set) var cancelCount = 0
    private(set) var wasFinalizedBeforeCollectorFinished = false

    func analyzeFile() async throws -> CMTime? {
        if shouldThrowOnAnalyze { throw VoiceTranscriptionBackendError.unreadableAudio }
        return lastSampleTime
    }

    func finalize(through time: CMTime) async throws {
        finalizedThrough = time
    }

    func cancelAndFinish() async {
        cancelCount += 1
    }

    func collectFinalSegments() async throws -> [String] {
        // Yield so analyzeFile + finalize run while collector is actively awaiting results.
        for _ in 0..<20 {
            if finalizedThrough != nil || cancelCount > 0 { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        wasFinalizedBeforeCollectorFinished = (finalizedThrough != nil)
        return segments
    }
}

private actor MockVoiceTranscriptionBackend: VoiceTranscriptionBackend {
    nonisolated let isPlatformSupported: Bool
    var status: VoiceTranscriptionModelStatus
    var transcriptResult: String?
    var shouldThrowOnTranscribe = false
    var downloadCallCount = 0
    var transcribeCallCount = 0

    init(isPlatformSupported: Bool = true, status: VoiceTranscriptionModelStatus = .installed, transcriptResult: String? = "Ocean breeze") {
        self.isPlatformSupported = isPlatformSupported
        self.status = status
        self.transcriptResult = transcriptResult
    }

    func setStatus(_ newStatus: VoiceTranscriptionModelStatus) { status = newStatus }
    func setTranscriptResult(_ text: String?) { transcriptResult = text }
    func setShouldThrow(_ flag: Bool) { shouldThrowOnTranscribe = flag }

    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus { status }

    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool {
        downloadCallCount += 1
        onProgress?(0.5)
        onProgress?(1.0)
        status = .installed
        return true
    }

    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String? {
        transcribeCallCount += 1
        if shouldThrowOnTranscribe { throw VoiceTranscriptionBackendError.unreadableAudio }
        return transcriptResult
    }
}

final class VoiceTranscriberTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "VoiceTranscriberTests")
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testFlagOffSkipsBackendAndNeverDownloads() async throws {
        let audioURL = tempDir.appendingPathComponent("voice.m4a")
        try SyntheticAudioFixture.writeM4A(to: audioURL)
        let backend = MockVoiceTranscriptionBackend(status: .supported)
        let transcriber = VoiceTranscriber(backend: backend, isEnabled: { false })

        let outcome = await transcriber.transcribe(fileURL: audioURL, locale: Locale(identifier: "en-US"))
        XCTAssertEqual(outcome, .disabled)
        let downloaded = try await transcriber.downloadModel(for: Locale(identifier: "en-US"))
        XCTAssertFalse(downloaded)
        let downloads = await backend.downloadCallCount
        let runs = await backend.transcribeCallCount
        XCTAssertEqual(downloads, 0)
        XCTAssertEqual(runs, 0)
    }

    func testMissingModelNeverDownloadsSilentlyAndExplicitTapDownloads() async throws {
        let audioURL = tempDir.appendingPathComponent("voice.m4a")
        try SyntheticAudioFixture.writeM4A(to: audioURL)
        let backend = MockVoiceTranscriptionBackend(status: .supported, transcriptResult: "Sunset in Kyoto")
        let transcriber = VoiceTranscriber(backend: backend, isEnabled: { true })

        let outcome = await transcriber.transcribe(fileURL: audioURL, locale: Locale(identifier: "en-US"))
        XCTAssertEqual(
            outcome,
            .modelDownloadRequired(localeIdentifier: "en-US", update: .init(transcript: nil, locale: nil, state: .unavailable))
        )
        let silentDownloads = await backend.downloadCallCount
        let runsBeforeDownload = await backend.transcribeCallCount
        XCTAssertEqual(silentDownloads, 0, "Speech model must NEVER be downloaded silently")
        XCTAssertEqual(runsBeforeDownload, 0)

        // Explicit user tap downloads model and enables transcription.
        let downloaded = try await transcriber.downloadModel(for: Locale(identifier: "en-US"))
        XCTAssertTrue(downloaded)
        let afterDownload = await transcriber.transcribe(fileURL: audioURL, locale: Locale(identifier: "en-US"))
        XCTAssertEqual(afterDownload, .completed(.init(transcript: "Sunset in Kyoto", locale: "en-US", state: .ready)))
    }

    func testTranscriptionFailureNeverLosesRecordingAndProtectsEditedText() async throws {
        let audioURL = tempDir.appendingPathComponent("voice.m4a")
        let originalBytes = try SyntheticAudioFixture.writeM4A(to: audioURL)
        let backend = MockVoiceTranscriptionBackend(status: .installed)
        await backend.setShouldThrow(true)
        let transcriber = VoiceTranscriber(backend: backend, isEnabled: { true })

        let failed = await transcriber.transcribe(fileURL: audioURL, locale: Locale(identifier: "zh-Hans"))
        XCTAssertEqual(failed, .failed(.init(transcript: nil, locale: nil, state: .unavailable)))
        XCTAssertEqual(try Data(contentsOf: audioURL), originalBytes, "Transcription failure must never lose or mutate the recording")

        // OS unsupported (e.g. macOS 15.x without SpeechAnalyzer) returns .unavailable cleanly.
        await backend.setStatus(.osUnsupported)
        let unsupported = await transcriber.transcribe(fileURL: audioURL, locale: Locale(identifier: "zh-Hans"))
        XCTAssertEqual(unsupported, .unavailable(.init(transcript: nil, locale: nil, state: .unavailable)))

        // Edited transcript is protected from automatic overwrite.
        await backend.setStatus(.installed)
        await backend.setShouldThrow(false)
        await backend.setTranscriptResult("Auto overwrite attempt")
        let preserved = await transcriber.transcribe(
            fileURL: audioURL, locale: Locale(identifier: "zh-Hans"),
            currentState: .edited, currentTranscript: "My manual caption", currentLocale: "zh-Hans"
        )
        XCTAssertEqual(preserved, .completed(.init(transcript: "My manual caption", locale: "zh-Hans", state: .edited)))
    }

    func testLiveSpeechFileAnalysisKeepsSessionAliveThroughFinalizeAndCancelsOnEmptyOrError() async throws {
        let session = MockSpeechFileSession()
        let text = try await LiveSpeechAnalyzerBackend.runFileAnalysis(session: session)
        XCTAssertEqual(text, "Harbor bells")
        XCTAssertEqual(session.finalizedThrough, CMTime(seconds: 2.0, preferredTimescale: 600))
        XCTAssertTrue(session.wasFinalizedBeforeCollectorFinished)
        XCTAssertEqual(session.cancelCount, 0)

        let emptySession = MockSpeechFileSession()
        emptySession.lastSampleTime = nil
        emptySession.segments = []
        let emptyText = try await LiveSpeechAnalyzerBackend.runFileAnalysis(session: emptySession)
        XCTAssertNil(emptyText)
        XCTAssertEqual(emptySession.cancelCount, 1)

        let failingSession = MockSpeechFileSession()
        failingSession.shouldThrowOnAnalyze = true
        do {
            _ = try await LiveSpeechAnalyzerBackend.runFileAnalysis(session: failingSession)
            XCTFail("Expected analyze error")
        } catch let error as VoiceTranscriptionBackendError {
            XCTAssertEqual(error, .unreadableAudio)
        }
        XCTAssertGreaterThanOrEqual(failingSession.cancelCount, 1)
    }
}
