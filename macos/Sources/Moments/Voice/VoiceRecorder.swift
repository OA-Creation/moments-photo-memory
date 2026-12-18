// not-high-risk: transient audio capture staging handed to VoiceAudioStore for durable storage
import AVFoundation
import Foundation
import MomentsCore
import Observation

enum VoiceRecorderState: Equatable, Sendable {
    case idle
    case recording(elapsedSeconds: Double, inWarningWindow: Bool)
}

enum VoiceAutoFinalizeReason: String, Equatable, Sendable {
    case reachedMaxDuration, audioInterruption, enteredBackground
}

enum VoiceRecorderError: Error, Equatable, Sendable {
    case featureDisabled, alreadyRecording, notRecording, tooShort, backendFailed
    case exceedsByteLimit(actual: Int, limit: Int)
}

struct FinishedVoiceRecording: Equatable, Sendable {
    let fileURL: URL
    let durationSeconds: Double
    let byteCount: Int
    let sha256: String
    let waveformBins: Data
    let hitMaximumCap: Bool
    let autoFinalizedReason: VoiceAutoFinalizeReason?
}

@MainActor
protocol VoiceRecordingBackend: AnyObject {
    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws
    func currentTime() -> TimeInterval
    func sampleNormalizedPeak() -> Float
    func finishRecording() -> TimeInterval
    func cancelRecording()
}

/// Live `AVAudioRecorder` backend targeting AAC-LC mono 24 kHz 32 kbps `.m4a`.
@MainActor
final class AVFoundationVoiceRecordingBackend: VoiceRecordingBackend {
    private var recorder: AVAudioRecorder?

    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        #endif
        let audioRecorder = try AVAudioRecorder(url: outputURL, settings: settings)
        audioRecorder.isMeteringEnabled = true
        guard audioRecorder.prepareToRecord(), audioRecorder.record() else {
            deactivateSession(); throw VoiceRecorderError.backendFailed
        }
        recorder = audioRecorder
    }

    func currentTime() -> TimeInterval { recorder?.currentTime ?? 0 }

    func sampleNormalizedPeak() -> Float {
        guard let recorder else { return 0 }
        recorder.updateMeters()
        let db = recorder.peakPower(forChannel: 0)
        guard db.isFinite else { return 0 }
        return min(1, max(0, (db + 60.0) / 60.0))
    }

    func finishRecording() -> TimeInterval {
        let elapsed = recorder?.currentTime ?? 0
        recorder?.stop(); recorder = nil; deactivateSession()
        return elapsed
    }

    func cancelRecording() {
        recorder?.stop(); recorder?.deleteRecording(); recorder = nil; deactivateSession()
    }

    private func deactivateSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// Shared voice recorder enforcing 0.5 s trim, 180 s / 2 MB caps, waveform metering,
/// and automatic zero-loss finalization on interruption or background transition.
@MainActor
@Observable
final class VoiceRecorder {
    static var encodingSettings: [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: VoiceMemoryRules.sampleRateHz,
            AVNumberOfChannelsKey: VoiceMemoryRules.channelCount,
            AVEncoderBitRateKey: VoiceMemoryRules.targetBitRateBps,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
    }

    private(set) var state: VoiceRecorderState = .idle
    var onAutoFinalized: ((FinishedVoiceRecording) -> Void)?
    var onAutoDiscarded: ((VoiceAutoFinalizeReason) -> Void)?

    private let backend: any VoiceRecordingBackend
    private let stagingDirectory: URL
    private let isEnabled: @Sendable () -> Bool
    private let onWillStartRecording: (@MainActor () -> Void)?
    private let meterIntervalNanoseconds: UInt64
    private var activeOutputURL: URL?
    private var meterSamples: [Float] = []
    private nonisolated(unsafe) var meterTask: Task<Void, Never>?
    private nonisolated(unsafe) var interruptionObserver: NSObjectProtocol?

