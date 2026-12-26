// not-high-risk: transient audio capture staging handed to VoiceAudioStore for durable storage
import AVFoundation
import Foundation
import MomentsCore
import Observation
import os

enum VoiceRecorderState: Equatable, Sendable { case idle, recording(elapsedSeconds: Double, inWarningWindow: Bool) }
enum VoiceAutoFinalizeReason: String, Equatable, Sendable { case reachedMaxDuration, audioInterruption, enteredBackground }
enum VoiceRecorderError: Error, Equatable, Sendable {
    case featureDisabled, alreadyRecording, notRecording, tooShort, backendFailed
    case exceedsByteLimit(actual: Int, limit: Int)
}
struct FinishedVoiceRecording: Equatable, Sendable {
    let fileURL: URL, durationSeconds: Double, byteCount: Int, sha256: String, waveformBins: Data
    let hitMaximumCap: Bool, autoFinalizedReason: VoiceAutoFinalizeReason?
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
final class AVFoundationVoiceRecordingBackend: VoiceRecordingBackend, @unchecked Sendable {
    private struct Box: @unchecked Sendable {
        var recorder: AVAudioRecorder?; var hasActiveSession = false; var outputURL: URL?; var maxObservedElapsed: TimeInterval = 0
    }
    private struct Snapshot: @unchecked Sendable {
        let recorder: AVAudioRecorder?; let hasActiveSession: Bool; let outputURL: URL?; let observed: TimeInterval
    }
    private let state = OSAllocatedUnfairLock(initialState: Box())

    deinit {
        let snap = state.withLock { box -> Snapshot in
            let s = Snapshot(recorder: box.recorder, hasActiveSession: box.hasActiveSession, outputURL: box.outputURL, observed: box.maxObservedElapsed)
            box.recorder = nil; box.hasActiveSession = false; box.outputURL = nil
            return s
        }
        snap.recorder?.stop()
        Self.deactivateSessionIfNeeded(snap.hasActiveSession)
    }

    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws { try prepareAndStartOffMain(outputURL: outputURL, settings: settings) }

    nonisolated func prepareAndStartOffMain(outputURL: URL, settings: [String: Any]) throws {
        state.withLock { $0.maxObservedElapsed = 0 }
        #if os(iOS)
        guard AVAudioApplication.shared.recordPermission == .granted else { throw VoiceRecorderError.backendFailed }
        let session = AVAudioSession.sharedInstance()
        AudioSessionOrder.shared.waitForEarlier()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        state.withLock { $0.hasActiveSession = true }
        #endif
        do {
            let audioRecorder = try AVAudioRecorder(url: outputURL, settings: settings)
            audioRecorder.isMeteringEnabled = true
            guard audioRecorder.prepareToRecord(), audioRecorder.record(forDuration: VoiceMemoryRules.maximumDurationSeconds) else {
                audioRecorder.deleteRecording(); deactivateSessionOffMain(); throw VoiceRecorderError.backendFailed
            }
            state.withLock { $0.recorder = audioRecorder; $0.outputURL = outputURL }
        } catch { deactivateSessionOffMain(); throw error }
    }

    func currentTime() -> TimeInterval {
        state.withLock { box in
            let live = box.recorder?.currentTime ?? 0
            if live.isFinite, live > box.maxObservedElapsed { box.maxObservedElapsed = live }
            return box.maxObservedElapsed
        }
    }

    func sampleNormalizedPeak() -> Float {
        state.withLock { box in
            guard let recorder = box.recorder else { return 0 }
            recorder.updateMeters()
            let db = recorder.peakPower(forChannel: 0)
            return db.isFinite ? min(1, max(0, (db + 60.0) / 60.0)) : 0
        }
    }

    func finishRecording() -> TimeInterval { finishRecordingOffMain() }

    nonisolated func finishRecordingOffMain() -> TimeInterval {
        let snap = state.withLock { box -> Snapshot in
            let s = Snapshot(recorder: box.recorder, hasActiveSession: box.hasActiveSession, outputURL: box.outputURL, observed: box.maxObservedElapsed)
            box.recorder = nil; box.outputURL = nil; box.maxObservedElapsed = 0; box.hasActiveSession = false
            return s
        }
        let live = snap.recorder?.currentTime ?? 0
        snap.recorder?.stop()
        let measured = snap.outputURL.flatMap { try? AVAudioFile(forReading: $0) }.map {
            $0.processingFormat.sampleRate > 0 ? Double($0.length) / $0.processingFormat.sampleRate : 0
        } ?? 0
        Self.deactivateSessionIfNeeded(snap.hasActiveSession)
        return max(live.isFinite ? live : 0, snap.observed, measured)
    }

    func cancelRecording() { cancelRecordingOffMain() }

