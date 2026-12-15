import Foundation
import MomentsCore
import Translation

/// Low-level platform adapter around Apple's `Translation` framework so
/// `AppleTranslationEngine` can be deterministically unit-tested on macOS and
/// iOS Simulator without downloading language packs or triggering system sheets.
protocol AppleTranslationBackend: Sendable {
    var supportsDirectBackgroundSession: Bool { get }
    var supportsHighFidelityStrategy: Bool { get }
    var supportsNativeSkipsTranslation: Bool { get }

    func availability(
        from source: TranslationLanguage,
        to target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async -> TranslationAvailability

    func translateBatchDirect(
        _ payloads: [TranslationSessionPayload],
        source: TranslationLanguage,
        target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async throws -> [String: String]
}

/// Production backend backed directly by Apple's `Translation.framework`.
struct LiveAppleTranslationBackend: AppleTranslationBackend {
    var supportsDirectBackgroundSession: Bool {
        if #available(iOS 26.0, macOS 26.0, *) {
            return true
        }
        return false
    }

    var supportsHighFidelityStrategy: Bool {
        if #available(iOS 26.4, macOS 26.4, *) {
            return true
        }
        return false
    }

    var supportsNativeSkipsTranslation: Bool {
        if #available(iOS 26.4, macOS 26.4, *) {
            return true
        }
        return false
    }

    func availability(
        from source: TranslationLanguage,
        to target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async -> TranslationAvailability {
        let availability: LanguageAvailability
        if #available(iOS 26.4, macOS 26.4, *), preferHighFidelity {
            availability = LanguageAvailability(preferredStrategy: .highFidelity)
        } else {
            availability = LanguageAvailability()
        }
        let sourceLocale = Locale.Language(identifier: source.appleTranslationIdentifier)
        let targetLocale = Locale.Language(identifier: target.appleTranslationIdentifier)
        let status = await availability.status(from: sourceLocale, to: targetLocale)
        switch status {
        case .installed:
            return .installed
        case .supported:
            return .supported
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    func translateBatchDirect(
        _ payloads: [TranslationSessionPayload],
        source: TranslationLanguage,
        target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async throws -> [String: String] {
        guard !payloads.isEmpty else { return [:] }
        guard #available(iOS 26.0, macOS 26.0, *) else {
            throw TranslationEngineError.engineUnavailable(
                reason: "Direct TranslationSession requires macOS 26.0 or iOS 26.0"
            )
        }
        let sourceLocale = Locale.Language(identifier: source.appleTranslationIdentifier)
        let targetLocale = Locale.Language(identifier: target.appleTranslationIdentifier)

        let session: TranslationSession
        if #available(iOS 26.4, macOS 26.4, *), preferHighFidelity {
            session = TranslationSession(
                installedSource: sourceLocale,
                target: targetLocale,
                preferredStrategy: .highFidelity
            )
        } else {
            session = TranslationSession(
                installedSource: sourceLocale,
                target: targetLocale
            )
        }

        return try await withTaskCancellationHandler {
            try await AppleTranslationEngine.runBatch(
                payloads: payloads,
                using: session,
                source: source,
                target: target
            )
        } onCancel: {
            session.cancel()
        }
    }
}

/// On-device offline translation engine powered by Apple's `Translation`
/// framework, shared between the Mac and iPhone apps.
///
/// Key guarantees:
/// - **iOS 26+ & macOS 26+**: uses `TranslationSession(installedSource:target:)`
///   for direct background batch translation without SwiftUI involvement.
/// - **iOS 26.4+ & macOS 26.4+**: enables `.highFidelity` strategy (which
///   automatically falls back to `.lowLatency` on hardware without Apple
///   Intelligence) and native `AttributedString.skipsTranslation` to protect
///   person names, nicknames, private place aliases, URLs, and emojis.
/// - **macOS 15.0–15.x**: bridges already-installed language pairs through
///   `TranslationSessionHost` with placeholder protection + corruption recovery.
/// - **Never downloads in the background**: if a language pair is `.supported`
///   but not `.installed`, `translate` / `translateBatch` always throws
///   `TranslationEngineError.languagePackNotInstalled` without invoking
///   `prepareTranslation()`. Only explicit calls to `prepareLanguagePack(from:to:)`
///   present Apple's download sheet.
/// - **Never masquerades errors as translations**: missing batch responses or
///   failed/cancelled corruption retries propagate errors instead of returning
///   untranslated source text.
final class AppleTranslationEngine: TranslationEngine, @unchecked Sendable {
    static let defaultProviderDisplayName = "Apple"

