import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
private final class FakeSessionRecordingBackend: VoiceRecordingBackend {
    var simulatedElapsed: TimeInterval = 3.0
    var shouldThrowOnStart = false
    var startCalls = 0
    var cancelCalls = 0
    private var outputURL: URL?

    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws {
        startCalls += 1
        if shouldThrowOnStart { throw VoiceRecorderError.backendFailed }
        self.outputURL = outputURL
    }
    func currentTime() -> TimeInterval { simulatedElapsed }
    func sampleNormalizedPeak() -> Float { 0.65 }
    func finishRecording() -> TimeInterval {
        if let outputURL { _ = try? SyntheticAudioFixture.writeM4A(to: outputURL, durationSeconds: 0.6) }
        return simulatedElapsed
    }
    func cancelRecording() {
        cancelCalls += 1
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
    }
}

@MainActor
private final class FakeSessionPlaybackBackend: VoicePlaybackBackend {
    var loadCalls = 0
    var pauseCalls = 0
    var resumeCalls = 0
    var stopCalls = 0
    var lastSeek: TimeInterval?
    var lastRate: Float?
    var simulatedDuration: TimeInterval = 38.0
    private var position: TimeInterval = 0

    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval {
        loadCalls += 1; lastRate = rate; position = 0; return simulatedDuration
    }
    func pause() { pauseCalls += 1 }
    func resume() -> Bool { resumeCalls += 1; return true }
    func seek(to time: TimeInterval) { position = max(0, time); lastSeek = position }
    func setRate(_ rate: Float) { lastRate = rate }
    func currentTime() -> TimeInterval { position }
    func stop() { stopCalls += 1; position = 0 }
}

private final class FakeSessionTranscriptionBackend: VoiceTranscriptionBackend, @unchecked Sendable {
    var status: VoiceTranscriptionModelStatus = .installed
    var resultText: String? = "Warm wind over the bridge."
    var shouldThrow = false
    var downloadCalls = 0

    var isPlatformSupported: Bool { status != .osUnsupported }
    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus { status }
    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool {
        downloadCalls += 1; onProgress?(1.0); status = .installed; return true
    }
    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String? {
        if shouldThrow { throw VoiceTranscriptionBackendError.unreadableAudio }
        return resultText
    }
}