    nonisolated func cancelRecordingOffMain() {
        let snap = state.withLock { box -> Snapshot in
            let s = Snapshot(recorder: box.recorder, hasActiveSession: box.hasActiveSession, outputURL: box.outputURL, observed: box.maxObservedElapsed)
            box.recorder = nil; box.outputURL = nil; box.maxObservedElapsed = 0; box.hasActiveSession = false
            return s
        }
        snap.recorder?.stop(); snap.recorder?.deleteRecording()
        Self.deactivateSessionIfNeeded(snap.hasActiveSession)
    }

    private nonisolated func deactivateSessionOffMain() {
        let active = state.withLock { box -> Bool in let was = box.hasActiveSession; box.hasActiveSession = false; return was }
        Self.deactivateSessionIfNeeded(active)
    }

    private nonisolated static func deactivateSessionIfNeeded(_ active: Bool) {
        guard active else { return }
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
    nonisolated static var encodingSettings: [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: VoiceMemoryRules.sampleRateHz,
            AVNumberOfChannelsKey: VoiceMemoryRules.channelCount, AVEncoderBitRateKey: VoiceMemoryRules.targetBitRateBps,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
    }

    private(set) var state: VoiceRecorderState = .idle
    private(set) var livePeaks: [Float] = []
    var onAutoFinalized: ((FinishedVoiceRecording) -> Void)?
    var onAutoDiscarded: ((VoiceAutoFinalizeReason) -> Void)?
    private let backend: any VoiceRecordingBackend
    private let stagingDirectory: URL
    private let isEnabled: @Sendable () -> Bool
    private let onWillStartRecording: (@MainActor () -> Void)?
    private let meterIntervalNanoseconds: UInt64
    private var activeOutputURL: URL?
    private var isTransitioning = false
    private var meterSamples: [Float] = []
    private var maxObservedElapsed: TimeInterval = 0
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
        guard state == .idle, !isTransitioning else { throw VoiceRecorderError.alreadyRecording }
        TestDataIsolationGuard.assertSafeFileURL(stagingDirectory, purpose: "VoiceRecorder.start")
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let outputURL = stagingDirectory.appendingPathComponent("voice-\(UUID().uuidString).\(VoiceMemoryRules.fileExtension)")
        onWillStartRecording?()
        do { try backend.prepareAndStart(outputURL: outputURL, settings: Self.encodingSettings) }
        catch let error as VoiceRecorderError { throw error }
        catch { MomentsLog.error(.app, "voiceRecorderStartFailed", error: error); throw VoiceRecorderError.backendFailed }
        activeOutputURL = outputURL; meterSamples = []; livePeaks = []; maxObservedElapsed = 0
        state = .recording(elapsedSeconds: 0, inWarningWindow: false)
        startMeterLoop()
    }

