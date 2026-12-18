// not-high-risk: read-only audio playback coordinator with no persistent file writes
import AVFoundation
import Foundation
import MomentsCore
import Observation

enum VoicePlaybackRate: Float, CaseIterable, Equatable, Sendable {
    case normal = 1.0, fast = 1.5, faster = 2.0
    var next: VoicePlaybackRate { self == .normal ? .fast : (self == .fast ? .faster : .normal) }
}

enum VoicePlaybackState: Equatable, Sendable {
    case idle
    case playing(voiceID: String, currentTime: TimeInterval, duration: TimeInterval, rate: VoicePlaybackRate)
    case paused(voiceID: String, currentTime: TimeInterval, duration: TimeInterval, rate: VoicePlaybackRate)
    var activeVoiceID: String? {
        switch self {
        case .idle: return nil
        case .playing(let id, _, _, _), .paused(let id, _, _, _): return id
        }
    }
}

enum VoicePlayerError: Error, Equatable, Sendable {
    case featureDisabled, missingFile, playbackFailed
}

@MainActor
protocol VoicePlaybackBackend: AnyObject {
    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval
    func pause()
    func resume() -> Bool
    func seek(to time: TimeInterval)
    func setRate(_ rate: Float)
    func currentTime() -> TimeInterval
    func stop()
}

/// Live `AVAudioPlayer` backend using `.playback` on iOS so voice memories play even with silent switch on.
@MainActor
final class AVFoundationVoicePlaybackBackend: NSObject, VoicePlaybackBackend, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var onDidFinish: (@MainActor () -> Void)?

    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval {
        stop()
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
        try session.setActive(true)
        #endif
        let audioPlayer = try AVAudioPlayer(contentsOf: fileURL)
        audioPlayer.enableRate = true; audioPlayer.rate = rate; audioPlayer.delegate = self
        guard audioPlayer.prepareToPlay(), audioPlayer.play() else { deactivateSession(); throw VoicePlayerError.playbackFailed }
        self.player = audioPlayer; self.onDidFinish = onDidFinish
        return audioPlayer.duration
    }

    func pause() { player?.pause() }
    func resume() -> Bool { player?.play() ?? false }
    func seek(to time: TimeInterval) { player?.currentTime = max(0, time) }
    func setRate(_ rate: Float) { player?.rate = rate }
    func currentTime() -> TimeInterval { player?.currentTime ?? 0 }

    func stop() {
        let hadPlayer = player != nil
        player?.delegate = nil; player?.stop(); player = nil; onDidFinish = nil
        if hadPlayer { deactivateSession() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let callback = self.onDidFinish; self.stop(); callback?()
        }
    }

    private func deactivateSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// Enforces one-player-at-a-time exclusivity across all `VoicePlayer` instances and external audio sources.
@MainActor
final class VoicePlaybackCoordinator {
    static let shared = VoicePlaybackCoordinator()
    private weak var activePlayer: VoicePlayer?
    private var externalStopHandler: (() -> Void)?

    func claimPlayback(for player: VoicePlayer) {
        if let previous = activePlayer, previous !== player { previous.stopFromCoordinator() }
        externalStopHandler?()
        activePlayer = player
    }

    func releasePlayback(for player: VoicePlayer) { if activePlayer === player { activePlayer = nil } }
    func stopActivePlayer() { activePlayer?.stopFromCoordinator(); activePlayer = nil }
    func registerExternalAudioStop(_ stopHandler: (() -> Void)?) { externalStopHandler = stopHandler }
}

/// Shared voice memory player enforcing feature-flag gating, speed/seek controls, and one-at-a-time exclusivity.
@MainActor
@Observable
final class VoicePlayer {
    private(set) var state: VoicePlaybackState = .idle
    var onActiveVoiceChanged: ((String?) -> Void)?

    private let backend: any VoicePlaybackBackend
    private let coordinator: VoicePlaybackCoordinator
    private let isEnabled: @Sendable () -> Bool
    private var rate: VoicePlaybackRate = .normal
    private var activeVoiceID: String?
    private var activeDuration: TimeInterval = 0

    init(
        backend: (any VoicePlaybackBackend)? = nil,
        coordinator: VoicePlaybackCoordinator = .shared,
        isEnabled: @escaping @Sendable () -> Bool = { VoiceMemoriesFlag.isEnabled }
    ) {
        self.backend = backend ?? AVFoundationVoicePlaybackBackend()
        self.coordinator = coordinator; self.isEnabled = isEnabled
    }

    func play(voiceID: String, fileURL: URL) throws {
        guard isEnabled() else { throw VoicePlayerError.featureDisabled }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { throw VoicePlayerError.missingFile }
        if activeVoiceID != nil { stop() }
        coordinator.claimPlayback(for: self)
        do {
            let duration = try backend.loadAndPlay(fileURL: fileURL, rate: rate.rawValue) { [weak self] in
                self?.resetToIdle(stopBackend: false, releaseCoordinator: true)
            }
            activeVoiceID = voiceID; activeDuration = max(0, duration)
            state = .playing(voiceID: voiceID, currentTime: 0, duration: activeDuration, rate: rate)
            onActiveVoiceChanged?(voiceID)
        } catch let error as VoicePlayerError {
            coordinator.releasePlayback(for: self); throw error
        } catch {
            coordinator.releasePlayback(for: self)
            MomentsLog.error(.app, "voicePlayerStartFailed", error: error, id: voiceID)
            throw VoicePlayerError.playbackFailed
        }
    }

    func pause() {
        guard case .playing(let id, _, let duration, let currentRate) = state else { return }
        backend.pause()
        state = .paused(voiceID: id, currentTime: backend.currentTime(), duration: duration, rate: currentRate)
    }

    @discardableResult
    func resume() -> Bool {
        guard case .paused(let id, _, let duration, let currentRate) = state else { return false }
        coordinator.claimPlayback(for: self)
        guard backend.resume() else { return false }
        state = .playing(voiceID: id, currentTime: backend.currentTime(), duration: duration, rate: currentRate)
        return true
    }

    func seek(to time: TimeInterval) {
        guard let id = activeVoiceID else { return }
        let clamped = min(activeDuration, max(0, time))
        backend.seek(to: clamped)
        if case .playing = state { state = .playing(voiceID: id, currentTime: clamped, duration: activeDuration, rate: rate) }
        else if case .paused = state { state = .paused(voiceID: id, currentTime: clamped, duration: activeDuration, rate: rate) }
    }

    func setRate(_ newRate: VoicePlaybackRate) {
        rate = newRate; backend.setRate(newRate.rawValue)
        if case .playing(let id, _, let duration, _) = state {
            state = .playing(voiceID: id, currentTime: backend.currentTime(), duration: duration, rate: newRate)
        } else if case .paused(let id, let time, let duration, _) = state {
            state = .paused(voiceID: id, currentTime: time, duration: duration, rate: newRate)
        }
    }

    func stop() { resetToIdle(stopBackend: true, releaseCoordinator: true) }
    fileprivate func stopFromCoordinator() { resetToIdle(stopBackend: true, releaseCoordinator: false) }

    private func resetToIdle(stopBackend: Bool, releaseCoordinator: Bool) {
        let hadActive = activeVoiceID != nil
        if stopBackend { backend.stop() }
        activeVoiceID = nil; activeDuration = 0; state = .idle
        if releaseCoordinator { coordinator.releasePlayback(for: self) }
        if hadActive { onActiveVoiceChanged?(nil) }
    }
}