@MainActor
final class MacVoiceSessionTests: XCTestCase {
    private var tempDir: URL!
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        tempDir = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "MacVoiceSessionTests")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Schema(versionedSchema: SchemaV14.self), configurations: [config])
        context = ModelContext(container)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func makeSession(
        enabled: Bool = true,
        rec: FakeSessionRecordingBackend? = nil,
        play: FakeSessionPlaybackBackend? = nil,
        tx: FakeSessionTranscriptionBackend? = nil
    ) -> (MacVoiceSession, FakeSessionRecordingBackend, FakeSessionPlaybackBackend, FakeSessionTranscriptionBackend, VoiceAudioStore) {
        let recBackend = rec ?? FakeSessionRecordingBackend()
        let playBackend = play ?? FakeSessionPlaybackBackend()
        let txBackend = tx ?? FakeSessionTranscriptionBackend()
        let store = VoiceAudioStore(storeFolder: tempDir, platform: .macOS, isEnabled: { enabled })
        let recorder = VoiceRecorder(backend: recBackend, stagingDirectory: tempDir.appendingPathComponent("staging", isDirectory: true),
                                     isEnabled: { enabled }, onWillStartRecording: nil, meterIntervalSeconds: 10.0, observeSystemInterruptions: false)
        let player = VoicePlayer(backend: playBackend, coordinator: VoicePlaybackCoordinator(), isEnabled: { enabled })
        let transcriber = VoiceTranscriber(backend: txBackend, isEnabled: { enabled })
        let session = MacVoiceSession(recorder: recorder, player: player, audioStore: store, transcriber: transcriber, isEnabled: { enabled })
        return (session, recBackend, playBackend, txBackend, store)
    }

    func testFlagOffBlocksRecordingAndFetching() {
        let (session, rec, _, _, _) = makeSession(enabled: false)
        XCTAssertFalse(session.startRecording(for: "photo-1", existingOwnCount: 0, context: context))
        XCTAssertEqual(rec.startCalls, 0)
        XCTAssertFalse(session.isRecording)
        XCTAssertTrue(session.fetchVoiceMemories(for: ["photo-1"], in: context).isEmpty)
        XCTAssertFalse(session.hasVoiceMemory(for: "photo-1"))
    }

    func testRecordCancelConfirmSaveEnforcesThreePerPhotoAndPreservesHandwrittenMemory() async throws {
        let photo = MediaItem(id: "photo-1", kind: .photo, width: 100, height: 100, source: .demo, title: "Bridge")
        let handwritten = Memory(id: "mem-1", text: "Handwritten words stay untouched.", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        context.insert(photo)
        context.insert(handwritten)
        try context.save()

        let (session, rec, _, _, store) = makeSession(enabled: true)

        // Cancel confirmation threshold (> 5 s).
        rec.simulatedElapsed = 2.0
        XCTAssertTrue(session.startRecording(for: photo.id, existingOwnCount: 0, context: context))
        session.recorder.pollMeterTick()
        XCTAssertFalse(session.shouldConfirmCancel)
        rec.simulatedElapsed = 6.2
        session.recorder.pollMeterTick()
        XCTAssertTrue(session.shouldConfirmCancel)
        session.cancelRecording()
        XCTAssertEqual(rec.cancelCalls, 1)
        XCTAssertFalse(session.isRecording)

        // Too-short recording (< 0.5 s) is discarded cleanly with notice.
        rec.simulatedElapsed = 0.2
        XCTAssertTrue(session.startRecording(for: photo.id, existingOwnCount: 0, context: context))
        let tooShort = await session.stopAndSaveRecording(context: context)
        XCTAssertNil(tooShort)
        XCTAssertEqual(session.notice?.kind, .problem)

        // Save valid recording -> persists VoiceMemory + Own audio + transcribes without touching Memory.text.
        rec.simulatedElapsed = 18.0
        XCTAssertTrue(session.startRecording(for: photo.id, existingOwnCount: 0, context: context))
        let saved = await session.stopAndSaveRecording(context: context)
        XCTAssertNotNil(saved)
        let savedVoice = try XCTUnwrap(saved)
        XCTAssertEqual(savedVoice.mediaID, photo.id)
        XCTAssertEqual(savedVoice.durationSeconds, 18.0)
        XCTAssertTrue(session.hasVoiceMemory(for: photo.id))
        let storedAudio = await store.existingAudio(for: savedVoice.id)
        XCTAssertEqual(storedAudio?.bucket, .own)

        // Wait briefly for async transcription to complete.
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(savedVoice.transcript, "Warm wind over the bridge.")
        XCTAssertEqual(savedVoice.transcriptStatus, .ready)
        XCTAssertEqual(handwritten.text, "Handwritten words stay untouched.")

        // Inline edit updates VoiceMemory.transcript and marks .edited without altering handwritten Memory.
        session.saveEditedTranscript(voice: savedVoice, text: "Edited voice note.", context: context)
        XCTAssertEqual(savedVoice.transcript, "Edited voice note.")
        XCTAssertEqual(savedVoice.transcriptStatus, .edited)
        XCTAssertEqual(handwritten.text, "Handwritten words stay untouched.")

        // Clearing transcript sets nil while keeping audio file intact.
        session.saveEditedTranscript(voice: savedVoice, text: "   ", context: context)
        XCTAssertNil(savedVoice.transcript)
        XCTAssertEqual(savedVoice.transcriptStatus, .edited)
        let stillThere = await store.existingAudio(for: savedVoice.id)
        XCTAssertNotNil(stillThere)

        // Max 3 per person per photo enforced.
        XCTAssertFalse(session.startRecording(for: photo.id, existingOwnCount: VoiceMemoryRules.maxPerPhotoPerAuthor, context: context))
        XCTAssertFalse(session.isRecording)
    }

    func testPlayPauseResumeSeekSpeedOfflineAndDeleteFlow() async throws {
        let photo = MediaItem(id: "photo-2", kind: .photo, width: 100, height: 100, source: .demo, title: "Harbor")
        let handwritten = Memory(id: "mem-2", text: "Keep this handwritten memory.", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        context.insert(photo); context.insert(handwritten)
        try context.save()

        let (session, rec, play, _, store) = makeSession(enabled: true)
        rec.simulatedElapsed = 38.0
        XCTAssertTrue(session.startRecording(for: photo.id, existingOwnCount: 0, context: context))
        let savedVoice = await session.stopAndSaveRecording(context: context)
        let voice = try XCTUnwrap(savedVoice)

        session.togglePlay(voice: voice)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(play.loadCalls, 1)
        XCTAssertEqual(session.player.state.activeVoiceID, voice.id)

        session.cycleSpeed()
        XCTAssertEqual(play.lastRate, VoicePlaybackRate.fast.rawValue)
        session.seek(voiceID: voice.id, fraction: 0.5, duration: 38.0)
        XCTAssertEqual(play.lastSeek ?? -1, 19.0, accuracy: 0.01)

        session.togglePlay(voice: voice) // pause
        XCTAssertEqual(play.pauseCalls, 1)
        session.togglePlay(voice: voice) // resume
        XCTAssertEqual(play.resumeCalls, 1)

        // Deleting voice stops playback, removes audio file, removes VoiceMemory, preserves Memory.
        session.deleteVoiceMemory(voice, context: context)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(play.stopCalls, 1)
        XCTAssertEqual(session.player.state, .idle)
        XCTAssertTrue(session.fetchVoiceMemories(for: [photo.id], in: context).isEmpty)
        let removedAudio = await store.existingAudio(for: voice.id)
        XCTAssertNil(removedAudio)
        XCTAssertEqual(handwritten.text, "Keep this handwritten memory.")

        // Missing local + no cloud backend -> offlineUnavailable state.
        let evicted = VoiceMemory(
            id: "v-evicted", mediaID: photo.id, authorAccountID: "demo-partner", durationSeconds: 20,
            byteCount: 1024, audioSHA256: String(repeating: "a", count: 64), waveformBins: WaveformBins.silent
        )
        context.insert(evicted); try context.save()
        session.togglePlay(voice: evicted)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(session.audioAvailabilityByID[evicted.id], .offlineUnavailable)
    }

    func testDisappearAutoSavesAndModelDownloadPath() async throws {
        let (session, rec, _, tx, _) = makeSession(enabled: true)
        tx.status = .supported
        rec.simulatedElapsed = 10.0
        XCTAssertTrue(session.startRecording(for: "photo-3", existingOwnCount: 0, context: context))
        session.handleRecordingDisappear(for: "photo-3", context: context)
        try await Task.sleep(for: .milliseconds(150))

        let fetched = session.fetchVoiceMemories(for: ["photo-3"], in: context)
        XCTAssertEqual(fetched.count, 1)
        let voice = try XCTUnwrap(fetched.first)
        XCTAssertNotNil(session.modelDownloadLocaleByID[voice.id])

        // Explicit user-triggered download installs model and completes transcription.
        session.downloadModel(for: voice, localeIdentifier: "en-US", context: context)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(tx.downloadCalls, 1)
        XCTAssertEqual(voice.transcript, "Warm wind over the bridge.")
        XCTAssertEqual(voice.transcriptStatus, .ready)
    }
}
