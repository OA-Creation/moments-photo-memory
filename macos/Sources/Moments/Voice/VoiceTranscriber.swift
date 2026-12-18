// not-high-risk: read-only on-device SpeechAnalyzer transcription wrapper with no persistent file writes
import AVFoundation
import CoreMedia
import Foundation
import MomentsCore
import Speech

enum VoiceTranscriptionModelStatus: Equatable, Sendable {
    case installed, supported, downloading, unsupported, osUnsupported
}

enum VoiceTranscriptionOutcome: Equatable, Sendable {
    case disabled
    case completed(VoiceTranscriptState.Update)
    case modelDownloadRequired(localeIdentifier: String, update: VoiceTranscriptState.Update)
    case unavailable(VoiceTranscriptState.Update)
    case failed(VoiceTranscriptState.Update)
}

enum VoiceTranscriptionBackendError: Error, Equatable, Sendable {
    case osUnsupported, localeUnsupported, modelNotInstalled, unreadableAudio
}

protocol VoiceTranscriptionBackend: Sendable {
    var isPlatformSupported: Bool { get }
    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus
    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool
    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String?
}

protocol SpeechFileAnalysisSession: AnyObject, Sendable {
    func analyzeFile() async throws -> CMTime?
    func finalize(through time: CMTime) async throws
    func cancelAndFinish() async
    func collectFinalSegments() async throws -> [String]
}

@available(iOS 26.0, macOS 26.0, *)
private final class LiveSpeechFileSession: SpeechFileAnalysisSession {
    let analyzer: SpeechAnalyzer
    let transcriber: SpeechTranscriber
    nonisolated(unsafe) let audioFile: AVAudioFile

    init(transcriber: SpeechTranscriber, audioFile: AVAudioFile) {
        self.analyzer = SpeechAnalyzer(modules: [transcriber])
        self.transcriber = transcriber
        self.audioFile = audioFile
    }

    func analyzeFile() async throws -> CMTime? { try await analyzer.analyzeSequence(from: audioFile) }
    func finalize(through time: CMTime) async throws { try await analyzer.finalizeAndFinish(through: time) }
    func cancelAndFinish() async { await analyzer.cancelAndFinishNow() }

    func collectFinalSegments() async throws -> [String] {
        var segments: [String] = []
        for try await result in transcriber.results where result.isFinal {
            let piece = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { segments.append(piece) }
        }
        return segments
    }
}