    let preferHighFidelity: Bool
    private let backend: any AppleTranslationBackend
    private let hostBridge: (any TranslationSessionBridging)?

    init(
        preferHighFidelity: Bool = true,
        hostBridge: (any TranslationSessionBridging)? = nil,
        backend: any AppleTranslationBackend = LiveAppleTranslationBackend()
    ) {
        self.preferHighFidelity = preferHighFidelity
        self.hostBridge = hostBridge
        self.backend = backend
    }

    var engineTier: TranslationEngineTier {
        if preferHighFidelity && backend.supportsHighFidelityStrategy {
            return .appleHighFidelity
        }
        return .appleLowLatency
    }

    var providerDisplayName: String {
        Self.defaultProviderDisplayName
    }

    func availability(
        from source: TranslationLanguage,
        to target: TranslationLanguage
    ) async -> TranslationAvailability {
        if source.isSameLanguage(as: target) {
            return .installed
        }
        return await backend.availability(
            from: source,
            to: target,
            preferHighFidelity: preferHighFidelity
        )
    }

    /// Explicitly triggers Apple's native download prompt for `(source, target)`
    /// via `TranslationSessionHost` (`session.prepareTranslation()`).
    func prepareLanguagePack(
        from source: TranslationLanguage,
        to target: TranslationLanguage
    ) async throws {
        let current = await availability(from: source, to: target)
        switch current {
        case .installed:
            return
        case .unsupported:
            throw TranslationEngineError.unsupportedLanguagePair(source: source, target: target)
        case .supported:
            guard let hostBridge else {
                throw TranslationEngineError.engineUnavailable(
                    reason: "TranslationSessionHost is required to download language packs"
                )
            }
            try await hostBridge.prepareLanguagePack(from: source, to: target)
        }
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        let results = try await translateBatch([request])
        guard let first = results.first else {
            throw TranslationEngineError.underlying("Missing translation response for request \(request.id)")
        }
        return first
    }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        guard !requests.isEmpty else { return [] }
        try Task.checkCancellation()

        struct BucketKey: Hashable {
            let source: TranslationLanguage
            let target: TranslationLanguage
        }

        // Preserve original request order while bucketing homogeneous
        // `(source, target)` pairs for `TranslationSession.translate(batch:)`.
        var bucketOrder: [BucketKey] = []
        var buckets: [BucketKey: [(index: Int, request: TranslationRequest)]] = [:]
        var outputs: [TranslationResult?] = Array(repeating: nil, count: requests.count)

