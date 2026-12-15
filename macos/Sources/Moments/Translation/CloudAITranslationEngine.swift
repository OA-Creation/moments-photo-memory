// high-risk: sends single-item translation text and bounded context to the user's configured cloud AI service
import Foundation
import MomentsCore

/// Single-item, user-initiated cloud AI translation refinement engine
/// ("Refine with my AI").
///
/// Design and privacy invariants:
/// - **Explicit single-item only**: never runs in background batches
///   (`translateBatch` refuses multi-item batches).
/// - **Strict five-fact outbound prompt**: delegates to `AITranslationPrompt`,
///   which sends ONLY the original text, addressing language/role, nearby
///   replies on the same photo, coarse place name, and matched protected terms
///   — never photos, EXIF, exact GPS coordinates, full people lists, face data,
///   or Keychain contents.
/// - **Shared AI plumbing**: reuses `AIService.ask`, `AIThrottle.shared` with
///   `AIPriority.person` (never blocked behind background chapter judging or
///   retries), low temperature (`AITranslationPrompt.defaultTemperature`), and
///   forces `AIReasoning` to `.none` (or the lowest tier a pure-reasoning model
///   accepts) regardless of the user's organizing effort setting.
/// - **Integrity guard**: runs `AITranslationGuard` on every model reply so
///   truncated summaries, chatty preambles, paragraph mismatches, dropped
///   protected names, or wrong-language answers throw `.outputGuardRejected`
///   and never overwrite the local translation cache.
struct CloudAITranslationEngine: TranslationEngine {
    typealias SendTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let endpointProvider: @Sendable () -> Result<AIEndpoint, AIFailure>
    private let throttle: AIThrottle
    private let detector: any LanguageDetecting
    private let wait: Double
    private let send: SendTransport

    init(
        endpointProvider: @escaping @Sendable () -> Result<AIEndpoint, AIFailure> = {
            let settings = AISettings.loadSynced()
            return NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: AIKeychain.key(for:))
        },
        throttle: AIThrottle = .shared,
        detector: any LanguageDetecting = NaturalLanguageDetector(),
        wait: Double = AITranslationPrompt.defaultTimeout,
        send: @escaping SendTransport = { request in
            try await AIConnection.organizing.data(for: request)
        }
    ) {
        self.endpointProvider = endpointProvider
        self.throttle = throttle
        self.detector = detector
        self.wait = wait
        self.send = send
    }

    init(
        endpoint: Result<AIEndpoint, AIFailure>,
        throttle: AIThrottle = .shared,
        detector: any LanguageDetecting = NaturalLanguageDetector(),
        wait: Double = AITranslationPrompt.defaultTimeout,
        send: @escaping SendTransport = { request in
            try await AIConnection.organizing.data(for: request)
        }
    ) {
        self.init(
            endpointProvider: { endpoint },
            throttle: throttle,
            detector: detector,
            wait: wait,
            send: send
        )
    }

    var engineTier: TranslationEngineTier {
        switch endpointProvider() {
        case .success(let endpoint):
            return .cloudAI(modelID: endpoint.model)
        case .failure:
            return .cloudAI(modelID: "")
        }
    }

    var providerDisplayName: String {
        switch endpointProvider() {
        case .success(let endpoint):
            return Self.displayName(for: endpoint)
        case .failure:
            return String(localized: "Cloud model")
        }
    }

    func availability(
        from source: TranslationLanguage,
        to target: TranslationLanguage
    ) async -> TranslationAvailability {
        guard !source.isSameLanguage(as: target) else {
            return .unsupported
        }
        switch endpointProvider() {
        case .success:
            return .installed
        case .failure:
            return .unsupported
        }
    }

    /// Translates one item on explicit user request, enforcing `.person`
    /// throttle priority, `AIReasoning(.none)` (or lowest allowed tier), low
    /// temperature, and `AITranslationGuard`.
    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        guard LanguageDetectionRules.hasTranslatableContent(request.text) else {
            throw TranslationEngineError.emptyInput
        }
        guard !request.sourceLanguage.isSameLanguage(as: request.targetLanguage) else {
            throw TranslationEngineError.unsupportedLanguagePair(
                source: request.sourceLanguage,
                target: request.targetLanguage
            )
        }

        let resolvedEndpoint = try endpointProvider().get()
        let endpoint = Self.translationEndpoint(from: resolvedEndpoint)
        let prompt = AITranslationPrompt.make(for: request, timeout: wait)
        let send = self.send

        let rawAnswer = try await throttle.ask(endpoint, .person) {
            try await AIService.ask(
                prompt.question,
                of: endpoint,
                temperature: prompt.temperature,
                send: send
            )
        }

        let verdict = AITranslationGuard.validate(
            candidate: rawAnswer,
            sourceText: request.text,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            protectedTerms: prompt.matchedProtectedTerms,
            detector: detector
        )

        switch verdict {
        case .accepted(let cleaned):
            return TranslationResult(
                id: request.id,
                translatedText: cleaned,
                sourceLanguage: request.sourceLanguage,
                targetLanguage: request.targetLanguage,
                engineTier: .cloudAI(modelID: endpoint.model),
                providerDisplayName: Self.displayName(for: endpoint)
            )
        case .rejected(let violation):
            MomentsLog.notice(.app, Self.logEventName(for: violation))
            throw TranslationEngineError.outputGuardRejected(reason: violation.summary)
        }
    }

    private static func logEventName(for violation: AITranslationGuardViolation) -> StaticString {
        switch violation {
        case .emptyOutput:
            return "translation-cloud-ai-guard-empty"
        case .boilerplatePrefix:
            return "translation-cloud-ai-guard-boilerplate"
        case .paragraphCountMismatch:
            return "translation-cloud-ai-guard-paragraphs"
        case .missingProtectedTerm:
            return "translation-cloud-ai-guard-protected-term"
        case .unexpectedTargetLanguage:
            return "translation-cloud-ai-guard-language"
        case .lengthRatioOutOfRange:
            return "translation-cloud-ai-guard-length-ratio"
        }
    }

    /// Cloud AI refinement runs ONLY one item at a time when explicitly tapped
    /// by the user; multi-item background batches are refused by design.
    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        guard !requests.isEmpty else { return [] }
        guard requests.count == 1 else {
            throw TranslationEngineError.engineUnavailable(
                reason: "Cloud AI refinement only translates one item at a time on explicit user action."
            )
        }
        return [try await translate(requests[0])]
    }

    /// Forces reasoning effort to `.none` (or the lowest tier accepted by a
    /// pure-reasoning model) so translation stays literal, fast, and cheap even
    /// when the user configured a higher reasoning tier for organizing notes.
    static func translationEndpoint(from endpoint: AIEndpoint) -> AIEndpoint {
        var adjusted = endpoint
        adjusted.reasoningEffort = AIReasoning.wireEffort(
            baseURL: endpoint.url.absoluteString,
            model: endpoint.model,
            stored: AIReasoningEffort.none.rawValue
        )
        return adjusted
    }

    static func displayName(for endpoint: AIEndpoint) -> String {
        let model = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty {
            return model
        }
        return endpoint.style == .anthropic ? "Anthropic" : String(localized: "Cloud model")
    }
}
