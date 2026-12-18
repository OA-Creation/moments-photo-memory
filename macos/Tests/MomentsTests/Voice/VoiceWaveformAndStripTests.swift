import Foundation
import MomentsCore
import SwiftUI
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

    func testWaveformNarrowWidthLayoutFitsWithoutClippingAndAlignsScrub() {
        let peaks = (0..<WaveformBins.binCount).map { $0 == 23 ? 1.0 : 0.2 }
        for width in [CGFloat(60), 100, 140, 165] {
            let layout = VoiceWaveformView.barLayout(forWidth: width)
            XCTAssertGreaterThanOrEqual(layout.count, 1)
            XCTAssertLessThan(layout.count, WaveformBins.binCount, "Width \(width) must reduce bar count below 48")
            XCTAssertGreaterThanOrEqual(layout.barWidth, 1.5)
            XCTAssertLessThanOrEqual(layout.barWidth, 3.5)
            XCTAssertGreaterThanOrEqual(layout.startX, 0)
            XCTAssertLessThanOrEqual(layout.endX, width + 0.001, "Bars must stay within width \(width)")

            let heights = VoiceWaveformView.barHeights(amplitudes: peaks, count: layout.count, maxHeight: 26, minHeight: 3)
            XCTAssertEqual(heights.count, layout.count)
            XCTAssertTrue(heights.allSatisfy { $0 >= 3 && $0 <= 26 })
            XCTAssertEqual(heights.max() ?? 0, 26, accuracy: 0.01)

            XCTAssertEqual(VoiceWaveformView.progress(forLocationX: layout.startX, width: width), 0, accuracy: 0.001)
            XCTAssertEqual(VoiceWaveformView.progress(forLocationX: layout.startX + layout.contentWidth / 2, width: width), 0.5, accuracy: 0.001)
            XCTAssertEqual(VoiceWaveformView.progress(forLocationX: layout.endX, width: width), 1, accuracy: 0.001)
        }

        for wide in [CGFloat(220), 300] {
            let layout = VoiceWaveformView.barLayout(forWidth: wide)
            XCTAssertEqual(layout.count, WaveformBins.binCount)
            XCTAssertLessThanOrEqual(layout.endX, wide + 0.001)
            XCTAssertEqual(VoiceWaveformView.progress(forLocationX: layout.startX, width: wide), 0, accuracy: 0.001)
            XCTAssertEqual(VoiceWaveformView.progress(forLocationX: layout.endX, width: wide), 1, accuracy: 0.001)
        }

        XCTAssertEqual(VoiceWaveformView.barLayout(forWidth: 0).count, 0)
        XCTAssertEqual(VoiceWaveformView.barLayout(forWidth: -20).count, 0)
    }

    func testLiveWaveformHidesPlaybackAccessibilityAndSoftensUnderReduceMotion() {
        XCTAssertEqual(VoiceWaveformView.accessibilityMode(isLive: true, hasSeekHandler: false), .hiddenLiveMeter)
        XCTAssertEqual(VoiceWaveformView.accessibilityMode(isLive: true, hasSeekHandler: true), .hiddenLiveMeter)
        XCTAssertEqual(VoiceWaveformView.accessibilityMode(isLive: false, hasSeekHandler: false), .decorativePlayback)
        XCTAssertEqual(VoiceWaveformView.accessibilityMode(isLive: false, hasSeekHandler: true), .interactiveScrubber)

        let frameA = (0..<WaveformBins.binCount).map { $0.isMultiple(of: 2) ? 0.0 : 1.0 }
        let frameB = (0..<WaveformBins.binCount).map { $0.isMultiple(of: 2) ? 1.0 : 0.0 }

        let normalA = VoiceWaveformView.renderedBarHeights(amplitudes: frameA, count: WaveformBins.binCount, maxHeight: 26, isLive: true, reduceMotion: false)
        let normalB = VoiceWaveformView.renderedBarHeights(amplitudes: frameB, count: WaveformBins.binCount, maxHeight: 26, isLive: true, reduceMotion: false)
        XCTAssertGreaterThan((normalA.max() ?? 0) - (normalA.min() ?? 0), 10)
        XCTAssertNotEqual(normalA, normalB)

        let reducedA = VoiceWaveformView.renderedBarHeights(amplitudes: frameA, count: WaveformBins.binCount, maxHeight: 26, isLive: true, reduceMotion: true)
        let reducedB = VoiceWaveformView.renderedBarHeights(amplitudes: frameB, count: WaveformBins.binCount, maxHeight: 26, isLive: true, reduceMotion: true)
        XCTAssertEqual(reducedA.count, WaveformBins.binCount)
        XCTAssertEqual(Set(reducedA).count, 1, "Live Reduce Motion bars must not jump bar-to-bar")
        XCTAssertEqual(reducedA, reducedB, "Shifted live peaks must not oscillate under Reduce Motion")

        let staticReduced = VoiceWaveformView.renderedBarHeights(amplitudes: frameA, count: WaveformBins.binCount, maxHeight: 26, isLive: false, reduceMotion: true)
        XCTAssertEqual(staticReduced, normalA, "Recorded playback waveform shape stays intact under Reduce Motion")
    }

    func testStripDynamicTypeLayoutWrapsAtAccessibilitySizes() {
        for size in DynamicTypeSize.allCases {
            let mode = VoiceStripLayoutMode.resolve(for: size)
            XCTAssertEqual(mode.wrapsPlaybackMetadata, size.isAccessibilitySize)
            XCTAssertEqual(mode.stacksErrorActionsVertically, size.isAccessibilitySize)
        }
        XCTAssertEqual(VoiceStripLayoutMode.resolve(for: .large), .inline)
        XCTAssertEqual(VoiceStripLayoutMode.resolve(for: .xxxLarge), .inline)
        XCTAssertEqual(VoiceStripLayoutMode.resolve(for: .accessibility1), .wrappedAccessibility)
        XCTAssertEqual(VoiceStripLayoutMode.resolve(for: .accessibility5), .wrappedAccessibility)
    }

    func testStripDisplayModelBackwardSeekAndClipSwitchDoNotStickToStaleTime() {
        let item = VoiceStripItem(
            id: "v-seek", mediaID: "m-1", isOwn: true, authorDisplayName: "", durationSeconds: 38,
            waveformBins: WaveformBins.silent, transcript: nil, transcriptLocale: nil, transcriptStatus: .ready
        )
        // Authoritative polled activePlaybackTime moves backward behind stale state currentTime (24 -> 6).
        let soughtBack = VoiceStripDisplayModel.make(
            item: item,
            playbackState: .playing(voiceID: "v-seek", currentTime: 24, duration: 38, rate: .normal),
            activePlaybackTime: 6,
            audioAvailability: .localReady
        )
        XCTAssertEqual(soughtBack.durationLabel, "0:06 / 0:38")
        XCTAssertEqual(soughtBack.progress, 6.0 / 38.0, accuracy: 0.001)

        // Seeking all the way back to 0 must not stick at the previous 25 s timestamp.
        let soughtZero = VoiceStripDisplayModel.make(
            item: item,
            playbackState: .playing(voiceID: "v-seek", currentTime: 25, duration: 38, rate: .normal),
            activePlaybackTime: 0,
            audioAvailability: .localReady
        )
        XCTAssertEqual(soughtZero.durationLabel, "0:00 / 0:38")
        XCTAssertEqual(soughtZero.progress, 0, accuracy: 0.001)

        // When activePlaybackTime is nil, VoicePlayer's state currentTime is used directly.
        let fromState = VoiceStripDisplayModel.make(
            item: item,
            playbackState: .playing(voiceID: "v-seek", currentTime: 4, duration: 38, rate: .fast),
            activePlaybackTime: nil,
            audioAvailability: .localReady
        )
        XCTAssertEqual(fromState.durationLabel, "0:04 / 0:38")
        XCTAssertEqual(fromState.progress, 4.0 / 38.0, accuracy: 0.001)

        // Non-finite playback time clamps safely to 0.
        let nonFinite = VoiceStripDisplayModel.make(
            item: item,
            playbackState: .playing(voiceID: "v-seek", currentTime: 10, duration: 38, rate: .normal),
            activePlaybackTime: .nan,
            audioAvailability: .localReady
        )
        XCTAssertEqual(nonFinite.durationLabel, "0:00 / 0:38")
        XCTAssertEqual(nonFinite.progress, 0, accuracy: 0.001)
    }

    func testTranscriptEditSessionNormalizesClearedTextToNilAndSkipsNoOpSaves() {
        XCTAssertNil(VoiceTranscriptEditSession.normalize(nil))
        XCTAssertNil(VoiceTranscriptEditSession.normalize(""))
        XCTAssertNil(VoiceTranscriptEditSession.normalize("   \n\t  "))
        XCTAssertEqual(VoiceTranscriptEditSession.normalize("  Rain stopped. \n"), "Rain stopped.")

        // No-op blur (unchanged or whitespace-padded equivalent) must not trigger a save.
        var session = VoiceTranscriptEditSession(initialTranscript: "Rain stopped.")
        XCTAssertEqual(session.decideSave(for: "Rain stopped."), .unchanged)
        XCTAssertEqual(session.decideSave(for: "  Rain stopped.\n "), .unchanged)

        // Clearing text normalizes to nil; a subsequent blur does not double-save.
        XCTAssertEqual(session.decideSave(for: "   \n  "), .save(nil))
        XCTAssertEqual(session.decideSave(for: ""), .unchanged)

        // Starting from nil and blurring empty/whitespace is a no-op.
        var emptySession = VoiceTranscriptEditSession(initialTranscript: nil)
        XCTAssertEqual(emptySession.decideSave(for: ""), .unchanged)
        XCTAssertEqual(emptySession.decideSave(for: "   "), .unchanged)

        // Real edit saves trimmed text; blur without further change skips save; later edit saves again.
        XCTAssertEqual(emptySession.decideSave(for: "  New note  "), .save("New note"))
        XCTAssertEqual(emptySession.decideSave(for: "New note"), .unchanged)
        XCTAssertEqual(emptySession.decideSave(for: "Updated note"), .save("Updated note"))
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