        for (index, request) in requests.enumerated() {
            guard !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TranslationEngineError.emptyInput
            }
            if request.sourceLanguage.isSameLanguage(as: request.targetLanguage) {
                outputs[index] = TranslationResult(
                    id: request.id,
                    translatedText: request.text,
                    sourceLanguage: request.sourceLanguage,
                    targetLanguage: request.targetLanguage,
                    engineTier: engineTier,
                    providerDisplayName: providerDisplayName
                )
                continue
            }
            let key = BucketKey(source: request.sourceLanguage, target: request.targetLanguage)
            if buckets[key] == nil {
                bucketOrder.append(key)
            }
            buckets[key, default: []].append((index, request))
        }

        for bucketKey in bucketOrder {
            try Task.checkCancellation()
            guard let items = buckets[bucketKey], !items.isEmpty else { continue }

            // Protect spans first so text composed solely of protected terms,
            // URLs, emojis, and punctuation (e.g. "Lukas 🌅") short-circuits
            // without sending placeholder-only tokens ("⟪M0⟫ ⟪M1⟫") to NMT.
            var itemsToTranslate: [(index: Int, request: TranslationRequest, protected: ProtectedText)] = []
            itemsToTranslate.reserveCapacity(items.count)

            for item in items {
                let protected = GlossaryProtector.protect(
                    item.request.text,
                    glossary: item.request.glossary,
                    sourceLanguage: item.request.sourceLanguage,
                    targetLanguage: item.request.targetLanguage
                )
                if Self.isFullyProtected(protected) {
                    outputs[item.index] = TranslationResult(
                        id: item.request.id,
                        translatedText: item.request.text,
                        sourceLanguage: item.request.sourceLanguage,
                        targetLanguage: item.request.targetLanguage,
                        engineTier: engineTier,
                        providerDisplayName: providerDisplayName
                    )
                } else {
                    itemsToTranslate.append((item.index, item.request, protected))
                }
            }

            guard !itemsToTranslate.isEmpty else { continue }

            // Strictly gate on `.installed` before touching any session so
            // neither direct 26+ nor macOS 15 host paths can ever silently
            // present a download dialog in the background.
            let pairAvailability = await availability(from: bucketKey.source, to: bucketKey.target)
            switch pairAvailability {
            case .installed:
                break
            case .supported:
                throw TranslationEngineError.languagePackNotInstalled(
                    source: bucketKey.source,
                    target: bucketKey.target
                )
            case .unsupported:
                throw TranslationEngineError.unsupportedLanguagePair(
                    source: bucketKey.source,
                    target: bucketKey.target
                )
            }

            let payloads = itemsToTranslate.map {
                TranslationSessionPayload(
                    id: $0.request.id,
                    protectedText: $0.protected
                )
            }

            let rawTranslations = try await executeBatch(
                payloads,
                source: bucketKey.source,
                target: bucketKey.target
            )

            // On platforms without native `skipsTranslation`, restore
            // placeholders and retry cleanly without placeholders if NMT
            // mangled any marker token.
            let usesNativeSkip = backend.supportsNativeSkipsTranslation
            var corruptedRetries: [(index: Int, request: TranslationRequest, protected: ProtectedText)] = []

            for item in itemsToTranslate {
                guard let rawTranslated = rawTranslations[item.request.id] else {
                    throw TranslationEngineError.underlying(
                        "Missing translation response for request \(item.request.id)"
                    )
                }
                if usesNativeSkip || item.protected.mappings.isEmpty {
                    outputs[item.index] = TranslationResult(
                        id: item.request.id,
                        translatedText: rawTranslated,
                        sourceLanguage: item.request.sourceLanguage,
                        targetLanguage: item.request.targetLanguage,
                        engineTier: engineTier,
                        providerDisplayName: providerDisplayName
                    )
                } else {
                    let restored = item.protected.restore(translatedText: rawTranslated, fallback: nil)
                    if restored.isIntact {
                        outputs[item.index] = TranslationResult(
                            id: item.request.id,
                            translatedText: restored.text,
                            sourceLanguage: item.request.sourceLanguage,
                            targetLanguage: item.request.targetLanguage,
                            engineTier: engineTier,
                            providerDisplayName: providerDisplayName
                        )
                    } else {
                        corruptedRetries.append(item)
                    }
                }
            }

            if !corruptedRetries.isEmpty {
                try Task.checkCancellation()
                let retryPayloads = corruptedRetries.map {
                    TranslationSessionPayload(
                        id: $0.request.id,
                        protectedText: $0.protected,
                        bypassProtection: true
                    )
                }
                // Propagate cancellation, language-pack, and session errors
                // rather than swallowing them and masquerading original text as
                // a successful translation.
                let retryResults = try await executeBatch(
                    retryPayloads,
                    source: bucketKey.source,
                    target: bucketKey.target
                )

                for item in corruptedRetries {
                    guard let finalText = retryResults[item.request.id] else {
                        throw TranslationEngineError.underlying(
                            "Missing retry translation response for request \(item.request.id)"
                        )
                    }
                    outputs[item.index] = TranslationResult(
                        id: item.request.id,
                        translatedText: finalText,
                        sourceLanguage: item.request.sourceLanguage,
                        targetLanguage: item.request.targetLanguage,
                        engineTier: engineTier,
                        providerDisplayName: providerDisplayName
                    )
                }
            }
        }

        return try outputs.enumerated().map { index, result in
            guard let result else {
                throw TranslationEngineError.underlying(
                    "Missing translation result at index \(index)"
                )
            }
            return result
        }
    }

    // MARK: - Session Execution Helpers

    private func executeBatch(
        _ payloads: [TranslationSessionPayload],
        source: TranslationLanguage,
        target: TranslationLanguage
    ) async throws -> [String: String] {
        do {
            if backend.supportsDirectBackgroundSession {
                return try await backend.translateBatchDirect(
                    payloads,
                    source: source,
                    target: target,
                    preferHighFidelity: preferHighFidelity
                )
            }
            guard let hostBridge else {
                throw TranslationEngineError.engineUnavailable(
                    reason: "TranslationSessionHost is required on macOS 15"
                )
            }
            return try await hostBridge.translateBatchViaHost(
                payloads,
                source: source,
                target: target,
                preferHighFidelity: preferHighFidelity
            )
        } catch {
            throw Self.mapTranslationError(error, source: source, target: target)
        }
    }

    /// Returns `true` when removing all protected spans leaves no translatable
    /// letters (for example `"Lukas 🌅"` or `"小满 — https://example.com"`).
    static func isFullyProtected(_ protectedText: ProtectedText) -> Bool {
        guard protectedText.hasProtectedSpans else { return false }
        let original = protectedText.originalText
        var cursor = original.startIndex
        var residual = ""
        for span in protectedText.spans {
            if cursor < span.range.lowerBound {
                residual.append(contentsOf: original[cursor..<span.range.lowerBound])
            }
            if cursor < span.range.upperBound {
                cursor = span.range.upperBound
            }
        }
        if cursor < original.endIndex {
            residual.append(contentsOf: original[cursor..<original.endIndex])
        }
        return !LanguageDetectionRules.hasTranslatableContent(residual)
    }

    /// Runs a batch of `TranslationSessionPayload`s against an active Apple
    /// `TranslationSession`, automatically choosing `AttributedString` with
    /// `skipsTranslation = true` on iOS/macOS 26.4+ and placeholder text on
    /// macOS 15.0–26.3.
    static func runBatch(
        payloads: [TranslationSessionPayload],
        using session: TranslationSession,
        source: TranslationLanguage,
        target: TranslationLanguage
    ) async throws -> [String: String] {
        let requests = buildSessionRequests(from: payloads)
        var results: [String: String] = [:]
        results.reserveCapacity(requests.count)

        do {
            for try await response in session.translate(batch: requests) {
                try Task.checkCancellation()
                guard let id = response.clientIdentifier else { continue }
                if #available(iOS 26.4, macOS 26.4, *),
                   let attributed = response.attributedTargetText
                {
                    results[id] = String(attributed.characters)
                } else {
                    results[id] = response.targetText
                }
            }
        } catch {
            throw mapTranslationError(error, source: source, target: target)
        }
        return results
    }

    /// Converts protected payloads into `TranslationSession.Request` values.
    static func buildSessionRequests(
        from payloads: [TranslationSessionPayload]
    ) -> [TranslationSession.Request] {
        payloads.map { payload in
            if payload.bypassProtection {
                return TranslationSession.Request(
                    sourceText: payload.protectedText.originalText,
                    clientIdentifier: payload.id
                )
            }
            if #available(iOS 26.4, macOS 26.4, *),
               payload.protectedText.hasProtectedSpans
            {
                let attributed = buildProtectedAttributedString(from: payload.protectedText)
                return TranslationSession.Request(
                    sourceText: attributed,
                    clientIdentifier: payload.id
                )
            }
            return TranslationSession.Request(
                sourceText: payload.protectedText.placeholderText,
                clientIdentifier: payload.id
            )
        }
    }

    /// Builds an `AttributedString` with `skipsTranslation = true` applied to
    /// every protected span (person names, nicknames, private place aliases,
    /// emojis, URLs, and inline target-language phrases).
    @available(iOS 26.4, macOS 26.4, *)
    static func buildProtectedAttributedString(from protectedText: ProtectedText) -> AttributedString {
        var attributed = AttributedString(protectedText.originalText)
        for span in protectedText.spans {
            guard let lower = AttributedString.Index(span.range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(span.range.upperBound, within: attributed),
                  lower < upper
            else {
                continue
            }
            attributed[lower..<upper].skipsTranslation = true
        }
        return attributed
    }

    /// Maps Apple `TranslationError` and `CancellationError` into the shared
    /// `TranslationEngineError` domain without leaking user text.
    static func mapTranslationError(
        _ error: Error,
        source: TranslationLanguage,
        target: TranslationLanguage
    ) -> TranslationEngineError {
        if let engineError = error as? TranslationEngineError {
            return engineError
        }
        if error is CancellationError {
            return .cancelled
        }
        if #available(iOS 26.0, macOS 26.0, *) {
            if TranslationError.notInstalled ~= error {
                return .languagePackNotInstalled(source: source, target: target)
            }
            if TranslationError.alreadyCancelled ~= error {
                return .cancelled
            }
        }
        if TranslationError.unsupportedSourceLanguage ~= error
            || TranslationError.unsupportedTargetLanguage ~= error
            || TranslationError.unsupportedLanguagePairing ~= error
        {
            return .unsupportedLanguagePair(source: source, target: target)
        }
        if TranslationError.unableToIdentifyLanguage ~= error {
            return .unableToIdentifyLanguage
        }
        if TranslationError.nothingToTranslate ~= error {
            return .emptyInput
        }
        let nsError = error as NSError
        return .underlying("\(nsError.domain)/\(nsError.code)")
    }
}