    /// Starts recording with directory creation and live AVFoundation setup off the main thread.
    func startRecordingAsync() async throws {
        guard isEnabled() else { throw VoiceRecorderError.featureDisabled }
        guard state == .idle, !isTransitioning else { throw VoiceRecorderError.alreadyRecording }
        TestDataIsolationGuard.assertSafeFileURL(stagingDirectory, purpose: "VoiceRecorder.start")
        isTransitioning = true; defer { isTransitioning = false }
        let dir = stagingDirectory
        let outputURL = dir.appendingPathComponent("voice-\(UUID().uuidString).\(VoiceMemoryRules.fileExtension)")
        onWillStartRecording?()
        let liveBackend = backend as? AVFoundationVoiceRecordingBackend
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if let liveBackend { try liveBackend.prepareAndStartOffMain(outputURL: outputURL, settings: Self.encodingSettings) }
            }.value
            if liveBackend == nil { try backend.prepareAndStart(outputURL: outputURL, settings: Self.encodingSettings) }
        } catch let error as VoiceRecorderError { throw error }
        catch { MomentsLog.error(.app, "voiceRecorderStartFailed", error: error); throw VoiceRecorderError.backendFailed }
        activeOutputURL = outputURL; meterSamples = []; livePeaks = []; maxObservedElapsed = 0
        state = .recording(elapsedSeconds: 0, inWarningWindow: false)
        startMeterLoop()
    }

    func stopRecording() throws -> FinishedVoiceRecording { try finalizeActiveRecording(reason: nil) }
    func stopRecordingAsync() async throws -> FinishedVoiceRecording { try await finalizeActiveRecordingAsync(reason: nil) }
    func cancelRecording() {
        meterTask?.cancel(); meterTask = nil; backend.cancelRecording()
        if let url = activeOutputURL { try? FileManager.default.removeItem(at: url) }
        activeOutputURL = nil; meterSamples = []; livePeaks = []; maxObservedElapsed = 0; state = .idle
    }
    func cancelRecordingDetached() {
        meterTask?.cancel(); meterTask = nil
        let url = activeOutputURL, liveBackend = backend as? AVFoundationVoiceRecordingBackend
        activeOutputURL = nil; meterSamples = []; livePeaks = []; maxObservedElapsed = 0; state = .idle
        if liveBackend == nil { backend.cancelRecording() }
        if liveBackend != nil || url != nil {
            Task.detached(priority: .utility) {
                liveBackend?.cancelRecordingOffMain()
                if let url { try? FileManager.default.removeItem(at: url) }
            }
        }
    }
    @discardableResult func handleAudioInterruption() -> FinishedVoiceRecording? { autoFinalizeIfRecording(reason: .audioInterruption) }
    @discardableResult func handleSceneEnteredBackground() -> FinishedVoiceRecording? { autoFinalizeIfRecording(reason: .enteredBackground) }
    @discardableResult func handleSceneEnteredBackgroundAsync() async -> FinishedVoiceRecording? { await autoFinalizeIfRecordingAsync(reason: .enteredBackground) }
    func pollMeterTick() {
        guard case .recording = state else { return }
        let raw = backend.currentTime()
        if raw.isFinite, raw > maxObservedElapsed { maxObservedElapsed = raw }
        let peak = backend.sampleNormalizedPeak()
        meterSamples.append(peak)
        livePeaks.append(peak)
        if livePeaks.count > WaveformBins.binCount { livePeaks.removeFirst(livePeaks.count - WaveformBins.binCount) }
        if maxObservedElapsed >= VoiceMemoryRules.maximumDurationSeconds {
            if backend is AVFoundationVoiceRecordingBackend {
                Task { @MainActor [weak self] in _ = await self?.autoFinalizeIfRecordingAsync(reason: .reachedMaxDuration) }
            } else {
                _ = autoFinalizeIfRecording(reason: .reachedMaxDuration)
            }
        } else {
            state = .recording(elapsedSeconds: maxObservedElapsed, inWarningWindow: VoiceMemoryRules.isInWarningWindow(elapsed: maxObservedElapsed))
        }
    }
    private func startMeterLoop() {
        meterTask?.cancel(); let interval = meterIntervalNanoseconds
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
    private func autoFinalizeIfRecordingAsync(reason: VoiceAutoFinalizeReason) async -> FinishedVoiceRecording? {
        guard case .recording = state else { return nil }
        do { let finished = try await finalizeActiveRecordingAsync(reason: reason); onAutoFinalized?(finished); return finished }
        catch { onAutoDiscarded?(reason); return nil }
    }

    private func finalizeActiveRecording(reason: VoiceAutoFinalizeReason?) throws -> FinishedVoiceRecording {
        guard case .recording = state, let outputURL = activeOutputURL else { throw VoiceRecorderError.notRecording }
        meterTask?.cancel(); meterTask = nil
        let rawElapsed = backend.finishRecording()
        let observed = maxObservedElapsed, samples = meterSamples
        activeOutputURL = nil; meterSamples = []; livePeaks = []; maxObservedElapsed = 0; state = .idle
        return try Self.finalizePayload(outputURL: outputURL, rawElapsed: rawElapsed, observedElapsed: observed, samples: samples, reason: reason)
    }

    private func finalizeActiveRecordingAsync(reason: VoiceAutoFinalizeReason?) async throws -> FinishedVoiceRecording {
        guard case .recording = state, let outputURL = activeOutputURL else { throw VoiceRecorderError.notRecording }
        meterTask?.cancel(); meterTask = nil
        let observed = maxObservedElapsed, samples = meterSamples, liveBackend = backend as? AVFoundationVoiceRecordingBackend
        activeOutputURL = nil; meterSamples = []; livePeaks = []; maxObservedElapsed = 0; state = .idle
        let mockElapsed: TimeInterval? = liveBackend == nil ? backend.finishRecording() : nil
        return try await Task.detached(priority: .userInitiated) {
            let rawElapsed = liveBackend?.finishRecordingOffMain() ?? mockElapsed ?? 0
            return try Self.finalizePayload(outputURL: outputURL, rawElapsed: rawElapsed, observedElapsed: observed, samples: samples, reason: reason)
        }.value
    }

    private nonisolated static func finalizePayload(
        outputURL: URL, rawElapsed: TimeInterval, observedElapsed: TimeInterval,
        samples: [Float], reason: VoiceAutoFinalizeReason?
    ) throws -> FinishedVoiceRecording {
        let effectiveElapsed = max(rawElapsed.isFinite ? rawElapsed : 0, observedElapsed)
        switch VoiceMemoryRules.evaluateRecording(durationSeconds: effectiveElapsed) {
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
