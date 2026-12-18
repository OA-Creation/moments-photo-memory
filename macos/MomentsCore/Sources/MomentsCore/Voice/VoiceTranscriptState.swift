import Foundation

/// Local-only transcription working state persisted in `VoiceMemory.transcriptStatusRaw`
/// (never synced to CloudKit; only `transcript` and `transcriptLocale` sync).
public enum VoiceTranscriptState: String, CaseIterable, Codable, Equatable, Sendable {
    case pending = "pending"
    case ready = "ready"
    case edited = "edited"
    case ambient = "ambient"
    case unavailable = "unavailable"

    /// Delay before showing an inline transcription progress indicator (0.4 s).
    public static let progressRevealDelaySeconds: Double = 0.4

    public struct Update: Equatable, Sendable {
        public let transcript: String?
        public let locale: String?
        public let state: VoiceTranscriptState

        public init(transcript: String?, locale: String?, state: VoiceTranscriptState) {
            self.transcript = transcript
            self.locale = locale
            self.state = state
        }
    }

    public static func from(rawValue: String) -> VoiceTranscriptState {
        VoiceTranscriptState(rawValue: rawValue) ?? .unavailable
    }

    public var isProtectedFromAutoOverwrite: Bool { self == .edited }
    public var isInProgress: Bool { self == .pending }

    public static func shouldShowProgressIndicator(
        state: VoiceTranscriptState,
        elapsedSeconds: Double
    ) -> Bool {
        state == .pending && elapsedSeconds.isFinite && elapsedSeconds >= progressRevealDelaySeconds
    }

    /// Transitions a voice memory into `.pending` before starting automatic
    /// transcription or user-requested re-transcription. Protects `.edited` and
    /// existing non-empty `.ready` transcripts unless `forceOverwrite` is `true`.
    public static func beginTranscription(
        currentState: VoiceTranscriptState,
        currentTranscript: String?,
        currentLocale: String?,
        forceOverwrite: Bool = false
    ) -> Update {
        if !forceOverwrite {
            if currentState.isProtectedFromAutoOverwrite {
                return Update(transcript: currentTranscript, locale: currentLocale, state: .edited)
            }
            if currentState == .ready, let existing = normalizedText(currentTranscript) {
                return Update(transcript: existing, locale: currentLocale, state: .ready)
            }
        }
        return Update(transcript: currentTranscript, locale: currentLocale, state: .pending)
    }

    /// Applies an automatic on-device transcription result while protecting `.edited` text
    /// and existing non-empty `.ready`/`.pending` transcripts against empty overwrites unless
    /// `forceOverwrite` is explicitly `true`.
    public static func applyAutomaticTranscription(
        text: String?,
        locale: String?,
        currentState: VoiceTranscriptState,
        currentTranscript: String?,
        currentLocale: String?,
        forceOverwrite: Bool = false
    ) -> Update {
        if currentState.isProtectedFromAutoOverwrite && !forceOverwrite {
            return Update(transcript: currentTranscript, locale: currentLocale, state: currentState)
        }
        let cleaned = normalizedText(text)
        let resolvedLocale = normalizedText(locale) ?? currentLocale
        if let cleaned {
            return Update(transcript: cleaned, locale: resolvedLocale, state: .ready)
        }
        if !forceOverwrite,
           (currentState == .ready || currentState == .pending),
           let existing = normalizedText(currentTranscript) {
            return Update(transcript: existing, locale: currentLocale, state: .ready)
        }
        return Update(transcript: nil, locale: resolvedLocale, state: .ambient)
    }

    /// Applies a manual edit; clearing all text sets `transcript = nil` while keeping `.edited`.
    public static func applyUserEdit(text: String?, currentLocale: String?) -> Update {
        Update(transcript: normalizedText(text), locale: currentLocale, state: .edited)
    }

    /// Records unavailable transcription without wiping an existing manual or ready transcript,
    /// always settling `.pending` out of an in-progress state.
    public static func applyUnavailable(
        currentState: VoiceTranscriptState,
        currentTranscript: String?,
        currentLocale: String?
    ) -> Update {
        if currentState.isProtectedFromAutoOverwrite {
            return Update(transcript: currentTranscript, locale: currentLocale, state: .edited)
        }
        if let existing = normalizedText(currentTranscript) {
            return Update(transcript: existing, locale: currentLocale, state: .ready)
        }
        return Update(transcript: nil, locale: currentLocale, state: .unavailable)
    }

    private static func normalizedText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
