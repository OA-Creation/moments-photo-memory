import Foundation

/// Availability of a translation language pair on a given engine.
public enum TranslationAvailability: Equatable, Hashable, Sendable, Codable {
    /// Language pack or engine is immediately ready (offline for Apple engines).
    case installed
    /// Supported by the engine, but requires an explicit user-triggered
    /// download (for example `TranslationSession.prepareTranslation()`).
    case supported
    /// Language pair is not supported by this engine.
    case unsupported
}

/// Optional contextual facts attached to a translation request for cloud AI
/// refinement (2026-12-15 decision: original text + addressing language/role +
/// surrounding comments on the same photo + coarse place name + matched
/// protected terms only — NEVER photos, EXIF, exact GPS, or full people lists).
public struct TranslationContext: Equatable, Hashable, Sendable, Codable {
    /// Short description of who is speaking and in what register/language.
    public let authorRoleDescription: String?
    /// Preceding and following comments on the same photo for conversational flow.
    public let surroundingComments: [String]
    /// Coarse city/region place name (never exact coordinates).
    public let coarsePlaceName: String?
    /// Only the glossary terms actually matched in this specific text.
    public let matchedProtectedTerms: [String]

    public static let empty = TranslationContext()

    public init(
        authorRoleDescription: String? = nil,
        surroundingComments: [String] = [],
        coarsePlaceName: String? = nil,
        matchedProtectedTerms: [String] = []
    ) {
        self.authorRoleDescription = authorRoleDescription?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.surroundingComments = surroundingComments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.coarsePlaceName = coarsePlaceName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.matchedProtectedTerms = matchedProtectedTerms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Input passed to a `TranslationEngine`.
public struct TranslationRequest: Equatable, Hashable, Sendable {
    /// Caller-assigned identifier returned verbatim on `TranslationResult.id`.
    public let id: String
    /// Source text to translate.
    public let text: String
    /// Explicit detected source language (never `nil` so short words cannot
    /// trigger `TranslationError.unableToIdentifyLanguage`).
    public let sourceLanguage: TranslationLanguage
    /// Viewer's resolved target language.
    public let targetLanguage: TranslationLanguage
    /// Glossary used to protect person names, nicknames, and private aliases.
    public let glossary: TranslationGlossary
    /// Optional bounded context for single-item cloud AI refinement.
    public let context: TranslationContext?

    public init(
        id: String,
        text: String,
        sourceLanguage: TranslationLanguage,
        targetLanguage: TranslationLanguage,
        glossary: TranslationGlossary = .empty,
        context: TranslationContext? = nil
    ) {
        self.id = id
        self.text = text
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.glossary = glossary
        self.context = context
    }
}

/// Output returned by a `TranslationEngine`.
public struct TranslationResult: Equatable, Hashable, Sendable, Codable {
    public let id: String
    public let translatedText: String
    public let sourceLanguage: TranslationLanguage
    public let targetLanguage: TranslationLanguage
    public let engineTier: TranslationEngineTier
    /// Attribution name shown in the quiet caption (for example `"Apple"` or
    /// the user's configured cloud AI model name).
    public let providerDisplayName: String

    public init(
        id: String,
        translatedText: String,
        sourceLanguage: TranslationLanguage,
        targetLanguage: TranslationLanguage,
        engineTier: TranslationEngineTier,
        providerDisplayName: String
    ) {
        self.id = id
        self.translatedText = translatedText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.engineTier = engineTier
        self.providerDisplayName = providerDisplayName
    }
}

/// Errors reported by a `TranslationEngine`.
public enum TranslationEngineError: Error, Equatable, Hashable, Sendable {
    case languagePackNotInstalled(source: TranslationLanguage, target: TranslationLanguage)
    case unsupportedLanguagePair(source: TranslationLanguage, target: TranslationLanguage)
    case unableToIdentifyLanguage
    case emptyInput
    case cancelled
    case engineUnavailable(reason: String)
    case outputGuardRejected(reason: String)
    case underlying(String)
}

/// Shared contract for on-device Apple translation, cloud AI refinement, and
/// deterministic test stubs.
public protocol TranslationEngine: Sendable {
    var engineTier: TranslationEngineTier { get }
    var providerDisplayName: String { get }

    func availability(
        from source: TranslationLanguage,
        to target: TranslationLanguage
    ) async -> TranslationAvailability

    func translate(_ request: TranslationRequest) async throws -> TranslationResult

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult]
}

public extension TranslationEngine {
    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        var results: [TranslationResult] = []
        results.reserveCapacity(requests.count)
        for request in requests {
            try Task.checkCancellation()
            let translated = try await translate(request)
            results.append(translated)
        }
        return results
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