/// Production backend using ONLY Apple's on-device `SpeechAnalyzer` + `SpeechTranscriber` + `AssetInventory`
/// (`macOS 26+` / `iOS 26+`). No `SFSpeechRecognizer` fallback; never downloads models silently.
struct LiveSpeechAnalyzerBackend: VoiceTranscriptionBackend {
    static func runFileAnalysis(session: any SpeechFileAnalysisSession) async throws -> String? {
        let collector = Task<[String], any Error> { try await session.collectFinalSegments() }
        return try await withTaskCancellationHandler {
            do {
                if let lastSampleTime = try await session.analyzeFile() {
                    try await session.finalize(through: lastSampleTime)
                } else {
                    await session.cancelAndFinish()
                }
                let joined = try await collector.value.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                _ = session
                return joined.isEmpty ? nil : joined
            } catch {
                await session.cancelAndFinish()
                collector.cancel()
                throw error
            }
        } onCancel: {
            Task { await session.cancelAndFinish() }
            collector.cancel()
        }
    }
    var isPlatformSupported: Bool {
        if #available(iOS 26.0, macOS 26.0, *) { return SpeechTranscriber.isAvailable }
        return false
    }

    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus {
        guard #available(iOS 26.0, macOS 26.0, *) else { return .osUnsupported }
        guard SpeechTranscriber.isAvailable,
              let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return .unsupported }
        let transcriber = SpeechTranscriber(locale: resolved, preset: .transcription)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return .installed
        case .supported: return .supported
        case .downloading: return .downloading
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool {
        guard #available(iOS 26.0, macOS 26.0, *) else { throw VoiceTranscriptionBackendError.osUnsupported }
        guard SpeechTranscriber.isAvailable,
              let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw VoiceTranscriptionBackendError.localeUnsupported
        }
        let transcriber = SpeechTranscriber(locale: resolved, preset: .transcription)
        if await AssetInventory.status(forModules: [transcriber]) == .installed { onProgress?(1.0); return true }
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
            return await AssetInventory.status(forModules: [transcriber]) == .installed
        }
        let observation = request.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
            onProgress?(min(1.0, max(0.0, progress.fractionCompleted)))
        }
        defer { observation.invalidate() }
        try await request.downloadAndInstall()
        onProgress?(1.0)
        return true
    }

    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String? {
        guard #available(iOS 26.0, macOS 26.0, *) else { throw VoiceTranscriptionBackendError.osUnsupported }
        guard SpeechTranscriber.isAvailable,
              let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw VoiceTranscriptionBackendError.localeUnsupported
        }
        let transcriber = SpeechTranscriber(locale: resolved, preset: .transcription)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw VoiceTranscriptionBackendError.modelNotInstalled
        }
        let audioFile: AVAudioFile
        do { audioFile = try AVAudioFile(forReading: fileURL) } catch { throw VoiceTranscriptionBackendError.unreadableAudio }
        return try await Self.runFileAnalysis(session: LiveSpeechFileSession(transcriber: transcriber, audioFile: audioFile))
    }
}

/// On-device transcription coordinator: feature-flag gated, zero silent model downloads,
/// and never loses or mutates the recorded audio file on failure.
actor VoiceTranscriber {
    private let backend: any VoiceTranscriptionBackend
    private let isEnabled: @Sendable () -> Bool

    init(
        backend: any VoiceTranscriptionBackend = LiveSpeechAnalyzerBackend(),
        isEnabled: @escaping @Sendable () -> Bool = { VoiceMemoriesFlag.isEnabled }
    ) { self.backend = backend; self.isEnabled = isEnabled }

    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus {
        guard isEnabled() else { return .unsupported }
        return await backend.modelStatus(for: locale)
    }

    /// Explicit user-initiated offline language model download (never called automatically).
    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)? = nil) async throws -> Bool {
        guard isEnabled() else { return false }
        return try await backend.downloadModel(for: locale, onProgress: onProgress)
    }

    func transcribe(
        fileURL: URL, locale: Locale, currentState: VoiceTranscriptState = .pending,
        currentTranscript: String? = nil, currentLocale: String? = nil, forceOverwrite: Bool = false
    ) async -> VoiceTranscriptionOutcome {
        guard isEnabled() else { return .disabled }
        if currentState.isProtectedFromAutoOverwrite && !forceOverwrite {
            return .completed(.init(transcript: currentTranscript, locale: currentLocale, state: currentState))
        }
        let fallback = VoiceTranscriptState.applyUnavailable(
            currentState: currentState, currentTranscript: currentTranscript, currentLocale: currentLocale
        )
        switch await backend.modelStatus(for: locale) {
        case .supported, .downloading: return .modelDownloadRequired(localeIdentifier: locale.identifier, update: fallback)
        case .unsupported, .osUnsupported: return .unavailable(fallback)
        case .installed: break
        }
        do {
            let text = try await backend.transcribeAudioFile(at: fileURL, locale: locale)
            return .completed(VoiceTranscriptState.applyAutomaticTranscription(
                text: text, locale: locale.identifier, currentState: currentState,
                currentTranscript: currentTranscript, currentLocale: currentLocale, forceOverwrite: forceOverwrite
            ))
        } catch {
            MomentsLog.error(.app, "voiceTranscriptionFailed", error: error)
            return .failed(fallback)
        }
    }
}
