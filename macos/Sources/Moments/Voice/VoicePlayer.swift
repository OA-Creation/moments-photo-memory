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

enum VoicePlayerError: Error, Equatable, Sendable { case featureDisabled, missingFile, playbackFailed }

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
final class AVFoundationVoicePlaybackBackend: NSObject, VoicePlaybackBackend, AVAudioPlayerDelegate, @unchecked Sendable {
    struct PreparedPlayback: @unchecked Sendable {
        let player: AVAudioPlayer; let duration: TimeInterval; let hasActiveSession: Bool
        func stopAndDeactivate() { player.delegate = nil; player.stop(); AVFoundationVoicePlaybackBackend.deactivateSessionIfNeeded(hasActiveSession) }
    }

    private nonisolated(unsafe) var player: AVAudioPlayer?
    private nonisolated(unsafe) var hasActiveSession = false
    private var onDidFinish: (@MainActor () -> Void)?

    deinit { player?.delegate = nil; player?.stop(); player = nil; Self.deactivateSessionIfNeeded(hasActiveSession) }

    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval {
        stop()
        let prepared = try prepareAndPlayOffMain(fileURL: fileURL, rate: rate)
        adoptPrepared(prepared, onDidFinish: onDidFinish)
        return prepared.duration
    }

    nonisolated func prepareAndPlayOffMain(fileURL: URL, rate: Float) throws -> PreparedPlayback {
        var activatedSession = false
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        AudioSessionOrder.shared.waitForEarlier()
        try session.setCategory(.playback, mode: .spokenAudio, options: []); try session.setActive(true); activatedSession = true
        #endif
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: fileURL)
            audioPlayer.enableRate = true; audioPlayer.rate = rate; audioPlayer.delegate = self
            audioPlayer.volume = AppSound.volume(1)
            guard audioPlayer.prepareToPlay(), audioPlayer.play() else {
                Self.deactivateSessionIfNeeded(activatedSession); throw VoicePlayerError.playbackFailed
            }
            return PreparedPlayback(player: audioPlayer, duration: audioPlayer.duration, hasActiveSession: activatedSession)
        } catch { Self.deactivateSessionIfNeeded(activatedSession); throw error }
    }

    func adoptPrepared(_ prepared: PreparedPlayback, onDidFinish: @escaping @MainActor () -> Void) {
        stopDetached(); self.player = prepared.player; self.hasActiveSession = prepared.hasActiveSession; self.onDidFinish = onDidFinish
    }

    func pause() { player?.pause() }
    func resume() -> Bool {
        #if os(iOS)
        AudioSessionOrder.shared.waitForEarlier()
        #endif
        return player?.play() ?? false
    }
    func seek(to time: TimeInterval) { player?.currentTime = max(0, time) }
    func setRate(_ rate: Float) { player?.rate = rate }
    func currentTime() -> TimeInterval { player?.currentTime ?? 0 }
    func stop() { player?.delegate = nil; player?.stop(); player = nil; onDidFinish = nil; deactivateSession() }

    func stopDetached() {
        let oldPlayer = player, oldSession = hasActiveSession
        oldPlayer?.delegate = nil; player = nil; hasActiveSession = false; onDidFinish = nil
        guard oldPlayer != nil || oldSession else { return }
        let box = oldPlayer.map { PreparedPlayback(player: $0, duration: 0, hasActiveSession: oldSession) }
        Task.detached(priority: .utility) { if let box { box.stopAndDeactivate() } else { Self.deactivateSessionIfNeeded(oldSession) } }
    }

    nonisolated static func deactivateSessionIfNeeded(_ active: Bool) {
        guard active else { return }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in self?.handlePlayerEnded(id: finishedID) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let failedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            if let error { MomentsLog.error(.app, "voicePlayerDecodeError", error: error) }
            self?.handlePlayerEnded(id: failedID)
        }
    }

    func handlePlayerEnded(id: ObjectIdentifier) {
        guard let active = player, ObjectIdentifier(active) == id else { return }
        let callback = onDidFinish; stop(); callback?()
    }

    private func deactivateSession() {
        guard hasActiveSession else { return }
        hasActiveSession = false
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
    var hasActivePlayer: Bool { activePlayer != nil }

    func claimPlayback(for player: VoicePlayer) {
        if let previous = activePlayer, previous !== player { previous.stopFromCoordinator() }
        externalStopHandler?(); activePlayer = player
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
    private var playbackToken: UInt64 = 0

    init(backend: (any VoicePlaybackBackend)? = nil, coordinator: VoicePlaybackCoordinator = .shared, isEnabled: @escaping @Sendable () -> Bool = { VoiceMemoriesFlag.isEnabled }) {
        self.backend = backend ?? AVFoundationVoicePlaybackBackend(); self.coordinator = coordinator; self.isEnabled = isEnabled
    }

    func play(voiceID: String, fileURL: URL) throws {
        guard isEnabled() else { throw VoicePlayerError.featureDisabled }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { throw VoicePlayerError.missingFile }
        if activeVoiceID != nil { stop() }
        coordinator.claimPlayback(for: self)
        playbackToken &+= 1; let token = playbackToken
        do {
            let duration = try backend.loadAndPlay(fileURL: fileURL, rate: rate.rawValue) { [weak self] in
                guard let self, self.playbackToken == token else { return }
                self.resetToIdle(stopBackend: false, releaseCoordinator: true)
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

    /// Starts playback with file existence check and live `AVAudioPlayer` preparation off the main thread.
    func playAsync(voiceID: String, fileURL: URL) async throws {
        guard isEnabled() else { throw VoicePlayerError.featureDisabled }
        if activeVoiceID != nil { stop() }
        coordinator.claimPlayback(for: self)
        playbackToken &+= 1; let token = playbackToken; let currentRate = rate
        let liveBackend = backend as? AVFoundationVoicePlaybackBackend
        do {
            let prepared = try await Task.detached(priority: .userInitiated) { () throws -> AVFoundationVoicePlaybackBackend.PreparedPlayback? in
                guard FileManager.default.fileExists(atPath: fileURL.path) else { throw VoicePlayerError.missingFile }
                guard let liveBackend else { return nil }
                return try liveBackend.prepareAndPlayOffMain(fileURL: fileURL, rate: currentRate.rawValue)
            }.value
            guard !Task.isCancelled, playbackToken == token, isEnabled() else {
                if let prepared { Task.detached(priority: .utility) { prepared.stopAndDeactivate() } }
                if playbackToken == token { coordinator.releasePlayback(for: self) }
                return
            }
            let duration: TimeInterval
            let onFinish: @MainActor () -> Void = { [weak self] in
                guard let self, self.playbackToken == token else { return }
                self.resetToIdle(stopBackend: false, releaseCoordinator: true)
            }
            if let liveBackend, let prepared {
                liveBackend.adoptPrepared(prepared, onDidFinish: onFinish)
                duration = prepared.duration
            } else {
                duration = try backend.loadAndPlay(fileURL: fileURL, rate: currentRate.rawValue, onDidFinish: onFinish)
            }
            activeVoiceID = voiceID; activeDuration = max(0, duration)
            state = .playing(voiceID: voiceID, currentTime: 0, duration: activeDuration, rate: currentRate)
            onActiveVoiceChanged?(voiceID)
        } catch let error as VoicePlayerError {
            if playbackToken == token { coordinator.releasePlayback(for: self) }
            throw error
        } catch {
            if playbackToken == token { coordinator.releasePlayback(for: self) }
            MomentsLog.error(.app, "voicePlayerStartFailed", error: error, id: voiceID)
            throw VoicePlayerError.playbackFailed
        }
    }

    func pause() {
        guard case .playing(let id, _, let duration, let currentRate) = state else { return }
        backend.pause(); state = .paused(voiceID: id, currentTime: backend.currentTime(), duration: duration, rate: currentRate)
    }
    @discardableResult func resume() -> Bool {
        guard isEnabled() else { stop(); return false }
        guard case .paused(let id, _, let duration, let currentRate) = state else { return false }
        coordinator.claimPlayback(for: self)
        guard backend.resume() else { coordinator.releasePlayback(for: self); return false }
        state = .playing(voiceID: id, currentTime: backend.currentTime(), duration: duration, rate: currentRate)
        return true
    }
    func seek(to time: TimeInterval) {
        guard let id = activeVoiceID else { return }
        let clamped = min(activeDuration, max(0, time)); backend.seek(to: clamped)
        if case .playing = state { state = .playing(voiceID: id, currentTime: clamped, duration: activeDuration, rate: rate) }
        else if case .paused = state { state = .paused(voiceID: id, currentTime: clamped, duration: activeDuration, rate: rate) }
    }
    func setRate(_ newRate: VoicePlaybackRate) {
        rate = newRate; backend.setRate(newRate.rawValue)
        if case .playing(let id, _, let duration, _) = state { state = .playing(voiceID: id, currentTime: backend.currentTime(), duration: duration, rate: newRate) }
        else if case .paused(let id, let time, let duration, _) = state { state = .paused(voiceID: id, currentTime: time, duration: duration, rate: newRate) }
    }
    func stop() { resetToIdle(stopBackend: true, releaseCoordinator: true) }
    fileprivate func stopFromCoordinator() { resetToIdle(stopBackend: true, releaseCoordinator: false) }
    private func resetToIdle(stopBackend: Bool, releaseCoordinator: Bool) {
        playbackToken &+= 1; let hadActive = activeVoiceID != nil
        if stopBackend {
            if let live = backend as? AVFoundationVoicePlaybackBackend { live.stopDetached() }
            else { backend.stop() }
        }
        activeVoiceID = nil; activeDuration = 0; state = .idle
        if releaseCoordinator { coordinator.releasePlayback(for: self) }
        if hadActive { onActiveVoiceChanged?(nil) }
    }
}
