import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
private final class MeterProbeRecordingBackend: VoiceRecordingBackend {
    var simulatedElapsed: TimeInterval = 1.5
    private var tick = 0
    private var outputURL: URL?

    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws {
        self.outputURL = outputURL
        tick = 0
    }
    func currentTime() -> TimeInterval { simulatedElapsed }
    func sampleNormalizedPeak() -> Float {
        tick += 1
        return Float(min(1.0, Double(tick % 10) / 10.0))
    }
    func finishRecording() -> TimeInterval {
        if let outputURL { _ = try? SyntheticAudioFixture.writeM4A(to: outputURL, durationSeconds: 0.6) }
        return simulatedElapsed
    }
    func cancelRecording() {
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
    }
}

@MainActor
final class VoiceWaveformAndStripTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "VoiceWaveformAndStripTests")
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testWaveformBarHeightsScrubbingAndVoiceOverStepping() {
        let empty = VoiceWaveformView.barHeights(amplitudes: [], maxHeight: 26)
        XCTAssertEqual(empty.count, WaveformBins.binCount)
        XCTAssertTrue(empty.allSatisfy { $0 == 3 })

        let sanitized = VoiceWaveformView.barHeights(amplitudes: [.nan, .infinity, -0.5, 0.5, 2.0], maxHeight: 26, minHeight: 3)
        XCTAssertEqual(sanitized.count, WaveformBins.binCount)
        XCTAssertTrue(sanitized.allSatisfy { $0 >= 3 && $0 <= 26 })
        XCTAssertEqual(sanitized.last ?? 0, 26, accuracy: 0.01)

        XCTAssertEqual(VoiceWaveformView.progress(forLocationX: -10, width: 100), 0)
        XCTAssertEqual(VoiceWaveformView.progress(forLocationX: 50, width: 100), 0.5, accuracy: 0.001)
        XCTAssertEqual(VoiceWaveformView.progress(forLocationX: 150, width: 100), 1)
        XCTAssertEqual(VoiceWaveformView.progress(forLocationX: 25, width: 0), 0)

        // 5-second VoiceOver increment/decrement on a 50-second clip = ±0.10.
        XCTAssertEqual(VoiceWaveformView.steppedProgress(current: 0.2, duration: 50, direction: 1), 0.3, accuracy: 0.001)
        XCTAssertEqual(VoiceWaveformView.steppedProgress(current: 0.05, duration: 50, direction: -1), 0, accuracy: 0.001)
        XCTAssertEqual(VoiceWaveformView.steppedProgress(current: 0.96, duration: 50, direction: 1), 1, accuracy: 0.001)
    }

    func testStripDisplayModelIdlePlayingPausedSpeedAndOfflineStates() {
        let ownItem = VoiceStripItem(
            id: "v-own", mediaID: "m-1", isOwn: true, authorDisplayName: "", durationSeconds: 38,
            waveformBins: WaveformBins.silent, transcript: "Rain stopped over the bridge.",
            transcriptLocale: "en-US", transcriptStatus: .ready
        )
        let idle = VoiceStripDisplayModel.make(
            item: ownItem, playbackState: .idle, activePlaybackTime: 0, audioAvailability: .localReady
        )
        XCTAssertFalse(idle.isActive)
        XCTAssertEqual(idle.durationLabel, "0:38")
        XCTAssertNil(idle.speedLabel)
        XCTAssertEqual(idle.progress, 0)
        XCTAssertTrue(idle.showsMoreMenu)
        XCTAssertFalse(idle.isPlayDimmed)
        XCTAssertEqual(idle.transcriptDisplay, .text("Rain stopped over the bridge."))

        let playing = VoiceStripDisplayModel.make(
            item: ownItem,
            playbackState: .playing(voiceID: "v-own", currentTime: 2, duration: 38, rate: .fast),
            activePlaybackTime: 19,
            audioAvailability: .localReady
        )
        XCTAssertTrue(playing.isPlaying)
        XCTAssertEqual(playing.durationLabel, "0:19 / 0:38")
        XCTAssertEqual(playing.speedLabel, "1.5×")
        XCTAssertEqual(playing.progress, 0.5, accuracy: 0.001)

        let paused = VoiceStripDisplayModel.make(
            item: ownItem,
            playbackState: .paused(voiceID: "v-own", currentTime: 14, duration: 38, rate: .faster),
            activePlaybackTime: 30,
            audioAvailability: .localReady
        )
        XCTAssertTrue(paused.isPaused)
        XCTAssertEqual(paused.durationLabel, "0:14 / 0:38")
        XCTAssertEqual(paused.speedLabel, "2×")

        let otherPlaying = VoiceStripDisplayModel.make(
            item: ownItem,
            playbackState: .playing(voiceID: "v-other", currentTime: 5, duration: 20, rate: .normal),
            activePlaybackTime: 5,
            audioAvailability: .offlineUnavailable
        )
        XCTAssertFalse(otherPlaying.isActive)
        XCTAssertTrue(otherPlaying.isPlayDimmed)
        XCTAssertEqual(otherPlaying.durationLabel, "0:38")
    }

    func testStripTranscriptDisplayTransitionsForOwnAndPartner() {
        let baseOwn = VoiceStripItem(
            id: "v-1", mediaID: "m-1", isOwn: true, authorDisplayName: "", durationSeconds: 20,
            waveformBins: WaveformBins.silent, transcript: nil, transcriptLocale: nil, transcriptStatus: .pending
        )
        XCTAssertEqual(
            VoiceStripDisplayModel.make(item: baseOwn, playbackState: .idle, activePlaybackTime: 0, audioAvailability: .localReady).transcriptDisplay,
            .transcribing
        )
        XCTAssertEqual(
            VoiceStripDisplayModel.make(item: baseOwn, playbackState: .idle, activePlaybackTime: 0, audioAvailability: .localReady,
                                        modelDownloadLocale: "zh-Hans", modelDownloadProgress: 0.4).transcriptDisplay,
            .needsModelDownload(localeIdentifier: "zh-Hans", progress: 0.4)
        )
        XCTAssertEqual(
            VoiceStripDisplayModel.make(item: baseOwn, playbackState: .idle, activePlaybackTime: 0, audioAvailability: .localReady,
                                        transcriptionFailed: true).transcriptDisplay,
            .failed
        )
        XCTAssertEqual(
            VoiceStripDisplayModel.make(item: baseOwn, playbackState: .idle, activePlaybackTime: 0, audioAvailability: .localReady,
                                        isOSUnsupported: true).transcriptDisplay,
            .osUnsupported
        )

        let partnerNoText = VoiceStripItem(
            id: "v-p", mediaID: "m-1", isOwn: false, authorDisplayName: "Lukas", durationSeconds: 27,
            waveformBins: WaveformBins.silent, transcript: "   ", transcriptLocale: "de-DE", transcriptStatus: .pending
        )
        let partnerModel = VoiceStripDisplayModel.make(
            item: partnerNoText, playbackState: .idle, activePlaybackTime: 0, audioAvailability: .localReady,
            transcriptionFailed: true, isOSUnsupported: true
        )
        XCTAssertFalse(partnerModel.showsMoreMenu)
        XCTAssertEqual(partnerModel.transcriptDisplay, .ambient)
    }

    func testVoiceRecorderLivePeaksCapAt48AndResetOnStopOrCancel() throws {
        let backend = MeterProbeRecordingBackend()
        let recorder = VoiceRecorder(
            backend: backend, stagingDirectory: tempDir, isEnabled: { true },
            onWillStartRecording: nil, meterIntervalSeconds: 10.0, observeSystemInterruptions: false
        )
        try recorder.startRecording()
        for _ in 0..<60 { recorder.pollMeterTick() }
        XCTAssertEqual(recorder.livePeaks.count, WaveformBins.binCount)

        recorder.cancelRecording()
        XCTAssertTrue(recorder.livePeaks.isEmpty)

        try recorder.startRecording()
        recorder.pollMeterTick()
        XCTAssertEqual(recorder.livePeaks.count, 1)
        let finished = try recorder.stopRecording()
        XCTAssertTrue(recorder.livePeaks.isEmpty)
        try? FileManager.default.removeItem(at: finished.fileURL)
    }

    func testVoiceStringCatalogHasLocalizedEntriesInEnglishChineseAndGerman() throws {
        let bundle = Bundle(for: VoiceWaveformAndStripTests.self)
        let appBundle = Bundle.main
        let keys = [
            "Record a voice memory",
            "Recording…",
            "Delete this voice memory?",
            "Transcribing on this device…",
            "Connect to the internet to play.",
        ]
        XCTAssertEqual(L10nTable.voice.rawValue, "Voice")
        for lang in ["zh-Hans", "de"] {
            let langPath = appBundle.path(forResource: lang, ofType: "lproj")
                ?? bundle.path(forResource: lang, ofType: "lproj")
            guard let langPath, let langBundle = Bundle(path: langPath) else {
                XCTFail("Missing \(lang).lproj bundle")
                return
            }
            for key in keys {
                let localized = L10nTable.voice.localized(key, bundle: langBundle)
                XCTAssertNotEqual(localized, key, "Missing \(lang) translation in Voice.xcstrings for key '\(key)'")
            }
        }
    }
}