    init(
        backend: (any VoiceRecordingBackend)? = nil, stagingDirectory: URL? = nil,
        isEnabled: @escaping @Sendable () -> Bool = { VoiceMemoriesFlag.isEnabled },
        onWillStartRecording: (@MainActor () -> Void)? = { VoicePlaybackCoordinator.shared.stopActivePlayer() },
        meterIntervalSeconds: TimeInterval = 0.05, observeSystemInterruptions: Bool = true
    ) {
        self.backend = backend ?? AVFoundationVoiceRecordingBackend()
        let dir = stagingDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("MomentsVoiceStaging", isDirectory: true)
        TestDataIsolationGuard.assertSafeFileURL(dir, purpose: "VoiceRecorder.staging")
        self.stagingDirectory = dir; self.isEnabled = isEnabled; self.onWillStartRecording = onWillStartRecording
        self.meterIntervalNanoseconds = UInt64(max(0.01, meterIntervalSeconds) * 1_000_000_000)
        #if os(iOS)
        if observeSystemInterruptions {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
                Task { @MainActor [weak self] in _ = self?.handleAudioInterruption() }
            }
        }
        #endif
    }

    deinit {
        meterTask?.cancel()
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
    }

    func startRecording() throws {
        guard isEnabled() else { throw VoiceRecorderError.featureDisabled }
        guard state == .idle else { throw VoiceRecorderError.alreadyRecording }
        TestDataIsolationGuard.assertSafeFileURL(stagingDirectory, purpose: "VoiceRecorder.start")
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let outputURL = stagingDirectory.appendingPathComponent("voice-\(UUID().uuidString).\(VoiceMemoryRules.fileExtension)")
        onWillStartRecording?()
        do { try backend.prepareAndStart(outputURL: outputURL, settings: Self.encodingSettings) }
        catch let error as VoiceRecorderError { throw error }
        catch { MomentsLog.error(.app, "voiceRecorderStartFailed", error: error); throw VoiceRecorderError.backendFailed }
        activeOutputURL = outputURL; meterSamples = []
        state = .recording(elapsedSeconds: 0, inWarningWindow: false)
        startMeterLoop()
    }

    func stopRecording() throws -> FinishedVoiceRecording { try finalizeActiveRecording(reason: nil) }

    func cancelRecording() {
        meterTask?.cancel(); meterTask = nil; backend.cancelRecording()
        if let url = activeOutputURL { try? FileManager.default.removeItem(at: url) }
        activeOutputURL = nil; meterSamples = []; state = .idle
    }

    @discardableResult func handleAudioInterruption() -> FinishedVoiceRecording? { autoFinalizeIfRecording(reason: .audioInterruption) }
    @discardableResult func handleSceneEnteredBackground() -> FinishedVoiceRecording? { autoFinalizeIfRecording(reason: .enteredBackground) }

    func pollMeterTick() {
        guard case .recording = state else { return }
        let elapsed = backend.currentTime()
        meterSamples.append(backend.sampleNormalizedPeak())
        if elapsed >= VoiceMemoryRules.maximumDurationSeconds {
            _ = autoFinalizeIfRecording(reason: .reachedMaxDuration)
        } else {
            state = .recording(elapsedSeconds: max(0, elapsed), inWarningWindow: VoiceMemoryRules.isInWarningWindow(elapsed: elapsed))
        }
    }

    private func startMeterLoop() {
        meterTask?.cancel()
        let interval = meterIntervalNanoseconds
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled, let self, case .recording = self.state else { break }
                self.pollMeterTick()
            }
        }
    }

    private func autoFinalizeIfRecording(reason: VoiceAutoFinalizeReason) -> FinishedVoiceRecording? {
        guard case .recording = state else { return nil }
        do { let finished = try finalizeActiveRecording(reason: reason); onAutoFinalized?(finished); return finished }
        catch { onAutoDiscarded?(reason); return nil }
    }

    private func finalizeActiveRecording(reason: VoiceAutoFinalizeReason?) throws -> FinishedVoiceRecording {
        guard case .recording = state, let outputURL = activeOutputURL else { throw VoiceRecorderError.notRecording }
        meterTask?.cancel(); meterTask = nil
        let rawElapsed = backend.finishRecording()
        let samples = meterSamples
        activeOutputURL = nil; meterSamples = []; state = .idle
        switch VoiceMemoryRules.evaluateRecording(durationSeconds: rawElapsed) {
        case .tooShort:
            try? FileManager.default.removeItem(at: outputURL); throw VoiceRecorderError.tooShort
        case .valid(let clampedDuration, let hitCap):
            guard let data = try? Data(contentsOf: outputURL, options: [.mappedIfSafe]), !data.isEmpty else {
                try? FileManager.default.removeItem(at: outputURL); throw VoiceRecorderError.backendFailed
            }
            if data.count > VoiceMemoryRules.maximumByteCount {
                try? FileManager.default.removeItem(at: outputURL)
                throw VoiceRecorderError.exceedsByteLimit(actual: data.count, limit: VoiceMemoryRules.maximumByteCount)
            }
            return FinishedVoiceRecording(
                fileURL: outputURL, durationSeconds: clampedDuration, byteCount: data.count,
                sha256: VoiceMemoryRules.sha256Hex(of: data), waveformBins: WaveformBins.normalize(samples: samples),
                hitMaximumCap: hitCap, autoFinalizedReason: reason
            )
        }
    }
}
